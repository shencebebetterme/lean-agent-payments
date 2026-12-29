import Payments.AP2
import Payments.Identifier
import Payments.X402

/-!
A host-side, serial audit of one authenticated principal and one AP2 policy.
A trusted quote links the checkout projection to the x402 tuple. An approved
payment reserves the whole amount once, including on an uncertain settlement.
-/
namespace Payments.Checkout
open X402

deriving instance DecidableEq for AP2.Payment, Mandate

structure Quote where
  mandate : Mandate
  merchantId : String
  instrument : String
  checkoutHash : String
  cents : Nat
  atomic : Nat
  method : String
  operationRef : String
  deriving Repr, DecidableEq

/-- The fingerprint is the normalized payload itself. It excludes the simulated
    facilitator answers, which can change on a replay. -/
structure Purchase where
  quote : Quote
  payment : AP2.Payment
  order : Order
  accepted : Order
  method : String
  operationRef : String
  deriving Repr, DecidableEq

def Bound (r : Purchase) : Prop :=
  Authorized r.quote.mandate r.order ∧ r.order = r.accepted ∧
  r.payment.payee.id = r.quote.merchantId ∧ r.quote.merchantId ≠ "" ∧
  r.payment.instrument = r.quote.instrument ∧ r.quote.instrument ≠ "" ∧
  r.payment.openCheckoutHash = r.quote.checkoutHash ∧
  r.payment.currency = "USD" ∧ r.payment.amount = r.quote.cents ∧ 0 < r.quote.cents ∧
  r.order.terms.amount = r.quote.atomic ∧
  r.method = r.quote.method ∧ (r.method = "GET" ∨ r.method = "POST") ∧
  r.operationRef = r.quote.operationRef ∧ r.operationRef ≠ ""

instance (r : Purchase) : Decidable (Bound r) := by unfold Bound; infer_instance

structure Submission where
  echo : Identifier.Echo
  purchase : Purchase
  script : Script
  deriving Repr

abbrev Tx := String × String

inductive Outcome where
  | ready (tx : Tx)
  | pending (tx : Tx)
  | awaiting
  | review
  | reusedTx (tx : Tx)
  deriving Repr, DecidableEq

def Outcome.permit : Outcome → Option Tx
  | .ready tx => some tx
  | _ => none

structure Reservation where
  key : String
  purchase : Purchase
  outcome : Outcome
  reports : List Tx
  deriving Repr, DecidableEq

def Reservation.business (e : Reservation) := e.purchase.order.requestId
def Reservation.permit (e : Reservation) := e.outcome.permit

structure Store where
  usage : AP2.Usage
  rows : List Reservation := []
  deriving Repr, DecidableEq

def Store.keys (s : Store) := s.rows.map Reservation.key
def Store.business (s : Store) := s.rows.map Reservation.business
def Store.permits (s : Store) := s.rows.filterMap Reservation.permit
def Store.seen (s : Store) := s.permits ++ s.rows.flatMap Reservation.reports

inductive Gate where
  | invalidIdentifier | conflict | duplicateRequest | unbound
  | exactDenied | sdkDenied | verificationFailed
  | cached (status : Outcome)
  | admit (key : String)
  deriving Repr, DecidableEq

/-- A repeated identifier is resolved before any new authorization or settlement.
    A request ID is also single-use under any other payment identifier. -/
def gate (p : AP2.Policy) (s : Store) (a : Submission) : Gate :=
  match a.echo.validated with
  | none => .invalidIdentifier
  | some id =>
    if id ∈ s.keys then
      match s.rows.find? (fun e => e.key == id) with
      | some e => if e.purchase = a.purchase then .cached e.outcome else .conflict
      | none => .conflict
    else if a.purchase.order.requestId ∈ s.business then .duplicateRequest
    else if ¬ Bound a.purchase then .unbound
    else if !AP2.check p s.usage a.purchase.payment then .exactDenied
    else if !AP2.sdkCheck p s.usage a.purchase.payment then .sdkDenied
    else if a.script.verify != .valid then .verificationFailed
    else .admit id

def reports (a : Submission) : List Tx :=
  (attempts a.purchase.order a.purchase.accepted a.script).filterMap fun r =>
    match r with
    | .result resp _ | .httpError resp _ =>
      if resp.transaction = "" then none else some (resp.network,resp.transaction)
    | _ => none

def auditPhase (a : Submission) :=
  audit a.purchase.quote.mandate a.purchase.order a.purchase.accepted a.script

/-- This profile requires explicit amount evidence for automatic delivery. -/
def finalAmount (a : Submission) :=
  match (attempts a.purchase.order a.purchase.accepted a.script).getLast? with
  | some (.result _ amt) => amt
  | _ => none

def classify (s : Store) (a : Submission) : Outcome :=
  let token := fun tx => (a.purchase.order.terms.network,tx)
  match auditPhase a with
  | some (.settled tx) =>
    if finalAmount a ≠ some a.purchase.order.terms.amount then .review
    else if token tx ∈ s.seen then .reusedTx (token tx)
    else .ready (token tx)
  | some (.pending tx _) => .pending (token tx)
  | some .awaiting => .awaiting
  | _ => .review

def reserve (s : Store) (a : Submission) (id : String) : Store :=
  ⟨s.usage.add a.purchase.payment, ⟨id, a.purchase, classify s a, reports a⟩ :: s.rows⟩

def advance (p : AP2.Policy) (s : Store) (a : Submission) :=
  match gate p s a with
  | .admit id => reserve s a id
  | _ => s

/-- Returned only at the first transition to a fresh settled outcome. -/
def permit (p : AP2.Policy) (s : Store) (a : Submission) :=
  match gate p s a with
  | .admit _ => (classify s a).permit
  | _ => none

theorem gate_iff (p : AP2.Policy) (s : Store) (a : Submission) (id : String) :
    gate p s a = .admit id ↔
      a.echo.validated = some id ∧ id ∉ s.keys ∧ a.purchase.order.requestId ∉ s.business ∧
      Bound a.purchase ∧ AP2.Allowed p s.usage a.purchase.payment ∧
      AP2.sdkCheck p s.usage a.purchase.payment ∧ a.script.verify = .valid := by
  rw [← AP2.check_iff]
  unfold gate
  cases a.echo.validated with
  | none => simp
  | some i =>
    by_cases h : i ∈ s.keys
    · simp only [h, ↓reduceIte]
      split <;> grind
    · simp [h]
      grind

theorem replay {p : AP2.Policy} {s : Store} {a : Submission} {id : String}
    (hk : a.echo.validated = some id) (h : id ∈ s.keys ∨ a.purchase.order.requestId ∈ s.business) :
    advance p s a = s ∧ permit p s a = none := by
  have no (key : String) : gate p s a ≠ .admit key := by
    intro ha
    have h' := (gate_iff ..).mp ha
    grind
  unfold advance permit
  cases he : gate p s a <;> simp <;> exact (no _ he).elim

theorem classify_iff (s : Store) (a : Submission) (tx : Tx) :
    (classify s a).permit = some tx ↔
      auditPhase a = some (.settled tx.2) ∧ tx.1 = a.purchase.order.terms.network ∧
      finalAmount a = some a.purchase.order.terms.amount ∧ tx ∉ s.seen := by
  unfold classify
  split <;> simp [Outcome.permit] <;> grind [Outcome.permit]

end Payments.Checkout
