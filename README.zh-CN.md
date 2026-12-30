# Lean Agent Payments · 智能体支付

重放 AP2 授权、x402 结算与失败重试，对照付款方的预算和服务方的实际扣款。

[English](README.md) · [SQLite 复现实验](docs/settlement.zh-CN.md) · [复验命令与证明](https://github.com/shencebebetterme/LeanFactory/blob/main/PROJECTS.md#lean-agent-payments) · [LeanFactory](https://github.com/shencebebetterme/LeanFactory/blob/main/README.zh-CN.md)

> **预算上限 100 美分，付款方预留 74 美分，支付服务的扣款记录却合计 103 美分。**

结算超时后能直接重试吗？[本地实验](scripts/capture_settlement.py)用两个 SQLite 数据库分别记录预留与扣款，模拟进程在扣款提交后、回执送达前退出。订单是合成的，不涉及真实资金。

## 结算回执丢失后，多扣了 29 美分

安装 [Lean 4.35.0](lean-toolchain)、Lake 和 Python 3.10+ 后，在仓库根目录运行。三份记录均可离线复验，只需 Python 标准库。

```sh
lake build
python3 -S scripts/verify_settlement.py examples/settlement-retry.json \
  --verify examples/proofs/settlement-retry.lean
python3 -S scripts/verify_settlement.py examples/settlement-pending.json \
  --verify examples/proofs/settlement-pending.lean

# 反例，预期退出码 1
python3 -S scripts/verify_settlement.py examples/settlement-duplicate.json \
  --verify examples/proofs/settlement-duplicate.lean
```

| 记录与证明 | 预留 `spent` | 扣款 `chargedCents` | 回执数 | 退出码 |
| --- | ---: | ---: | ---: | ---: |
| [重试后恢复](examples/settlement-retry.json) · [证明](examples/proofs/settlement-retry.lean) | 74 | 74 | 2 | 0 |
| [仍待扣款](examples/settlement-pending.json) · [证明](examples/proofs/settlement-pending.lean) | 74 | 29 | 1 | 0 |
| [分两次提交](examples/settlement-duplicate.json) · [拒绝证明](examples/proofs/settlement-duplicate.lean) | 74 | 103 | 1 | 1 |

[核验器](scripts/verify_settlement.py)对通过的记录显示最终读数，对反例显示首次失败时的读数。重试成功和分两次提交的记录，前六帧完全相同。最后一条命令在下标 6（从零起算）报 `duplicate_charge`。查看 `frames[6].observed.charges` 可以看到，45 美分的订单先完成，随后交易 2 和 3 以同一个幂等键各扣了 29 美分。

```mermaid
sequenceDiagram
    participant W as 结算进程
    participant P as 支付服务
    W->>P: 为订单 A 扣款 29 美分
    P->>P: 提交交易 2
    Note over W,P: 进程退出，付款方尚未保存回执
    W->>P: 使用原幂等键重试
    alt 扣款与幂等键一起提交
        P-->>W: 复用交易 2
    else 幂等键尚未保存
        P->>P: 再扣 29 美分
        P-->>W: 返回交易 3
    end
```

重试前应按原键查账。支付服务应把扣款和幂等索引放在同一事务中提交。如果进程在两次提交之间退出，重试时就可能查不到先前的扣款。

第二条复验命令退出 0，仍有 45 美分待扣。最后一条命令核验拒绝证明后退出 1。退出 2 表示输入、证书或工具有问题。

[结算模型](Payments/Settlement.lean)要求同一付款方的串行记录完整、可信。[安全性证明](Payments/SettlementSafety.lean)逐帧核对预留能否覆盖扣款，并限制每个幂等键和每笔订单至多扣一次。反例的 `uncovered` 和 `overBudget` 分别证明这份记录违反安全条件、扣款超过预算。证明不保证待处理订单最终完成。

## 重放支付记录

根据事件记录核验 AP2 授权、x402 结算和资源交付。Lean 4 检查器离线追踪单笔订单及多订单共享预算，处理重试与待确认付款，不签名或发起支付。

可用 Elan 安装 Lean 4.35.0。另需 Python 3.10+。

```sh
lake build
lake exe payments examples/delivered.json
lake exe payments examples/premature.json
scripts/check.sh
```

另用 Node 22+ 与 npm 对照 SDK。

```sh
npm ci --ignore-scripts
node tests/sdk_diff.mjs
```

`.lake/build/bin/payments` 不传文件时逐行读取 JSON。只要正常给出判定就退出 0，包括拒绝记录。
需分别查看 `valid` 和 `state.phase`。解析错误退出 2。

第一条轨迹依次记录了待确认、超时、原交易核对、成功结算和交付，最终进入 `delivered`。
第二条在结算前交付，检查器报告失败的事件下标 1，`valid` 为 `false`。金额和额度均使用最小单位的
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

[金额边界证明](Payments/Budget.lean)覆盖全部小于 2^53 美分的非负整数预算。
模拟换算后最多相差 1 美分，低于 100 × 2^46 美分时不会向上偏移。
`examples/ap2-upward.json` 给出大额反向样本，整数额度已用完，固定版本 SDK
仍允许最后 1 美分。联动检查取两种额度的较小值。22,430 组定向测试中，
Lean 的 SDK 预测和实际 SDK 全部一致，其中 1,077 组与整数策略的决策不同。
这是专门选取的边界样本，比例不能推算实际业务中的频率。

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

## 服务端已执行，确认却丢了

运行 `lake exe payments examples/durable.json`。两个工作进程竞争同一笔订单，
一方预留 29 美分，另一方的版本过旧。重启后再次结账、履约后丢失确认、
再次重启并重新投递，最终仍只有一次预留和一次履约。
[跨进程续跑指南](docs/durable.zh-CN.md)包含 SQLite 日志、检查点重放、
[Lean 证明](Payments/Recovery.lean)和六次 SQL 提交边界的进程退出测试。

## 联动结账

`lake exe payments examples/checkout.json` 把 AP2 授权和 x402 结算接入同一份记录。
示例由可信报价把 29 美分对应到 50 个代币最小单位，不推断汇率。两次结算调用
只占用一次预算、产生一次交付许可。按顺序重放完整的 submissions，在同一历史内
重复支付 ID 会命中缓存或产生冲突，业务请求和交易记录也不能重复获得许可。
超时及证据不足的支付继续预留额度，等待外部核对。

[复现说明、字段约定和证明](docs/checkout.md)包含 68 条联动历史、356 次提交、
251 次 AP2 检查和 246 次模拟 x402 结算调用。
每份输入都从空缓存开始。实际部署还需要可信报价、身份绑定、持久化、原子更新、
签名与交易终局性检查。模拟程序不接触真实资金。

### 离线复核 SDK 记录

[复核样例](examples/checkout-review.json)的第一次 HTTP 错误报告 49 个单位，重试后
SDK 返回成功并报告报价的 50 个单位。旧检查器会丢掉错误中的金额。现在，HTTP 错误
如果声称成功，或者携带与订单不符的金额，就会进入 `review`，保留预留额度并扣留许可。
同一笔支付重放返回 `cached`，另一订单复用交易返回 `reused_tx`。
[实际记录](examples/checkout-review.sdk.json)最终有两次预留、共 58 美分，许可数为零。

完成 `lake build` 后，以下命令只需 Python 3.10+ 标准库和 Lean。

```sh
python3 scripts/verify_checkout.py examples/checkout.json examples/checkout.sdk.json examples/proofs/checkout.lean
python3 scripts/verify_checkout.py examples/checkout-review.json examples/checkout-review.sdk.json examples/proofs/checkout-review.lean
python3 scripts/verify_checkout.py examples/checkout.json examples/checkout-invalid.sdk.json examples/proofs/checkout.lean
```

第三条命令会指出 `observed.decisions[0].permit.transaction` 被替换，退出码为 1。
记录一致且证书通过内核检查时退出 0，被拒绝的支付也可以有有效证书，需另看 `permits`。
观测或证书不一致退出 1，输入格式、工具错误及写入已有文件退出 2。

按[依赖安装步骤](docs/checkout.md#evidence)准备 Node 24、Git 和 Python 环境后，
可以重新调用上游库并导出自己的记录和证书。

```sh
out="$(mktemp -d)"
PYTHON=.venv/bin/python node scripts/observe_checkout.mjs examples/checkout.json > "$out/sdk.json"
python3 scripts/verify_checkout.py --write examples/checkout.json "$out/sdk.json" "$out/Report.lean"
python3 scripts/verify_checkout.py examples/checkout.json "$out/sdk.json" "$out/Report.lean"
```

[记录器](scripts/observe_checkout.mjs)保存原请求、逐笔判定、实际 AP2 查询和预算换算、
x402 SDK 发出的请求体以及测试传输层提供的响应。使用非空的归一化结账历史，
JSON 整数须为非负安全整数，代币原子单位用规范十进制字符串。证书与记录均含明文，
只用合成数据。[核验器](scripts/verify_checkout.py)拒绝重复键，逐项比对实际记录，
再从观测值重建[证书](examples/proofs/checkout.lean)，逐字节比对并仅运行新生成的副本。
两份原始文件的 SHA-256 摘要在 Lean 外核对。即使只追加换行，也需要新证书。

[`report_safe` 证明](Payments/CheckoutEvidence.lean)覆盖每步使用额度、许可总数、
网络与交易组合的唯一性，以及每份许可对应的 AP2 授权、实际请求及结算证据。
内核核验类型化记录，信任 JSON 投影、SDK 版本、传输层采集和观测来源。
HTTP 响应由本地测试程序提供，无法据此证明真实资金的交易终局性。

## 用真实 SDK 对照自定义输入

```sh
node scripts/compare.mjs examples/x402.json
PYTHON=.venv/bin/python node scripts/compare.mjs examples/ap2-boundary.json
PYTHON=.venv/bin/python node scripts/compare.mjs examples/checkout.json
```

[安装、八种模式和返回字段](docs/replay.md)。复制并修改任一 SDK 示例即可复现。
`lean` 是完整判定，`observed` 是 SDK 或独立联动程序的实际输出。
`match` 仅表示两者在对应字段一致，交付仍需查看 `canDeliver` 或新的 `permit`。
返回码 0 表示一致，1 表示差异，2 表示输入或运行失败。HTTP 使用合成响应，
无须钱包和凭证。请只使用测试数据。

## 证明检查

`scripts/check.sh` 使用 `leanchecker` 重放库和命令行模块。
[依赖审计](tests/Audit.lean)遍历项目导入的全部定理，包括私有辅助证明和自动生成的引理。
发现新增公理或依赖 `propext`、`Classical.choice`、`Quot.sound` 之外的公理时，检查失败。
