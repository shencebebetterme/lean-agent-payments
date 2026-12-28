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

def handle (j : Json) : Except String Json := do
  match ← j.getObjValAs? String "mode" with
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
