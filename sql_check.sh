#!/bin/bash
#===============================================================================
# sql_check.sh — TiDB SQL 质量巡检工具 v2.0
#===============================================================================
# 用法:
#   sql_check.sh total             集群级扫描（所有用户+所有库一次性）
#   sql_check.sh all               自动按用户/数据库轮询扫描
#   sql_check.sh user <u> <d>      指定用户和数据库扫描
#
#   sql_check.sh --help            显示帮助
#   sql_check.sh --dry-run         仅打印 SQL 不执行
#   sql_check.sh --format json     输出 JSON 格式报告
#
# 变更记录 (v1.6 → v2.0):
#   - 三脚本合一，消除 ~70% 重复代码
#   - 修复管道子 shell 变量丢失 Bug（all 模式评分永远为 0）
#   - 修复 $? 检测错位（mysql 返回值从未被正确捕获）
#   - 用安全字符串替换替代 eval（消除命令注入风险），变量名按长度降序防包含
#   - 消除硬编码计数器限制
#   - 统一系统库排除列表为可配置变量
#   - 增加 mysql/bc 客户端可用性检查
#   - 增加基于总分的退出码（0=通过, 1=警告, 2=严重）
#   - all 模式复用 run_checks 核心引擎，消除 ~80 行重复代码
#   - 支持 --dry-run / --format json / --help
#===============================================================================

set -euo pipefail

# bash 5.2 起 patsub_replacement 默认开启：${var//pat/repl} 中若 repl 含 &，
# 会把它展开成「被匹配的文本」。配置值（如 sql_exclude_keywords 的正则片段）
# 一旦含 &，替换结果就会把占位符回填进来、同时丢掉真实值，而且生成的 SQL
# 语法依然合法 —— 属于最难发现的静默错误。关掉它。
# 更早的 bash 没有这个选项，shopt -u 会返回非 0，在 set -e 下会直接退出，
# 所以必须 || true。
shopt -u patsub_replacement 2>/dev/null || true

# --- 前置检查 ------------------------------------------------------------------
if ! command -v mysql >/dev/null 2>&1; then
    echo -e "\033[0;31mmysql 客户端未安装，请先安装 MySQL 客户端\033[0m"
    exit 2
fi

if ! command -v bc >/dev/null 2>&1; then
    echo -e "\033[0;31mbc 未安装，请先安装 bc（apt install bc / yum install bc）\033[0m"
    exit 2
fi

# --- 常量 & 路径 ---------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/env_vars"
RULES_FILE="${SCRIPT_DIR}/rules.list"

# --- ANSI 颜色 -----------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
RESET='\033[0m'

# --- 全局状态 ------------------------------------------------------------------
DRY_RUN=false
HTML_SUMMARY_ONLY=false     # --summary-only：HTML 只放汇总，明细留在 .log
OUTPUT_FORMAT="table"       # table | json | html | json,html
SKIP_SPEC=""                # --skip 的原始串，如 3,7,9-11

# 被跳过的规则：(section):(序号)，如 poor_sql:3 / object:7
declare -a SKIPPED_RULES=()
declare -a SKIPPED_LABELS=()

# --- HTML 报告用的逐项结果 ------------------------------------------------------
# 每行一个 0x1F 分隔的记录：section|label|idx|name|coeff|result|score|status
# status = ok | skip | fail
declare -a REPORT_ROWS=()
REPORT_ROW_SEP=$'\x1f'

# HTML 报告用的逐项明细表（exec_sql_table 的输出），仅命中>0 的项
declare -a DETAIL_CAPTURE=()

# --- 作用域变量（显式绑定）------------------------------------------------------
# 脚本运行在 set -u 下。total 模式会同时给 user_list / db_list 赋值，但
# all 模式分两段跑：先逐用户跑 poor_sql，此时 db_list 还没人赋值；反之亦然。
# 不在这里给空值兜底，substitute_vars 展开时就会 unbound variable 直接退出。
user_list=""
db_list=""

# --- 解析命令行参数 ------------------------------------------------------------
MODE=""
USER_ARGS=""
DB_ARGS=""

# 位置参数按顺序收集，供 user 模式取用。不能用 $2/$3 —— 一旦前面出现
# --dry-run 之类的选项，位置就错位了。
POSITIONAL=()
LEGACY_EXIT_CODE=false

while [ $# -gt 0 ]; do
    arg="$1"
    case "$arg" in
        --legacy-exit-code)
            LEGACY_EXIT_CODE=true
            shift
            continue
            ;;
        --help|-h)
            cat <<'EOF'
用法: sql_check.sh <MODE> [OPTIONS]

MODE (必选其一):
  total             集群级扫描 — 所有用户和数据库一次性检查
  all               逐用户/逐库轮询 — 分别对每个用户和数据库输出结果
  user <u> <d>      指定范围 — 用户列表和数据库列表，单引号逗号分隔
                    例: sql_check.sh user "'rq1'" "'db1','db2'"

OPTIONS:
  --dry-run         仅打印将要执行的 SQL，不实际连接数据库
  --format FORMAT   额外输出报告：json / html / json,html（可组合）
  --summary-only    HTML 只输出汇总（不嵌逐项明细表）；明细仍完整写进 .log
  --skip LIST       跳过检查项，逗号分隔，支持闭区间，如 3 或 3,5-7
                    ⚠ 序号按【各检查类内部】从 1 计，与输出里的「检查项-NN」一致。
                      劣质SQL 与 对象规范 各自从 1 开始，所以 --skip 1 会同时
                      跳过两类的第 1 项（共 2 项），--skip 10 只影响对象规范。
  --legacy-exit-code
                    all 模式返回 0（v1.6 行为）。默认已改为随分数变化。
  --help, -h        显示此帮助

环境配置: 编辑同目录下的 env_vars 文件设置连接参数和阈值
EOF
            exit 0
            ;;
        --dry-run)     DRY_RUN=true ;;
        --summary-only) HTML_SUMMARY_ONLY=true ;;
        --format)
            if [ $# -lt 2 ]; then
                echo -e "${RED}--format 后面需要参数（table|json）${RESET}" >&2
                exit 1
            fi
            OUTPUT_FORMAT="$2"; shift ;;
        --format=*)    OUTPUT_FORMAT="${arg#*=}" ;;
        --skip)
            if [ $# -lt 2 ]; then
                echo -e "${RED}--skip 后面需要参数，如 --skip 3,7 或 --skip 3,5-7${RESET}" >&2
                exit 1
            fi
            SKIP_SPEC="$2"; SKIP_GIVEN=1; shift ;;
        --skip=*)      SKIP_SPEC="${arg#*=}"; SKIP_GIVEN=1 ;;
        --help|-h)     ;;   # 已在上面 exit 0
        total)         MODE="total"; POSITIONAL+=("$arg") ;;
        all)           MODE="all"; POSITIONAL+=("$arg") ;;
        user)          MODE="user"; POSITIONAL+=("$arg") ;;
        -*)            echo -e "${RED}未知选项 $arg${RESET}" >&2; exit 1 ;;
        *)             POSITIONAL+=("$arg") ;;
    esac
    shift
done

case "$OUTPUT_FORMAT" in
    table|json|html|json,html|html,json) ;;
    *) echo -e "${RED}--format 只支持 table / json / html / json,html，收到: $OUTPUT_FORMAT${RESET}" >&2; exit 1 ;;
esac

if [ "$MODE" = "user" ]; then
    USER_ARGS="${POSITIONAL[1]:-}"
    DB_ARGS="${POSITIONAL[2]:-}"
    if [ -z "$USER_ARGS" ] || [ -z "$DB_ARGS" ]; then
        echo -e "${RED}user 模式需要用户列表和数据库列表参数${RESET}"
        echo -e "${RED}例: sh $0 user \"'user1','user2'\" \"'db1','db2'\"${RESET}"
        exit 1
    fi
fi

# --- 解析 --skip 规格 -----------------------------------------------------------
# 语法: 逗号分隔的序号或闭区间 (a-b)，序号按各检查类内部从 1 计。
# 非法输入（非数字、区间倒挂、0 或负数）直接报错退出 —— 静默忽略等于
# 让用户以为跳过了、实际还在跑，是巡检工具最不能犯的错。
parse_skip_spec() {
    # --skip "" 与不带 --skip 必须区分：前者是用户填错了，静默忽略等于
    # 让他以为跳过了、实际全跑。
    if [ -n "${SKIP_GIVEN:-}" ] && [ -z "${SKIP_SPEC// /}" ]; then
        echo -e "${RED}--skip 的值为空，请填写序号，如 --skip 3,7${RESET}" >&2
        exit 1
    fi
    [ -z "$SKIP_SPEC" ] && return 0
    local IFS=',' part lo hi i
    for part in $SKIP_SPEC; do
        part="${part// /}"
        [ -z "$part" ] && continue
        if [[ "$part" =~ ^[0-9]+$ ]]; then
            lo=$((10#$part)); hi=$lo
        elif [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            lo=$((10#${BASH_REMATCH[1]})); hi=$((10#${BASH_REMATCH[2]}))
        else
            echo -e "${RED}--skip 值非法: '$part'（只接受 3 或 3-5 形式）${RESET}" >&2
            exit 1
        fi
        if [ "$lo" -lt 1 ] || [ "$hi" -lt "$lo" ]; then
            echo -e "${RED}--skip 区间非法: '$part'（序号从 1 开始且左端不得大于右端）${RESET}" >&2
            exit 1
        fi
        for ((i=lo; i<=hi; i++)); do SKIP_SET+=("$i"); done
    done
    return 0
}

declare -a SKIP_SET=()
parse_skip_spec

# 越界检查必须在读到 rules.list 之后做（需要知道每类实际条数）
validate_skip_range() {
    [ "${#SKIP_SET[@]}" -eq 0 ] && return 0
    if [ ! -f "$RULES_FILE" ]; then
        echo -e "${RED}规则文件 $RULES_FILE 不存在！${RESET}" >&2
        exit 1
    fi
    local poor_cnt obj_cnt
    poor_cnt=$(count_rules "poor_sql")
    obj_cnt=$(count_rules "object")
    local max_cnt=$(( poor_cnt > obj_cnt ? poor_cnt : obj_cnt ))
    local j
    for j in "${SKIP_SET[@]}"; do
        if [ "$j" -gt "$max_cnt" ]; then
            echo -e "${RED}--skip 序号 $j 越界：劣质SQL ${poor_cnt} 项、对象规范 ${obj_cnt} 项，序号按各类内部从 1 计${RESET}" >&2
            exit 1
        fi
    done
}

if [ -z "$MODE" ]; then
    echo -e "${RED}请指定模式: total | all | user${RESET}"
    echo -e "使用 --help 查看完整用法"
    exit 1
fi

# --- 加载配置 ------------------------------------------------------------------
if [ ! -f "$ENV_FILE" ]; then
    echo -e "${RED}配置文件 $ENV_FILE 不存在！${RESET}"
    exit 1
fi
source "$ENV_FILE"

# 系统库排除列表（env_vars 可覆盖，未配置则使用默认值）
SYSTEM_DB_EXCLUDE="${system_db_exclude:-'INFORMATION_SCHEMA','METRICS_SCHEMA','PERFORMANCE_SCHEMA','mysql','test','sys'}"

if [ ! -f "$RULES_FILE" ]; then
    echo -e "${RED}规则文件 $RULES_FILE 不存在！${RESET}"
    exit 1
fi

# --- 安全变量替换（替代危险的 eval）----------------------------------------------
# 仅支持 ${var} 形式（统一规则文件写法，避免 $var 被部分匹配的风险）
# 变量名按长度降序排列，确保 scan_process_keys 在 process_keys 之前替换，
# 杜绝变量名包含关系导致的误匹配
substitute_vars() {
    local str="$1"
    # 变量名按长度降序 — 先替换长名再替换短名，防止部分匹配
    # 每个展开都带 :- 默认空值：脚本运行在 set -u 下，而 poor_sql 阶段
    # 不会给 db_list 赋值（反之亦然），裸展开会直接击穿脚本。
    # 劣质 SQL 变量（按长度降序）
    str="${str//\$\{cartesian_query_elapsed\}/${cartesian_query_elapsed:-}}"
    str="${str//\$\{sql_exclude_keywords\}/${sql_exclude_keywords:-}}"
    str="${str//\$\{scan_process_keys\}/${scan_process_keys:-}}"
    str="${str//\$\{sql_text_length\}/${sql_text_length:-}}"
    str="${str//\$\{query_elapsed\}/${query_elapsed:-}}"
    str="${str//\$\{process_keys\}/${process_keys:-}}"
    str="${str//\$\{begin_time\}/${begin_time:-}}"
    str="${str//\$\{user_list\}/${user_list:-}}"
    str="${str//\$\{mem_size\}/${mem_size:-}}"
    str="${str//\$\{end_time\}/${end_time:-}}"
    # 对象规范变量（按长度降序）
    str="${str//\$\{standard_data_type\}/${standard_data_type:-}}"
    str="${str//\$\{idx_column_cnt\}/${idx_column_cnt:-}}"
    str="${str//\$\{column_count\}/${column_count:-}}"
    str="${str//\$\{name_length\}/${name_length:-}}"
    str="${str//\$\{db_list\}/${db_list:-}}"
    str="${str//\$\{idx_cnt\}/${idx_cnt:-}}"
    echo "$str"
}

# --- 数据库连接检测 ------------------------------------------------------------
check_db_connection() {
    echo ''
    echo '-----------------------------------------------------------'
    echo -e "The Target Database Connect Check ............."
    echo -e "DB Connection: mysql -h $HOST -P $PORT -u $USER"

    if $DRY_RUN; then
        echo -e "${YELLOW}[DRY-RUN] 跳过连接检测${RESET}"
        return 0
    fi

    # 注意：本函数运行在 set -e 下。命令替换失败会让 shell 直接退出，
    # 下面的 if 分支根本走不到。必须用 || true 吃掉返回码，再由 $conn_flag
    # 是否为空来判断，才能真正打印失败提示。
    local conn_flag=""
    conn_flag=$(mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N \
        -e "select ifnull(count(*),0) from mysql.user" 2>/dev/null) || true
    if [ -z "$conn_flag" ]; then
        echo -e "${RED}DB Connect Failed, Please check!!!${RESET}"
        exit 1
    else
        echo -e "${GREEN}DB Connect Successfully!!!${RESET}"
        echo ''
    fi
}

# --- 执行单条 SQL（正确捕获返回值）-----------------------------------------------
# exec_sql 在命令替换里执行（子 shell），全局变量传不回来，
# 所以 stderr 落在这个固定文件里，由调用方读。只进 JSON 的 failed_rules，
# 绝不回显到终端 —— mysql 的报错可能带连接串片段。
# 必须在顶层创建：exec_sql 运行在命令替换的子 shell 里，
# 在那里赋值传不回来。
SQL_ERR_FILE=$(mktemp "${TMPDIR:-/tmp}/sqlcheck_err.XXXXXX")
trap 'rm -f "$SQL_ERR_FILE"' EXIT
SQL_ERR=""                      # 调用方 read_sql_err 后填这里

exec_sql() {
    local sql="$1"
    : > "$SQL_ERR_FILE"
    if $DRY_RUN; then
        echo "0|0"
        return 0
    fi
    local result rc
    result=$(mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N -e "$sql" 2>"$SQL_ERR_FILE") && rc=$? || rc=$?
    result=${result:-0}
    echo "${result}|${rc}"
}

# 读取并压平上一次 exec_sql 的 stderr。压平换行/制表符是必须的：
# stderr 是多行的，裸换行会破坏 JSON 字符串（json_string_array 只转义引号）。
read_sql_err() {
    SQL_ERR=""
    [ -n "$SQL_ERR_FILE" ] && [ -s "$SQL_ERR_FILE" ] || return 0
    # 过滤所有客户端 warning 行，不只是密码那一条：
    #   Oracle : mysql: [Warning] Using a password on the command line interface can be insecure.
    #            mysql: [Warning] World-writable config file '...' is ignored.
    #   MariaDB: Warning: World-writable config file '...' is ignored
    # 世界可写 cnf 的警告会带完整路径，路径一长就把 200 字符窗口吃光、
    # 把真正的 ERROR 挤出 cut -c1-200 —— 那正是 failed_rules 唯一的诊断信息。
    # 只删行首是 "mysql: [Warning]" / "Warning:" 的整行，真实报错一律保留。
    # || true：过滤后若 stderr 为空，grep 返回 1，在 set -euo pipefail 下会打断脚本。
    SQL_ERR=$(grep -viE '^mysql: \[Warning\]|^Warning:' "$SQL_ERR_FILE" \
        | tr '\n\t' '  ' | sed 's/  */ /g' | cut -c1-200 || true)
    return 0
}

# --- 执行带表头输出的 SQL（用于生成明细日志）------------------------------------
exec_sql_table() {
    local sql="$1"
    if $DRY_RUN; then
        echo "[DRY-RUN] $sql"
        return 0
    fi
    mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" --table -e "$sql" 2>/dev/null || true
}

# --- 输出对齐计算 ---------------------------------------------------------------
calc_padding() {
    local text="$1"
    local total_width="${2:-90}"
    local display_length
    display_length=$(echo -n "$text" | awk '{
        len=0; for(i=1;i<=length;i++){c=substr($0,i,1);len+=((c~/[一-龥]/)?2:1)} print len
    }')
    echo $((total_width - display_length))
}

# --- 格式化单条检查结果行 -------------------------------------------------------
# 参数: counter name padding score result score_result [label_prefix]
format_result_line() {
    local counter="$1" name="$2" padding="$3" score="$4" result="$5" score_result="$6"
    printf "检查项-%02d：%s%*s 分值系数：%-10.2f  检查结果：%-10s    得分: %-10.2f\n" \
        "$counter" "$name" "$padding" "" "$score" "$result" "-$score_result"
}

format_result_line_compact() {
    local label="$1" counter="$2" name="$3" padding="$4" score="$5" result="$6" score_result="$7"
    printf "%-20s 检查项-%02d：%s%*s 系数:%-6.2f 结果:%-8s 得分:-%.2f\n" \
        "$label" "$counter" "$name" "$padding" "" "$score" "$result" "$score_result"
}

# --- 逐行读取规则文件并返回规则数组 --------------------------------------------
count_rules() {
    local section="$1" target_section="" in_target=false n=0
    case "$section" in
        poor_sql) target_section="[劣质SQL检查]" ;;
        object)   target_section="[对象规范检查]" ;;
    esac
    while IFS='|' read -r score name sql; do
        if [ -z "$name" ]; then continue
        elif [ "$name" = "$target_section" ]; then in_target=true; continue
        elif [[ "$name" == \[*\] ]]; then [ "$in_target" = true ] && break; continue
        fi
        [ "$in_target" = true ] && [ -n "$score" ] && n=$((n+1))
    done < "$RULES_FILE"
    echo "$n"
}

parse_rules_into_array() {
    local -n arr=$1
    local section=$2        # "poor_sql" | "object"
    local target_section="" in_target=false
    arr=()

    case "$section" in
        poor_sql) target_section="[劣质SQL检查]" ;;
        object)   target_section="[对象规范检查]" ;;
    esac

    # 序号按**各检查类内部**从 1 计，与输出一致：劣质SQL 与 对象规范
    # 各自从 01 开始，各带独立章节标题（见 run_checks 的节标题）。
    # 因此 --skip 1 会同时跳过两类的第 1 项 —— 这是两套编号的必然结果，
    # 已在 --help 与报错文案里写明。
    local n=0 idx=0 skip=false j
    while IFS='|' read -r score name sql; do
        if [ -z "$name" ]; then
            continue
        elif [ "$name" = "$target_section" ]; then
            in_target=true
            continue
        elif [[ "$name" == \[*\] ]]; then
            [ "$in_target" = true ] && break
            continue
        fi
        if [ "$in_target" = true ] && [ -n "$score" ]; then
            n=$((n + 1))
            idx=$n
            skip=false
            for j in "${SKIP_SET[@]}"; do
                [ "$j" = "$idx" ] && { skip=true; break; }
            done
            if $skip; then
                SKIPPED_RULES+=("${section}:${idx}")
                SKIPPED_LABELS+=("${section}:${idx}:$(substitute_vars "$name")")
                # 仍然放进数组并打标记，让 run_checks 按 idx 就地输出。
                # 若在这里 continue 掉，跳过项会在输出里全部挤到执行项之前，
                # 出现「检查项-02 显示在 01 上方」的乱序。
                arr+=("${score}|${name}|${sql}"$'\x1f'"${idx}"$'\x1f'"1")
                continue
            fi
            # 序号带上原始 idx：跳过项移出数组后若重新编号，
            # 输出里的「检查项-NN」就会和 --skip 的序号对不上。
            # SQL 文本本身含 '|'（正则交替），不能用 '|' 分隔附加字段。
            # 用 ASCII 单元分隔符 0x1F，正常 SQL / 规则名里不会出现。
            arr+=("${score}|${name}|${sql}"$'\x1f'"${idx}"$'\x1f'"0")
        fi
    done < "$RULES_FILE"
}

# --- 执行规则检查（核心引擎）---------------------------------------------------
# 参数:
#   $1 = scope_list       $user_list 或 $db_list
#   $2 = check_type       "poor_sql" | "object"
#   $3 = log_file         日志文件路径
#   $4 = header_label     标题显示文本
#   $5 = rules_array_ref  规则数组引用（nameref）
#   $6 = counter_out_ref  输出：计数器（nameref）
#   $7 = score_out_ref    输出：总分（nameref）
#   $8 = compact_label    可选：compact 模式下的前置标签（如用户名/数据库名）
# 全局：记录本次运行中「执行失败」的规则，供退出码与 JSON 使用。
# 巡检工具最不该把「查不出来」和「没问题」记成同一个数。
declare -a FAILED_RULES=()

run_checks() {
    local scope_list="$1"
    local check_type="$2"
    local log_file="$3"
    local header_label="$4"
    local -n _rules=$5
    local -n _counter=$6
    local -n _score_sum=$7
    local compact_label="${8:-}"     # 非空 = compact 模式（不打印节头）

    _counter=0
    _score_sum=0
    local section_title=""

    case "$check_type" in
        poor_sql) section_title="劣质SQL检查" ;;
        object)   section_title="对象规范检查" ;;
    esac

    # --- 节标题（compact 模式跳过）---
    if [ -z "$compact_label" ]; then
        echo -e "${RED}$(printf '=%.0s' {1..140})${RESET}" | tee -a "$log_file"
        echo -e "${RED}${section_title} — ${header_label}${RESET}" | tee -a "$log_file"
        echo "---------------------------------------" | tee -a "$log_file"
        if [ "$check_type" = "poor_sql" ]; then
            printf "${GREEN}%-20s${RESET}: ${GREEN}%s${RESET}\n" "Scan Time Range" "[${begin_time}] ~ [${end_time}]" | tee -a "$log_file"
            printf "${GREEN}%-20s${RESET}: ${GREEN}%s${RESET}\n" "SQL Exclude Keywords" "${sql_exclude_keywords}" | tee -a "$log_file"
        fi
        echo '' | tee -a "$log_file"
    fi

    # 被跳过的规则要在输出里明确标注，不能静默消失 ——
    # 否则「主动跳过」会等价于「没有问题」，与 FAILED_RULES 同一类错误。
    local _sk
    # ★ 设置全局变量供 substitute_vars 使用（export 给子进程不需要，但给同进程函数可见需要）
    # 这些是 deliberately global — substitute_vars 依赖它们
    if [ "$check_type" = "poor_sql" ]; then
        user_list="$scope_list"
    else
        db_list="$scope_list"
    fi

    for rule in "${_rules[@]}"; do
        # 注意：SQL 文本内含 '|'，read 只能给 3 个变量，多给一个会把 SQL 截断。
        local rule_meta="${rule##*$'\x1f'}"          # 最后一个 0x1F 之后是跳过标记
        local rule_head="${rule%$'\x1f'*}"
        local rule_idx="${rule_head##*$'\x1f'}"       # 再往前是原始序号
        IFS='|' read -r score name sql <<< "${rule_head%$'\x1f'*}"
        [ -z "$name" ] && continue

        # 用原始序号而非执行顺序，保证「检查项-NN」与 --skip 的序号一致
        _counter="${rule_idx:-$((_counter + 1))}"

        # 跳过项就地打印，保持与执行项相同的阅读顺序（不能全挤到前面）
        if [ "$rule_meta" = "1" ]; then
            local pad_sk
            pad_sk=$(calc_padding "$(substitute_vars "$name")" 90)
            REPORT_ROWS+=("${check_type}|${compact_label}|${_counter}|$(substitute_vars "$name")|${score}|-|-|skip")
            if [ -n "$compact_label" ]; then
                printf "%-20s 检查项-%02d：%s%*s  已跳过 (--skip)\n" \
                    "$compact_label" "$_counter" "$(substitute_vars "$name")" "$pad_sk" "" | tee -a "$log_file"
            else
                printf "${YELLOW}检查项-%02d：%s%*s  已跳过 (--skip)${RESET}\n" \
                    "$_counter" "$(substitute_vars "$name")" "$pad_sk" "" | tee -a "$log_file"
            fi
            continue
        fi

        # 安全变量替换
        local rendered_sql rendered_name
        rendered_sql=$(substitute_vars "$sql")
        rendered_name=$(substitute_vars "$name")

        if $DRY_RUN; then
            echo -e "${CYAN}[DRY-RUN] 检查项-$_counter: $rendered_name${RESET}" | tee -a "$log_file"
            echo -e "${CYAN}  SQL: ${rendered_sql:0:200}...${RESET}" | tee -a "$log_file"
            echo -e "${CYAN}  分值系数: $score${RESET}" | tee -a "$log_file"
            continue
        fi

        # ★ 正确捕获 mysql 返回码
        local output result mysql_rc
        output=$(exec_sql "$rendered_sql")
        result="${output%%|*}"
        mysql_rc="${output##*|}"
        result=${result:-0}
        read_sql_err

        # 计分
        local score_result
        score_result=$(echo "scale=2; $result * $score" 2>/dev/null | bc 2>/dev/null || echo "0")
        score_result=${score_result:-0}
        _score_sum=$(echo "scale=2; $_score_sum + $score_result" 2>/dev/null | bc 2>/dev/null || echo "$_score_sum")
        _score_sum=${_score_sum:-0}

        # 生成明细 SQL（count→*）
        local detail_sql
        if [ "$check_type" = "poor_sql" ]; then
            detail_sql=$(echo "$rendered_sql" | sed 's/count(distinct digest)/*/g')
        else
            detail_sql=$(echo "$rendered_sql" | sed 's/count(\*)/*/g')
        fi

        local padding_width
        padding_width=$(calc_padding "$rendered_name" 90)

        if [ "$mysql_rc" -eq 0 ]; then
            REPORT_ROWS+=("${check_type}|${compact_label}|${_counter}|${rendered_name}|${score}|${result}|${score_result}|ok")
            if [ -n "$compact_label" ]; then
                format_result_line_compact "$compact_label" "$_counter" "$rendered_name" \
                    "$padding_width" "$score" "$result" "$score_result" | tee -a "$log_file"
            else
                format_result_line "$_counter" "$rendered_name" \
                    "$padding_width" "$score" "$result" "$score_result" | tee -a "$log_file"
            fi
            # 明细表同时落日志和内存（供 HTML 嵌入），只有命中>0 才有内容，
            # 避免把空表塞进报告。
            local _det
            _det=$(exec_sql_table "$detail_sql")
            printf '%s\n' "$_det" >> "$log_file"
            if [ "$result" != "0" ] && [ -n "$_det" ]; then
                # 分隔符必须用 0x1F —— 明细是 mysql --table 输出，正文全是 '|'
                DETAIL_CAPTURE+=("${check_type}"$'\x1f'"${_counter}"$'\x1f'"${rendered_name}"$'\x1f'"${_det}")
            fi
        else
            # 把 mysql 的报错附在规则名后面：failed_rules 从「哪条挂了」
            # 升级成「为什么挂了」，真实库的列名兼容性排查全靠它。
            if [ -n "$SQL_ERR" ]; then
                FAILED_RULES+=("${check_type}:${_counter}:${rendered_name} — ${SQL_ERR}")
            else
                FAILED_RULES+=("${check_type}:${_counter}:${rendered_name}")
            fi
            REPORT_ROWS+=("${check_type}|${compact_label}|${_counter}|${rendered_name}|${score}|执行失败|-|fail")
            if [ -n "$compact_label" ]; then
                printf "%-20s 检查项-%02d：%s%*s 执行失败 (rc=%s)\n" \
                    "$compact_label" "$_counter" "$rendered_name" "$padding_width" "" "$mysql_rc" | tee -a "$log_file"
            else
                printf "检查项-%02d：%s%*s 检查结果：执行失败 (rc=%s)\n" \
                    "$_counter" "$rendered_name" "$padding_width" "" "$mysql_rc" | tee -a "$log_file"
            fi
        fi
    done

    # 输出总分
    if [ "${#_rules[@]}" -gt 0 ] || [ "${#SKIPPED_RULES[@]}" -gt 0 ]; then
        local sum_display
        if [ "$(echo "$_score_sum == 0" | bc 2>/dev/null)" = "1" ]; then
            sum_display=$(printf "%.1f" "$_score_sum")
        else
            sum_display=$(printf -- "-%.1f" "$_score_sum")
        fi
        if [ -n "$compact_label" ]; then
            printf "${RED}%-20s ${section_title}总分：%s${RESET}\n" "$compact_label" "$sum_display" | tee -a "$log_file"
        else
            printf "${RED}${section_title}总分：%s${RESET}\n" "$sum_display" | tee -a "$log_file"
        fi
        echo "" | tee -a "$log_file"
    fi
}

# --- 模式: user（指定用户+数据库）----------------------------------------------
run_mode_user() {
    local log_file="${SCRIPT_DIR}/user_detail_log_$(date "+%Y%m%d%H%M%S").log"
    local user_list="$USER_ARGS"
    local db_list="$DB_ARGS"
    local lower_user_list="${user_list,,}"
    local lower_db_list="${db_list,,}"

    check_db_connection

    if ! $DRY_RUN; then
        local user_exists db_exists
        user_exists=$(mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N \
            -e "select ifnull(count(*),0) from mysql.user where lower(user) in ($lower_user_list)" 2>/dev/null)
        db_exists=$(mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N \
            -e "select ifnull(count(*),0) from information_schema.SCHEMATA where lower(SCHEMA_NAME) in ($lower_db_list)" 2>/dev/null)

        user_exists=${user_exists:-0}
        db_exists=${db_exists:-0}

        if [ "$user_exists" -eq 0 ]; then
            echo -e "${RED}The User $lower_user_list not exists, Please check!!!${RESET}"
        fi
        if [ "$db_exists" -eq 0 ]; then
            echo -e "${RED}The DB $lower_db_list not exists, Please check!!!${RESET}"
        fi
        [ "$user_exists" -eq 0 ] || [ "$db_exists" -eq 0 ] && exit 1
    fi

    local poor_rules=() object_rules=()
    parse_rules_into_array poor_rules "poor_sql"
    parse_rules_into_array object_rules "object"

    local counter score_sum
    run_checks "$user_list" "poor_sql" "$log_file" "用户：$user_list" poor_rules counter score_sum
    local poor_score=$score_sum

    run_checks "$db_list" "object" "$log_file" "数据库：$db_list" object_rules counter score_sum
    local obj_score=$score_sum

    echo "" | tee -a "$log_file"
    echo -e "${GREEN}明细日志: $log_file${RESET}"
    printf "\n\n"

    case "$OUTPUT_FORMAT" in
        *json*) generate_json "$poor_score" "$obj_score" "$log_file" ;;
    esac
    case "$OUTPUT_FORMAT" in
        *html*) generate_html "user" "$poor_score" "$obj_score" "$log_file" ;;
    esac

    FINAL_POOR_SCORE=$poor_score
    FINAL_OBJ_SCORE=$obj_score
}

# --- 模式: total（集群级，一次性扫描所有用户+库）-------------------------------
run_mode_total() {
    local log_file="${SCRIPT_DIR}/total_detail_log_$(date "+%Y%m%d%H%M%S").log"

    check_db_connection

    local user_list db_list
    if $DRY_RUN; then
        user_list="'dry_run_user'"
        db_list="'dry_run_db'"
    else
        user_list=$(mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N \
            -e "select group_concat('''',user,'''') from mysql.user;" 2>/dev/null)
        db_list=$(mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N \
            -e "select group_concat('''',schema_name,'''') from information_schema.SCHEMATA where SCHEMA_NAME not in (${SYSTEM_DB_EXCLUDE});" 2>/dev/null)
    fi

    local poor_rules=() object_rules=()
    parse_rules_into_array poor_rules "poor_sql"
    parse_rules_into_array object_rules "object"

    local counter score_sum
    run_checks "$user_list" "poor_sql" "$log_file" "用户：$user_list" poor_rules counter score_sum
    local poor_score=$score_sum

    run_checks "$db_list" "object" "$log_file" "数据库：$db_list" object_rules counter score_sum
    local obj_score=$score_sum

    echo "" | tee -a "$log_file"
    echo -e "${GREEN}明细日志: $log_file${RESET}"
    printf "\n\n"

    case "$OUTPUT_FORMAT" in
        *json*) generate_json "$poor_score" "$obj_score" "$log_file" ;;
    esac
    case "$OUTPUT_FORMAT" in
        *html*) generate_html "total" "$poor_score" "$obj_score" "$log_file" ;;
    esac

    FINAL_POOR_SCORE=$poor_score
    FINAL_OBJ_SCORE=$obj_score
}

# --- 模式: all（逐用户/逐库轮询）------------------------------------------------
# ★ 关键修复：使用进程替换 < <(mysql ...) 替代管道，避免子 shell 变量丢失
# ★ 复用 run_checks() 核心引擎，compact 模式抑制节头、逐项输出
run_mode_all() {
    local log_file="${SCRIPT_DIR}/all_detail_log_$(date "+%Y%m%d%H%M%S").log"
    ALL_POOR_SCORE=0
    ALL_OBJ_SCORE=0

    check_db_connection

    # 解析规则（一次性）
    local poor_rules=() object_rules=()
    parse_rules_into_array poor_rules "poor_sql"
    parse_rules_into_array object_rules "object"

    # 分组明细，供 generate_json_all 输出（all 是多用户/多库结果，形状与 total/user 不同）
    ALL_USER_NAMES=(); ALL_USER_SCORES=(); ALL_DB_NAMES=(); ALL_DB_SCORES=()
    echo -e "${RED}=========================================================================== 劣质SQL检查 ===========================================================================${RESET}" | tee -a "$log_file"
    printf "${GREEN}%-20s${RESET}: ${GREEN}%s${RESET}\n" "Scan Time Range" "[${begin_time}] ~ [${end_time}]" | tee -a "$log_file"
    printf "${GREEN}%-20s${RESET}: ${GREEN}%s${RESET}\n" "SQL Exclude Keywords" "${sql_exclude_keywords}" | tee -a "$log_file"
    echo '' | tee -a "$log_file"

    if $DRY_RUN; then
        echo -e "${YELLOW}[DRY-RUN] 将逐用户执行劣质SQL检查${RESET}"
    else
        while read -r user_line; do
            local counter score_sum
            local user_list="'$user_line'"
            # compact 模式：跳过节头，用用户名作为每行的前置标签
            run_checks "$user_list" "poor_sql" "$log_file" "" poor_rules counter score_sum "$user_line"
            ALL_POOR_SCORE=$(echo "scale=2; ${ALL_POOR_SCORE:-0} + $score_sum" | bc)
            ALL_USER_NAMES+=("$user_line"); ALL_USER_SCORES+=("$score_sum")
        done < <(mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N \
            -e "select user from mysql.user;" 2>/dev/null)
    fi

    # ===== 对象规范检查：逐数据库 =====
    echo -e "${RED}=========================================================================== 对象规范检查 ===========================================================================${RESET}" | tee -a "$log_file"

    if $DRY_RUN; then
        echo -e "${YELLOW}[DRY-RUN] 将逐数据库执行对象规范检查${RESET}"
    else
        while read -r db_line; do
            local counter score_sum
            local db_list="'$db_line'"
            run_checks "$db_list" "object" "$log_file" "" object_rules counter score_sum "$db_line"
            ALL_OBJ_SCORE=$(echo "scale=2; ${ALL_OBJ_SCORE:-0} + $score_sum" | bc)
            ALL_DB_NAMES+=("$db_line"); ALL_DB_SCORES+=("$score_sum")
        done < <(mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N \
            -e "select SCHEMA_NAME from information_schema.SCHEMATA where SCHEMA_NAME not in (${SYSTEM_DB_EXCLUDE});" 2>/dev/null)
    fi

    echo "" | tee -a "$log_file"
    echo -e "${GREEN}明细日志: $log_file${RESET}"
    printf "\n\n"

    # v2.0.3：all 模式补 JSON（此前三种模式里唯一不产 JSON 的，恰好最适合挂 cron）
    case "$OUTPUT_FORMAT" in
        *json*) generate_json_all "${ALL_POOR_SCORE:-0}" "${ALL_OBJ_SCORE:-0}" "$log_file" ;;
    esac
    case "$OUTPUT_FORMAT" in
        *html*) generate_html "all" "${ALL_POOR_SCORE:-0}" "${ALL_OBJ_SCORE:-0}" "$log_file" ;;
    esac

    # all 模式原先每用户/库独立计分、退出码恒 0，导致「查出 50 条和 0 条返回码一样」。
    # 默认改为累加，让退出码反映实际情况；--legacy-exit-code 可恢复 v1.6 行为。
    if $LEGACY_EXIT_CODE; then
        FINAL_POOR_SCORE=0
        FINAL_OBJ_SCORE=0
    else
        FINAL_POOR_SCORE=$ALL_POOR_SCORE
        FINAL_OBJ_SCORE=$ALL_OBJ_SCORE
    fi
}

# --- JSON 报告生成 -------------------------------------------------------------
# 把 FAILED_RULES 渲染成合法的 JSON 字符串数组。
# 规则名里含引号、逗号、方括号，必须逐个转义，不能靠 printf/sed 拼。
json_string_array() {
    local -n _arr=$1
    local first=true item esc
    printf '['
    # 空数组在 bash < 4.4 的 set -u 下展开会报 unbound variable，先判长度
    if [ "${#_arr[@]}" -eq 0 ]; then
        printf ']'
        return
    fi
    for item in "${_arr[@]}"; do
        # 转义反斜杠与双引号，并把制表/换行压平
        esc="${item//\\/\\\\}"
        esc="${esc//\"/\\\"}"
        esc="${esc//$'\t'/ }"
        esc="${esc//$'\n'/ }"
        $first || printf ','
        first=false
        printf '"%s"' "$esc"
    done
    printf ']'
}

generate_json() {
    local poor_score="$1" obj_score="$2" log_file="$3"
    local json_file="${log_file%.log}.json"
    local total_score
    total_score=$(echo "scale=2; $poor_score + $obj_score" 2>/dev/null | bc 2>/dev/null || echo "0")

    cat > "$json_file" <<JSONEOF
{
  "tool": "sql_check",
  "version": "2.1.1",
  "scan_time": "$(date '+%Y-%m-%d %H:%M:%S')",
  "target_host": "${HOST}:${PORT}",
  "time_range": "${begin_time} ~ ${end_time}",
  "scores": {
    "poor_sql": $(printf "%.2f" "$poor_score"),
    "object_check": $(printf "%.2f" "$obj_score"),
    "total": $(printf "%.2f" "$total_score")
  },
  "detail_log": "$log_file",
  "failed_rules": $(json_string_array FAILED_RULES),
  "skipped_rules": $(json_string_array SKIPPED_LABELS)
}
JSONEOF
    echo -e "${GREEN}JSON 报告: $json_file${RESET}" | tee -a "$log_file"
}

generate_json_all() {
    local poor_score="$1" obj_score="$2" log_file="$3"
    local json_file="${log_file%.log}.json"
    local total_score
    total_score=$(echo "scale=2; $poor_score + $obj_score" 2>/dev/null | bc 2>/dev/null || echo "0")

    # all 模式是多用户/多库分组结果，形状与 total/user 不同：每个用户/库一个对象。
    # 这是产品决策（分组 vs 汇总），单列 by_user / by_databases 两个数组而不是拍平。
    _json_group_array() {
        local -n _names=$1 _scores=$2
        local first=true i esc n
        printf '['
        if [ "${#_names[@]}" -eq 0 ]; then printf ']'; return; fi
        for i in "${!_names[@]}"; do
            n="${_names[$i]}"
            # 转义与 json_string_array 同口径
            esc="${n//\\/\\\\}"; esc="${esc//\"/\\\"}"
            esc="${esc//$'\t'/ }"; esc="${esc//$'\n'/ }"
            $first || printf ','
            first=false
            printf '{"name":"%s","score":%s}' "$esc" "$(printf '%.2f' "${_scores[$i]:-0}")"
        done
        printf ']'
    }

    cat > "$json_file" <<JSONEOF
{
  "tool": "sql_check",
  "version": "2.1.1",
  "mode": "all",
  "scan_time": "$(date '+%Y-%m-%d %H:%M:%S')",
  "target_host": "${HOST}:${PORT}",
  "time_range": "${begin_time} ~ ${end_time}",
  "scores": {
    "poor_sql": $(printf "%.2f" "$poor_score"),
    "object_check": $(printf "%.2f" "$obj_score"),
    "total": $(printf "%.2f" "$total_score")
  },
  "by_user": $( _json_group_array ALL_USER_NAMES ALL_USER_SCORES ),
  "by_database": $( _json_group_array ALL_DB_NAMES ALL_DB_SCORES ),
  "detail_log": "$log_file",
  "failed_rules": $(json_string_array FAILED_RULES),
  "skipped_rules": $(json_string_array SKIPPED_LABELS)
}
JSONEOF
    echo -e "${GREEN}JSON 报告: $json_file${RESET}" | tee -a "$log_file"
}

# --- HTML 报告 -----------------------------------------------------------------
# 生成单文件 HTML：自包含 CSS，无外链、无 JS 依赖，可直接当附件转发。
# 明细用 <details> 折叠，不单独存文件 —— 用户要求「太大可拆」，但拆成多文件
# 就需要打包/相对路径管理，运维机上反而更脆。用折叠 + CSS 控制，单文件即可。
html_escape() {
    local s="$1"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    s="${s//\"/&quot;}"
    printf '%s' "$s"
}

# 档位判定：与退出码同口径（0 通过 / 1 警告 <=2.0 / 2 严重 >2.0）
score_verdict() {
    local abs_score="$1"
    if [ "${#FAILED_RULES[@]}" -gt 0 ]; then
        printf 'incomplete'; return
    fi
    if [ "$(echo "$abs_score == 0" | bc 2>/dev/null)" = "1" ]; then
        printf 'pass'
    elif [ "$(echo "$abs_score <= 2.0" | bc 2>/dev/null)" = "1" ]; then
        printf 'warn'
    else
        printf 'fail'
    fi
}

generate_html() {
    local mode="$1" poor_score="$2" obj_score="$3" log_file="$4"
    local html_file="${log_file%.log}.html"
    local total_score abs_total verdict verdict_text verdict_cls
    total_score=$(echo "scale=2; $poor_score + $obj_score" 2>/dev/null | bc 2>/dev/null || echo "0")
    abs_total=$(echo "scale=2; if ($total_score < 0) -1 * $total_score else $total_score" 2>/dev/null | bc 2>/dev/null || echo "0")
    verdict=$(score_verdict "$abs_total")
    case "$verdict" in
        pass)       verdict_text="通过"; verdict_cls="ok" ;;
        warn)       verdict_text="警告"; verdict_cls="warn" ;;
        fail)       verdict_text="严重"; verdict_cls="bad" ;;
        *)          verdict_text="结论不完整"; verdict_cls="bad" ;;
    esac

    # 明细映射：key = section|idx -> 明细表文本（exec_sql_table 的原样输出）
    # bash 4 没有关联数组的嵌套，用两段循环拼 key。
    declare -A det_map=()
    local d k
    for d in "${DETAIL_CAPTURE[@]:-}"; do
        [ -z "$d" ] && continue
        # 不能用 read：read 只读第一行，而明细是多行文本（表格会有 N 行）。
        # 用参数展开按 0x1F 逐个剥离，最后一段自然包含全部换行。
        _rest="$d"
        _ds="${_rest%%$'\x1f'*}"; _rest="${_rest#*$'\x1f'}"
        _di="${_rest%%$'\x1f'*}"; _rest="${_rest#*$'\x1f'}"
        _dn="${_rest%%$'\x1f'*}"; _dt="${_rest#*$'\x1f'}"
        det_map["${_ds}|${_di}"]="$_dt"
    done

    # 逐项结果 -> HTML 行。REPORT_ROWS 每行：section|label|idx|name|coeff|result|score|status
    local rows_html="" sec r label idx name coeff result score status
    local cur_sec=""
    for r in "${REPORT_ROWS[@]:-}"; do
        [ -z "$r" ] && continue
        IFS='|' read -r sec label idx name coeff result score status <<< "$r"
        # 节标题只在 section 变化时插入
        if [ "$sec" != "$cur_sec" ]; then
            case "$sec" in
                poor_sql) local title="劣质 SQL 检查" ;;
                object)   local title="对象规范检查" ;;
                *)        local title="$sec" ;;
            esac
            [ -n "$cur_sec" ] && rows_html+="</tbody></table></section>"
            rows_html+="<section><h2>${title}</h2><table><thead><tr><th>#</th><th>检查项</th><th>系数</th><th>命中</th><th>得分</th></tr></thead><tbody>"
            cur_sec="$sec"
        fi
        local row_cls=""
        case "$status" in
            skip) row_cls=" class=\"skip\"" ;;
            fail) row_cls=" class=\"fail\"" ;;
        esac
        local label_html=""
        [ -n "$label" ] && label_html="<span class=\"scope\">$(html_escape "$label")</span> "
        # 明细：默认嵌入（陈攀峰要求「明细放到 HTML 里」），--summary-only 时不嵌
        local detail_html=""
        if ! $HTML_SUMMARY_ONLY && [ -n "${det_map["${sec}|${idx}"]:-}" ]; then
            # 明细是 mysql --table 的纯文本，用 <pre> 原样保留列对齐
            detail_html="<details class=\"det\"><summary>明细</summary><pre>$(html_escape "${det_map["${sec}|${idx}"]}")</pre></details>"
        fi
        rows_html+="<tr${row_cls}><td class=\"num\">$(printf '%02d' "$idx" 2>/dev/null || echo "$idx")</td><td>${label_html}$(html_escape "$name")</td><td class=\"num\">${coeff}</td><td class=\"num\">${result}</td><td class=\"num\">${score}</td></tr>"
        if [ -n "$detail_html" ]; then
            rows_html+="<tr class=\"detrow\"><td colspan=\"5\">${detail_html}</td></tr>"
        fi
    done
    [ -n "$cur_sec" ] && rows_html+="</tbody></table></section>"

    # 失败与跳过清单
    local fail_html="" skip_html="" f item
    for f in "${FAILED_RULES[@]:-}"; do
        [ -z "$f" ] && continue
        fail_html+="<li>$(html_escape "$f")</li>"
    done
    for f in "${SKIPPED_LABELS[@]:-}"; do
        [ -z "$f" ] && continue
        skip_html+="<li>$(html_escape "$f")</li>"
    done

    cat > "$html_file" <<HTMLEOF
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>SQL Check 报告 — ${HOST}:${PORT}</title>
<style>
:root{--bg:#f6f7f9;--card:#fff;--ink:#151a21;--muted:#5d6875;--line:#e4e8ee;
--ok:#0d7a4d;--ok-bg:#e7f6ee;--warn:#9a5800;--warn-bg:#fff4e3;--bad:#a32525;--bad-bg:#fdecec;
--mono:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
*{box-sizing:border-box}
body{margin:0;padding:32px 20px 64px;background:var(--bg);color:var(--ink);
font:14.5px/1.65 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif}
.wrap{max-width:1000px;margin:0 auto}
h1{font-size:24px;margin:0 0 4px;letter-spacing:-.02em}
.sub{color:var(--muted);margin:0 0 20px;font-size:13px}
.verdict{border-radius:12px;padding:16px 20px;margin:0 0 20px;border:1px solid}
.verdict.ok{background:var(--ok-bg);border-color:#bfe3d0;color:var(--ok)}
.verdict.warn{background:var(--warn-bg);border-color:#f0d9b0;color:var(--warn)}
.verdict.bad{background:var(--bad-bg);border-color:#efc6c6;color:var(--bad)}
.verdict .big{font-size:17px;font-weight:700;margin-bottom:4px}
.verdict .num{font-family:var(--mono);font-size:26px;font-weight:700}
.scores{display:flex;gap:12px;flex-wrap:wrap;margin:0 0 24px}
.tile{flex:1 1 180px;background:var(--card);border:1px solid var(--line);border-radius:10px;padding:14px 16px}
.tile .k{color:var(--muted);font-size:12px;margin-bottom:4px}
.tile .v{font-family:var(--mono);font-size:22px;font-weight:600}
section{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:6px 18px 14px;margin:0 0 16px}
h2{font-size:15px;margin:14px 0 8px}
table{width:100%;border-collapse:collapse;font-size:13.5px}
th,td{padding:7px 8px;text-align:left;border-bottom:1px solid var(--line);vertical-align:top}
th{color:var(--muted);font-weight:600;font-size:12px}
td.num{font-family:var(--mono);text-align:right;white-space:nowrap}
tr.skip td{color:var(--muted);background:#fafbfc}
tr.fail td{background:var(--bad-bg)}
.scope{color:var(--muted);font-family:var(--mono);font-size:12px}
ul{margin:6px 0 0;padding-left:20px;font-size:13px}
ul li{font-family:var(--mono);font-size:12.5px;word-break:break-all}
.foot{color:var(--muted);font-size:12px;margin-top:24px}
details.det summary{cursor:pointer;color:#2f6feb;font-size:12px;font-weight:600;padding:2px 0}
details.det pre{background:#fafbfc;border:1px solid var(--line);border-radius:6px;padding:10px;margin:6px 0 2px;
overflow-x:auto;font:12px/1.5 var(--mono);white-space:pre}
tr.detrow td{padding:0 8px 8px}
</style>
</head>
<body><div class="wrap">
<h1>SQL Check 报告</h1>
<p class="sub">模式 ${mode} · 目标 ${HOST}:${PORT} · 扫描窗口 ${begin_time} ~ ${end_time} · $(date '+%Y-%m-%d %H:%M:%S')</p>

<div class="verdict ${verdict_cls}">
<div class="big">${verdict_text}</div>
<div>总扣分 <span class="num">${abs_total}</span> &nbsp;（劣质 SQL ${poor_score} + 对象规范 ${obj_score}）</div>
</div>

<div class="scores">
<div class="tile"><div class="k">劣质 SQL 扣分</div><div class="v">${poor_score}</div></div>
<div class="tile"><div class="k">对象规范扣分</div><div class="v">${obj_score}</div></div>
<div class="tile"><div class="k">合计</div><div class="v">${total_score}</div></div>
</div>

${rows_html}

$( [ -n "$fail_html" ] && printf '<section><h2>执行失败的规则（结果不完整）</h2><ul>%s</ul></section>' "$fail_html" )
$( [ -n "$skip_html" ] && printf '<section><h2>已跳过（--skip）</h2><ul>%s</ul></section>' "$skip_html" )

<p class="foot">明细日志：${log_file}$( $HTML_SUMMARY_ONLY && echo '（--summary-only：逐项明细只在日志，不在本报告）' )<br>
阈值口径：0 通过 / ≤2.0 警告 / &gt;2.0 严重（与退出码一致）。危险线阈值不在本工具内，需结合使用方评估口径。</p>
</div></body></html>
HTMLEOF
    echo -e "${GREEN}HTML 报告: $html_file${RESET}" | tee -a "$log_file"
}

# --- 退出码计算 ----------------------------------------------------------------
# 退出码语义: 0=通过, 1=警告(轻微扣分≤2), 2=严重(扣分>2)
determine_exit_code() {
    local total_score="$1"
    local abs_score
    abs_score=$(echo "scale=2; if ($total_score < 0) -1 * $total_score else $total_score" 2>/dev/null | bc 2>/dev/null || echo "0")

    # 有规则执行失败时，分数为 0 并不意味着"没问题"，而是"没查出来"。
    # 这种情况下最低返回 1（警告），绝不返回 0（通过）。
    if [ "${#FAILED_RULES[@]}" -gt 0 ]; then
        return 1
    fi

    if [ "$(echo "$total_score == 0" | bc 2>/dev/null)" = "1" ]; then
        return 0
    elif [ "$(echo "$abs_score <= 2.0" | bc 2>/dev/null)" = "1" ]; then
        return 1
    else
        return 2
    fi
}

# --skip 越界校验：规则文件已就绪、函数已定义
validate_skip_range

# --- 主入口 --------------------------------------------------------------------
FINAL_POOR_SCORE=0
FINAL_OBJ_SCORE=0

case "$MODE" in
    total) run_mode_total ;;
    all)   run_mode_all ;;
    user)  run_mode_user ;;
    *)     echo -e "${RED}未知模式: $MODE${RESET}"; exit 1 ;;
esac

TOTAL_SCORE=$(echo "scale=2; $FINAL_POOR_SCORE + $FINAL_OBJ_SCORE" 2>/dev/null | bc 2>/dev/null || echo "0")
determine_exit_code "$TOTAL_SCORE"
exit $?
