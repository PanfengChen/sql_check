#!/bin/bash
# 清理 A 级夹具：drop 所有 sqlcheck_e2e* 库与两个账号。
# 用法：bash cleanup.sh <sql_check.sh 所在目录>
# 读 <pkg>/env_vars 取连接信息。
set -uo pipefail
PKG="${1:?用法: cleanup.sh <sql_check.sh 所在目录>}"
ENVF="$PKG/env_vars"
[ -f "$ENVF" ] || { echo "CLEANUP: 缺 $ENVF"; exit 1; }
# shellcheck disable=SC1090
source "$ENVF"

MQ(){ mysql -h "$HOST" -P "$PORT" -u "$USER" --password="$PASSWORD" -N -e "$1" 2>/dev/null; }

# 枚举所有 sqlcheck_e2e 前缀库（含 r1..r10 / clean / run），逐个 drop
dbs=$(MQ "select schema_name from information_schema.schemata where schema_name like 'sqlcheck\\_e2e%'")
for db in $dbs; do
    MQ "drop database if exists \`$db\`" >/dev/null 2>&1 || true
done
MQ "drop user if exists 'sqlcheck_e2e'@'%'" >/dev/null 2>&1 || true
MQ "drop user if exists 'sqlcheck_e2e_obj'@'%'" >/dev/null 2>&1 || true
# 清理本包运行时产出的明细日志/JSON，避免残留污染仓库
( cd "$PKG" && rm -f *_detail_log_*.log *_detail_log_*.json 2>/dev/null ) || true
echo "CLEANUP done: dbs=$dbs"
