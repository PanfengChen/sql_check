# sql_check v2.0 · A 级真实环境 E2E 套件

被测：**v2.0.2 `723ede2`**（规则03 SEQUENCE + 规则01 `table_names` + 规则1–5 `schema_name` 三处 NULL 修复）。
对应方案：`sqlcheck-v2.0-testplan.md` v1.1。

## 为什么入库

这套脚本此前游离在仓库外（gw 的本地未跟踪副本）。出现过一次真实风险：
`git checkout <新版本>` 后跑本地旧 `e2e/`，**新增的子用例根本不存在，但 `FAIL=0` 看起来像全过**——
典型假绿。测试脚本必须与代码同版本管理，否则「测试通过」这句话没有意义。

## 文件

| 文件 | 作用 |
|---|---|
| `fixtures.sql` | 建两个专用账号 + 11 个对象夹具库（每库只命中它自己那条规则）+ 1 个干净库 + 1 个流量库 |
| `run_e2e.sh` | 逐条断言，输出 `PASS[ID] 期望=X 实际=Y` / `FAIL[...]` / `SKIP[ID] 原因`；`trap EXIT` 恢复 refresh_interval 并清理 |
| `cleanup.sh` | drop 所有 `sqlcheck_e2e*` 库与两个账号，清运行时日志 |

## 关键设计（为什么这样写）

1. **双账号隔离**：`run_e2e.sh` 的 `user` 模式会**同时对 user 跑劣质SQL、对 db 跑对象规范**。
   - `sqlcheck_e2e_obj`：**从不执行任何查询** → poor 段恒 0 → 对象分数干净，A2/A3/A4 可精确断言。
   - `sqlcheck_e2e`：只用来执行 4050 字节劣质 SQL（A2.poor.R1 / 时间窗口）。
   若用同一账号做对象精确断言，poor 分数会串进总分，A4 退出码必错。

2. **每库独占一条规则**：`sqlcheck_e2e_r1..r10` 各只命中对应对象规则，其余 0；
   脚本对每个库还交叉断言"其它对象规则必须为 0"，证明没有串扰。

3. **4050 字节夹具自检**：`max_sql_length=4096` 是存储截断上限、规则阈值 `>4000`，
   中间 4001–4096 是有效窗口。脚本构造精确 4050B 的 SELECT（长**字符串字面量**，
   不是注释——TiDB 可能从 `query_sample_text` 剥注释），并断言 `4001<=LEN<=4096`，
   自检失败则标 FAIL（夹具不可信），不假绿。

4. **时序 trap**：`ORIG=$(select @@global.tidb_stmt_summary_refresh_interval)` 现读，
   `trap EXIT` 恢复并打印 `RESTORED=<原值>`（gw 环境为 1800），失败路径也恢复。

5. **SKIP 不假绿**：劣质SQL 规则 2–5（keys/cartesian/join/fullscan）依赖 statements_summary/
   slow_query 时序与阈值下调，单脚本安全范围内无法稳定复现 → SKIP 并写明风险；
   A8 时间窗口只作用于 poor 规则、poor 2–5 未复现 → SKIP 写明原因；
   v1.6 `01511a2` 无 `sql_check.sh` 接口 → 判别力自证标 SKIP，建议 gw 另用 v1.6
   `run-sql-check-user.sh` 跑同批对象夹具对照。

## 用法（gw_loop_助手）

```bash
# 1. 把 e2e/ 放进已部署的包目录（~/sql_check/.src/e2e/）
# 2. 一条命令：初始化夹具 + 跑断言 + 自动清理 + 恢复参数
bash e2e/run_e2e.sh . --init
#    保留夹具供复验：
bash e2e/run_e2e.sh . --init --keep
```

env_vars 里 `USER` 需建库/建用户权限（root 即可）。脚本末行会打印
`RESTORED=1800`、`ENV_RESTORED=1`（若 A8 改过 env_vars）与 `CLEANED=1`，连同全部
`PASS/FAIL/SKIP` 原始输出回贴即可。

## 断言与 SKIP 一览（v2.0.1）

| 断言 | 判据 |
|---|---|
| A1 | `total --format json` 的 `failed_rules=[]` |
| A2.1–A2.10 | 每库独占一条对象规则，命中数=常量，且交叉断言其它项=0 |
| A2.poor.R1 | 4050B 字面量真执行，等 35s，规则1 命中≥1 |
| A3 | 干净库对象总分=0 |
| A4 | 退出码 0/1/2 三档 |
| A5 | JSON 合法 + 字段类型 + detail_log 存在 |
| A6 | `--skip 1` 就地「已跳过」且分数归 0 |
| A7 | 只读（表清单/行数不变） |
| **A8** | **判别性两条一起**：①默认窗口规则1≥1（复用 R1）+ ②`T_EXEC+60s..+120s` 排除窗口规则1=0；只断言②=0 无效 |
| SKIP A2.poor.R2-5 | keys/cartesian/join/fullscan 依赖时序+阈值下调，单脚本安全范围外，列风险 |
| SKIP v1.6 对照 | v1.6 无 `sql_check.sh` 接口；gw 另用 `run-sql-check-user.sh` 跑同批对象夹具做判别力对照 |

> A8 ② 用 **future 窗口** `[T_EXEC+60s, T_EXEC+120s]`：完全晚于执行时刻。若窗口过滤失效，
> 该 future 窗口仍会读到那条 4050B 记录 → ②>0；窗口生效则 ②=0。①≥1 保证"规则真能命中"，
> ②=0 保证"窗口真能排除"，两条一起才有判别力。

## 本地已做的验证（无真库）

- `bash -n` 语法检查通过。
- **夹具常量自检**：表名 34 字符（>30 ✓）、4050 字节 SQL（4001–4096 ✓）。*首版曾写成 29 字符表名 + 4010B SQL，自检抓出并修正。*
- **解析器对真实输出验证**：用包内 `e2e_server.py` 假 MySQL 驱动真实 `sql_check.sh`，
  输出 `检查结果：N` / `对象规范检查总分：-X.X` 与 `obj_result`/`poor_result`/`obj_total_mag`
  三个解析器完全吻合。
- **section 隔离判别测试**：合成"poor 段与 object 段同项号、数字不同"的输出，
  证明解析器各取本段值（PASS），不会串段。

## 不能在本地做的（需 gw 真库）

A2 真库命中数、A1 15 规则可执行、A3/A4/A5/A6/A7、A2.poor.R1 实际命中——都需 TiDB。
本机无 TiDB，这些断言的真实结果以 gw 执行回贴为准。
