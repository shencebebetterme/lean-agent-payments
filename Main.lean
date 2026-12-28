import Payments.IdentifierJson
import Payments.AP2Json
import Payments
import Lean.Data.Json

open Lean Payments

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
  | "result" =>
    let r ← j.getObjVal? "response"
    let amount ← match r.getObjVal? "amount" with
      | .ok _ => some <$> units r "amount"
      | .error _ => pure none
    return .result (← response r) amount
  | "httpError" => return .httpError (← response (← j.getObjVal? "response"))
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
    | some (.httpError r) => receiptFields "SettleError" r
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

def flow (j : Json) : Except String Json := do
  let m ← mandate (← j.getObjVal? "mandate")
  let o ← order (← j.getObjVal? "order")
  let a ← order (← j.getObjVal? "accepted")
  unless o.terms.maxTimeoutSeconds < 2^53 && a.terms.maxTimeoutSeconds < 2^53 do
    throw "timeout exceeds JS safe integer range"
  let v ← verification (← j.getObjValAs? String "verify")
  let s : Script := ⟨v, ← reply (← j.getObjVal? "first"), ← reply (← j.getObjVal? "second")⟩
  let state := audit m o a s
  let ready := match state with | some (.settled _) => true | _ => false
  return Json.mkObj [("sdk", observation o a s), ("state", toJson (state.map phase)),
    ("canDeliver", toJson ready)]

-- Object nodes preserve the difference between an empty object and an absent field.
-- Arrays are deep-equal leaves for the SDK matcher. Validate their numbers too.
def fields : Nat → List String → Json → Except String (List Field)
  | 0, _, _ => .error "extra nesting exceeds 32 levels"
  | fuel+1, path, j => do
    match j with
    | .obj obj =>
      let mut result := [Field.mk path none]
      for (key,v) in obj.toList do
        result := result ++ (← fields fuel (path ++ [key]) v)
      return result
    | .arr xs =>
      for v in xs do
        let _ ← fields fuel [] v
      return [⟨path, some j.compress⟩]
    | .num n =>
      unless n.exponent == 0 && n.mantissa.natAbs < 2^53 do
        throw "extra requires JS-safe integers"
      return [⟨path, some j.compress⟩]
    | _ => return [⟨path, some j.compress⟩]

def offer (j : Json) : Except String Offer := do
  let e ← j.getObjVal? "extra"
  let _ ← e.getObj?
  let core ← terms (j.setObjVal! "extra" (Json.mkObj []))
  unless core.maxTimeoutSeconds < 2^53 do throw "timeout exceeds JS safe integer range"
  return ⟨core, ← fields 32 [] e⟩

def selection (j : Json) : Except String Json := do
  let keys ← j.getObjValAs? (List String) "dynamic"
  let echo ← offer (← j.getObjVal? "accepted")
  let choices ← (← j.getObjValAs? (List Json) "offers").mapM offer
  return Json.mkObj [("index", toJson (X402.select keys echo choices))]

def handle (j : Json) : Except String Json := do
  match ← j.getObjValAs? String "mode" with
  | "x402" => flow j
  | "x402-id" => Identifier.inspect j
  | "x402-select" => selection j
  | "x402-percent" =>
    let base ← units j "base"
    let bps ← units j "bps"
    return Json.mkObj [("amount", toJson ((percentage base bps).map toString))]
  | "ap2" => AP2.audit j
  | "sdk" =>
    let required ← terms (← j.getObjVal? "required")
    let accepted ← terms (← j.getObjVal? "accepted")
    let r ← response (← j.getObjVal? "response")
    return Json.mkObj [("matches", toJson (termsMatch required accepted)),
      ("retryable", toJson (retryable r))]
  | "trace" =>
    let m ← mandate (← j.getObjVal? "mandate")
    let o ← order (← j.getObjVal? "order")
    let a ← order (← j.getObjVal? "accepted")
    let v ← j.getObjValAs? Bool "verified"
    let es ← (← j.getObjValAs? (List Json) "events").mapM event
    match run m o a v es with
    | some p => return Json.mkObj [("valid", .bool true), ("state", phase p)]
    | none =>
      unless start m o a v do
        return Json.mkObj [("valid", .bool false), ("reason", toJson "authorization_or_verification")]
      let mut p := Phase.awaiting
      let mut i := 0
      for e in es do
        let some q := step o p e | return Json.mkObj [("valid", .bool false),
          ("reason", toJson "transition"), ("index", toJson i), ("state", phase p)]
        p := q
        i := i+1
      throw "inconsistent trace"
  | _ => throw "unknown payments mode"


def emit (input : String) : IO UInt32 := do
  match Json.parse input >>= handle with
  | .ok output =>
    IO.println output.compress
    return 0
  | .error msg =>
    IO.println (Json.mkObj [("error", toJson msg)]).compress
    return 2

def main (args : List String) : IO UInt32 := do
  match args with
  | [file] => emit (← IO.FS.readFile file)
  | [] =>
    let stdin ← IO.getStdin
    let mut status := 0
    repeat
      let line ← stdin.getLine
      if line.isEmpty then break
      status := max status (← emit line)
    return status
  | _ =>
    IO.eprintln "Usage: payments [file.json] (default: JSON lines on stdin)"
    return 2
