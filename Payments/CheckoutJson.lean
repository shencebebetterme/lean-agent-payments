import Payments.CheckoutSafety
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

def status : Outcome → String
  | .ready _ => "ready"
  | .pending _ => "pending"
  | .awaiting => "awaiting"
  | .reusedTx _ => "reused_tx"
  | .review => "review"

def label : Gate → String
  | .invalidIdentifier => "invalid_identifier"
  | .conflict => "conflict"
  | .duplicateRequest => "duplicate_request"
  | .unbound => "unbound"
  | .exactDenied => "exact_denied"
  | .sdkDenied => "sdk_denied"
  | .verificationFailed => "verification_failed"
  | .cached _ => "cached"
  | .admit _ => "reserved"

def decision (p : AP2.Policy) (s : Store) (a : Submission) : Json :=
  let g := gate p s a
  let t := advance p s a
  let cached := match g with | .cached o => some (status o) | _ => none
  let code := match g with | .admit _ => status (classify s a) | _ => label g
  let sdk := match g with
    | .admit _ | .verificationFailed => observation a.purchase.order a.purchase.accepted a.script
    | _ => Json.null
  let receipt := (permit p s a).map fun (network,tx) => Json.mkObj [
    ("requestId", toJson a.purchase.order.requestId), ("network", toJson network),
    ("transaction", toJson tx)]
  Json.mkObj [("status",toJson code), ("cachedStatus",toJson cached), ("sdk",sdk),
    ("usage",toJson t.usage), ("permit",toJson receipt)]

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
