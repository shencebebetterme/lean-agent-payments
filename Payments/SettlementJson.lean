import Payments.SettlementSafety
import Payments.CheckoutJson

namespace Payments.Settlement
open Lean

deriving instance FromJson, ToJson for Bill, Charge, Snapshot, Frame

/-- The wire input contains a preflight decision, never a fabricated settlement
reply. Reuse checkout parsing and gate logic with both reply slots unused. -/
private def request (j : Json) : Except String Checkout.Submission := do
  Checkout.fields j 8
  let ext ← j.getObjVal? "extension"
  let info ← ext.getObjVal? "info"
  Checkout.fields ext 1
  Checkout.fields info 2
  let _ ← info.getObjValAs? Bool "required"
  let _ ← info.getObjValAs? String "id"
  let blank := Json.mkObj [("kind", .str "timeout")]
  let a ← Checkout.submission ((j.setObjVal! "first" blank).setObjVal! "second" blank)
  unless [a.purchase.order.terms.amount, a.purchase.accepted.terms.amount,
          a.purchase.quote.atomic, a.purchase.quote.mandate.cap].all (· < 2^53) do
    throw "expected atomic quantities below 2^53"
  return a

private def stats (v : Snapshot) : List (String × Json) :=
  [("spent", toJson v.usage.spent), ("reservations", toJson v.holds.length),
   ("charges", toJson v.charges.length), ("chargedCents", toJson (v.paid.map Bill.cents).sum),
   ("acknowledgements", toJson v.acknowledgements.length)]

def inspect (j : Json) : Except String Json := do
  Checkout.fields j 5
  let p ← AP2.exactObject AP2.Policy (← j.getObjVal? "policy")
  let u ← AP2.exactObject AP2.Usage (← j.getObjVal? "usage")
  unless p.currency == "USD" && p.budgetCents < 2^53 do throw "expected USD budget below 2^53 cents"
  unless u.spent ≤ p.budgetCents && u.uses ≤ p.maxUses do throw "invalid initial usage"
  let requests ← (← j.getObjValAs? (List Json) "requests").mapM request
  let frames ← AP2.exactObject (List Frame) (← j.getObjVal? "frames")
  if requests.isEmpty then throw "expected at least one request"
  let some last := frames.getLast? | throw "expected at least one frame"
  unless frames.all (fun f => [0, 10, 70, 71, 72, 73, 74, 75].contains f.exitCode) do
    throw "unknown process exit code"
  if let some (idx, problem) := firstFailure p requests (initial u) frames 0 then
    let some bad := frames[idx]? | throw "internal frame index error"
    return Json.mkObj ([("valid", .bool false), ("index", toJson idx),
      ("error", .str problem)] ++ stats bad.observed)
  return Json.mkObj ([("valid", .bool true), ("attempts", toJson frames.length),
    ("crashes", toJson (frames.filter (·.exitCode ≥ 70)).length),
    ("denied", toJson (frames.filter (·.exitCode == 10)).length)] ++ stats last.observed)

end Payments.Settlement
