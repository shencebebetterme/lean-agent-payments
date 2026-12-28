import Std

namespace Payments

/-- Normalized x402 v2 requirements with empty extra. Amounts are atomic units. -/
structure Terms where
  scheme : String
  network : String
  asset : String
  payTo : String
  amount : Nat
  maxTimeoutSeconds : Nat
  deriving DecidableEq, Repr

structure Order where
  requestId : String
  resource : String
  terms : Terms
  deriving DecidableEq, Repr

/-- Trusted projection of checkout, merchant-to-address mapping and remaining allowance. -/
structure Mandate where
  requestId : String
  resource : String
  network : String
  asset : String
  payTo : String
  cap : Nat
  deriving Repr

def Authorized (m : Mandate) (o : Order) : Prop :=
  o.requestId = m.requestId ∧ o.resource = m.resource ∧
  o.terms.network = m.network ∧ o.terms.asset = m.asset ∧
  o.terms.payTo = m.payTo ∧ o.terms.amount ≤ m.cap ∧
  o.terms.scheme = "exact" ∧ 0 < o.terms.amount ∧ 0 < o.terms.maxTimeoutSeconds ∧
  o.requestId ≠ "" ∧ o.resource ≠ "" ∧ o.terms.network ≠ "" ∧
  o.terms.asset ≠ "" ∧ o.terms.payTo ≠ ""

instance (m : Mandate) (o : Order) : Decidable (Authorized m o) := by
  unfold Authorized
  infer_instance

def termsMatch (required accepted : Terms) := decide (required = accepted)

structure Response where
  success : Bool
  network : String
  transaction : String
  errorReason : String := ""
  deriving DecidableEq, Repr

/-- SDK result predicate. Network binding is an additional ledger check. -/
def retryable (r : Response) : Bool :=
  !r.success && r.errorReason == "settlement_pending" && r.transaction != ""

inductive Phase where
  | awaiting
  | pending (tx : String) (retried : Bool)
  | settled (tx : String)
  | delivered (tx : String)
  deriving DecidableEq, Repr

/-- Each record carries the business order retrieved by the host for this event. -/
inductive Event where
  | report (order : Order) (result : Response)
  | timeout
  | retry (order : Order) (tx : String)
  | deliver (order : Order) (tx : String)
  deriving Repr

def receive (o actual : Order) (r : Response) (retried : Bool) : Option Phase :=
  if o ≠ actual ∨ r.network ≠ o.terms.network ∨ r.transaction = "" then none
  else if r.success then
    if r.errorReason = "" then some (.settled r.transaction) else none
  else if retryable r then some (.pending r.transaction retried) else none

def step (o : Order) : Phase → Event → Option Phase
  | .awaiting, .report a r => receive o a r false
  | .pending t used, .report a r =>
    if t = r.transaction then receive o a r used else none
  | .pending t false, .retry a u =>
    if o = a ∧ t = u then some (.pending t true) else none
  | .awaiting, .timeout => some .awaiting
  | .pending t b, .timeout => some (.pending t b)
  | .settled t, .deliver a u =>
    if o = a ∧ t = u then some (.delivered t) else none
  | _, _ => none

/-- The host provides the verifier's result on this specific accepted order. -/
def start (m : Mandate) (o accepted : Order) (verified : Bool) : Bool :=
  decide (Authorized m o) && decide (o = accepted) && verified

def run (m : Mandate) (o accepted : Order) (verified : Bool) (events : List Event) :=
  if start m o accepted verified then events.foldlM (step o) Phase.awaiting else none

end Payments
