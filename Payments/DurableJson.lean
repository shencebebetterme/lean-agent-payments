import Payments.CheckoutJson
import Payments.Recovery

namespace Payments.Durable
open Lean Checkout

deriving instance FromJson, ToJson for Ticket

private def readTicket (j : Json) : Except String Ticket :=
  AP2.exactObject Ticket =<< j.getObjVal? "ticket"

/-- Store a full admission envelope in the checkpoint. The origin is private
    to a single replay. A later batch may reuse submission indices freely. -/
private def encode (raw : Array Json) : Write → Except String Json
  | .reserve a => do
    let some envelope := raw[a.origin]? | throw "missing admitted envelope"
    return Json.mkObj [("op", .str "reserve"), ("submission", envelope)]
  | .receive t => return Json.mkObj [("op", .str "receive"), ("ticket", toJson t)]
  | .ack t => return Json.mkObj [("op", .str "ack"), ("ticket", toJson t)]

private def decode (j : Json) (origin : Nat) : Except String Write := do
  fields j 2
  match ← j.getObjValAs? String "op" with
  | "reserve" => return .reserve ⟨origin, ← submission (← j.getObjVal? "submission")⟩
  | "receive" => return .receive (← readTicket j)
  | "ack" => return .ack (← readTicket j)
  | _ => throw "unknown checkpoint record"

private def worker (j : Json) : Except String String := do
  let name ← j.getObjValAs? String "worker"
  if name.isEmpty then throw "empty worker"
  return name

private def action (inputs : Array Input) (j : Json) : Except String Action := do
  match ← j.getObjValAs? String "op" with
  | "prepare" | "commit" =>
    fields j 3
    let i ← j.getObjValAs? Nat "index"
    let some a := inputs[i]? | throw "index outside submissions"
    if (← j.getObjValAs? String "op") = "prepare" then return .prepare (← worker j) a
    return .commit (← worker j) a.origin
  | "crash" => fields j 2; return .crash (← worker j)
  | "restart" => fields j 1; return .restart
  | "receive" => fields j 2; return .receive (← readTicket j)
  | "ack" => fields j 2; return .ack (← readTicket j)
  | _ => throw "unknown durable event"

private def status (p : AP2.Policy) (s : Runtime) (e : Action) : String :=
  match plan s e with
  | .quiet _ reason => reason
  | .write _ (.reserve a) =>
    match gate p s.db.store a.body with
    | .admit _ => Checkout.status (classify s.db.store a.body)
    | g => label g
  | .write _ (.receive t) =>
    if t ∉ s.db.issued then "no_permit"
    else if t ∈ s.db.received then "duplicate_delivery"
    else "applied"
  | .write _ (.ack t) =>
    if t ∉ s.db.received then "no_receipt"
    else if t ∈ s.db.acked then "already_acked"
    else "acked"

private def indexed (context : String) (i : Nat) (value : Except String α) : Except String α :=
  value.mapError (fun msg => s!"{context}[{i}] {msg}")

private def reopen (p : AP2.Policy) (u : AP2.Usage) (journal : List Write) :
    Except String Runtime := do
  if let some s := boot p u journal then return s
  let mut d := initial u
  let mut i := 0
  for w in journal.reverse do
    let some next := persist p d w | throw s!"log[{i}] refused or duplicate write"
    d := next
    i := i + 1
  throw "inconsistent checkpoint replay"

def inspect (j : Json) : Except String Json := do
  fields j 4
  let checkpoint ← j.getObjVal? "checkpoint"
  fields checkpoint 3
  let p ← AP2.exactObject AP2.Policy (← checkpoint.getObjVal? "policy")
  unless p.currency == "USD" && p.budgetCents < 2^53 do throw "expected USD budget below 2^53 cents"
  let prior ← AP2.exactObject AP2.Usage (← checkpoint.getObjVal? "usage")
  unless prior.spent ≤ p.budgetCents && prior.uses ≤ p.maxUses do throw "invalid initial usage"
  let mut raw : Array Json := #[]
  let mut journal := []
  let mut pos := 0
  for item in ← checkpoint.getObjValAs? (Array Json) "log" do
    let w ← indexed "log" pos (decode item raw.size)
    if let .reserve _ := w then raw := raw.push (← item.getObjVal? "submission")
    journal := w :: journal
    pos := pos + 1
  let mut s ← reopen p prior journal
  let mut inputs : Array Input := #[]
  for item in ← j.getObjValAs? (Array Json) "submissions" do
    let body ← indexed "submissions" inputs.size (submission item)
    inputs := inputs.push ⟨raw.size,body⟩
    raw := raw.push item
  let mut timeline := #[]
  for item in ← j.getObjValAs? (Array Json) "events" do
    let e ← indexed "events" timeline.size (action inputs item)
    let next := step p s e
    timeline := timeline.push (Json.mkObj [
      ("status", .str (status p s e)), ("permit", toJson (emitted p s e)),
      ("reservations", toJson next.db.version), ("usage", toJson next.db.store.usage),
      ("received", toJson next.db.received.length), ("acked", toJson next.db.acked.length)])
    s := next
  let records ← s.log.reverse.mapM (encode raw)
  return Json.mkObj [
    ("timeline", .arr timeline), ("usage", toJson s.db.store.usage),
    ("reservations", toJson s.db.version), ("issued", toJson s.db.issued.reverse),
    ("outbox", toJson s.db.outbox.reverse), ("received", toJson s.db.received.reverse),
    ("acked", toJson s.db.acked.reverse),
    ("checkpoint", Json.mkObj [("policy", toJson p), ("usage", toJson prior), ("log", toJson records)])]

end Payments.Durable
