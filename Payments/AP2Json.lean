import Payments.AP2
import Lean.Data.Json

open Lean
namespace Payments.AP2

deriving instance FromJson, ToJson for Merchant, Policy, Usage, Payment

private def exactObject (α : Type) [FromJson α] [ToJson α] (j : Json) : Except String α := do
  let a ← fromJson? (α := α) j
  unless toJson a == j do throw "unsupported field or noncanonical AP2 value"
  return a

def audit (j : Json) : Except String Json := do
  let m ← exactObject Policy (← j.getObjVal? "policy")
  let p ← exactObject Payment (← j.getObjVal? "payment")
  let prior ← j.getObjVal? "usage"
  unless m.budgetCents < 2^53 do throw "budgetCents must be below 2^53"
  unless m.currency == "USD" do throw "this two-decimal profile expects a USD policy"
  let limit := sdkCents m.budgetCents
  let u ← if prior == .null then pure none else some <$> exactObject Usage prior
  let exactAfter := u.bind (approve m · p)
  let sdkAfter := u.bind (approve {m with budgetCents := limit} · p)
  return Json.mkObj [
    ("exact", .bool exactAfter.isSome), ("sdk", .bool sdkAfter.isSome),
    ("sdkBudgetCents", toJson limit), ("exactAfter", toJson exactAfter), ("sdkAfter", toJson sdkAfter),
    ("differs", .bool (exactAfter.isSome != sdkAfter.isSome))]

end Payments.AP2
