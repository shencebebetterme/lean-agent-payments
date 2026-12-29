import Payments.CheckoutEvidence
import Payments.AP2Json
import Payments.IdentifierJson
import Payments.Wire

namespace Payments.Checkout
open Lean Wire

def fields (j : Json) (size : Nat) : Except String Unit := do
  unless (← j.getObj?).size == size do throw "missing or unsupported checkout field"

def quote (j : Json) : Except String Quote := do
  fields j 8
  let raw ← j.getObjVal? "mandate"
  fields raw 6
  return ⟨← mandate raw, ← j.getObjValAs? String "merchantId",
    ← j.getObjValAs? String "instrument", ← j.getObjValAs? String "checkoutHash",
    ← j.getObjValAs? Nat "cents", ← units j "atomic",
    ← j.getObjValAs? String "method", ← j.getObjValAs? String "operationRef"⟩

def submission (j : Json) : Except String Submission := do
  fields j 10
  fields (← j.getObjVal? "order") 3
  fields (← j.getObjVal? "accepted") 3
  let (o,a,s) ← plan j
  let r : Purchase := ⟨← quote (← j.getObjVal? "quote"),
    ← AP2.exactObject AP2.Payment (← j.getObjVal? "payment"), o, a,
    ← j.getObjValAs? String "method", ← j.getObjValAs? String "operationRef"⟩
  return ⟨← Identifier.echo (← j.getObjVal? "extension"), r, s⟩

private def sdkJson (x : SDK) : Json :=
  let fields := [("outcome", toJson x.outcome), ("verifyCalls", toJson x.verifyCalls),
    ("settleCalls", toJson x.settleCalls)]
  let receipt := [("network", toJson x.network), ("transaction", toJson x.transaction),
    ("errorReason", toJson x.errorReason)]
  let extra := match x.outcome with
    | "result" => ("success", toJson x.success) :: ("amount", toJson (x.amount.map toString)) :: receipt
    | "SettleError" => receipt
    | _ => []
  Json.mkObj (fields ++ extra)

def decision (p : AP2.Policy) (s : Store) (a : Submission) : Json :=
  let row := reading p s a
  let receipt := row.grant.map fun (id, network, tx) => Json.mkObj [
    ("requestId", toJson id), ("network", toJson network), ("transaction", toJson tx)]
  Json.mkObj [("status",toJson row.status), ("cachedStatus",toJson row.cachedStatus),
    ("sdk",toJson (row.sdk.map sdkJson)), ("usage",toJson row.usage), ("permit",toJson receipt)]

def inspect (j : Json) : Except String Json := do
  fields j 4
  let p ← AP2.exactObject AP2.Policy (← j.getObjVal? "policy")
  unless p.currency == "USD" && p.budgetCents < 2^53 do throw "expected USD budget below 2^53 cents"
  let prior ← AP2.exactObject AP2.Usage (← j.getObjVal? "usage")
  unless prior.spent ≤ p.budgetCents && prior.uses ≤ p.maxUses do throw "invalid initial usage"
  let mut s : Store := {usage := prior}
  let mut out := #[]
  for item in ← j.getObjValAs? (Array Json) "submissions" do
    let a ← submission item
    out := out.push (decision p s a)
    s := advance p s a
  return Json.mkObj [("decisions", .arr out), ("usage",toJson s.usage),
    ("reservations", toJson s.rows.length), ("permits",toJson s.permits.length)]

end Payments.Checkout
