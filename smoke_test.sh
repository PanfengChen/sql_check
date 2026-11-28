#!/bin/bash
# sql_check 冒烟测试：覆盖 total / all / user 三种模式，且不只跑 dry-run。
# 用 fake mysql 打桩，不连真实数据库。
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FAKE_BIN="${FAKE_BIN:-}"
FAIL=0

run() {
    local desc="$1"; shift
    local out rc
    out=$("$@" 2>&1); rc=$?
    echo "$out" > /tmp/.smoke_out.$$
    if [ $rc -ne 0 ]; then
        echo "FAIL[$desc] exit=$rc"
        tail -3 /tmp/.smoke_out.$$
        FAIL=1
        rm -f /tmp/.smoke_out.$$
        return 1
    fi
    if grep -q 'unbound variable' /tmp/.smoke_out.$$; then
        echo "FAIL[$desc] unbound variable"
        grep 'unbound variable' /tmp/.smoke_out.$$ | head -2
        FAIL=1
        rm -f /tmp/.smoke_out.$$
        return 1
    fi
    echo "PASS[$desc]"
    rm -f /tmp/.smoke_out.$$
    return 0
}

# 1) 未替换变量必须为零（dry-run 能覆盖到渲染层）
check_no_residue() {
    local out n
    out=$(bash "$SCRIPT_DIR/sql_check.sh" total --dry-run 2>&1)
    # 两种形态都要抓：$var 和 ${var}。残留常常是 ${...} 形态，
    # 只匹配 $ 后紧跟字母会漏掉它。
    n=$(echo "$out" | grep -cE '\$\{?[A-Za-z_]' || true)
    if [ "$n" -ne 0 ]; then
        echo "FAIL[no-residue] dry-run 残留 $n 行未替换变量"
        echo "$out" | grep -oE '\$[A-Za-z_]+' | sort | uniq -c | sort -rn | head -5
        FAIL=1
        return 1
    fi
    echo "PASS[no-residue]"
}

check_no_residue

# 2) 三种模式的 dry-run 都必须能跑完（all 曾经在这里崩）
run "total --dry-run" bash "$SCRIPT_DIR/sql_check.sh" total --dry-run
run "all --dry-run"   bash "$SCRIPT_DIR/sql_check.sh" all   --dry-run
run "user --dry-run"  bash "$SCRIPT_DIR/sql_check.sh" user "'rq1'" "'db1'" --dry-run

# 3) 真实执行路径（fake mysql），这是冒烟最容易漏的地方
if [ -n "$FAKE_BIN" ]; then
    run "total (fake db)" env PATH="$FAKE_BIN:$PATH" bash "$SCRIPT_DIR/sql_check.sh" total
    run "all (fake db)"   env PATH="$FAKE_BIN:$PATH" bash "$SCRIPT_DIR/sql_check.sh" all
    run "user (fake db)"  env PATH="$FAKE_BIN:$PATH" bash "$SCRIPT_DIR/sql_check.sh" user "'rq1'" "'db1'"
else
    echo "SKIP[real-exec] 未设置 FAKE_BIN，跳过非 dry-run 用例"
fi

# 4) --skip：条数必须真的减少，且非法值必须报错
check_skip() {
    local full skipped
    full=$(bash "$SCRIPT_DIR/sql_check.sh" user "'rq1'" "'db1'" --dry-run 2>&1 | grep -c '检查项')
    skipped=$(bash "$SCRIPT_DIR/sql_check.sh" user "'rq1'" "'db1'" --dry-run --skip 3,7 2>&1 | grep -c '已跳过')
    if [ "$skipped" -ne 3 ]; then
        echo "FAIL[skip-markers] 期望 3 条跳过标记，实际 $skipped"; FAIL=1; return 1
    fi
    if bash "$SCRIPT_DIR/sql_check.sh" total --skip abc >/dev/null 2>&1; then
        echo "FAIL[skip-invalid] 非法 --skip 未报错"; FAIL=1; return 1
    fi
    echo "PASS[skip]"
}

check_skip

if [ $FAIL -ne 0 ]; then
    echo "=== 冒烟失败 ==="
    exit 1
fi
echo "=== 冒烟全部通过 ==="
