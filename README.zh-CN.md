# Lean Agent 支付检查器

[English 与证明索引](README.md)

```sh
lake build
lake exe payments examples/delivered.json
lake exe payments examples/premature.json
scripts/check.sh
npm ci --ignore-scripts
node tests/sdk_diff.mjs
```

需要 Elan、Python 3.10+。最后两条差分测试命令另需 Node 22+ 和 npm。
程序离线检查一笔业务的记录，不发起付款。无文件时逐行读取 JSON。
正常判定退出码为 0，需分别查看 valid 和 state.phase。解析错误退出码为 2。

第一条轨迹依次记录了待确认、超时、原交易核对、成功结算和交付。
第二条在结算前交付，检查器报告失败的事件下标 1。金额和额度均使用最小单位的
无符号十进制字符串。授权、报价、接受的订单及每笔记录必须绑定同一业务和资源。
只支持 exact、空 extra。待确认时必须提供非空交易哈希并匹配网络。
超时不会重置状态，最多允许一次原交易核对。未知结果不能当作结算成功。

Lean 证明对整条合法轨迹成立，覆盖授权约束、至多一次成功结算和交付、
交付与结算对应、交易哈希不变及重试次数。另以 192 组输入调用固定版本的
x402 SDK，比较条款匹配和返回结果触发重试的行为。SDK 单独的重试判断
没有检查网络一致性，账本额外检查这一条件。

输入是 AP2 和 x402 的业务投影。外部系统负责验签、确认商户地址和剩余额度、
可信回执、按业务键持久化并串行处理同一历史，以及外部操作的幂等性。
不覆盖独立重放、真实资金转移、退款或最终一定交付。请使用合成数据。

## AP2 SDK 约束对照

`lake exe payments examples/ap2-boundary.json` 对同一请求分别计算整数美分和
Python SDK 的判定。预算 0.29 美元在固定版本 SDK 中转换成了 28 美分，
因此 29 美分的请求被拒绝。对照程序构造真实 Pydantic 对象并调用
check_payment_constraints，检查金额区间、商户、支付工具、预算、按需使用次数和
外部传入的结账引用。详见[复现与证明范围](docs/ap2.md)。本模式只处理美元，
不假设与 x402 代币的换算关系。

## x402 公共接口

`lake exe payments examples/x402.json` 输出 SDK 的观察结果和账本的交付判定。
把第二次交易的 transaction 改成 tx-43，SDK 仍会返回成功，账本会拒绝交付。
核对时需要保留两次回执。公共接口测试使用真实的 HTTPFacilitatorClient，
只替换 fetch，覆盖结构化 HTTP 错误、超时、格式错误和重试。
`x402-select` 检查嵌套报价及动态字段，`x402-percent` 检查按基点指定的结算金额。
详见[复现说明与源码索引](docs/x402.md)。

`lake exe payments examples/x402-id.json` 分别检查 x402 支付 ID 的格式、扩展结构和
服务端强制要求。使用 `node tests/id_diff.mjs` 可运行 1,102 个 SDK 差分用例。
输入契约和三组输出见[支付标识符](docs/x402.md#payment-identifier)。
