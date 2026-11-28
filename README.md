# SQL Check — TiDB SQL 质量巡检工具

> Bash + `mysql` 客户端 · 单脚本 · 开箱即用

对 TiDB 集群做一次 SQL 质量体检：扫描历史执行统计与表结构，按规则逐条扣分，
输出**劣质 SQL** 与 **对象规范** 两类问题的明细和总分。

用于回答一个问题：**这个应用的库，能不能合并到共享集群里跑。**

> 工具只给出**扣分与档位**（通过 / 警告 / 严重），不替你下「能不能合并」的结论——
> 阈值和使用方口径需要结合自身标准判断。

---

## 工作原理

全部逻辑是一个 Bash 脚本 + `mysql` 客户端，直接查询 TiDB 的 `information_schema`，
不采集指标、不装 agent、不写目标库。

| 数据来源 | 用途 |
|---|---|
| `information_schema.cluster_statements_summary`（含 `_history`） | 近期 SQL 的执行统计（耗时、扫描行数、内存、执行计划） |
| `information_schema.cluster_slow_query` | 慢查询明细 |
| `information_schema.columns` / `tables` / `tidb_indexes` / `sequences` | 对象结构与索引规范 |

每条规则是一条 SQL，返回**命中数量**；得分 = 命中数 × 权重。分数越高问题越多。

---

## 环境要求

| 依赖 | 说明 |
|---|---|
| `bash` ≥ 4.3 | 用了 `local -n`（nameref） |
| `mysql` 客户端 | Oracle MySQL 8.x 或 MariaDB 10.x 均可 |
| `bc` | 分数计算（`apt install bc` / `yum install bc`） |

**只支持 TiDB**：规则依赖 `cluster_statements_summary`、`tidb_indexes` 等 TiDB 特有表，
MySQL 上无法运行。

---

## 快速开始

### 1. 准备

```bash
git clone https://github.com/PanfengChen/sql_check.git
cd sql_check

# 或从发布包解压
# mkdir -p /opt/sql_check && tar xzf sqlcheck-v2.0.tar.gz -C /opt/sql_check --strip-components=1
```

### 2. 配置连接

```bash
cp env_vars.template env_vars
vi env_vars          # 填写 HOST / PORT / USER / PASSWORD
```

`env_vars` 已在 `.gitignore` 中，不会被提交。

> **凭据只来自 `env_vars`。** 脚本用 `--password="$PASSWORD"` 连接，
> 会**强制覆盖** `~/.my.cnf` 里的 `[client] password`——这是有意设计（否则空密码时
> 会静默用 cnf 的凭据连错实例）。代价是密码在 `ps` 可见：共享主机上跑 cron 时请注意。

### 3. 自检（不连库）

```bash
bash run_regress.sh "$PWD"                     # 期望 80/80 PASS
bash sql_check.sh total --dry-run | head -40   # 只看 SQL 拼接，不执行
```

### 4. 运行

```bash
# 全集群：所有用户 + 所有库一次性检查（默认）
bash sql_check.sh total

# 逐用户、逐库轮询（适合用户/库很多、total 拼接会超长的情况）
bash sql_check.sh all

# 指定用户 × 指定库（复用/独立部署场景）
bash sql_check.sh user "'rq1'" "'db1','db2'"
```

`user` 模式参数格式：**每项用单引号，整体用双引号，逗号分隔**。

脚本通过自身所在目录定位 `env_vars`，可在任意目录调用。

### 5. 常用选项

| 选项 | 作用 |
|---|---|
| `--dry-run` | 只打印将要执行的 SQL，不连库 |
| `--format FORMAT` | 额外输出报告：`json` / `html` / `json,html`（可组合） |
| `--summary-only` | HTML 只输出汇总，不嵌逐项明细（明细仍完整写进 `.log`） |
| `--skip LIST` | 跳过检查项，逗号分隔，支持区间：`3` / `3,7` / `3,5-7` |
| `--legacy-exit-code` | `all` 模式恢复 v1.6 行为：退出码恒为 0 |
| `--help`, `-h` | 显示帮助 |

> **`--skip` 序号按各检查类内部从 1 计**，与输出里的「检查项-NN」一致。
> 劣质SQL 与 对象规范各自从 1 开始，所以 `--skip 1` 会同时跳过两类的第 1 项（共 2 项），
> `--skip 10` 只影响对象规范。

### 6. 查看结果

终端彩色输出，同时写入 `*_detail_log_<时间戳>.log`：

```
=========================================================================== 劣质SQL检查 ===========================================================================
用户：'query','rg1','root','sqlcheck','user1','usr1'
检查项-01：单条SQL长度大于4000字节                        分值系数：2.00   检查结果：1   得分: -2.00
检查项-02：SQL单次处理表Keys超过10000000                  分值系数：1.00   检查结果：0   得分: -0.00
...
劣质SQL总分：-2.0

=========================================================================== 对象规范检查 ===========================================================================
数据库列表：'br','db1','sgme_czfs'
检查项-03：表必须有主键且非auto_increment自增列            分值系数：1.00   检查结果：7   得分: -7.00
对象规范检查总分：-13.0
```

命中的规则会在日志中附上明细表格（具体是哪些 SQL、哪些表）。

### 7. 退出码

| 码 | 含义 |
|---|---|
| `0` | 通过（无扣分） |
| `1` | 警告（扣分 ≤ 2.0，**或**有规则执行失败） |
| `2` | 严重（扣分 > 2.0），或缺少 `mysql` / `bc` 客户端 |

「有规则执行失败」时最低返回 `1`，绝不返回 `0`——否则「没查出来」会被当成「没问题」。

> **`all` 模式的退出码**：v2.0 起默认随分数变化（与 `total` 一致）。
> 若你的 cron/CI 依赖旧行为（恒 0），加 `--legacy-exit-code`。

---

## 检查规则

规则定义在 `rules.list`，格式为 `权重|规则名|SQL`，用 `|[组名]` 分行分组。

### 劣质 SQL 检查（5 条，带权重）

从历史执行统计里捞有问题的 SQL：

| 权重 | 规则 | 阈值变量 |
|---|---|---|
| 2.0 | 单条 SQL 超过 N 字节 | `sql_text_length`（默认 4000） |
| 1.0 | 单次处理 Keys 或内存用量超限 | `process_keys`（1000 万）/ `mem_size`（1 GB） |
| 0.3 | 多表笛卡尔积且耗时超阈值 | `cartesian_query_elapsed`（300 ms） |
| 0.2 | 关联超过 3 张表且耗时超阈值 | `query_elapsed`（300 ms） |
| 0.1 | 全表扫描 / 全索引扫描且扫描行数超阈值 | `scan_process_keys`（2 万） |

### 对象规范检查（10 条，权重均为 1.0）

直接查表结构和索引：

| 规则 | 阈值变量 |
|---|---|
| 表名或字段名过长 | `name_length`（30） |
| 单表字段数量过多 | `column_count`（80） |
| 表没有主键，或主键是 `auto_increment` 自增列 | — |
| 唯一索引的列允许为 NULL | — |
| 表或字段字符集 / 排序规则不是 `utf8mb4_bin` | — |
| 使用了白名单以外的数据类型 | `standard_data_type` |
| 单表索引数量过多 | `idx_cnt`（5） |
| 复合索引列数过多 | `idx_column_cnt`（5） |
| 存在重复索引 | — |
| 使用了 sequence | — |

### 自定义规则

在 `rules.list` 里按同样格式加一行即可，无需改脚本：

```
1|规则名|SELECT count(*) FROM ... WHERE ...;
```

SQL 中可使用 `env_vars` 里的变量（`${db_list}`、`${user_list}` 及各阈值变量），
脚本执行前会用安全字符串替换展开（不是 `eval`）。劣质 SQL 类规则应使用
`count(distinct digest)`，对象规范类使用 `count(*)`——脚本靠这个区别生成明细查询。

---

## 配置项说明（env_vars）

**连接**

| 变量 | 说明 |
|---|---|
| `HOST` / `PORT` | TiDB 地址 |
| `USER` / `PASSWORD` | 巡检账号（需要读 `information_schema` 与 `mysql.user`） |
| `INPUT_FILE` | 规则文件，默认 `rules.list` |

**扫描范围**

| 变量 | 说明 |
|---|---|
| `begin_time` | 统计起点，可写 `"now() - interval 2 day"` 或 `"'2025-11-10 00:00:00'"` |
| `end_time` | 统计终点，默认 `"now()"` |
| `sql_exclude_keywords` | 额外排除关键字，小写，形如 `"|ninedata|aaaaaaa"` |
| `system_db_exclude` | 系统库排除列表，默认已含 `INFORMATION_SCHEMA`/`METRICS_SCHEMA` 等 |

**阈值**：见上方规则表。测试环境数据量比生产小几个数量级时，可适当下调
`process_keys` / `mem_size` / `scan_process_keys`，否则测试环境永远扫不出问题。

---

## 关于分数

工具输出的是**各分组总分**（文本显示为负号 + 扣分幅值）。分值越高代表问题越多。

> 符号约定：文本总分显示为 `-18.0`，JSON 的 `scores.*` 为**正数幅值** `18.0`。

**危险线阈值不在本工具内**。是否超线、能否合并到共享集群、
是否需要申请独立部署，属于使用方的评估口径，需结合自身标准判断。
`docs/original-notes.txt` 里记录了原始的口径说明，可作为参考。

---

## 已知限制

- **劣质SQL 规则 2–5 尚未在真库端到端验证**（keys / 笛卡尔积 / 3 表关联 / 全表扫描）。
  v2.0.1 在真实 TiDB v8.5.7 上用夹具逐条验证了对象规范 10 条 + 劣质SQL 规则 1 + 时间窗口；
  规则 2–5 需要造千万行或调整全局阈值才能稳定复现，本轮未覆盖。
  **「这几条没报出问题」不等于「没问题」**——它们与规则 1 同一批写法，不能假定没有同类缺陷。
- **`total` 模式的 `group_concat` 截断**：用户数很多（约 30 个 32 字符名以上）时，
  拼出的用户/库列表会被 `group_concat_max_len`（默认 1024）截断。最坏情况下截断点
  恰在引号后，SQL 语法合法但**静默漏查**部分用户。用户量大的环境请改用 `all` 模式。
- **统计窗口内的 SQL 才会被检查**。`begin_time` ~ `end_time` 之外的执行不会出现在结果里，
  低频业务建议放宽窗口。
- **`--password=` 让密码在 `ps` 可见**（见上文取舍说明）。
- **`@eaDir/` 是 Synology NAS 的元数据目录**，已从仓库排除。

---

## 目录结构

```
sql_check/
├── README.md                    # 本文档
├── sql_check.sh                 # 主脚本（total / all / user 三模式）
├── rules.list                   # 规则定义：权重|规则名|SQL（15 条）
├── env_vars.template            # 配置模板（复制为 env_vars 后修改）
├── run_regress.sh               # 回归套件（80 项，打桩 mysql）
├── check_order.sh               # 检查项顺序断言工具
├── smoke_test.sh                # 冒烟测试
├── TEST_MATRIX.md               # 回归用例说明
└── docs/
    └── original-notes.txt       # 原始说明文档（含阈值口径背景）
```

---

## 变更记录

### v2.1.1（HTML 明细内嵌 + 结论措辞）

- **明细默认嵌进 HTML**：命中项下方折叠显示明细表（`<details>`），不用翻日志。
  明细多行文本用 `<pre>` 原样保留列对齐。
- **新增 `--summary-only`**：只放汇总，明细仍完整写进 `.log`。用于分享给不需要细节的人。
- **结论区措辞简化**：`通过` / `警告` / `严重` / `结论不完整`。原先那句
  「不建议合入共享集群」太长，且越权——是否合并是使用方的判断，工具不该替他们下结论。
- 回归 75 → **80 项**，新增 R18e/f/g（默认为有明细、开关后无明细、明细必须完整多行）。

### v2.1.0（HTML 报告 + all 模式 JSON）

- 新增 `--format html`：单文件、无 JS、无外链，含三档结论区与逐项表
- 补上 **all 模式的 JSON**（此前唯一不产 JSON 的模式），形状为 `by_user` / `by_database`
- `--format json,html` 可组合
- 回归 67 → 75

### v2.0.2（`schema_name IS NULL` 假阴性）

真库实测确认：TiDB 的 `cluster_statements_summary(_history)` 中 **`schema_name` 确实会为 NULL**
（测试实例上 619 行 history 里有 606 行是 NULL），典型来源是**不带默认库名连接**发出的语句：

- `mysql -e "..."` 不带库名、运维脚本
- 跨库 DDL（`create table` / `create user` / `grant`）
- `select @@var` / `show databases` / `select 1` 等无表语句

规则 1–5 的 10 处 `lower(schema_name) NOT IN (...)` 与之求值成 NULL，`WHERE NULL` 为假 →
**这些语句整条被丢弃**，于是带长 SQL 的运维脚本/动态拼接语句可能永远查不出来。

修法同 v2.0.1 的 `table_names`：`(schema_name IS NULL OR lower(schema_name) NOT IN (...))`，共 10 处。

> 影响面比 `table_names` 窄：应用连接池几乎都带默认库（`schema_name` 非 NULL），
> 主要是运维路径。但这是**静默丢弃**，不修就没有任何提示。

### v2.0.1（真实环境测试发现的两处规则缺陷）

在 TiDB v8.5.7 上用夹具逐条验证 v2.0 时发现，两处**规则 SQL 层面的假阳性/假阴性**
（v1.6 就存在，不是 v2.0 引入——v1.6 上实测同样复现）：

> **验证结论（2026-11-28，真库 E2E，27 PASS / 0 FAIL）**：
> 对象规范 10 条精确命中、干净库零假阳性、退出码三档、JSON、`--skip`、只读性、
> 劣质SQL 规则 1、时间窗口生效（含排除窗口判别）全部通过。
> 未覆盖：劣质SQL 规则 2–5（见「已知限制」）。

- **规则 03「表必须有主键」把 SEQUENCE / VIEW 误判为无主键表**。
  `information_schema.tables` 里 sequence 与 view 没有 `columns` 行，使
  `(schema,table) NOT IN (有 PRI 的表)` 恒真 → 每个 sequence 被多扣 1 分。
  修法：加 `AND table_type='BASE TABLE'`（同时排除 VIEW）。
- **规则 01「单条SQL长度>4000」对 `table_names IS NULL` 的 SQL 假阴性**。
  `lower(NULL) NOT REGEXP '...'` 求值为 NULL，`WHERE NULL` 等价 false →
  纯字面量 SELECT、`SET`/`SHOW`/`CALL` 等无表名语句被静默丢弃。
  修法：`AND (table_names IS NULL OR lower(table_names) NOT REGEXP '...')`
  （SUMMARY 与 SUMMARY_HISTORY 两段各一处）。

其余规则已逐条排查：规则 05/07 从 `tables` 取数但被自身条件过滤，不受 sequence 影响；
01/02/04/08/09 只读 `columns`/`tidb_indexes`，无 impact。

### v2.0（相对 v1.6）

- 三个入口脚本合并为单脚本 `sql_check.sh`，模式由第一个参数决定（`total` / `all` / `user`），
  消除三份脚本约 70% 的重复。
- 修复 all 模式崩溃（`set -u` 下未赋值变量）、管道子 shell 变量丢失、`$?` 检测错位。
- 用安全字符串替换替代 `eval`，消除命令注入风险。
- 连接改用 `--password=`：修复空密码时 `-p` 退化为裸 `-p` 吞掉 stdin、导致整库静默漏检。
- 规则执行失败不再被记 0 分，而是计入 `failed_rules` 并让退出码至少为 1。
- 新增 `--dry-run`、`--format json`、`--skip`、`--legacy-exit-code`、`--help`。
- `all` 模式退出码默认随分数变化（旧行为可用 `--legacy-exit-code` 恢复）。
- 新增 66 项回归套件（打桩 mysql，断言实际下发的 SQL），并扩展至 67 项以覆盖退出码。

---

## 相关项目

- [tidb_check_sql](https://github.com/PanfengChen/tidb_check_sql) — Go 版，
  面向**上线前**：解析 MyBatis Mapper XML，在 TiDB 上跑 `EXPLAIN` 检查语法兼容性。

两者互补：本工具看**线上已经在跑的 SQL 有多差**，Go 版看**还没上线的 SQL 能不能跑**。
