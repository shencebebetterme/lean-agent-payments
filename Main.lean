import Payments.DurableJson
import Payments.CheckoutJson
import Payments
import Lean.Data.Json

open Lean Payments Payments.Wire Payments.X402

def flow (j : Json) : Except String Json := do
  let m ← mandate (← j.getObjVal? "mandate")
  let (o,a,s) ← plan j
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
  | "checkout" => Checkout.inspect j
  | "durable" => Durable.inspect j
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
