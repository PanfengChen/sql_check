#!/bin/bash
# 检查项顺序断言
# rc: 0=有序 1=乱序 2=断言无法生效（提取不足 / 段标题未识别）
awk '
{
  # 先剥 ANSI 颜色码：跳过行的行首带 \033[...m，执行行不带，
  # 不剥会把二者分到不同分组，导致每段内部各自单调而整体漏判。
  gsub(/\033\[[0-9;]*m/, "")

  if (index($0, "劣质SQL检查")) seg="poor"
  else if (index($0, "对象规范检查")) seg="object"

  n=$0
  sub(/.*检查项-/,"",n)
  sub(/[：:].*/,"",n)
  if (n !~ /^[0-9]+$/) next
  if (seg == "") { unknown=1; next }

  prefix=$0; sub(/检查项-.*/,"",prefix); gsub(/[[:space:]]/,"",prefix)
  key=seg "|" prefix
  if (key != cur) { cur=key; prev=0 }
  if (prev != 0 && n+0 <= prev) bad=1
  prev=n+0; count++
}
END {
  if (unknown) { print "ERROR: 出现检查项但段标题无法识别，断言失效"; exit 2 }
  if (count < 2) { print "ERROR: 提取到的序号不足 2 个"; exit 2 }
  if (bad) { print "FAIL: 序号非单调"; exit 1 }
  print "OK: " count " 个序号，段内单调"; exit 0
}' "$1"
