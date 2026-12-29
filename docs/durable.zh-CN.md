# 服务端已执行，确认却丢了

[English](durable.md) · [可运行输入](../examples/durable.json) · [联动结账的假设](checkout.md)

两个工作进程读到相同的可用预算。红方先预留 29 美分，蓝方稍后提交
相同订单。接收端履约后进程退出，确认还没写回。此时发送端的待确认队列
仍有这张票。重启后再投递一次，接收端会不会再执行一次？

```sh
lake build
.lake/build/bin/payments examples/durable.json | python3 -c '
import json,sys
r=json.load(sys.stdin)
for i,s in enumerate(r["timeline"]):
    print(i, s["status"], s["usage"]["spent"], s["received"], s["acked"])'
```

| 步骤（从 0 起） | 结果 | 预留美分 | 接收端执行次数 | 确认次数 |
|---|---|---:|---:|---:|
| 0、1 | 两个工作进程准备提交 | 0 | 0 | 0 |
| 2、3 | 红方收到唯一一张新票，蓝方的旧版本被拒绝 | 29 | 0 | 0 |
| 4–6 | 重启后再提交同一笔订单，命中缓存 | 29 | 0 | 0 |
| 7 | 接收端尚无记录，拒绝提前确认 | 29 | 0 | 0 |
| 8 | 接收端提交履约记录 | 29 | 1 | 0 |
| 9、10 | 重启后收到重复投递 | 29 | 1 | 0 |
| 11 | 确认成功，移出待确认队列 | 29 | 1 | 1 |

在模型中，支付标识、业务编号以及（网络，交易号）分别最多对应一次履约。
这依赖接收端将实际操作与去重记录一起原子提交。若操作在外部系统发生，
例如先发货再单独写入回执，证明不能直接约束外部系统的重复操作。

## 把合成测试记录存入本地 SQLite

在仓库根目录执行，使用带 SQLite 的 Python 3.10 以上版本和已编译的
Lean 程序。无需联网、钱包或 Node 依赖。

```sh
work=$(mktemp -d)
python3 scripts/journal.py create "$work/demo.sqlite" examples/durable.json > "$work/first.json"
python3 scripts/journal.py append "$work/demo.sqlite" examples/redeliver.json > "$work/retry.json"
python3 scripts/journal.py show "$work/demo.sqlite" > "$work/final.json"
python3 - "$work/retry.json" <<'PY'
import json,sys
with open(sys.argv[1]) as f:
    r=json.load(f)
print([s["status"] for s in r["timeline"]], r["usage"], len(r["received"]))
PY
```

应看到 `duplicate_delivery` 和 `already_acked`，总计只预留 29 美分、使用一次、
履约一次。[本地程序](../scripts/journal.py)的 `create` 拒绝覆盖现有文件。
`append` 接收只含 `submissions` 和 `events` 的批次。可将文件名换成 `-` 从
标准输入读取。写进程先开启写事务、读取检查点并交由 Lean 重放，再核对已有
前缀并追加新记录。每次启动只有已提交记录，准备和提交应放在同一个批次。
`show` 只读并重新检查文件。

本地程序以整个批次为一个数据库事务。格式出错会回滚整批，业务层拒绝某个
事件只使该事件不写入日志。想保留特定的中间状态，可以拆成两个批次。
下文的独立测试还逐项检查单次写入前后的进程退出。

## 输入约定

[样例](../examples/durable.json)含四个顶层字段。`mode` 为 `"durable"`。

- `checkpoint` 包含 `policy`、`usage` 和 `log`。这里的额度用量始终是第一条
  记录之前的初始值，首次可给空日志。恢复时原样传入上次返回的整个检查点。
- `submissions` 沿用[联动结账输入](checkout.md#input-boundary)。下标从 0 开始，
  只在本批次生效。日志保存每个获准请求的原始输入，下批次可以复用下标。
- `events` 给出工作进程、发送端和接收端交错执行的顺序。

| 操作 op | 其他字段 | 行为 |
|---|---|---|
| prepare | worker, index | 按当前预留笔数记录版本。工作进程已有准备项时返回 busy。 |
| commit | worker, index | 校验准备项下标、版本并重做结账判断。下标不符时保留准备项，版本过旧时丢弃。 |
| crash | worker | 仅丢弃该进程的准备项。 |
| restart | 无 | 清空全部准备项并保留已提交的记录。 |
| receive | ticket | 只接受已签发且逐字段相同的票，重复投递不再履约。 |
| ack | ticket | 只允许确认已有回执的票，重复确认不会新增记录。 |

票据必须精确匹配七个字段 `key`、`requestId`、`resource`、`method`、
`operationRef`、`network`、`transaction`。工作进程名和输入下标用于定位当前
准备项。主机负责把命令路由到正确的进程、会话和身份范围。

`timeline` 记录每一步后的结果。首次 `ready` 才会出现新的 `permit`。
`issued` 保留所有许可，`outbox` 包括已履约但还没确认的票。`received` 和
`acked` 按各自的提交顺序排列。`checkpoint.log` 只保留确实改变持久状态的
写入。重放过程中遇到重复写入、无效写入或格式错误时退出码为 2。

## 证明与复查

- [账本证明](../Payments/DurableSafety.lean)把任意合法日志中的预留记录对应到
  串行结账，证明许可需要有效绑定和结算证据。履约和确认均不能重复，也不能
  超前发生。付款标识、业务编号和交易对分别保持唯一。
- [重启和竞争证明](../Payments/Recovery.lean)覆盖过期快照、合法前缀、
  任意位置的重启续跑、重复投递、延迟确认、跨检查点的许可唯一性。
- [独立 SQLite 账本](../tests/test_durable.py)以数据库约束和余额汇总实现受限的
  合成结账流程。它逐项对照 300 条历史的 4,629 步和全部导出记录，核对样例
  的 13 个重启切点。两个真实数据库连接竞争写入，另有子进程分别在预留、
  履约和确认的 SQL 提交前后直接退出，共六次。
- [本地日志测试](../tests/test_journal.py)检查跨进程记录、批次回滚、错误日志、
  序号缺失和并发写入。以上检查均可通过 `scripts/check.sh` 运行。

另可按 [SDK 对照说明](replay.md)安装固定版本，在本地执行以下命令。

```sh
PYTHON=.venv/bin/python node scripts/compare.mjs examples/durable.json
PYTHON=.venv/bin/python node tests/durable_diff.mjs
```

[JavaScript 调度器](../tests/durable_driver.mjs)对照 70 条历史、4,969 个事件、
363 次 AP2 检查和 248 次模拟 x402 结算调用。对照程序恢复检查点时会用
SDK 重新评估已记录的输入，所有 HTTP 请求都由本地模拟器处理。

## 使用边界

每份记录限一个已认证的主体、一套固定策略和按提交顺序排列的完整历史。
报价、操作绑定、结算观察值和接收端回执来自可信主机。主机须防止改写、
遗漏、分叉与回滚。合法前缀即使被截短仍可能重放成功。初始用量无法识别
更早的支付。**请勿放入真实支付资料和凭证。**

一次结账的验证和结算观察值作为一个整体进入预留步骤。尚不确定的订单继续
占用额度，不能据此履约。后续资金核对、网络传输、验签、交易终局性、外部
服务行为、结算调用内部的崩溃恢复和最终必达均在证明范围之外。JSON 读写、
SQLite 和 SDK 适配器通过测试对照。

另见[结算恢复实验](settlement.zh-CN.md)，通过两份独立的 SQLite 日志核验支付服务
扣款与付款方登记回执之间的崩溃重试。
