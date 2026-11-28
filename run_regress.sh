#!/bin/bash
# run_regress.sh <package_dir>
# 永久回归用例：把 v3 两条渲染层修复钉死。
# 断言的对象是 **fake mysql 实际收到的 SQL**，不是终端输出 ——
# dry-run 只打印前 200 字符，靠输出里找残留会漏掉后半段。
set -uo pipefail

# 参数校验必须在任何 cp 之前完成。
# 曾经写成 PKG="$(cd "${1:?需要包目录}" && pwd)" —— 但没有 set -e，
# ${1:?} 只让命令替换失败，脚本继续跑，PKG 为空，
# 后面 cp -a "$PKG"/. 就变成 cp -a /.（复制整个根分区）。
if [ $# -lt 1 ] || [ -z "$1" ]; then
    echo "用法: bash run_regress.sh <包目录>" >&2
    echo "  例: bash run_regress.sh \"\$PWD\"        # 在包目录内执行" >&2
    echo "  例: bash run_regress.sh /opt/sql_check  # 指定包目录" >&2
    exit 2
fi
if [ ! -d "$1" ]; then
    echo "错误: '$1' 不是目录" >&2
    exit 2
fi
PKG="$(cd "$1" && pwd)"

# 兜底保险：包目录必须是根之外的真实目录，且含 sql_check.sh。
# 即使前面的校验被改坏，也不会再 cp -a /. 整个根分区。
if [ "$PKG" = "/" ] || [ -z "$PKG" ] || [ ! -f "$PKG/sql_check.sh" ]; then
    echo "错误: 包目录无效（'$PKG' 不是含 sql_check.sh 的目录），拒绝继续" >&2
    exit 2
fi
TMP="$(mktemp -d)"; BIN="$(mktemp -d)"; LOGD="$(mktemp -d)"
trap 'rm -rf "$TMP" "$BIN" "$LOGD"' EXIT
cp -a "$PKG"/. "$TMP"
cp "$(dirname "$0")/env_vars.template" "$TMP/env_vars"
chmod +x "$TMP/sql_check.sh"
FAIL=0
# bash < 5.2 没有 patsub_replacement，R2 在那些机器上**必然**为绿 ——
# 那是环境性空断言，不是修复生效。显式标注，别让它假绿。
BASH_MAJOR_MINOR=$((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1]))
HAS_PATSUB=0
[ "$BASH_MAJOR_MINOR" -ge 502 ] && HAS_PATSUB=1
pass() { echo "PASS[$1]"; }
fail() { echo "FAIL[$1] ${2:-}"; FAIL=1; }

# 模式无关的计数：total/user 打印 "检查结果：", all 打印 "结果:"。
# 不能用 '检查结果' 字面量 —— 那在 all 下恒为 0，会让断言必红或静默假绿。
count_exec() { sed 's/\x1b\[[0-9;]*m//g' <<<"$1" | grep '检查项-' | grep -vc '已跳过' || true; }
count_skip() { sed 's/\x1b\[[0-9;]*m//g' <<<"$1" | grep -c '已跳过' || true; }

# 打桩 mysql：把 -e 的 SQL 原文落到 $FAKE_SQL_LOG，便于断言真实下发内容
cat > "$BIN/mysql" <<'EOS'
#!/bin/bash
args=("$@")
for ((i=0;i<${#args[@]};i++)); do
    if [ "${args[$i]}" = "-e" ]; then printf '%s\n-----\n' "${args[$((i+1))]}" >> "$FAKE_SQL_LOG"; fi
done
a="$*"
# 还原真实 Oracle mysql 客户端的行为：出现 --password= 就在 stderr 打固定 warning。
# 这不是模拟故障，是 8.0.46 的实测输出。FAKE_MYSQL_WARN=mariadb 时不打（MariaDB 实测无此 warning）。
case "$*" in
  *--password=*)
      [ "${FAKE_MYSQL_WARN:-oracle}" = "oracle" ] && \
        printf "mysql: [Warning] Using a password on the command line interface can be insecure.\n" >&2 ;;
esac
# 世界可写 cnf 的警告：带完整路径，会挤占 stderr 的 200 字符窗口。
# 路径长度由 FAKE_CNF_PATH 控制，用来测「真实报错会不会被挤掉」。
if [ "${FAKE_MYSQL_WARN:-}" = "worldwritable" ]; then
    printf "mysql: [Warning] World-writable config file '%s/.my.cnf' is ignored.\n" \
        "${FAKE_CNF_PATH:-/root}" >&2
fi
case "${FAKE_MYSQL:-ok}" in
  fail-connect) exit 1 ;;
  # stderr-rules: 规则查询失败并输出真实报错文本，用来验证它进了 failed_rules
  stderr-rules)
      case "$*" in
          *group_concat*|*"lower(SCHEMA_NAME)"*|*"where lower(user)"*|*"from mysql.user"*) ;;
          *count\(distinct\ digest\)*)
              printf "ERROR 1054 (42S22): Unknown column 'max_latency' in 'field list'\n" >&2
              exit 1 ;;
      esac ;;
esac
# fail-rules 只让「规则查询」（count 聚合）失败；连接检测、存在性校验、
# 用户/库轮询都必须放行，否则脚本在准备阶段就退出，到不了规则执行层。
if [ "${FAKE_MYSQL:-ok}" = "fail-rules" ]; then
    case "$*" in
        *group_concat*|*"lower(SCHEMA_NAME)"*|*"where lower(user)"*|\
        *"from mysql.user"*) ;;
        *count\(distinct\ digest\)*|*count\(\*\)*)
            echo "ERROR 1064 (42000): syntax error" >&2; exit 1 ;;
    esac
fi
if [[ "$a" == *"from mysql.user where lower(user)"* ]]; then echo 1; exit 0; fi
if [[ "$a" == *"where lower(SCHEMA_NAME)"* ]]; then echo 1; exit 0; fi
# all 模式用 `select user from mysql.user;`，每行一个用户；库同理。
# 不能把 "'u1','u2'" 当成一行输出，否则 all 模式只会跑一轮。
if [[ "$a" == *"group_concat"* ]]; then echo "${FAKE_USERS:-fkuser}"; exit 0; fi
if [[ "$a" == *"select user from mysql.user"* ]]; then
    tr ',' '\n' <<< "${FAKE_USERS:-fkuser}" | tr -d "'"
    exit 0
fi
if [[ "$a" == *"from mysql.user"* ]]; then echo "${FAKE_USERS:-fkuser}"; exit 0; fi
if [[ "$a" == *"information_schema.schemata"* || "$a" == *"information_schema.SCHEMATA"* ]]; then
    if [[ "$a" == *"select SCHEMA_NAME from"* && "$a" != *"group_concat"* ]]; then
        tr ',' '\n' <<< "${FAKE_DBS:-fkdb}" | tr -d "'"
    else
        echo "${FAKE_DBS:-fkdb}"
    fi
    exit 0
fi
# hits-rules: 规则真的命中。用来走「总分非零」这条分支 —— 现有 62 项用例
# 全部让规则返回 0，所以那条分支从来没被执行过（见 R16）。
# --table 明细请求：给一张多行表，使 HTML 明细嵌入有真实内容可断言。
# 没有这个分支时明细恒为空，R18g（多行断言）会永远测不到东西。
if [[ "$a" == *"--table"* ]]; then
    printf '+------+--------+\n'
    printf '| name | detail |\n'
    printf '+------+--------+\n'
    printf '| a    | one    |\n'
    printf '| b    | two    |\n'
    printf '+------+--------+\n'
    exit 0
fi
if [ "${FAKE_MYSQL_HITS:-none}" = "rules" ]; then
    case "$*" in
        *"count(distinct digest)"*|*"count(*)"*) echo 1; exit 0 ;;
    esac
fi
echo 0; exit 0
EOS
chmod +x "$BIN/mysql"

run_mode() {  # run_mode <mode> [extra args...]
    local m="$1"; shift
    : > "$LOGD/sql.log"
    FAKE_SQL_LOG="$LOGD/sql.log" PATH="$BIN:$PATH" bash "$TMP/sql_check.sh" "$m" "$@" 2>&1
}

# ---- R0: 检测器自测（防止用例本身写错成永真）----
detect_residue() { grep -qE '\$\{?[A-Za-z_]' <<< "$1"; }
if detect_residue 'x${sql_exclude_keywords}y' && detect_residue 'x$user_list y'; then
    pass "R0-detector(self-test)"
else fail "R0-detector(self-test)" "检测器识别不出两种残留形态"; fi

# ---- R1: 真正下发的 SQL 不得有未替换变量 ----
out=$(run_mode total)
if detect_residue "$(cat "$LOGD/sql.log")"; then
    fail "R1-no-residue" "下发 SQL 残留: $(grep -oE '\$\{?[A-Za-z_]+' "$LOGD/sql.log" | sort -u | tr '\n' ' ')"
else pass "R1-no-residue"; fi

# ---- R2: 含 & 的配置值必须原样进入下发 SQL ----
sed -i 's/^sql_exclude_keywords=.*/sql_exclude_keywords="|err\&warn"/' "$TMP/env_vars"
out=$(run_mode total)
if grep -qF '|err&warn' "$LOGD/sql.log" && ! detect_residue "$(cat "$LOGD/sql.log")"; then
    pass "R2-ampersand"
    [ "$HAS_PATSUB" -eq 0 ] && echo "SKIP[R2-caveat] bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]} < 5.2，无 patsub_replacement，此条恒绿、不证明修复"
else
    fail "R2-ampersand" "下发 SQL 里: $(grep -o 'NOT REGEXP .\{0,60\}' "$LOGD/sql.log" | head -1)"
fi
sed -i 's/^sql_exclude_keywords=.*/sql_exclude_keywords=""/' "$TMP/env_vars"

# ---- R3: 三种模式真实执行路径不得崩 ----
for m in total all; do
    o=$(run_mode "$m"); rc=$?
    if [ $rc -eq 0 ] && ! grep -q 'unbound variable' <<<"$o"; then pass "R3-$m"; else fail "R3-$m" "rc=$rc"; fi
done
o=$(run_mode user "'fk1'" "'fkdb'"); rc=$?
if [ $rc -eq 0 ] && ! grep -q 'unbound variable' <<<"$o"; then pass "R3-user"; else fail "R3-user" "rc=$rc"; fi

# ---- R4: 规则执行失败必须非 0 退出（最危险的静默通过）----
FAKE_MYSQL=fail-rules FAKE_SQL_LOG="$LOGD/sql.log" PATH="$BIN:$PATH" \
    bash "$TMP/sql_check.sh" total >/dev/null 2>&1; rc=$?
if [ $rc -ne 0 ]; then pass "R4-fail-exit"; else fail "R4-fail-exit" "rc=0 失败被当通过"; fi

# ---- R5: 连库失败必须打印提示 ----
o=$(FAKE_MYSQL=fail-connect FAKE_SQL_LOG="$LOGD/sql.log" PATH="$BIN:$PATH" bash "$TMP/sql_check.sh" total 2>&1); rc=$?
if grep -q 'DB Connect Failed' <<<"$o"; then pass "R5-connect-msg"; else fail "R5-connect-msg" "rc=$rc 无提示"; fi

# ---- R6: JSON 合法 ----
run_mode total --format json >/dev/null
jf=$(ls -t "$TMP"/*.json 2>/dev/null | head -1)
if [ -n "$jf" ] && python3 -c "import json,sys;json.load(open(sys.argv[1]))" "$jf" 2>/dev/null; then
    pass "R6-json"
else fail "R6-json" "无 JSON 或非法"; fi


# ---- R7: --skip 只跳过指定项，且不静默消失 ----
# 语义：序号按【各检查类内部】从 1 计，与输出里两段各自从 01 开始一致。
# --skip 1 同时跳过两类的第 1 项 = 2 项。这条把语义显式钉住，
# 而不是靠 --skip 3,7 恰好凑出 3 来间接体现。
o=$(run_mode user "'fk1'" "'fkdb'" --skip 1)
n_exec=$(count_exec "$o"); n_skip=$(count_skip "$o")
if [ "$n_exec" -eq 13 ] && [ "$n_skip" -eq 2 ]; then pass "R7-skip-1-hits-both-sections"
else fail "R7-skip-1-hits-both-sections" "exec=$n_exec skip=$n_skip（期望 13/2）"; fi
# --skip 3,7 → 劣质#3 + 对象#3 + 对象#7 = 3 项
o=$(run_mode user "'fk1'" "'fkdb'" --skip 3,7)
n_exec=$(count_exec "$o"); n_skip=$(count_skip "$o")
if [ "$n_exec" -eq 12 ] && [ "$n_skip" -eq 3 ]; then pass "R7b-skip-two-specs"
else fail "R7b-skip-two-specs" "exec=$n_exec skip=$n_skip（期望 12/3）"; fi
# --skip 10 只影响对象规范（劣质SQL 只有 5 项）
o=$(run_mode user "'fk1'" "'fkdb'" --skip 10)
n_skip=$(count_skip "$o")
if [ "$n_skip" -eq 1 ]; then pass "R7c-skip-10-object-only"
else fail "R7c-skip-10-object-only" "skip=$n_skip（期望 1）"; fi

# ---- R7e: 计数判据必须模式无关（all 模式字段名与 total 不同）----
# all 的 compact 行是 "结果:"，total/user 是 "检查结果:"。
# 用 '检查结果' 字面量在 all 下恒为 0 —— 必红或（写成 -ge 时）静默假绿。
o=$(run_mode all --skip 2)
a_exec=$(count_exec "$o"); a_skip=$(count_skip "$o")
# 桩：1 用户 + 1 库 → 5 条劣质 + 10 条对象；--skip 2 跳 2 条
if [ "$a_exec" -eq 13 ] && [ "$a_skip" -eq 2 ]; then pass "R7e-all-count-mode-agnostic"
else fail "R7e-all-count-mode-agnostic" "exec=$a_exec skip=$a_skip（期望 13/2）"; fi
# 反证：用旧的模式相关判据会得到 0，说明这条断言确实有必要
old_style=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$o" | grep -c '检查结果' || true)
if [ "${old_style:-0}" -eq 0 ]; then pass "R7e-old-criterion-would-be-zero"
else fail "R7e-old-criterion-would-be-zero" "旧判据在 all 下得到 $old_style，本测试前提不成立"; fi

# ---- R7f: user 模式的多用户/多库是 IN 列表，不是循环 ----
# 这条钉住的是一轮里真实争论过的事实：user 模式把整个列表塞进
# `sample_user IN (...)`，跑一次全套规则（15 条），不随列表长度变。
# 若哪天改成循环，exec 会翻倍，这条会红。
o=$(run_mode user "'u1','u2','u3'" "'d1','d2'")
n_exec=$(count_exec "$o")
if [ "$n_exec" -eq 15 ]; then pass "R7f-user-mode-not-looped"
else fail "R7f-user-mode-not-looped" "exec=$n_exec（期望 15：是 IN 列表不是循环）"; fi

# 规则基数从 rules.list 读，不硬编码 5/10 ——
# 否则将来加规则时，断言会红成一个"skip 逻辑有 bug"的假象。
# rules.list 的段标题行形如 `|[劣质SQL检查]`（行首是竖线）。
# 必须锚定 `|`：写成 `/^\[/` 在当前文件也能得 10，但那只是因为
# 对象段恰好是最后一段 —— 一旦后面追加段落，`f` 不复位就会把
# 后续段落全算进来。这是实测过的真实缺陷（第三段实验：/^\[/ → 0/错）。
count_rules() {   # count_rules <rules.list> <段名>
    awk -F'|' -v want="$2" '
      /^\|\[/ { sec = substr($0, 2); next }
      NF >= 3 && $1 ~ /^[0-9.]+$/ && sec == want { c++ }
      END { print c + 0 }
    ' "$1"
}
N_POOR=$(count_rules "$TMP/rules.list" "[劣质SQL检查]")
N_OBJ=$(count_rules "$TMP/rules.list" "[对象规范检查]")
# 不依赖任何格式假设的交叉校验：段分类之和 == 规则行总数。
# score 列格式一变（如 '1' → '10%'），$1 ~ /^[0-9.]+$/ 会全不匹配，
# n_poor+n_obj 直接归零 —— 这时期望值会变成负数，报错信息却指向 --skip。
# 这条校验能把根因（格式变了）直接指出来。
total_rule_rows=$(awk -F'|' '!/^\|\[/ && NF>=3 && $0!="" && $1!="" {c++} END{print c+0}' "$TMP/rules.list")
if [ "$((N_POOR + N_OBJ))" -eq "$total_rule_rows" ]; then
    pass "R7b-rule-sumo"
else
    fail "R7b-rule-sumo" "段分类之和 $((N_POOR+N_OBJ)) ≠ 规则行总数 $total_rule_rows（rules.list 格式可能变更）"
fi

# 用第三种方法交叉验证基数：按段切分后数「以 数字| 开头」的行，
# 与被测脚本自己解析出的条数必须一致。任一处变更都应当立刻暴露。
# 交叉校验用另一种思路：按段序号切片后数字段开头行计数。
n_poor_cross=$(grep -cE '^[0-9.]+\|' <(sed -n '/^|\[劣质SQL检查\]/,/^|\[对象规范检查\]/p' "$TMP/rules.list") || true)
n_obj_cross=$(grep -cE '^[0-9.]+\|' <(sed -n '/^|\[对象规范检查\]/,$p' "$TMP/rules.list") || true)
if [ "$N_POOR" -gt 0 ] && [ "$N_OBJ" -gt 0 ] \
   && [ "$N_POOR" -eq "$n_poor_cross" ] && [ "$N_OBJ" -eq "$n_obj_cross" ]; then
    pass "R7b-rule-counts(${N_POOR}+${N_OBJ})"
else
    fail "R7b-rule-counts" "awk=$N_POOR/$N_OBJ sed=$n_poor_cross/$n_obj_cross（两种解析法应一致且非 0）"
fi

# ---- R7b-g: 基数提取的干扰矩阵 ----
# 「正常输入绿」不说明解析对。每条用例都主动构造会破坏解析假设的输入。
# 按【段名】而非段序号取数，这样前置/追加段落都不会错位。
OBJ_NAME="[对象规范检查]"
gcase() {   # <名称> <期望> <生成文件命令已执行后的文件>
    local name="$1" want="$2" f="$3" got
    got=$(count_rules "$f" "$OBJ_NAME")
    if [ "$got" -eq "$want" ]; then pass "R7b-g($name)"
    else fail "R7b-g($name)" "得 $got（期望 $want）"; fi
}
D="$LOGD/dist"
mkdir -p "$D"
cp "$TMP/rules.list" "$D/base.list";            gcase "baseline"                        "$N_OBJ" "$D/base.list"
{ cat "$TMP/rules.list"; printf '|[第三段]\n1|干扰A|SELECT 1;\n1|干扰B|SELECT 2;\n'; } > "$D/tail.list"
gcase "tail-third-section"        "$N_OBJ" "$D/tail.list"
{ printf '|[前段]\n1|前置|SELECT 0;\n'; cat "$TMP/rules.list"; } > "$D/head.list"
gcase "head-extra-section"        "$N_OBJ" "$D/head.list"
awk '/^\|\[对象规范检查\]/{print; print "1|新增规则ABC|SELECT 9;"; next}1' "$TMP/rules.list" > "$D/inrule.list"
gcase "object-rule-added"         $((N_OBJ+1)) "$D/inrule.list"
awk '/^\|\[对象规范检查\]/{print; print "1|规则[对象规范检查]名称|SELECT 8;"; next}1' "$TMP/rules.list" > "$D/name.list"
gcase "rule-name-has-section"     $((N_OBJ+1)) "$D/name.list"
awk '/^\|\[对象规范检查\]/{print; print "# 注释行"; print "[孤立注释]"; next}1' "$TMP/rules.list" > "$D/comment.list"
gcase "comments-and-stray-bracket" "$N_OBJ" "$D/comment.list"
{ printf '|[M2检查]\n1|段名含数字|SELECT 3;\n'; cat "$TMP/rules.list"; } > "$D/m2.list"
gcase "section-name-with-digit"   "$N_OBJ" "$D/m2.list"

# 反证：把解析换成"段名做子串匹配"，第 8 条必须算错，否则本矩阵没意义
loose=$(awk -F'|' -v want="对象规范检查" '/^\|\[/ { sec=$0; next } NF>=3 && $1 ~ /^[0-9.]+$/ && sec ~ want { c++ } END { print c+0 }' "$D/name.list")
if [ "$loose" -eq "$N_OBJ" ]; then
    fail "R7b-g-loose-would-fail" "子串匹配版也得 $loose，本矩阵前提不成立"
else
    pass "R7b-g-loose-would-fail"
fi

# ---- R7b: all 模式用相对关系（基数随用户/库数变，不能用绝对值）----
# (a,b) 必须显式声明，不能从输出反推 —— 反推要先知道 U/D，
# 而输出里没有 U/D。同理期望值不能靠"数输出"得到，那是以输出验输出。
# 桩固定 1 用户 + 1 库 → 每轮 5 条劣质 + 10 条对象。
# exec = U*(5-a) + D*(10-b)、skip = U*a + D*b。
# 只断言 exec+skip==总数是不够的：跳过完全没生效时 15+0 也成立。
# 必须分别断言 exec 与 skip。
check_all_formula() {   # <U> <D> <spec> <a> <b>
    local U="$1" D="$2" spec="$3" a="$4" b="$5" out e s
    local want_e want_s
    want_e=$(( U*(N_POOR-a) + D*(N_OBJ-b) ))
    want_s=$(( U*a + D*b ))
    out=$(run_all_ud "$U" "$D" --skip "$spec")
    e=$(count_exec "$out"); s=$(count_skip "$out")
    # 和式校验：exec+skip 恒等于规则总数。它在规则基数变更时报错，
    # 而公式法只会算出错误的期望值、不主动报警。
    if [ "$((e+s))" -ne "$(( U*N_POOR + D*N_OBJ ))" ]; then
        fail "R7b-sum(${U}u${D}d skip=$spec)" "exec+skip=$((e+s)) ≠ 规则总数 $(( U*N_POOR + D*N_OBJ ))"
    elif [ "$e" -eq "$want_e" ] && [ "$s" -eq "$want_s" ]; then
        pass "R7b(${U}u${D}d skip=$spec)"
    else
        fail "R7b(${U}u${D}d skip=$spec)" "exec=$e skip=$s（期望 $want_e/$want_s）"
    fi
}

# 多 U/D 组合的桩：用户数与库数由环境变量控制
run_all_ud() {   # <U> <D> [args...]
    local U="$1" D="$2"; shift 2
    local users dbs i
    users=""; for ((i=1;i<=U;i++)); do users+="${users:+,}'u$i'"; done
    dbs="";   for ((i=1;i<=D;i++)); do dbs+="${dbs:+,}'d$i'"; done
    : > "$LOGD/sql.log"
    FAKE_SQL_LOG="$LOGD/sql.log" FAKE_USERS="$users" FAKE_DBS="$dbs" \
      PATH="$BIN:$PATH" bash "$TMP/sql_check.sh" all "$@" 2>&1
}

# 语义：--skip 3   → a=1, b=1
#       --skip 3,7 → a=1, b=2
#       --skip 1-5 → a=5, b=5
check_all_formula 1 1 "3"     1 1
check_all_formula 2 1 "3"     1 1
check_all_formula 2 2 "1"     1 1
check_all_formula 2 2 "3,7"   1 2
check_all_formula 3 2 "1-5"   5 5

# 期望值的基数（U/D）必须显式声明，不能从被测输出反推 ——
# 反推时若实现静默丢掉整个用户，期望值跟着缩水，断言会自我一致。
# 这里的 U/D 全部来自本文件的显式常量，与 sql_check.sh 返回什么无关。
# 2u1d、--skip 3：若实现只跑了 1 个用户，exec 会是 13 而不是 17。
full_e=$(count_exec "$(run_all_ud 2 1 --skip 3)")
want_full=$(( 2*(N_POOR-1) + 1*(N_OBJ-1) ))
if [ "$full_e" -eq "$want_full" ]; then pass "R7b-no-silent-user-drop"
else fail "R7b-no-silent-user-drop" "2u1d exec=$full_e（期望 $want_full；只跑 1 个用户会明显偏小）"; fi


# ---- R13: all 模式必须覆盖每一个非系统库/用户 ----
# 这条锁的是「整块输出丢失」——之前真实库上 demo 库被 mysql 当密码吃掉，
# 整个库静默漏检，而没有任何用例断言「库都跑到了」。
# 桩里返回 2 个库 + 1 个用户，输出必须两个库段落都在。
o=$(run_all_ud 1 2)
clean=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$o")
# 数「对象规范检查」段里每个库的首项（检查项-01）的去重前缀数。
# sort -u：防某库重复输出被数两次。只取该段，避免与劣质段的用户名混淆。
# expect 必须是测试常量：若也从桩输出推，桩返回 0 时两边都 0 会假绿。
EXPECT_DBS=2
EXPECT_USERS=1
# 用例自身下限：期望值为 0 说明这条用例配置错了，不能判 PASS
[ "$EXPECT_DBS" -gt 0 ] && [ "$EXPECT_USERS" -gt 0 ] \
    || fail "R13-case-config" "期望值为 0，用例本身配错"
actual_dbs=$(awk '/对象规范检查/{f=1} f && /检查项-01/{print $1}' <<<"$clean" | sort -u | wc -l)
if [ "$actual_dbs" -eq "$EXPECT_DBS" ]; then pass "R13-all-covers-every-db($actual_dbs)"
else fail "R13-all-covers-every-db" "库段落数=$actual_dbs（期望 $EXPECT_DBS，少于此说明有整库被吞）"; fi
# 用户侧同规则
actual_users=$(awk '/劣质SQL检查/{f=1} /对象规范检查/{f=0} f && /检查项-01/{print $1}' <<<"$clean" | sort -u | wc -l)
if [ "$actual_users" -eq "$EXPECT_USERS" ]; then pass "R13-all-covers-every-user($actual_users)"
else fail "R13-all-covers-every-user" "用户段落数=$actual_users（期望 $EXPECT_USERS）"; fi

# ---- R14: 密码绝不能用裸 -p，必须用 --password= ----
# 真实库实测：-p"$PASSWORD" 在 PASSWORD="" 时退化成裸 -p →
#   mysql 进入交互式提示去读 stdin → 吃掉循环里下一行库名 → 整库静默漏检；
#   stdin 长开（cron/CI）时永久阻塞。
# 剂型对比（用真客户端 + 假服务端，读 auth response 字节数）：
#   裸 -p            → read(0)=1，openat(/dev/tty)=1   ← 根因
#   --password=      → read(0)=0，openat(/dev/tty)=0   ✓（唯一副作用是 Oracle warning）
#   MYSQL_PWD=       → read(0)=0，openat(/dev/tty)=0   ✓（无 warning，但见 R16）
# 选 --password= 的理由写在 FIX_NOTES；这里只钉「不许出现裸 -p」。
if grep -qE -- '(^|[^-])-p"\$PASSWORD"' "$TMP/sql_check.sh"; then
    fail "R14-no-bare-p" "仍存在裸 -p\"\$PASSWORD\"（会退化 + 吞 stdin）"
else
    pass "R14-no-bare-p"
fi
n_pw=$(grep -c -- '--password="\$PASSWORD"' "$TMP/sql_check.sh" || true)
# 只数真实调用：排除 echo/printf 里的提示文本
n_all=$(grep -E '(^|[^A-Za-z_])mysql -h ' "$TMP/sql_check.sh" | grep -vE '^\s*(echo|printf)' | wc -l)
if [ "$n_pw" -eq "$n_all" ] && [ "$n_all" -gt 0 ]; then pass "R14-all-calls-use-password-eq($n_all)"
else fail "R14-all-calls-use-password-eq" "--password==$n_pw / mysql 调用=$n_all"; fi

# ---- R15: 密码 warning 不得出现在 failed_rules 里 ----
# --password= 会让 Oracle mysql 每次调用都打固定 warning；它若被收进
# failed_rules 会把真正的报错挤出 200 字符窗口（实测过：真错误完全消失）。
# 桩现在**照实**在 --password= 时打这条 warning（FAKE_MYSQL_WARN=oracle）。
# 因此这条同时证明 read_sql_err 的过滤生效 —— 不是空断言。
o=$(PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL=stderr-rules FAKE_MYSQL_WARN=oracle \
    bash "$TMP/sql_check.sh" total --format json 2>&1)
jf=$(ls -t "$TMP"/*.json 2>/dev/null | head -1)
warned=$(python3 -c "
import json,sys
d=json.load(open(sys.argv[1]))
print(1 if any('Using a password' in f for f in d['failed_rules']) else 0)
" "$jf" 2>/dev/null || echo -1)
[ "$warned" -eq 0 ] && pass "R15-no-password-warning-in-json" \
    || fail "R15-no-password-warning-in-json" "failed_rules 里混入密码 warning"

# ---- R15b: 过滤必须只删这条 warning，真实报错要留下来 ----
# 若将来有人把过滤写宽（比如 grep -v Warning），真报错会被一起删掉。
kept=$(python3 -c "
import json,sys
d=json.load(open(sys.argv[1]))
print(1 if any('Unknown column' in f for f in d['failed_rules']) else 0)
" "$jf" 2>/dev/null || echo -1)
[ "$kept" -eq 1 ] && pass "R15b-real-error-survives-filter" \
    || fail "R15b-real-error-survives-filter" "过滤把真实报错一起吞了"

# ---- R7d: 带 --skip 时，段内「检查项-NN」必须单调递增 ----
# 三条约束（缺一条这条断言就会变成空断言或假红）：
#   1. 不能依赖列位：total 的 $1 是"检查项-NN：规则名"，all 的 $1 是用户名
#   2. 提取不到 ≥2 个序号必须 FAIL，不能当"空序列=有序"
#   3. 分组键必须含章节：total 两类的前缀都是空串，
#      「劣质 05 → 对象 01」不分组会被判乱序（假红）
# 顺序断言用 planner 交付的 check_order.sh（8 条用例双方独立验过），
# 不再在套件里另写一份 —— 两份实现分叉比没有实现更危险。
MONO=$(dirname "$0")/check_order.sh
[ -f "$MONO" ] || MONO="$TMP/check_order.sh"

mono_case() {   # mono_case <名称> <期望rc> <输入>
    local name="$1" want="$2" got
    printf '%s' "$3" > "$LOGD/t.txt"
    bash "$MONO" "$LOGD/t.txt" >/dev/null 2>&1; got=$?
    if [ "$got" -eq "$want" ]; then pass "R7d-self-$name"
    else fail "R7d-self-$name" "rc=$got（期望 $want）"; fi
}
# 覆盖的输入维度：模式(total/all) × 方向(有序/乱序) × 边界(空/单条/无段标题/缺总分行)
mono_case "total-ordered"   0 "$(printf '劣质SQL检查 — 用户：x\n检查项-01：a\n检查项-02：b\n对象规范检查 — 数据库：d\n检查项-01：c\n检查项-02：e\n')"
mono_case "total-disordered" 1 "$(printf '劣质SQL检查 — 用户：x\n检查项-03：a\n检查项-01：b\n检查项-02：c\n')"
mono_case "all-ordered"     0 "$(printf '===== 劣质SQL检查 =====\nu1 检查项-01：a\nu1 检查项-02：b\nu2 检查项-01：c\nu2 检查项-02：d\n')"
mono_case "all-disordered"  1 "$(printf '===== 劣质SQL检查 =====\nu1 检查项-01：a\nu1 检查项-02：b\nu2 检查项-02：c\nu2 检查项-01：d\n')"
mono_case "empty"           2 ""
mono_case "single-count"    2 "$(printf '劣质SQL检查\n检查项-01：a\n')"
mono_case "unknown-section" 2 "$(printf 'SQL质量检查\n检查项-01：a\n检查项-02：b\n')"
mono_case "no-score-line"   0 "$(printf '劣质SQL检查\n检查项-01：a\n对象规范检查\n检查项-01：b\n')"
# 第9条：唯一一个 total/all 行为不对称的维度 —— 带 ANSI 的乱序必须仍被抓到。
# 不加这条，将来谁把去色逻辑删了都不会被发现。
mono_case "total-disordered-ansi" 1 "$(printf '\033[0;31m===== 劣质SQL检查 =====\033[0m\n\033[0;33m检查项-03：a  已跳过\033[0m\n检查项-01：b\n检查项-02：c\n检查项-04：d\n')"
mono_case "total-ordered-ansi"    0 "$(printf '\033[0;31m===== 劣质SQL检查 =====\033[0m\n\033[0;33m检查项-01：a  已跳过\033[0m\n检查项-02：b\n检查项-03：c\n')"

check_monotonic() {
    local desc="$1"; shift
    local out rc msg
    # 故意不去色：断言必须自己在带 ANSI 的真实输出上工作
    out=$(run_mode "$@")
    printf '%s' "$out" > "$LOGD/real.txt"
    msg=$(bash "$MONO" "$LOGD/real.txt" 2>&1); rc=$?
    if [ $rc -eq 0 ]; then pass "$desc"
    else fail "$desc" "$msg"; fi
}

check_monotonic "R7d-order-total" total --skip 2,4
check_monotonic "R7d-order-all"   all   --skip 2,4

# ---- R8: 被跳过的规则不得下发 SQL，余下的必须照常下发 ----
# 不能只断言「少了」：一个拒绝执行（v3 遇 --skip 直接 exit）或把规则全跳掉的
# 实现也能让「少了」成立 —— 那是空断言（v4 的 R8 就是这么假绿的）。
# 用独立日志文件，避免与前面用例的 log 叠加
R8LOG="$LOGD/r8.log"
# 只数规则 SQL：聚合查询以 SELECT count 开头，明细以 SELECT * 开头，
# 都指向 information_schema；连接检测/用户/库列表计数不在此列。
# 排除存在性校验（information_schema.SCHEMATA）——它不属于规则 SQL。
# 注意：grep -c 无匹配时输出 0 且退出码 1，不能写 `|| echo 0`，
# 那会拼出 "0\n0" 让算术表达式报错。
count_all_sql() {
    local n
    n=$(grep -E 'information_schema' "$R8LOG" 2>/dev/null | grep -v 'SCHEMATA where lower(SCHEMA_NAME)' | wc -l)
    echo "${n:-0}"
}
run_r8() {
    : > "$R8LOG"
    FAKE_SQL_LOG="$R8LOG" PATH="$BIN:$PATH" bash "$TMP/sql_check.sh" "$@" 2>&1
}

run_r8 user "'fk1'" "'fkdb'" >/dev/null;            base=$(count_all_sql)
run_r8 user "'fk1'" "'fkdb'" --skip 2,4 >/dev/null; sk=$(count_all_sql)
# 类别内序号：2 和 4 在两类里都命中 → 跳过 4 条规则；每条规则 2 条 SQL
if [ "$((base - sk))" -eq 8 ]; then pass "R8a-skip-delta-exact"
else fail "R8a-skip-delta-exact" "base=$base skip=$sk（期望差 8 = 4 规则 × 2）"; fi

# R8b：跳过 4 条后，剩余 11 条规则仍必须执行并下发 SQL
o=$(run_r8 user "'fk1'" "'fkdb'" --skip 1-2); sk2=$(count_all_sql)
n_exec=$(count_exec "$o")
# base 的末尾 3 条是连接检测/用户/库列表，不随 --skip 变化
if [ "$n_exec" -eq 11 ] && [ "$sk2" -eq 22 ]; then pass "R8b-remaining-still-runs"
else fail "R8b-remaining-still-runs" "exec=$n_exec ruleSQL=$sk2（期望 11 / 22）"; fi

# ---- R9: 非法 --skip 必须报错退出 ----
for bad in abc 0 7-3 99; do
    o=$(run_mode total --skip "$bad"); rc=$?
    if [ $rc -ne 0 ]; then pass "R9-skip-invalid($bad)"; else fail "R9-skip-invalid($bad)" "rc=0 静默忽略"; fi
done
o=$(bash "$TMP/sql_check.sh" total --skip 2>&1); rc=$?
[ $rc -ne 0 ] && pass "R9-skip-missing-value" || fail "R9-skip-missing-value" "rc=0"
# --skip "" / --skip= ：用户填错了，必须报错而不是静默当作"没跳过"
o=$(bash "$TMP/sql_check.sh" total --dry-run --skip "" 2>&1); rc=$?
[ $rc -ne 0 ] && pass "R9-skip-empty-value" || fail "R9-skip-empty-value" "rc=0 静默忽略"
o=$(bash "$TMP/sql_check.sh" total --dry-run --skip= 2>&1); rc=$?
[ $rc -ne 0 ] && pass "R9-skip-equals-empty" || fail "R9-skip-equals-empty" "rc=0 静默忽略"

# ---- R10: JSON 里 skipped_rules 与实际跳过数一致 ----
run_mode total --skip 2,4,9-10 --format json >/dev/null
jf=$(ls -t "$TMP"/*.json 2>/dev/null | head -1)
n=$(python3 -c "import json,sys;print(len(json.load(open(sys.argv[1]))['skipped_rules']))" "$jf" 2>/dev/null || echo -1)
# 类别内序号：劣质#2+#4 + 对象#2+#4+#9+#10 = 6 项
[ "$n" -eq 6 ] && pass "R10-json-skipped" || fail "R10-json-skipped" "skipped_rules=$n（期望 6）"

# ---- R11: 跳过的规则若执行失败，不得进 failed_rules ----
o=$(FAKE_MYSQL=fail-rules FAKE_SQL_LOG="$LOGD/sql.log" PATH="$BIN:$PATH" \
    bash "$TMP/sql_check.sh" total --skip 1-5 --format json 2>&1); r11_rc=$?
jf=$(ls -t "$TMP"/*.json 2>/dev/null | head -1)
n_fail=$(python3 -c "import json,sys;print(len(json.load(open(sys.argv[1]))['failed_rules']))" "$jf" 2>/dev/null || echo -1)
n_skip=$(python3 -c "import json,sys;print(len(json.load(open(sys.argv[1]))['skipped_rules']))" "$jf" 2>/dev/null || echo -1)
# 跳过 10 项后仍执行的 object 6-10 全部失败；断言的重点不是恰好几条，
# 而是：failed_rules 里**一条被跳过的规则都不能出现**，且确有失败被记录。
n_leak=$(python3 -c "
import json,sys
d=json.load(open(sys.argv[1]))
skipped={x.rsplit(':',1)[0] for x in d['skipped_rules']}
print(sum(1 for f in d['failed_rules'] if f.rsplit(':',1)[0] in skipped))
" "$jf" 2>/dev/null || echo -1)
if [ "$n_skip" -eq 10 ] && [ "$n_fail" -ge 1 ] && [ "$n_leak" -eq 0 ]; then pass "R11-skip-not-failed"
else fail "R11-skip-not-failed" "skipped=$n_skip failed=$n_fail leak=$n_leak rc=$r11_rc"; fi

# ---- R12: mysql stderr 必须进 failed_rules，且不得回显终端 ----
: > "$LOGD/sql.log"
out=$(PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL=stderr-rules \
      bash "$TMP/sql_check.sh" total --format json 2>&1)
jf=$(ls -t "$TMP"/*.json 2>/dev/null | head -1)
has_err=$(python3 -c "
import json,sys
d=json.load(open(sys.argv[1]))
print(1 if any('Unknown column' in f for f in d['failed_rules']) else 0)
" "$jf" 2>/dev/null || echo -1)
if [ "$has_err" -eq 1 ]; then pass "R12-stderr-in-json"
else fail "R12-stderr-in-json" "failed_rules 里没有 mysql 报错文本"; fi
# 终端不得出现报错原文（可能含连接串）
if grep -q 'Unknown column' <<<"$out"; then fail "R12-stderr-not-echoed" "报错被回显到终端"
else pass "R12-stderr-not-echoed"; fi

# ---- R15c: 世界可写 cnf 的 warning 也必须被过滤，且长路径不能挤掉真实报错 ----
# 这条挡的不是"过滤没生效"，而是"过滤只认一条 warning"：客户端还会打
#   mysql: [Warning] World-writable config file '/very/long/path/.my.cnf' is ignored.
# 它带完整路径，路径一长就把 cut -c1-200 的窗口吃光，把唯一一条 ERROR 挤出
# failed_rules —— 那正是第 4 项存在的意义（"为什么挂了"）。
# 用 220 字符的路径：实测 149 字符起旧写法就丢 ERROR。
LONGPATH="/tmp/$(printf 'd%.0s' $(seq 1 200))"
rm -f "$TMP"/*.json   # 前面的用例会留下 JSON，ls -t 可能取错文件
o=$(PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL=stderr-rules \
    FAKE_MYSQL_WARN=worldwritable FAKE_CNF_PATH="$LONGPATH" \
    bash "$TMP/sql_check.sh" total --format json 2>&1)
jf=$(ls -t "$TMP"/*.json 2>/dev/null | head -1)
r15c=$(python3 -c "
import json,sys
try:
    d=json.load(open(sys.argv[1]))
except Exception:
    print('nojson'); raise SystemExit
fr=' '.join(d.get('failed_rules') or [])
print(('err' if 'Unknown column' in fr else 'noerr') + '/' +
      ('warn' if 'World-writable' in fr else 'nowarn'))
" "$jf" 2>/dev/null || echo nojson)
if [ "$r15c" = "err/nowarn" ]; then pass "R15c-worldwritable-warning-filtered"
else fail "R15c-worldwritable-warning-filtered" "$r15c（期望 err/nowarn：真实报错保留、warning 被过滤）"; fi

# ---- R16: 总分非零时必须完整跑完并产出 JSON ----
# 这一条是结构性缺口：现有 62 项用例的全部桩都让规则返回 0，于是
#   sum_display=$(printf "-%.1f" "$_score_sum")
# 这个「负分分支」从来没被执行过。而格式串以 - 开头会被 printf 当成选项，
# 在 set -e 下直接中止脚本 —— 于是：干净库正常，一查出问题就崩，
# 且 exit=2 与「分数超标」无法区分。表现为对象规范检查整段不执行、
# JSON 不生成。判据必须是「JSON 里 total 非零」，不能只看退出码。
rm -f "$TMP"/*.json   # 必须按「本次运行新产出的 JSON」判定，不能读到旧文件
o=$(PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    bash "$TMP/sql_check.sh" total --format json 2>&1)
jf=$(ls -t "$TMP"/*.json 2>/dev/null | head -1)
r16=$(python3 -c "
import json,sys
try:
    d=json.load(open(sys.argv[1]))
except Exception:
    print('nojson'); raise SystemExit
sc=d.get('scores') or {}
t=sc.get('total')
print('nonzero' if isinstance(t,(int,float)) and t != 0 else ('zero:%r' % (t,)))
" "$jf" 2>/dev/null || echo nojson)
if [ "$r16" = "nonzero" ]; then pass "R16-nonzero-score-completes"
else fail "R16-nonzero-score-completes" "$r16（总分非零时脚本必须跑完并输出 JSON；nojson=中途崩溃）"; fi
# 负分分支的输出本身也必须对：不能只剩一个 "-"
neg=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$o" | grep -o '总分：-[0-9][0-9.]*' | head -1)
if [ -n "$neg" ]; then pass "R16b-negative-total-rendered($neg)"
else fail "R16b-negative-total-rendered" "总分行缺失或格式错（说明 printf 负分格式串出错）"; fi

# R17: all 模式退出码 —— 默认随分数变化，--legacy-exit-code 恢复 v1.6 行为
# 这条原本锁的是「恒 0」的已知限制；限制已修复，断言随之改成
# 「默认非 0 + 兼容开关为 0」两条。改断言而不是删用例 —— 删了就没有东西
# 拦住「有人把退出码改回恒 0」这个回退。
o=$(PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    FAKE_USERS=u1,u2 FAKE_DBS=d1,d2 bash "$TMP/sql_check.sh" all 2>&1); rc=$?
sed 's/\x1b\[[0-9;]*m//g' <<<"$o" | grep -q '总分：-[0-9]' || fail "R17" "夹具没产生负分，用例失效"
[ "$rc" -eq 2 ] && pass "R17-all-exit-code-follows-score($rc)" \
    || fail "R17-all-exit-code-follows-score" "all 查出问题应返回 2（严重超标），实际 $rc"

rc2=0
o2=$(PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
     FAKE_USERS=u1,u2 FAKE_DBS=d1,d2 bash "$TMP/sql_check.sh" all --legacy-exit-code 2>&1) || rc2=$?
[ "$rc2" -eq 0 ] && pass "R17b-legacy-exit-code-returns-zero" \
    || fail "R17b-legacy-exit-code-returns-zero" "--legacy-exit-code 应返回 0，实际 $rc2"

# ---- R18: --format html 产出可解析的单文件 ----
# 断言三条：文件生成、无未替换占位符（$var / ${var}）、HTML 结构闭合。
# 第三条是关键：heredoc 里若有语法错误（少个引号/未闭合标签），
# 文件照样生成、大小也正常，但浏览器里是坏的 —— 只能靠结构断言抓。
rm -f "$TMP"/*.html
o=$(PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    FAKE_USERS=u1,u2 FAKE_DBS=d1,d2 bash "$TMP/sql_check.sh" all --format html 2>&1)
hf=$(ls -t "$TMP"/*.html 2>/dev/null | head -1)
if [ -z "$hf" ] || [ ! -f "$hf" ]; then
    fail "R18-html-generated" "生成 .html" "<未找到>"
else
    pass "R18-html-generated"
    # 未替换的 shell 占位符：$var / ${var}
    resid=$(grep -cE '\$\{?[A-Za-z_][A-Za-z0-9_]*\}?' "$hf" 2>/dev/null || true)
    if [ "${resid:-0}" -eq 0 ]; then
        pass "R18-html-no-residue"
    else
        fail "R18-html-no-residue" "0" "$resid" "$(grep -oE '\$\{?[A-Za-z_][A-Za-z0-9_]*\}?' "$hf" | head -3 | tr '\n' ' ')"
    fi
    # 结构闭合：doctype / table 开闭数量 / </html>
    dt=$(grep -c '<!doctype html>' "$hf" || true)
    tb_o=$(grep -o '<table>' "$hf" | wc -l); tb_c=$(grep -o '</table>' "$hf" | wc -l)
    if [ "$dt" -ge 1 ] && [ "$tb_o" -eq "$tb_c" ] && grep -q '</html>' "$hf"; then
        pass "R18-html-structure(table=$tb_o)"
    else
        fail "R18-html-structure" "结构闭合" "doctype=$dt table=$tb_o/$tb_c"
    fi
    # 结论区必须存在 —— 这是 HTML 报告相对文本输出的核心增量
    if grep -q 'class="verdict' "$hf"; then
        pass "R18-html-verdict"
    else
        fail "R18-html-verdict" "有结论区" "<无>"
    fi
    # 算术自洽：表格里每行的「命中 × 系数」加总，必须等于该节总分、也等于分数卡。
    # 这是纯报告内部的检查 —— 前两层对账（JSON↔表格式、HTML↔表格式）读的是
    # 同一个变量，渲染错时可能一起错而看起来一致；这一层会立刻暴露。
    # （worker 用真库样例手工验过这个，但手工验过的东西不写进套件就会退化。）
    arith=$(python3 - "$hf" <<'PYEOF'
import re,sys
s=open(sys.argv[1],encoding='utf-8').read()
# 分数卡：三个 <div class="v"> 依次为 劣质SQL / 对象规范 / 合计
tiles=[float(x) for x in re.findall(r'<div class="v">([\d.]+)</div>',s)]
if len(tiles)!=3: print("tiles=%d"%len(tiles)); raise SystemExit
poor_tile,obj_tile,total_tile=tiles
errs=[]
secs=re.findall(r'<section><h2>([^<]*)</h2>(.*?)</section>',s,re.S)
if len(secs)!=2: errs.append("sections=%d"%len(secs))
secsum={}
for title,body in secs:
    # 每行 5 个 td：序号 / 名称 / 系数 / 命中 / 得分
    tot=0.0; nrow=0
    for tr in re.findall(r'<tr[^>]*>(.*?)</tr>',body,re.S):
        tds=re.findall(r'<td[^>]*>(.*?)</td>',tr,re.S)
        if len(tds)!=5: continue
        def num(x):
            x=re.sub(r'<[^>]+>','',x).strip()
            try: return float(x)
            except: return None
        coeff,hit=num(tds[2]),num(tds[3])
        nrow+=1
        if coeff is None or hit is None: continue      # 已跳过/执行失败行，不计
        tot+=coeff*hit
    secsum["poor" if "劣质" in title else "obj"]=(tot,nrow)
if "poor" in secsum:
    if abs(secsum["poor"][0]-poor_tile)>0.005:
        errs.append("劣质 表格和=%.2f 卡片=%.2f"%(secsum["poor"][0],poor_tile))
if "obj" in secsum:
    if abs(secsum["obj"][0]-obj_tile)>0.005:
        errs.append("对象 表格和=%.2f 卡片=%.2f"%(secsum["obj"][0],obj_tile))
if abs(poor_tile+obj_tile-total_tile)>0.005:
    errs.append("劣质%.2f+对象%.2f≠合计%.2f"%(poor_tile,obj_tile,total_tile))
# 行数必须非零，否则「和=0=卡片0」是空断言
rows=sum(v[1] for v in secsum.values())
if rows==0: errs.append("表格无数据行（空断言）")
print("OK" if not errs else ";".join(errs))
PYEOF
)
    if [ "$arith" = "OK" ]; then
        pass "R18-html-arithmetic"
    else
        fail "R18-html-arithmetic" "表格行×系数=分数卡" "$arith"
    fi
fi

# ---- R18e/R18f: 明细嵌入 与 --summary-only ----
# 陈攀峰要求：明细默认进 HTML；提供开关时只放汇总、明细留 .log。
# 必须断言「默认有、开关后没有」两条，只断言其中一条都会被恒定状态蒙混过关。
rm -f "$TMP"/*.html
PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    bash "$TMP/sql_check.sh" user "'u1'" "'d1'" --format html >/dev/null 2>&1
hd=$(ls -t "$TMP"/*.html 2>/dev/null | head -1)
if [ -n "$hd" ] && grep -q '<details class="det">' "$hd"; then
    pass "R18e-html-detail-default"
else
    fail "R18e-html-detail-default" "默认含 <details class=\"det\">" "<无>"
fi
# 明细内容必须是【完整多行表格】，不能只有第一行。
# 踩过两次：IFS='|' 会被表格边框截断；read 只读第一行会丢掉其余行。
# 断言 <pre> 里至少有 5 行（3 条边框 + 表头 + 至少 1 行数据）。
# 注意：必须在第二次 rm 之前检查，否则文件已被删、读到空即恒红。
if [ -n "$hd" ]; then
    dlines=$(python3 - "$hd" <<'PYEOF'
import re,sys
s=open(sys.argv[1],encoding='utf-8').read()
ms=re.findall(r'<details class="det">.*?<pre>(.*?)</pre>',s,re.S)
if not ms: print(0); raise SystemExit
# 用 max 而不是 min：有些规则命中后明细仍可能是单行（空结果/单条），
# 要断言的是「明细能完整渲染多行表格」，只要有一块是多行即证明没有被截断。
print(max(m.count(chr(10))+1 for m in ms))
PYEOF
)
    if [ "${dlines:-0}" -ge 5 ]; then
        pass "R18g-detail-multiline(min=$dlines)"
    else
        fail "R18g-detail-multiline" ">=5 行" "$dlines" "明细被截断（| 或换行处理错了）"
    fi
fi

rm -f "$TMP"/*.html
PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    bash "$TMP/sql_check.sh" user "'u1'" "'d1'" --format html --summary-only >/dev/null 2>&1
hs=$(ls -t "$TMP"/*.html 2>/dev/null | head -1)
if [ -n "$hs" ] && ! grep -q '<details class="det">' "$hs"; then
    pass "R18f-summary-only-no-detail"
else
    fail "R18f-summary-only-no-detail" "开关后不含明细" "$( [ -z "$hs" ] && echo '<无文件>' || echo '<仍含明细>' )"
fi
# 但 --summary-only 下结构仍完整、结论区仍在（不能删过头）
if [ -n "$hs" ] && grep -q 'class="verdict' "$hs" && grep -q '</html>' "$hs"; then
    pass "R18f-summary-only-still-valid"
else
    fail "R18f-summary-only-still-valid" "结构完整" "<损坏>"
fi

# ---- R18b: --format html 在 total / user 模式也生效 ----
# 注意：两次运行之间不能删 h1 指向的文件再判断它的存在性 —— 那会把
# 「文件生成成功」误判成「未生成」。要在各自运行后立刻定格布尔值。
rm -f "$TMP"/*.html
PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    bash "$TMP/sql_check.sh" total --format html >/dev/null 2>&1
ok_total=0; [ -n "$(ls -t "$TMP"/*.html 2>/dev/null | head -1)" ] && ok_total=1
rm -f "$TMP"/*.html
PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    bash "$TMP/sql_check.sh" user "'u1'" "'d1'" --format html >/dev/null 2>&1
ok_user=0; [ -n "$(ls -t "$TMP"/*.html 2>/dev/null | head -1)" ] && ok_user=1
if [ "$ok_total" -eq 1 ] && [ "$ok_user" -eq 1 ]; then
    pass "R18b-html-total-user"
else
    fail "R18b-html-total-user" "total+user 均产 HTML" "total=$ok_total user=$ok_user"
fi

# ---- R18c: 非法 --format 必须 exit 1 ----
bad=0
PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" bash "$TMP/sql_check.sh" total --format xml >/dev/null 2>&1 || bad=$?
if [ "$bad" -eq 1 ]; then
    pass "R18c-bad-format-rejected"
else
    fail "R18c-bad-format-rejected" "exit 1" "exit=$bad"
fi

# ---- R18d: json,html 组合两个都产出 ----
rm -f "$TMP"/*.html "$TMP"/*.json
PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    FAKE_USERS=u1 FAKE_DBS=d1 bash "$TMP/sql_check.sh" all --format json,html >/dev/null 2>&1
hn=$(ls -t "$TMP"/*.html 2>/dev/null | wc -l); jn=$(ls -t "$TMP"/*.json 2>/dev/null | wc -l)
if [ "$hn" -ge 1 ] && [ "$jn" -ge 1 ]; then
    pass "R18d-json-html-combo"
else
    fail "R18d-json-html-combo" "html>=1 且 json>=1" "html=$hn json=$jn"
fi

# ---- R19: all 模式必须产 JSON（v2.1.0 新增；此前只有 total/user 有）----
rm -f "$TMP"/*.json
PATH="$BIN:$PATH" FAKE_SQL_LOG="$LOGD/sql.log" FAKE_MYSQL_HITS=rules \
    FAKE_USERS=u1,u2 FAKE_DBS=d1,d2 bash "$TMP/sql_check.sh" all --format json >/dev/null 2>&1
jf=$(ls -t "$TMP"/*.json 2>/dev/null | head -1)
if [ -z "$jf" ] || [ ! -f "$jf" ]; then
    fail "R19-all-json-generated" "all 产出 JSON" "<未找到>"
else
    chk=$(python3 - "$jf" <<'PYEOF'
import json,sys
try:
    d=json.load(open(sys.argv[1]))
except Exception as e:
    print("parse-fail:%s" % e); raise SystemExit
errs=[]
if d.get("mode") != "all": errs.append("mode=%r" % d.get("mode"))
for k in ("by_user","by_database"):
    v=d.get(k)
    if not isinstance(v,list): errs.append("%s 非数组" % k)
    elif not v: errs.append("%s 为空" % k)
    else:
        for e in v:
            if not isinstance(e,dict) or "name" not in e or "score" not in e:
                errs.append("%s 元素缺字段" % k); break
print("OK" if not errs else ";".join(errs))
PYEOF
)
    if [ "$chk" = "OK" ]; then
        pass "R19-all-json-shape"
    else
        fail "R19-all-json-shape" "OK" "$chk"
    fi
fi

echo "---"
[ $FAIL -eq 0 ] && { echo "=== 全部通过 ==="; exit 0; }
echo "=== 有失败 ==="; exit 1
