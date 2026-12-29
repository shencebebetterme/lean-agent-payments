# 付款方没收到回执，扣款可能已经落盘

[English](settlement.md) · [运行与核验](../README.zh-CN.md) · [恢复记录](../examples/settlement-retry.json) · [故障记录](../examples/settlement-duplicate.json)

预算共 100 美分。付款方为订单 A 预留 29 美分，为 B 预留 45 美分。
**此时两笔订单都还没扣款**，第三笔 35 美分的订单已超出可用额度，被拒绝。
B 先完成。支付服务为 A 提交扣款后，进程在付款方写入回执前退出。
新进程重试 A 时，能否找到已有的扣款？

[采集程序](../scripts/capture_settlement.py)实际执行两种提交方式。正常版本将扣款和幂等索引
放入同一笔 SQLite 事务。故障版本把索引写入推迟到第二笔事务。
两个版本都在扣款提交后直接退出进程。故障版本重启时查不到索引，再次扣款。

## 重放两个数据库的记录

使用 `lean-toolchain` 固定的 Lean 4.35.0 及带 SQLite 的 Python 3.10+。
无需额外 SDK、凭证或网络连接。

```sh
lake build
out="$(mktemp -d)"
python3 -S scripts/verify_settlement.py examples/settlement-retry.json --write "$out/Retry.lean"
python3 -S scripts/verify_settlement.py examples/settlement-retry.json --verify "$out/Retry.lean"
python3 -S scripts/verify_settlement.py examples/settlement-pending.json --verify examples/proofs/settlement-pending.lean
python3 -S scripts/verify_settlement.py examples/settlement-duplicate.json --verify examples/proofs/settlement-duplicate.lean
```

| 记录 | 尝试次数 | 中途退出次数 | 已预留美分 | 已扣美分 | 已登记回执数 |
|---|---:|---:|---:|---:|---:|
| [已恢复](../examples/proofs/settlement-retry.lean) | 9 | 6 | 74 | 74 | 2 |
| [仍有在途订单](../examples/proofs/settlement-pending.lean) | 4 | 2 | 74 | 29 | 1 |
| [分开提交](../examples/proofs/settlement-duplicate.lean)，截至首次失败 | 7 | 5 | 74 | 103 | 1 |

最后一条命令会以 **1** 退出，指出下标 6 的 `duplicate_charge`。
故障证书同时证明了重复扣款和突破 100 美分的预算上限。
在途订单仍有预留额度时也能通过核验，需结合输出字段判断业务状态。

| 退出码 | `scripts/verify_settlement.py` 行为 |
|---|---|
| 0 | 每次观测均与模型相符，JSON 给出最后一次快照的汇总。 |
| 1 | 发现业务错误，JSON 给出首个失败下标及当时的实际计数。若指定证书参数，核验的是拒绝证明。 |
| 2 | 输入格式错误、证书不匹配（`certificate mismatch`）、工具或文件错误。写入证书时需要新路径。 |

不带参数时使用编译后的 Lean 检查器。`--write` 和 `--verify` 另以 `--trust=0`
运行 Lean 内核。核验器重新生成有类型的数据与证明，逐字节比较证书，
只编译自己在独立临时目录中写出的新副本。Lean 外部用 SHA-256 绑定 JSON 原始字节，
包括空白。文件可移到其他路径，追加一个换行也需签发新证书。
底层 `payments` 的 JSON 行接口保留原有约定，正常解析并得出判定时统一退出 0。

## 重新采集

仓库样例使用 CPython 3.13.2 及 SQLite 3.47.1。命令会新建输出目录，
从公开的[结账样例](../examples/checkout.json)读取策略和请求模板。
输出的每份 JSON 都包含独立复验所需的数据。

```sh
work="$(mktemp -d)"
python3 -S scripts/capture_settlement.py --out "$work/observed"
for run in retry pending duplicate; do
  cmp "examples/settlement-$run.json" "$work/observed/settlement-$run.json"
done
```

每次尝试都启动新 Python 进程。付款方和支付服务分别使用独立的磁盘数据库，
开启回滚日志及 `synchronous=FULL`。工作进程在指定边界调用 `os._exit`。
父进程等待子进程终止后，以新连接检查数据库完整性和外键，直接读取两边的表。
观测独立于工作进程拟写入的内容和 Lean 的预测值。采集结束后删除临时数据库。

| 下标 | 订单 | 退出码及最后一步 | 已预留 | 已扣款 | 已确认 |
|---:|---|---|---:|---:|---:|
| 0 | A | 70，预留提交前 | 0 | 0 | 0 |
| 1 | A | 71，预留提交后 | 29 | 0 | 0 |
| 2 | B | 72，支付服务扣款提交前 | 74 | 0 | 0 |
| 3 | C | 10，拒绝 | 74 | 0 | 0 |
| 4 | B | 0，完成交易 1 | 74 | 45 | 45 |
| 5 | A | 73，支付服务提交交易 2 后 | 74 | 74 | 45 |
| 6 | A | 74，付款方提交回执前 | 74 | 74 | 45 |
| 7 | A | 75，付款方提交回执后 | 74 | 74 | 74 |
| 8 | A | 0，复用本地回执 | 74 | 74 | 74 |

金额均为报价中的美分。故障版本在下标 0–5 的可见记录完全相同，
独立的幂等索引表不在观测投影内。到下标 6，交易 2 和 3 都扣了 A 的款。
付款方缺失 A 的回执，支付服务的表里已经能看到两笔扣款。
[另一份有效记录](../examples/settlement-pending.json)中，A 完成了结算，
B 的 45 美分仍在预留中，尚未扣款。

## 数据约定

* `mode` 为 `settlement`。提供[联动结账](checkout.md)的 `policy` 和起始 `usage`。
  非空数组 `requests` 的每一项包含 `extension`、`quote`、`payment`、`method`、
  `operationRef`、`order`、`accepted` 和 `verify`。扩展的 `info` 需要
  `id` 和 `required`。验付结果由外部提供，请求内不包含预设的结算回复。
  同一支付 ID 重试时购买内容必须一致。换支付 ID 复用同一业务 ID 会被拒绝。
* `frames` 是按时间顺序排列的非空数组。每项包含从 0 起算的请求下标 `request`、
  上表中的真实进程退出码 `exitCode` 和观测 `observed`。每次观测都有 `usage`、
  全部预留 `holds`、全部扣款 `charges` 和全部回执 `acknowledgements`。
  各表分别按自身提交先后倒序排列。预留绑定支付 ID、业务 ID、操作、网络、
  资产、收款方、代币最小单位数量及报价美分。扣款、回执包含同样的 `bill`
  和本地整数交易号 `tx`。支付服务的交易号从 1 起连续递增。
* JSON 适配器拒绝重复字段、未知字段、非整数及超出 0 到 2^53 − 1 的整数。
  结账请求内的代币数量及上限以规范的无符号十进制字符串表示，也须落在此范围内。
  SQLite 观测使用整数。可信报价绑定两种单位，代币数量和美分分别核对。

## 内核证明

[Settlement.lean](../Payments/Settlement.lean)根据每次请求和进程退出位置推算下一状态，
逐一比较完整的观测投影。[SettlementSafety.lean](../Payments/SettlementSafety.lean)
对任意通过核验的历史证明以下结论。

* `sound` 证明每个断点的预留账目准确，金额和次数不超上限。每笔预留都有绑定的请求、
  有效标识符和成功的验付结果。两种 AP2 算术都根据此笔之前的全部预留计算并批准。
  每笔扣款有相符的预留，同一支付 ID 或同一业务 ID 都只能扣一次。
  回执对应已提交的扣款，旧记录不会消失。
* `Covered.dual_limit` 证明当前历史一旦批准新预留，所占用金额就不会超过
  精确额度和 SDK 换算额度中较小的一项。
* `SafeTrace.same_charge` 证明即使跨不同进程的两次观测，只要支付 ID 或业务 ID 相同，
  完整的扣款行就相同，包括交易号。
* `Covered.balance` 将占用额度精确分解为期初金额、已确认扣款、待确认扣款、
  已预留但尚未扣款的金额，单位都是美分。B 先于 A 完成也满足此式。

[SQLite 差分测试](../tests/test_settlement.py)重新采集三份记录，比较 49 种两次中断或
正常返回的有序组合、7 种分开提交重试、4 条策略和身份历史，并拒绝 291 处记录修改。
[证书测试](../tests/test_settlement_evidence.py)复验两份通过证明和一份拒绝证明，
核对 24 种格式错误、过期证书以及代码注入。还在保持最后快照不变的前提下，
对下标 6 的有类型数据增加一笔扣款，分别反证核验条件和安全结论。
内核还直接比较实测数据，证明正常版本和故障版本的策略、期初用量、请求、
退出顺序和前六次快照均相同，并证明仍有在途订单的记录区别于完整恢复记录。

## 可选的 SDK 预检对照

先[安装固定版本依赖](replay.md)，使用 Node 24 和 Python 3.13。

```sh
PYTHON=.venv/bin/python node tests/settlement_sdk.mjs
```

[对照程序](../tests/settlement_sdk.mjs)使用 x402 2.35.0 核验 22 次尝试中的支付 ID 和报价，
并将前一份 SQL 快照的用量交给 AP2 版本 `e1ea56db72` 检查 11 次未命中缓存的请求。
三次在已占用 74 美分时发起的 35 美分请求都被拒绝。SDK 不执行结算。
首次配置 AP2 时可能下载固定版本的源码。默认 SQLite 采集和证书核验保持离线。

## 可信边界

实验使用单一可信策略和主体下的合成订单。假设所列投影的历史完整、真实且串行，
退出码可信，期初占用与本次请求的标识符不重合，报价绑定及外部 x402 验付结果可信。
证明只覆盖观测到的记录。在可见记录受影响前，无法据此发现隐藏的幂等索引缺失。

内核不验证 Python、SQLite、解析、摘要、操作系统或断电持久性。
不覆盖未记录的请求、并发写入、真实转账、签名、交易终局性、履约或最终一定恢复。
协议调用见 [SDK 记录](checkout.md)，结账后的进程竞争和履约确认见[持久化指南](durable.zh-CN.md)。
