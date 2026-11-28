-- ============================================================================
-- sql_check v2.0 · A 级真实环境夹具（建库 / 建表 / 建用户 / 建序列）
-- ============================================================================
-- 设计原则（对应 sqlcheck-v2.0-testplan.md §2.1）：
--   * 每条【对象规范】规则单独一个 schema，只命中它自己，其余规则命中数 = 0。
--   * 每张"应当干净"的表都满足：名字<=30、列数<=80、有非自增主键、无 NULL 唯一索引、
--     表与列都是 utf8mb4_bin、数据类型在白名单内、索引数<5、无复合>5列、无重复索引。
--   * 预期命中数**写死在 run_e2e.sh 的常量里**，绝不从输出反推（防自我一致）。
--
-- ★ 关键计数语义（读 rules.list 的 SQL 得到，见 EXPECTED.md 逐条推导）：
--   - 规则01 名字>30：按 (schema,table,column) 去重计数 → 命中数 = 长名表/列的"列数"
--   - 规则05 字符集：只统计【字符型列】(b.character_set_name NOT NULL) → bigint 列不计
--   - 规则06 数据类型：按列计，NOT IN 白名单的列数
--   ============================================================================

-- ---------------------------------------------------------------------------
-- 两个专用账号（关键设计）：
--   sqlcheck_e2e      —— 只用于执行"劣质 SQL 流量"（A2.poor.R1 / A8 时间窗口）
--   sqlcheck_e2e_obj  —— 【从不执行任何查询】，仅作为对象扫描的 user 参数
-- 原因：user 模式会同时对 user 跑 poor_sql、对 db 跑 object。若用跑过流量的账号做
-- 对象精确断言，poor 规则的分数会串进总分，破坏 A4 退出码与 A2 精确命中。
-- 用"零流量账号"扫描，poor 段恒 0，对象分数才干净可断言。
-- ---------------------------------------------------------------------------
DROP USER IF EXISTS 'sqlcheck_e2e'@'%';
CREATE USER 'sqlcheck_e2e'@'%' IDENTIFIED BY 'E2e_pw_9x!2';
DROP USER IF EXISTS 'sqlcheck_e2e_obj'@'%';
CREATE USER 'sqlcheck_e2e_obj'@'%' IDENTIFIED BY 'Obj_pw_9x!2';

-- 流量库（sqlcheck_e2e 在此执行 4050 字节 SELECT，触发规则1）
DROP DATABASE IF EXISTS sqlcheck_e2e_run;
CREATE DATABASE sqlcheck_e2e_run DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_run.pad (
    id bigint NOT NULL,
    pad char(64) DEFAULT NULL,
    PRIMARY KEY (id)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
GRANT ALL PRIVILEGES ON sqlcheck_e2e_run.* TO 'sqlcheck_e2e'@'%';

-- ---------------------------------------------------------------------------
-- A3 干净库：空库，扫描后对象总分必须为 0（无假阳性）
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_clean;
CREATE DATABASE sqlcheck_e2e_clean DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R01 表/字段名超 30 字符 → 期望 命中1
-- 一张 34 字符表名（t_name_is_longer_than_thirty_chars）、仅 1 列（id，非自增主键）
-- → distinct(schema,table,column)=1
-- 其余规则：id bigint 有非自增 PRI、utf8mb4_bin、bigint 在白名单 → 全 0
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r1;
CREATE DATABASE sqlcheck_e2e_r1 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r1.t_name_is_longer_than_thirty_chars (
    id bigint NOT NULL,
    PRIMARY KEY (id)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R02 字段数超 80 → 期望 命中1（1 张 81 列表）
-- id + c01..c80 = 81 列，全部 int，id 为主键，utf8mb4_bin
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r2;
CREATE DATABASE sqlcheck_e2e_r2 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r2.t_many_cols (
    id  bigint NOT NULL,
    c01 int, c02 int, c03 int, c04 int, c05 int, c06 int, c07 int, c08 int, c09 int, c10 int,
    c11 int, c12 int, c13 int, c14 int, c15 int, c16 int, c17 int, c18 int, c19 int, c20 int,
    c21 int, c22 int, c23 int, c24 int, c25 int, c26 int, c27 int, c28 int, c29 int, c30 int,
    c31 int, c32 int, c33 int, c34 int, c35 int, c36 int, c37 int, c38 int, c39 int, c40 int,
    c41 int, c42 int, c43 int, c44 int, c45 int, c46 int, c47 int, c48 int, c49 int, c50 int,
    c51 int, c52 int, c53 int, c54 int, c55 int, c56 int, c57 int, c58 int, c59 int, c60 int,
    c61 int, c62 int, c63 int, c64 int, c65 int, c66 int, c67 int, c68 int, c69 int, c70 int,
    c71 int, c72 int, c73 int, c74 int, c75 int, c76 int, c77 int, c78 int, c79 int, c80 int,
    PRIMARY KEY (id)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R03 无主键 / 主键自增 → 期望 命中2（两张表各 1）
--   t_nopk  ：无主键
--   t_autoinc：id auto_increment 主键（EXTRA=auto_increment 被排除在"合格"子查询外）
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r3;
CREATE DATABASE sqlcheck_e2e_r3 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r3.t_nopk (
    id bigint NOT NULL
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r3.t_autoinc (
    id bigint NOT NULL AUTO_INCREMENT,
    PRIMARY KEY (id)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R04 唯一索引列可为 NULL → 期望 命中1
-- 唯一键 u1(col_null)，col_null 可空；distinct(schema,table,key,seq,col)=1
-- 主键 id 非自增 → R03 不命中；utf8mb4_bin → R05 不命中
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r4;
CREATE DATABASE sqlcheck_e2e_r4 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r4.t_uniq_null (
    id       bigint NOT NULL,
    col_null varchar(64) DEFAULT NULL,
    PRIMARY KEY (id),
    UNIQUE KEY u1 (col_null)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R05 字符集/排序规则非 utf8mb4_bin → 期望 命中1
-- 整表 latin1，只有 1 个【字符型】列 name（varchar）；id 是 bigint，charset 为 NULL 被排除
-- → 规则05 只计到 name 这 1 个字符列
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r5;
CREATE DATABASE sqlcheck_e2e_r5 DEFAULT CHARSET=latin1;
CREATE TABLE sqlcheck_e2e_r5.t_latin1 (
    id   bigint NOT NULL,
    name varchar(32) DEFAULT NULL,
    PRIMARY KEY (id)
) DEFAULT CHARSET=latin1;

-- ---------------------------------------------------------------------------
-- R06 不规范数据类型 → 期望 命中3（char / text / float 各 1 列不在白名单）
-- 白名单 = varchar,int,decimal,date,datetime,bigint
-- 表 utf8mb4_bin，使 char/text 的列字符集为 utf8mb4_bin → 不触发 R05
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r6;
CREATE DATABASE sqlcheck_e2e_r6 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r6.t_bad_types (
    id    bigint NOT NULL,
    c_chr char(1)       DEFAULT NULL,
    c_txt text,
    c_flt float         DEFAULT NULL,
    PRIMARY KEY (id)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R07 单表索引数 >= 5 → 期望 命中1
-- 主键 + k1..k5 = 6 个 key_name（>=5 命中），各列独立的单列索引 → 无重复(R09)、无复合(R08)
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r7;
CREATE DATABASE sqlcheck_e2e_r7 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r7.t_many_idx (
    id bigint NOT NULL,
    c1 int, c2 int, c3 int, c4 int, c5 int,
    PRIMARY KEY (id),
    KEY k1 (c1), KEY k2 (c2), KEY k3 (c3), KEY k4 (c4), KEY k5 (c5)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R08 复合索引列数 > 5 → 期望 命中1（key k 有 6 列 > 5）
-- 仅 2 个 key（PRIMARY + k）< 5 → R07 不命中；k 唯一 → R09 不命中
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r8;
CREATE DATABASE sqlcheck_e2e_r8 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r8.t_wide_idx (
    id bigint NOT NULL,
    a int, b int, c int, d int, e int, f int,
    PRIMARY KEY (id),
    KEY k (a, b, c, d, e, f)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R09 重复索引 → 期望 命中1（key a(x) 与 key b(x) 列序列相同）
-- key 数 = PRIMARY + a + b = 3 < 5 → R07 不命中；各 1 列 → R08 不命中
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r9;
CREATE DATABASE sqlcheck_e2e_r9 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE TABLE sqlcheck_e2e_r9.t_dup_idx (
    id bigint NOT NULL,
    x  int,
    PRIMARY KEY (id),
    KEY a (x),
    KEY b (x)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;

-- ---------------------------------------------------------------------------
-- R10 使用序列 → 期望 命中1
-- 空表库 + 一个 sequence；sequences 视图按 sequence_schema 过滤
-- ---------------------------------------------------------------------------
DROP DATABASE IF EXISTS sqlcheck_e2e_r10;
CREATE DATABASE sqlcheck_e2e_r10 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_bin;
CREATE SEQUENCE sqlcheck_e2e_r10.seq1 START WITH 1;

-- ---------------------------------------------------------------------------
-- mirror（镜像/复验用，可选）：不改任何断言的第二套精确违例
-- 用途：gw 若要独立复跑，可只建 mirror 库，避免和首跑共用同一批 schema。
-- 这里保持与 r1..r10 完全同构，命名前缀 mirror_，预期值相同（见 run_e2e.sh --suite mirror）。
-- ---------------------------------------------------------------------------
