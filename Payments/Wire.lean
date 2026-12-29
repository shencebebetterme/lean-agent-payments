import Payments.X402
import Lean.Data.Json

namespace Payments.Wire
open Lean

def units (j : Json) (key : String) : Except String Nat := do
  let s ← j.getObjValAs? String key
  let some x := s.toNat? | throw "expected unsigned decimal amount"
  unless toString x == s do throw "expected canonical decimal amount"
  return x

def terms (j : Json) : Except String Terms := do
  unless (← j.getObjVal? "extra") == Json.mkObj [] && (← j.getObj?).size == 7 do
    throw "expected seven fields with empty extra"
  return ⟨← j.getObjValAs? String "scheme", ← j.getObjValAs? String "network",
    ← j.getObjValAs? String "asset", ← j.getObjValAs? String "payTo",
    ← units j "amount", ← j.getObjValAs? Nat "maxTimeoutSeconds"⟩

def order (j : Json) : Except String Order := do
  return ⟨← j.getObjValAs? String "requestId", ← j.getObjValAs? String "resource",
    ← terms (← j.getObjVal? "terms")⟩

def mandate (j : Json) : Except String Mandate := do
  return ⟨← j.getObjValAs? String "requestId", ← j.getObjValAs? String "resource",
    ← j.getObjValAs? String "network", ← j.getObjValAs? String "asset",
    ← j.getObjValAs? String "payTo", ← units j "cap"⟩

def response (j : Json) : Except String Response := do
  let reason ← match j.getObjVal? "errorReason" with
    | .ok value => value.getStr?
    | .error _ => pure ""
  return ⟨← j.getObjValAs? Bool "success", ← j.getObjValAs? String "network",
    ← j.getObjValAs? String "transaction", reason⟩

def event (j : Json) : Except String Event := do
  match ← j.getObjValAs? String "op" with
  | "timeout" => return .timeout
  | "report" =>
    let actual ← order (← j.getObjVal? "order")
    let r ← j.getObjVal? "response"
    if let .ok _ := r.getObjVal? "amount" then
      unless (← units r "amount") == actual.terms.amount do throw "inconsistent receipt amount"
    return .report actual (← response r)
  | "retry" => return .retry (← order (← j.getObjVal? "order")) (← j.getObjValAs? String "transaction")
  | "deliver" => return .deliver (← order (← j.getObjVal? "order")) (← j.getObjValAs? String "transaction")
  | _ => throw "unknown event"

def phase (p : Phase) : Json :=
  let (name, tx, canRetry) := match p with
    | .awaiting => ("awaiting", "", false)
    | .pending t b => ("pending", t, !b)
    | .settled t => ("settled", t, false)
    | .delivered t => ("delivered", t, false)
  Json.mkObj [("phase", toJson name), ("transaction", toJson tx), ("canRetry", toJson canRetry)]

open Payments.X402

def verification : String → Except String Verification
  | "valid" => .ok .valid
  | "denied" => .ok .denied
  | "httpError" => .ok .httpError
  | "timeout" => .ok .timeout
  | "malformed" => .ok .malformed
  | _ => .error "unknown verification outcome"

def reply (j : Json) : Except String Reply := do
  match ← j.getObjValAs? String "kind" with
  | "result" | "httpError" =>
    let r ← j.getObjVal? "response"
    let amount ← match r.getObjVal? "amount" with
      | .ok _ => some <$> units r "amount"
      | .error _ => pure none
    let resp ← response r
    return if (← j.getObjValAs? String "kind") == "result" then .result resp amount
      else .httpError resp amount
  | "timeout" => return .timeout
  | "malformed" => return .malformed
  | _ => throw "unknown settlement outcome"

def receiptFields (tag : String) (r : Response) : List (String × Json) :=
  [("outcome", toJson tag), ("network", toJson r.network),
    ("transaction", toJson r.transaction), ("errorReason", toJson r.errorReason)]

def observation (o a : Order) (s : Script) : Json :=
  let visited := attempts o a s
  let result := match visited.getLast? with
    | some (.result r amount) => ("success", toJson r.success) ::
        ("amount", toJson (amount.map toString)) :: receiptFields "result" r
    | some (.httpError r _) => receiptFields "SettleError" r
    | some .timeout => [("outcome", toJson "FacilitatorTimeoutError")]
    | some .malformed => [("outcome", toJson "FacilitatorResponseError")]
    | none =>
      let status := if verifyCalls o a == 0 then "unmatched" else
        match s.verify with
        | .denied => "denied"
        | .httpError => "VerifyError"
        | .timeout => "FacilitatorTimeoutError"
        | .malformed => "FacilitatorResponseError"
        | .valid => "unmatched"
      [("outcome", toJson status)]
  Json.mkObj (("verifyCalls", toJson (verifyCalls o a)) ::
    ("settleCalls", toJson visited.length) :: result)

def plan (j : Json) : Except String (Order × Order × Script) := do
  let o ← order (← j.getObjVal? "order")
  let a ← order (← j.getObjVal? "accepted")
  unless o.terms.maxTimeoutSeconds < 2^53 && a.terms.maxTimeoutSeconds < 2^53 do
    throw "timeout exceeds JS safe integer range"
  let v ← verification (← j.getObjValAs? String "verify")
  let s : Script := ⟨v, ← reply (← j.getObjVal? "first"), ← reply (← j.getObjVal? "second")⟩
  return (o,a,s)

end Payments.Wire
