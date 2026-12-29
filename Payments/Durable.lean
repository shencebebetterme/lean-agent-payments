import Payments.CheckoutSafety

/-!
One principal, one policy, two durable services. A checkout append records
the reservation and any resulting outbox ticket atomically. The receiver can
commit its keyed effect before the sender has received an acknowledgement.
Their histories are interleaved in commit order. Each service persists its own
writes. Prepared work is volatile.
-/
namespace Payments.Durable
open Checkout

/-- Identity of the permitted operation, including the authorized transaction. -/
structure Ticket where
  key : String
  requestId : String
  resource : String
  method : String
  operationRef : String
  network : String
  transaction : String
  deriving Repr, DecidableEq

def Ticket.tx (t : Ticket) : Tx := (t.network, t.transaction)

def ticket (key : String) (r : Purchase) (tx : Tx) : Ticket :=
  ⟨key, r.order.requestId, r.order.resource, r.method, r.operationRef, tx.1, tx.2⟩

def grant (r : Reservation) : Option Ticket :=
  r.permit.map (ticket r.key r.purchase)

structure Database where
  store : Store
  received : List Ticket := []
  acked : List Ticket := []
  deriving Repr, DecidableEq

def initial (prior : AP2.Usage) : Database := {store := {usage := prior}}

/-- Only reservations influence budget decisions. They are append-only. -/
def Database.version (d : Database) := d.store.rows.length

def Database.issued (d : Database) := d.store.rows.filterMap grant

def Database.outbox (d : Database) := d.issued.filter (fun t => t ∉ d.acked)

/-- The origin is a pointer to the original input envelope kept by the host for
    exporting a self-contained journal. Authorization uses only the submission. -/
structure Input where
  origin : Nat
  body : Submission

inductive Write where
  | reserve (a : Input)
  | receive (t : Ticket)
  | ack (t : Ticket)

def Write.checkout : Write → Option Submission
  | .reserve a => some a.body
  | _ => none

def Write.receipt : Write → Option Ticket
  | .receive t => some t
  | _ => none

def Write.acknowledgement : Write → Option Ticket
  | .ack t => some t
  | _ => none

/-- The three durable writes. A refused, duplicate or uncertain delivery never
    becomes a receipt. Acknowledgements require the matching receiver record. -/
def persist (p : AP2.Policy) (d : Database) : Write → Option Database
  | .reserve a =>
    match gate p d.store a.body with
    | .admit id => some {d with store := Checkout.reserve d.store a.body id}
    | _ => none
  | .receive t =>
    if t ∈ d.issued ∧ t ∉ d.received then some {d with received := t :: d.received}
    else none
  | .ack t =>
    if t ∈ d.received ∧ t ∉ d.acked then some {d with acked := t :: d.acked}
    else none

/-- Internally the journal is newest first, while the wire order is chronological.
    Every record must be a successful change. Reject a non-replayable journal. -/
def restore (p : AP2.Policy) (prior : AP2.Usage) (log : List Write) :=
  log.reverse.foldlM (persist p) (initial prior)

structure Prepared where
  atVersion : Nat
  input : Input

abbrev Workers := String → Option Prepared

def put (workers : Workers) (who : String) (x : Option Prepared) : Workers :=
  fun name => if name = who then x else workers name

structure Runtime where
  db : Database
  log : List Write := []
  workers : Workers := fun _ => none

def Runtime.consistent (p : AP2.Policy) (prior : AP2.Usage) (s : Runtime) :=
  restore p prior s.log = some s.db

def boot (p : AP2.Policy) (prior : AP2.Usage) (log : List Write) : Option Runtime :=
  (restore p prior log).map fun db => {db, log}

inductive Action where
  | prepare (who : String) (a : Input)
  | commit (who : String) (origin : Nat)
  | crash (who : String)
  | restart
  | receive (t : Ticket)
  | ack (t : Ticket)

/-- Commit an attempt against its own snapshot or consume the stale attempt.
    An unrelated commit command cannot cancel a worker's current task. -/
inductive Plan where
  | quiet (workers : Workers) (reason : String)
  | write (workers : Workers) (change : Write)

def plan (s : Runtime) : Action → Plan
  | .prepare who a =>
    if (s.workers who).isSome then .quiet s.workers "busy"
    else .quiet (put s.workers who (some ⟨s.db.version, a⟩)) "prepared"
  | .commit who index =>
    match s.workers who with
    | none => .quiet s.workers "not_prepared"
    | some q =>
      if index ≠ q.input.origin then .quiet s.workers "wrong_input"
      else if q.atVersion ≠ s.db.version then .quiet (put s.workers who none) "stale"
      else .write (put s.workers who none) (.reserve q.input)
  | .crash who => .quiet (put s.workers who none) "crashed"
  | .restart => .quiet (fun _ => none) "recovered"
  | .receive t => .write s.workers (.receive t)
  | .ack t => .write s.workers (.ack t)

/-- A successful write is the only persistent transition. -/
def execute (p : AP2.Policy) (s : Runtime) : Plan → Runtime
  | .quiet workers _ => {s with workers}
  | .write workers change =>
    match persist p s.db change with
    | none => {s with workers}
    | some db => ⟨db, change :: s.log, workers⟩

def step (p : AP2.Policy) (s : Runtime) (e : Action) := execute p s (plan s e)

def run (p : AP2.Policy) (s : Runtime) (events : List Action) :=
  events.foldl (step p) s

end Payments.Durable
