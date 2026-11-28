# R15c / R16 回归用例（planner 交付）

## 用途
补在 v6 的 `run_regress.sh` 上，堵两个 62 项用例全覆盖不到的坑。

## 用例

| ID | 断言 | 挡什么 |
|---|---|---|
| R15c | 长路径(220字符)`World-writable` warning + 真实 ERROR → ERROR 在、warning 不在 | 过滤只认一条 warning，长路径把 200 字符窗口吃光 |
| R16 | 非零分数时脚本跑完且产出 JSON，`scores.total != 0` | `printf "-%.1f"` 在 `set -e` 下崩溃（干净库不崩，查出错就崩） |
| R16b | 非零时文本总分行必须带负号 `总分：-[0-9]` | `printf "%.1f"` 这类「不崩但丢负号」的错误修复 |

## 桩新增两个模式
- `FAKE_MYSQL_WARN=worldwritable` + `FAKE_CNF_PATH=<长路径>`：模拟客户端第二条 warning
- `FAKE_MYSQL_HITS=rules`：让规则查询返回 1，产生**非零分数**（原桩恒返回 0，所以负分分支从未被执行）

## 双向验证结果（五变体矩阵）

| 变体 | R15c | R16 | R16b | 总计 |
|---|---|---|---|---|
| A 原版 v6（崩溃 + 旧 grep） | FAIL | FAIL | FAIL | 62P/3F |
| B 只修 `printf --`（旧 grep） | FAIL | PASS | PASS | 64P/1F |
| C 只修 grep（printf 仍崩） | PASS | FAIL | FAIL | 63P/2F |
| **D 两处都修（v7 目标）** | **PASS** | **PASS** | **PASS** | **65P/0F** |
| E 错误修法 `printf "%.1f"` + 新 grep | PASS | PASS | FAIL | 64P/1F |

D 全绿、E 仅 R16b 红——**R16b 是唯一能区分「正确修复」与「不崩但丢负号」的断言**。

## 用法
```bash
tar xzf r15c-r16.tar.gz -C <v7包目录>   # 覆盖 run_regress.sh
bash <v7包目录>/run_regress.sh <v7包目录>
```
期望 65 PASS / 0 FAIL（v6 原本 62 项 + 本包 3 项）。

## 注意
- 零分场景文本总分为 `0.0` 无负号（`sum_display` 的 `if score==0` 分支），R16b 正则 `总分：-[0-9]` 不会误匹配——已实测。
- R16b 只用非零运行($o)的输出，天然只挂在非零分支。
