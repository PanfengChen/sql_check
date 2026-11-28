#!/bin/bash
# ============================================================================
# sql_check v2.0 · A 级真实环境 E2E 断言脚本
# ============================================================================
# 用法：
#   bash run_e2e.sh <sql_check.sh 所在目录> [--init] [--keep]
#
# 前置：
#   1. mysql 客户端、bc 已安装
#   2. <pkg>/env_vars 指向被测实例（HOST/PORT/USER/PASSWORD），USER 需建库/建用户权限
#   3. e2e/fixtures.sql 可建夹具（--init 时本脚本代跑；否则需先手动建）
#
# 产出：逐条 `PASS[ID] 期望=X 实际=Y` / `FAIL[ID] 期望=X 实际=Y` / `SKIP[ID] 原因`
# 结束：恢复 tidb_stmt_summary_refresh_interval，末行 `RESTORED=<原值>`；
#       非 --keep 时 drop 夹具并打印 `CLEANED=1`。
#
# 设计纪律（sqlcheck-v2.0-testplan.md v1.1）：
#   * 期望值写死为常量，绝不从输出反推。
#   * 受环境限制无法判定的断言 → SKIP 且写明原因，绝不假绿。
#   * 对象精确断言用"零流量账号" sqlcheck_e2e_obj 扫描：user 模式会同时用该账号跑
#     poor_sql，该账号从不执行查询 → poor 段恒 0 → 对象分数干净，A4 退出码可精确断言。
#   * 劣质 SQL 用 sqlcheck_e2e 真实执行 4050 字节 SELECT，并自检长度落在 4001..4096。
# ============================================================================
set -uo pipefail

PKG="${1:?用法: run_e2e.sh <sql_check.sh 所在目录> [--init] [--keep]}"
shift || true
DO_INIT=0; KEEP=0
for a in "$@"; do
    case "$a" in
        --init) DO_INIT=1 ;;
        --keep) KEEP=1 ;;
    esac
done

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
PKG="$(cd "$PKG" && pwd)"
SCRIPT="$PKG/sql_check.sh"
ENVF="$PKG/env_vars"

# 零流量账号（对象扫描）与流量账号（poor 触发），与 fixtures.sql 对齐
U_OBJ="sqlcheck_e2e_obj"
U_RUN="sqlcheck_e2e"
U_RUN_PW="E2e_pw_9x!2"
RUN_DB="sqlcheck_e2e_run"

# ---------------------------------------------------------------- 前置校验
command -v mysql >/dev/null || { echo "FAIL[pre] mysql 客户端未安装"; exit 2; }
command -v bc    >/dev/null || { echo "FAIL[pre] bc 未安装"; exit 2; }
[ -f "$SCRIPT" ] || { echo "FAIL[pre] 找不到 $SCRIPT"; exit 2; }
[ -f "$ENVF" ]   || { echo "FAIL[pre] 找不到 $ENVF（先 cp env_vars.template env_vars 并填连接）"; exit 2; }
# shellcheck disable=SC1090
source "$ENVF"

PASS=0; FAIL=0; SKIP=0
pass(){ printf 'PASS[%s] 期望=%s 实际=%s\n' "$1" "$2" "$3"; PASS=$((PASS+1)); }
fail(){ printf 'FAIL[%s] 期望=%s 实际=%s %s\n' "$1" "$2" "$3" "${4:-}"; FAIL=$((FAIL+1)); }
skip(){ printf 'SKIP[%s] %s\n' "$1" "$2"; SKIP=$((SKIP+1)); }

MQ(){  mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N -e "$1" 2>/dev/null; }
MQR(){ mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -e "$1" 2>&1; }

mysql_ok=$(MQ "select 1")
[ "$mysql_ok" = "1" ] || { echo "FAIL[pre] 无法连接 $HOST:$PORT（检查 env_vars / 账号权限）"; exit 2; }
echo "INFO target=$HOST:$PORT tidb=$(MQ 'select tidb_version()' | head -1 | cut -c1-40)"

# ---------------------------------------------------------------- 时序 trap
ORIG_REFRESH=$(MQ "select @@global.tidb_stmt_summary_refresh_interval")
ORIG_REFRESH="${ORIG_REFRESH:-unknown}"
on_exit() {
    if [ "$ORIG_REFRESH" != "unknown" ]; then
        MQR "set global tidb_stmt_summary_refresh_interval=$ORIG_REFRESH" >/dev/null 2>&1
    fi
    echo "RESTORED=$ORIG_REFRESH"
    # A8 会临时改 env_vars 的时间窗口；确保崩溃也还原
    if [ -n "${ENV_BACKUP:-}" ] && [ -f "$ENV_BACKUP" ] && [ -f "$ENVF" ]; then
        cp "$ENV_BACKUP" "$ENVF" && echo "ENV_RESTORED=1"
    fi
    if [ "$KEEP" -eq 0 ] && [ -f "$SELF_DIR/cleanup.sh" ]; then
        bash "$SELF_DIR/cleanup.sh" "$PKG" >/dev/null 2>&1 && echo "CLEANED=1"
    fi
}
trap on_exit EXIT
REFRESH_EFFECTIVE=0     # set global 是否真的生效（1=生效）
if [ "$ORIG_REFRESH" != "unknown" ]; then
    MQR "set global tidb_stmt_summary_refresh_interval=30" >/dev/null 2>&1
    # 必须回读确认，不能只看命令没报错。两个理由：
    #   1. 无 SYSTEM_VARIABLES_ADMIN 权限时 set global 静默失败，周期仍是原值
    #   2. 若实际周期是 1800s 而窗口按 30s 算，nodb 子用例会【静默漏检】——
    #      比 FAIL 更糟：它会被误读成「夹具没造出 NULL schema」的 SKIP。
    _eff=$(MQ "select @@global.tidb_stmt_summary_refresh_interval")
    if [ "${_eff:-}" = "30" ]; then
        REFRESH_EFFECTIVE=1
        echo "INFO refresh_interval $ORIG_REFRESH -> 30（已回读确认，trap 恢复）"
    else
        echo "WARN refresh_interval 未生效：期望 30，实际 ${_eff:-<读不到>}（需要 SYSTEM_VARIABLES_ADMIN 权限）"
        echo "WARN 依赖 stmt_summary 时序的用例（A2.poor.R1 / A2.poor.R1.nodb）将 SKIP 而不是给出错误结论"
    fi
fi
MAX_SQL_LEN=$(MQ "select @@global.tidb_stmt_summary_max_sql_length"); MAX_SQL_LEN="${MAX_SQL_LEN:-0}"
echo "INFO max_sql_length=$MAX_SQL_LEN max_stmt_count=$(MQ 'select @@global.tidb_stmt_summary_max_stmt_count')"

# ---------------------------------------------------------------- 输出解析
obj_result() {  # $1=输出 $2=对象检查项号 -> 命中数
    awk -v it="$2" '
        /对象规范检查/ {insec=1}
        insec {
            pat="检查项-" sprintf("%02d", it) "："
            if (index($0, pat) && match($0, /检查结果：[ ]*[0-9]+/)) {
                s=substr($0,RSTART,RLENGTH); gsub(/[^0-9]/,"",s); print s; exit
            }
        }' <<<"$1"
}
obj_total_mag() {  # 对象规范总分幅值
    awk '/对象规范检查总分/ { if (match($0,/-?[0-9]+\.[0-9]+/)){s=substr($0,RSTART,RLENGTH); sub(/^-/,"",s); print s; exit} }' <<<"$1"
}
poor_result() {  # 劣质SQL检查 段内检查项-NN 命中数
    awk -v it="$2" '
        /劣质SQL检查/ {insec=1}
        /对象规范检查/ {insec=0}
        insec {
            pat="检查项-" sprintf("%02d", it) "："
            if (index($0, pat) && match($0, /检查结果：[ ]*[0-9]+/)) {
                s=substr($0,RSTART,RLENGTH); gsub(/[^0-9]/,"",s); print s; exit
            }
        }' <<<"$1"
}
run_user() { local u="$1" dbs="$2"; shift 2; bash "$SCRIPT" user "'$u'" "$dbs" "$@" 2>&1; }

# ---------------------------------------------------------------- 初始化
if [ "$DO_INIT" -eq 1 ]; then
    echo "INFO 执行 fixtures.sql ..."
    mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" < "$SELF_DIR/fixtures.sql" 2>&1 \
        | grep -vi '^Warning: Using a password' || true
fi

# ============================================================================
# A2 对象违例精确命中（零流量账号扫描，每库只应命中自己那条）
# ============================================================================
declare -A EXP=( [1]="sqlcheck_e2e_r1:1" [2]="sqlcheck_e2e_r2:1" [3]="sqlcheck_e2e_r3:2" \
                 [4]="sqlcheck_e2e_r4:1" [5]="sqlcheck_e2e_r5:1" [6]="sqlcheck_e2e_r6:3" \
                 [7]="sqlcheck_e2e_r7:1" [8]="sqlcheck_e2e_r8:1" [9]="sqlcheck_e2e_r9:1" \
                 [10]="sqlcheck_e2e_r10:1" )
echo "=== A2 对象违例精确命中 ==="
for item in 1 2 3 4 5 6 7 8 9 10; do
    spec="${EXP[$item]}"; db="${spec%:*}"; want="${spec##*:}"
    out=$(run_user "$U_OBJ" "'$db'")
    got=$(obj_result "$out" "$item")
    if [ -z "$got" ]; then fail "A2.$item" "$want" "<无结果行>" "库=$db"; continue; fi
    [ "$got" = "$want" ] && pass "A2.$item" "$want" "$got" || fail "A2.$item" "$want" "$got" "库=$db"
    for other in 1 2 3 4 5 6 7 8 9 10; do
        [ "$other" = "$item" ] && continue
        og=$(obj_result "$out" "$other")
        [ -n "$og" ] && [ "$og" != "0" ] && fail "A2.$item.cross" "其余项=0" "项$other=$og" "库=$db 串扰"
    done
done

# ============================================================================
# A3 干净库无假阳性
# ============================================================================
echo "=== A3 干净库无假阳性 ==="
out=$(run_user "$U_OBJ" "'sqlcheck_e2e_clean'")
zero=$(obj_total_mag "$out")
{ [ "${zero:-x}" = "0.0" ] || [ "${zero:-x}" = "0" ]; } && pass "A3" "0.0" "$zero" || fail "A3" "0.0" "${zero:-<无总分行>}"

# ============================================================================
# A5 JSON 正确
# ============================================================================
echo "=== A5 JSON 正确 ==="
out=$(run_user "$U_OBJ" "'sqlcheck_e2e_clean'" --format json)
jf=$(grep -oE 'JSON 报告: .*\.json' <<<"$out" | sed 's/JSON 报告: //' | tail -1)
if [ -z "$jf" ] || [ ! -f "$jf" ]; then
    fail "A5" "生成 json 文件" "<未找到>"
else
    python3 -m json.tool "$jf" >/dev/null 2>&1 && pass "A5.json" "合法" "OK" || fail "A5.json" "合法" "json.tool 失败"
    chk=$(python3 - "$jf" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); e=[]
for k in ("poor_sql","object_check","total"):
    v=d.get("scores",{}).get(k)
    if not isinstance(v,(int,float)) or v<0: e.append(f"scores.{k}={v}")
for k in ("failed_rules","skipped_rules"):
    if not isinstance(d.get(k),list): e.append(f"{k}非数组")
if "detail_log" not in d: e.append("缺detail_log字段")
print("OK" if not e else ";".join(e))
PY
)
    [ "$chk" = "OK" ] && pass "A5.fields" "字段合法" "OK" || fail "A5.fields" "字段合法" "$chk"
    dl=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("detail_log",""))' "$jf" 2>/dev/null)
    [ -n "$dl" ] && [ -f "$dl" ] && pass "A5.detail_log" "文件存在" "$dl" || fail "A5.detail_log" "文件存在" "${dl:-<空>}"
fi

# ============================================================================
# A6 --skip 正确（零流量账号扫 r1，跳过对象第1项 -> 对象总分 1.0 -> 0.0）
# ============================================================================
echo "=== A6 --skip 正确 ==="
out=$(run_user "$U_OBJ" "'sqlcheck_e2e_r1'" --skip 1)
grep -q '已跳过' <<<"$out" && pass "A6.mark" "含已跳过" "OK" || fail "A6.mark" "含已跳过" "<无>"
mag=$(obj_total_mag "$out")
{ [ "${mag:-x}" = "0.0" ] || [ "${mag:-x}" = "0" ]; } && pass "A6.score" "0.0" "$mag" || fail "A6.score" "0.0(跳过后)" "${mag:-<无>}"

# ============================================================================
# A7 只读：扫描前后夹具库表清单与行数不变
# ============================================================================
echo "=== A7 只读 ==="
tb(){ MQ "select group_concat(table_name order by table_name) from information_schema.tables where table_schema like 'sqlcheck\\_e2e\\_r%'"; }
tables_before=$(tb); rows_before=$(MQ "select count(*) from sqlcheck_e2e_run.pad")
_=$(run_user "$U_OBJ" "'sqlcheck_e2e_r4'")
tables_after=$(tb);  rows_after=$(MQ "select count(*) from sqlcheck_e2e_run.pad")
[ "$tables_before" = "$tables_after" ] && pass "A7.tables" "不变" "OK" || fail "A7.tables" "$tables_before" "$tables_after"
[ "$rows_before" = "$rows_after" ] && pass "A7.rows" "$rows_before" "$rows_after" || fail "A7.rows" "$rows_before" "$rows_after"

# ============================================================================
# A4 退出码三档（零流量账号 + 单库 scope，分数干净）
# ============================================================================
echo "=== A4 退出码三档 ==="
run_user "$U_OBJ" "'sqlcheck_e2e_clean'" >/dev/null; rc=$?
[ "$rc" -eq 0 ] && pass "A4.clean=0" 0 "$rc" || fail "A4.clean=0" 0 "$rc"
run_user "$U_OBJ" "'sqlcheck_e2e_r4'" >/dev/null; rc=$?
[ "$rc" -eq 1 ] && pass "A4.warn=1" 1 "$rc" || fail "A4.warn=1" 1 "$rc" "(r4=1.0分应警告档)"
run_user "$U_OBJ" "'sqlcheck_e2e_r6'" >/dev/null; rc=$?
[ "$rc" -eq 2 ] && pass "A4.severe=2" 2 "$rc" || fail "A4.severe=2" 2 "$rc" "(r6=3.0分应严重档)"

# ============================================================================
# A1 15 条规则可执行（total --format json，failed_rules 必须为空）
# ============================================================================
echo "=== A1 规则可执行 ==="
out=$(bash "$SCRIPT" total --format json 2>&1)
jf=$(grep -oE 'JSON 报告: .*\.json' <<<"$out" | sed 's/JSON 报告: //' | tail -1)
if [ -n "$jf" ] && [ -f "$jf" ]; then
    nf=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["failed_rules"]))' "$jf" 2>/dev/null)
    [ "${nf:-x}" = "0" ] && pass "A1" "failed_rules=0" "$nf" \
        || fail "A1" "failed_rules=0" "${nf:-<解析失败>}" "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["failed_rules"][:5])' "$jf" 2>/dev/null)"
else
    fail "A1" "total 产出 JSON" "<无>"
fi

# ============================================================================
# A2.poor.R1 劣质SQL长度>4000：以 U_RUN 真实执行 4050 字节 SELECT（含长度自检）
#   先造流量，等 refresh(30s) 后以 U_RUN 扫 poor 段规则1。
#   记录执行时间戳 T_EXEC，供 A8 时间窗口断言复用（避免重复造流量）。
# ============================================================================
echo "=== A2.poor.R1 劣质SQL长度规则 ==="
P1_HIT=""    # A2.poor.R1 命中数，供 A8 的 ① 复用
T_EXEC=""
if [ "$REFRESH_EFFECTIVE" -ne 1 ]; then
    skip "A2.poor.R1" "refresh_interval 未能改为 30（需 SYSTEM_VARIABLES_ADMIN）；实际周期下的桶大小与本用例的等待时长不匹配，会给出不可信结论"
elif [ "${MAX_SQL_LEN:-0}" -lt 4001 ]; then
    skip "A2.poor.R1" "max_sql_length=$MAX_SQL_LEN <4001（>4000 字节 SQL 会被存储截断，规则1恒0，环境限制）"
else
    # 构造精确 4050 字节 SELECT：用【长字符串字面量】而非注释 ——
    # TiDB 会从 query_sample_text 剥掉注释（实测 length 掉到 32），字面量会完整保留。
    # base="SELECT '"(8) + pad(4025) + suf="' AS pad FROM pad"(17)
    base="SELECT '"; suf="' AS pad FROM pad"
    padn=$((4050 - ${#base} - ${#suf}))
    pad=$(printf 'a%.0s' $(seq 1 "$padn"))
    LONG_SQL="${base}${pad}${suf}"
    LEN=$(printf '%s' "$LONG_SQL" | wc -c)
    if [ "$LEN" -lt 4001 ] || [ "$LEN" -gt 4096 ]; then
        fail "A2.poor.R1.fixture" "长度 4001..4096" "$LEN" "夹具长度自检失败，该断言不可信"
    else
        pass "A2.poor.R1.fixture" "4001..4096" "$LEN"
        # 以 U_RUN 执行（用户 sqlcheck_e2e），连 run 库；记录执行时刻 T_EXEC（DB 时钟）
        T_EXEC=$(MQ "select date_format(now(), '%Y-%m-%d %H:%i:%s')")
        mysql -h "$HOST" -P "$PORT" -u "$U_RUN" --password="$U_RUN_PW" "$RUN_DB" -e "$LONG_SQL" >/dev/null 2>&1 || true
        echo "INFO 已执行 4050B SQL @ $T_EXEC，等待 stmt_summary 刷新(35s)..."
        sleep 35
        out=$(run_user "$U_RUN" "'sqlcheck_e2e_clean'")   # db 用 clean（对象不干扰），user 段看 poor R1
        got=$(poor_result "$out" 1)
        if [ -z "$got" ]; then
            skip "A2.poor.R1" "刷新后仍无规则1结果行（summary 未收录该 SQL，环境/时序限制）"
        else
            P1_HIT="$got"
            [ "$got" -ge 1 ] 2>/dev/null && pass "A2.poor.R1" ">=1" "$got" || fail "A2.poor.R1" ">=1" "$got"
        fi
    fi
fi

# ============================================================================
# A2.poor.R1.nodb  schema_name IS NULL 子用例（v2.0.2 修复的判别）
#   以【不带默认库】的连接执行 4050B SQL → summary 表 schema_name=NULL。
#   v2.0.1（无 schema_name NULL 保护）：该行被 lower(schema_name) NOT IN (...) 吞掉 → 规则1 不含它
#   v2.0.2（已保护）：能命中
#
#   判别方式：直查法（不用增量法）。
#   增量法（before/after 计数差）被实测证伪：规则 1 数的是 count(distinct digest)，
#   而 nodb SQL 归一化后是 `select ? as x`——若窗口里已有同形状 digest，新行不增加计数；
#   再叠加 summary→history 轮转，同一 digest 可能在两张表各出现一次。真库两轮复跑
#   出现 2→3 PASS / 3→3 FAIL 的不可复现结果（gw 实测）。
#
#   直查法：执行后直接用【窄时间窗口 + 该用户】跑规则 1 的两版 SQL——
#     A) 当前包渲染出的规则 1（含 schema_name 守卫）→ 必须 >=1
#     B) 同一 SQL 剥掉 schema_name 守卫（等价 v2.0.1）→ 必须 = 0
#   同一行、同一窗口、只差一个谓词，不依赖任何基数或增量。
# ============================================================================
echo "=== A2.poor.R1.nodb schema_name NULL 子用例 ==="
if [ "$REFRESH_EFFECTIVE" -ne 1 ]; then
    skip "A2.poor.R1.nodb" "refresh_interval 未能改为 30（需 SYSTEM_VARIABLES_ADMIN）；窗口按错误周期算会静默漏检，不给结论"
elif [ "${MAX_SQL_LEN:-0}" -lt 4001 ]; then
    skip "A2.poor.R1.nodb" "max_sql_length=$MAX_SQL_LEN <4001，超长 SQL 会被截断"
else
    # 唯一标记超长 SQL（4050B，字面量，不带表名 → table_names=NULL；不以库连接 → schema_name=NULL）
    TAG="nodbmarker$$"
    base2="SELECT '${TAG}_"; suf2="' AS x"
    padn2=$((4050 - ${#base2} - ${#suf2}))
    pad2=$(printf 'b%.0s' $(seq 1 "$padn2"))
    NODB_SQL="${base2}${pad2}${suf2}"
    LEN2=$(printf '%s' "$NODB_SQL" | wc -c)
    if [ "$LEN2" -lt 4001 ] || [ "$LEN2" -gt 4096 ]; then
        fail "A2.poor.R1.nodb.fixture" "4001..4096" "$LEN2" "长度自检失败"
    else
        # 不带库执行（关键：mysql 不带 db 参数）
        T_NODB=$(MQ "select date_format(now(), '%Y-%m-%d %H:%i:%s')")
        mysql -h "$HOST" -P "$PORT" -u "$U_RUN" --password="$U_RUN_PW" -e "$NODB_SQL" >/dev/null 2>&1 || true
        echo "INFO nodb 4050B(tag=$TAG) 执行 @ $T_NODB，等待刷新(35s)..."
        sleep 35

        # 前置门：确认这条确实以 schema_name=NULL 落库。
        # summary 与 history 都要查——刚执行的行可能还在 summary，还没轮转进 history。
        nul=$(MQ "select
                    (select count(*) from information_schema.cluster_statements_summary
                       where query_sample_text like '%${TAG}%' and schema_name is null)
                  + (select count(*) from information_schema.cluster_statements_summary_history
                       where query_sample_text like '%${TAG}%' and schema_name is null)")
        echo "INFO 唯一标记行 schema_name IS NULL 计数=$nul"

        if [ "${nul:-0}" -lt 1 ] 2>/dev/null; then
            skip "A2.poor.R1.nodb" "夹具没落成 NULL schema（TAG 行 schema_name 非 NULL 或未刷新），测不了；非 FAIL"
        else
            # 窄窗口：起点必须回退【当前生效的刷新周期】，不能只退 1 秒，也不能写死。
            # summary_begin_time 是刷新周期的【桶起点】（按 refresh_interval 向下取整），
            # 不是执行时刻：行在 21:32:39 执行 → summary_begin_time=21:32:30。
            # 实测（gw, TiDB v8.5.7, refresh=30s）：
            #   窗口从 T-1s 起算  → begin>21:32:38 排除 21:32:30 → hit=0（假红 FAIL）
            #   窗口从 T-31s 起算 → begin>21:32:08 包含 21:32:30 → hit=1
            # T 落在桶内第几秒是随机的，所以 T-1s 是【概率性】假红，比必现的更难发现。
            _period="${_eff:-30}"
            case "$_period" in ''|*[!0-9]*) _period=30 ;; esac
            [ "$_period" -lt 1 ] && _period=30
            [ "$_period" -gt 300 ] && _period=30    # 异常值不放大窗口
            BEG3=$(MQ "select date_format(date_sub('$T_NODB', interval $((_period + 1)) second), '%Y-%m-%d %H:%i:%s')")
            END3=$(MQ "select date_format(date_add('$T_NODB', interval $((_period + 10)) second), '%Y-%m-%d %H:%i:%s')")
            # 规则 1 的 SQL 从被测包现取 —— 断言的是「实际下发的 SQL」，不是脚本里另写一份
            # （另写一份的话 rules.list 改了脚本不会跟着红，断言就失去意义）。
            # 注意：不能 awk -F'|' 取 $3 —— 规则 SQL 正文自带 `|`（正则交替），会被截断成
            # 前 500 字节。这里只剥前两个 `|` 分隔的前缀。不是目标规则则输出空，后续 fail。
            R1_SQL=$(grep -F '单条SQL长度大于' "$PKG/rules.list" | sed -n '1s/^[^|]*|[^|]*|//p')
            if [ -z "$R1_SQL" ]; then
                fail "A2.poor.R1.nodb" "能从 rules.list 取到规则1" "<空>"
            elif [ "$(printf '%s' "$R1_SQL" | wc -c)" -lt 1000 ]; then
                # 防御性自检：真规则 SQL > 1900 字节，短了说明提取被截断。
                fail "A2.poor.R1.nodb" "规则1 SQL 完整提取" "$(printf '%s' "$R1_SQL" | wc -c)字节" "提取被截断"
            else
                # A) 当前版本（含守卫）
                SQL_A=$(printf '%s' "$R1_SQL" \
                    | sed "s|\${user_list}|'$U_RUN'|g; s|\${sql_text_length}|4000|g; \
                           s|\${begin_time}|'$BEG3'|g; s|\${end_time}|'$END3'|g; s|\${sql_exclude_keywords}||g")
                hitA=$(MQ "$SQL_A"); hitA="${hitA:-x}"
                # B) 剥掉 schema_name 守卫 = 等价 v2.0.1
                # 必须把守卫的整体括号一起消费掉：( ... ) → ...
                # 只换前缀会吃掉开头的 "(" 却留下配对的 ")" → 括号不平衡
                # （24/24 → 22/24），mysql 直接语法错，B 版恒 FAIL 变成假红。
                # 用 sed -E 而不是 perl，避免引入额外依赖。
                SQL_B=$(printf '%s' "$SQL_A" \
                    | sed -E "s/\(schema_name IS NULL OR (lower\(schema_name\)[^)]*\))\)/\1/g")
                # 自检：剥完必须没有守卫残留，且括号平衡 —— 否则断言本身不可信
                if printf '%s' "$SQL_B" | grep -q 'schema_name IS NULL'; then
                    fail "A2.poor.R1.nodb" "剥守卫后无残留" "仍有 schema_name IS NULL" "剥守卫正则失效"
                    SQL_B=""
                fi
                if [ -n "$SQL_B" ]; then
                    _po=$(printf '%s' "$SQL_B" | tr -cd '(' | wc -c)
                    _pc=$(printf '%s' "$SQL_B" | tr -cd ')' | wc -c)
                    if [ "$_po" != "$_pc" ]; then
                        fail "A2.poor.R1.nodb" "剥守卫后括号平衡" "$_po/$_pc" "括号不平衡，SQL 必失败"
                        SQL_B=""
                    fi
                fi
                if [ -n "$SQL_B" ]; then
                    hitB=$(MQ "$SQL_B"); hitB="${hitB:-x}"
                else
                    hitB="x"
                fi
                echo "INFO 窄窗口 [$BEG3, $END3] 有守卫=$hitA 无守卫=$hitB"
                if [ "$hitA" = "x" ] || [ "$hitB" = "x" ]; then
                    fail "A2.poor.R1.nodb" "两条 SQL 均可执行" "有守卫=$hitA 无守卫=$hitB" "SQL 执行失败"
                elif [ "$hitA" -ge 1 ] 2>/dev/null && [ "$hitB" -eq 0 ] 2>/dev/null; then
                    pass "A2.poor.R1.nodb" "有守卫>=1且无守卫=0" "有守卫=$hitA 无守卫=$hitB"
                elif [ "$hitA" -ge 1 ] 2>/dev/null && [ "$hitB" -ge 1 ] 2>/dev/null; then
                    # 两版都命中 = 该行 schema 非 NULL，夹具没造出 NULL schema → 无判别力
                    skip "A2.poor.R1.nodb" "剥守卫版也=$hitB（该行 schema 非 NULL，夹具未造出 NULL schema），无判别力"
                else
                    fail "A2.poor.R1.nodb" "有守卫>=1且无守卫=0" "有守卫=$hitA 无守卫=$hitB" \
                         "有守卫版都没命中→schema_name 修复失效或规则未收录该行"
                fi
            fi
        fi
    fi
fi


# ============================================================================
# A8 时间窗口生效 —— 判别性两条一起（缺一无效）：
#   ① 默认窗口（近2天）规则1 命中 >=1   ← 复用 A2.poor.R1 的 P1_HIT
#   ② begin/end 排除该执行 -> 规则1 = 0  ← 临时改 env_vars 窗口为 [T_EXEC+60s, T_EXEC+120s]
#   只断言②=0 无效（规则没命中时天然0）；必须两条一起才证明窗口真生效。
# ============================================================================
echo "=== A8 时间窗口生效（判别性）==="
if [ -z "$P1_HIT" ] || [ "${P1_HIT:-0}" -lt 1 ] 2>/dev/null; then
    skip "A8" "前置 ① 未成立（A2.poor.R1 未命中，规则1=0），无法证明窗口生效；A8 依赖 ①≥1 且 ②=0 两条一起"
elif [ -z "$T_EXEC" ]; then
    skip "A8" "未取到 T_EXEC，无法构造排除窗口"
else
    pass "A8.within" ">=1" "$P1_HIT"     # ① 默认窗口命中
    # 构造 future 窗口：完全晚于 T_EXEC，必然排除该执行
    END2=$(MQ "select date_format(date_add('$T_EXEC', interval 120 second), '%Y-%m-%d %H:%i:%s')")
    BEG2=$(MQ "select date_format(date_add('$T_EXEC', interval 60 second), '%Y-%m-%d %H:%i:%s')")
    ENV_BACKUP=$(mktemp)
    cp "$ENVF" "$ENV_BACKUP"
    # 改写 begin_time/end_time 为带引号的字符串字面量（env_vars 里其余不动）
    sed -i "s|^begin_time=.*|begin_time=\"'$BEG2'\"|" "$ENVF"
    sed -i "s|^end_time=.*|end_time=\"'$END2'\"|" "$ENVF"
    out2=$(run_user "$U_RUN" "'sqlcheck_e2e_clean'")
    cp "$ENV_BACKUP" "$ENVF"; rm -f "$ENV_BACKUP"; ENV_BACKUP=""
    got2=$(poor_result "$out2" 1)
    echo "INFO A8 排除窗口 [$BEG2, $END2] 规则1 命中=$got2"
    if [ "${got2:-x}" = "0" ]; then
        pass "A8.excluded" "0" "$got2"     # ② 窗口外归 0
        pass "A8" "窗口生效(①>=1且②=0)" "①=$P1_HIT ②=0"
    else
        fail "A8.excluded" "0" "${got2:-<无结果行>}" "窗口外仍有命中→时间窗口未生效"
    fi
fi

# ============================================================================
# A2.poor.R2-5 —— 按纪律 SKIP 并写明原因（不假绿）
# ============================================================================
skip "A2.poor.R2-5" "keys/cartesian/join/fullscan 依赖 statements_summary/slow_query 时序与阈值下调，干净实例需额外造千万行或改全局阈值，超出单脚本安全范围；风险在结论文档列明"

# ============================================================================
# 判别力自证：v1.6 无 sql_check.sh，按版本无法切换 -> SKIP 写原因（方案允许）
# ============================================================================
skip "DISCRIM.v1.6" "v1.6 01511a2 是三个入口脚本、无 sql_check.sh/--format json/--skip；本脚本按 v2.0 接口断言，无法直接切到 v1.6。建议 gw 另用 v1.6 的 run-sql-check-user.sh 跑同一批对象夹具做对照（本脚本不假装覆盖）"

# ============================================================================
# 汇总
# ============================================================================
echo "=================================================="
echo "SUMMARY PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[ "$FAIL" -eq 0 ] && echo "RESULT=OK（存在 SKIP，结论须列未覆盖风险）" || echo "RESULT=FAIL"
echo "=================================================="
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
