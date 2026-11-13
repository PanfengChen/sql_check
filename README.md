# SQL Check — TiDB SQL 质量巡检工具

> Bash + MySQL 客户端 · 开箱即用 · 无需部署

对 TiDB 集群做一次 SQL 质量体检：扫描历史执行统计与表结构，按规则逐条扣分，
输出**劣质 SQL** 与**对象规范**两类问题的明细和总分。

用于回答一个问题：**这个应用的库，能不能合并到共享集群里跑。**

---

## 工作原理

全部逻辑是 Bash 脚本 + `mysql` 客户端，直接查询 TiDB 的 `information_schema`，
不采集指标、不装 agent、不写目标库。

| 数据来源 | 用途 |
|---|---|
| `information_schema.cluster_statements_summary`（含 `_history`） | 近期 SQL 的执行统计（耗时、扫描行数、内存、执行计划） |
| `information_schema.cluster_slow_query` | 慢查询明细 |
| `information_schema.columns` / `tables` / `tidb_indexes` / `sequences` | 对象结构与索引规范 |

每条规则是一条 SQL，返回**命中数量**；得分 = 命中数 × 权重。分数越高问题越多。

---

## 快速开始

### 1. 准备环境

```bash
# 需要 mysql 客户端
mysql --version

# 下载本仓库
git clone https://github.com/PanfengChen/sql_check.git
cd sql_check
```

### 2. 配置连接

```bash
cp env_vars.example env_vars
vi env_vars          # 填写 HOST / PORT / USER / PASSWORD
```

`env_vars` 已在 `.gitignore` 中，不会被提交。

### 3. 运行

```bash
# 按用户 + 库扫描（复用集群部署场景）
bash run-sql-check-user.sh "'user1','user2'" "'db1','db2'"

# 整个集群扫描（自动取全部用户和库）
bash run-sql-check-total.sh

# 逐用户、逐库轮询扫描（自动化跑批）
bash run-sql-check-all.sh
```

> 脚本通过 `source $(pwd)/env_vars` 读取配置，**必须在 `env_vars` 所在目录执行**。

### 4. 查看结果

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

---

## 三个入口脚本

| 脚本 | 扫描范围 | 用户 / 库列表来源 |
|---|---|---|
| `run-sql-check-user.sh` | 指定用户 × 指定库 | 命令行参数 |
| `run-sql-check-total.sh` | 整个集群 | 自动：`mysql.user` + 全部业务 schema |
| `run-sql-check-all.sh` | 整个集群，逐个用户、逐个库轮询 | 自动：同上，循环执行 |

三者共用同一份 `env_vars` 和 `rules.list`，区别只在如何确定扫描范围。

`run-sql-check-user.sh` 参数格式需注意：**每项用单引号，整体用双引号，逗号分隔**。

```bash
bash run-sql-check-user.sh "'rq1'" "'db1','db2'"
```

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

SQL 中可使用 `env_vars` 里的变量（`$db_list`、`$user_list` 及各阈值变量），
脚本执行前会用 `eval` 展开。劣质 SQL 类规则应使用 `count(distinct digest)`，
对象规范类使用 `count(*)`——脚本靠这个区别生成明细查询。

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

**阈值**：见上方规则表。测试环境数据量比生产小几个数量级时，可适当下调
`process_keys` / `mem_size` / `scan_process_keys`，否则测试环境永远扫不出问题。

---

## 关于分数

工具输出的是**各分组总分**（负数累加）。分值越高代表问题越多。

需要注意：**危险线阈值不在本工具内**。是否超线、能否合并到共享集群、
是否需要申请独立部署，属于使用方的评估口径，需结合自身标准判断。
`docs/original-notes.txt` 里记录了原始的口径说明，可作为参考。

---

## 已知限制

- **只支持 TiDB**。规则依赖 `cluster_statements_summary`、`cluster_slow_query`、
  `tidb_indexes` 等 TiDB 特有表，MySQL 上无法运行。
- **统计窗口内的 SQL 才会被检查**。`begin_time` ~ `end_time` 之外的执行不会出现在结果里，
  低频业务建议放宽窗口。
- **规则 SQL 用 `eval` 展开变量**，`rules.list` 属于可信输入，不要从外部来源加载。
- **`@eaDir/` 是 Synology NAS 的元数据目录**，已从仓库排除。

---

## 目录结构

```
sql_check/
├── README.md                    # 本文档
├── env_vars.example             # 连接配置样例（复制为 env_vars 后修改）
├── rules.list                   # 规则定义：权重|规则名|SQL
├── run-sql-check-user.sh        # 指定用户 + 库
├── run-sql-check-total.sh       # 全集群
├── run-sql-check-all.sh         # 全集群轮询
└── docs/
    └── original-notes.txt       # 原始说明文档（含阈值口径背景）
```

---

## 相关项目

- [tidb_check_sql](https://github.com/PanfengChen/tidb_check_sql) — Go 版，
  面向**上线前**：解析 MyBatis Mapper XML，在 TiDB 上跑 `EXPLAIN` 检查语法兼容性。

两者互补：本工具看**线上已经在跑的 SQL 有多差**，Go 版看**还没上线的 SQL 能不能跑**。
