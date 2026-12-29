import Payments.CheckoutSafety

/-! Two independent journals during settlement. The payer commits a reservation
before invoking the facilitator. A retry can see the debit before it has a
local receipt. Each frame records both stores read after a worker has exited. -/
namespace Payments.Settlement
open Checkout

/-- A quote links AP2 cents to x402 atomic units. These amounts are never added
together. The projection is also the provider's durable debit payload. -/
structure Bill where
  key : String
  requestId : String
  operationRef : String
  network : String
  asset : String
  payTo : String
  atomic : Nat
  cents : Nat
  deriving DecidableEq

def bill (key : String) (r : Purchase) : Bill :=
  let t := r.order.terms
  ⟨key, r.order.requestId, r.operationRef, t.network, t.asset, t.payTo,
    t.amount, r.payment.amount⟩

structure Charge where
  tx : Nat
  bill : Bill
  deriving DecidableEq

/-- Tables are read newest first in their own commit orders. Acknowledgements
carry the original provider row number and the payer's reserved bill. -/
structure Snapshot where
  usage : AP2.Usage
  holds : List Bill
  charges : List Charge
  acknowledgements : List Charge
  deriving DecidableEq

def Snapshot.paid (v : Snapshot) := v.charges.map Charge.bill

structure Frame where
  request : Nat
  exitCode : Nat
  observed : Snapshot
  deriving DecidableEq

/-- The model reconstructs the full payer store from the request history.
Only the preflight verification of a submission is used to authorize a hold.
The simulated replies in checkout scripts do not represent provider debits. -/
structure State where
  payer : Store
  charges : List Charge := []
  receipts : List Charge := []

def State.view (s : State) : Snapshot :=
  ⟨s.payer.usage, s.payer.rows.map (fun r => bill r.key r.purchase), s.charges, s.receipts⟩

def initial (u : AP2.Usage) : State := { payer := { usage := u } }

def reserveOnce (p : AP2.Policy) (s : State) (a : Submission) : Option (String × State) :=
  match gate p s.payer a with
  | .admit k => some (k, {s with payer := reserve s.payer a k})
  | .cached _ => a.echo.validated.map (fun k => (k, s))
  | _ => none

/-- Provider idempotency. A matching bill reuses the existing transaction.
Only a previously reserved bill may reach this transition. -/
def debit (s : State) (b : Bill) : State :=
  if b ∈ s.view.paid then s
  else {s with charges := ⟨s.charges.length + 1, b⟩ :: s.charges}

def confirm (s : State) (b : Bill) : State :=
  match s.charges.find? (fun c => decide (c.bill = b)) with
  | none => s
  | some c => if c ∈ s.receipts then s else {s with receipts := c :: s.receipts}

/-- Codes 72/73 straddle the provider commit. Codes 74/75 straddle the
payer's acknowledgement commit. A known receipt short-circuits retries. -/
def settle (s : State) (b : Bill) (code : Nat) : Option State :=
  if b ∉ s.view.holds then none
  else if b ∈ s.receipts.map Charge.bill then
    if code = 0 then some s else none
  else if code = 72 then some s
  else if code = 73 ∨ code = 74 then some (debit s b)
  else if code = 0 ∨ code = 75 then some (confirm (debit s b) b)
  else none

/-- Codes 70/71 straddle the reservation commit. A preflight refusal exits
10 without calling the provider. A normal return exits 0. -/
def attempt (p : AP2.Policy) (s : State) (a : Submission) (code : Nat) : Option State :=
  match reserveOnce p s a with
  | none => if code = 10 then some s else none
  | some (key, held) =>
    if code = 70 then some s
    else if code = 71 then some held
    else settle held (bill key a.purchase) code

def diagnose (expected actual : Snapshot) : String :=
  if ¬(actual.paid.map Bill.key).Nodup then "duplicate_charge"
  else if ¬(actual.paid.map Bill.requestId).Nodup then "duplicate_business_charge"
  else if expected.usage ≠ actual.usage then "usage_mismatch"
  else if expected.holds ≠ actual.holds then "reservation_mismatch"
  else if expected.charges ≠ actual.charges then "provider_mismatch"
  else "acknowledgement_mismatch"

/-- Compare complete observations at every cut, including interrupted attempts.
The next prediction depends only on previously accepted state and input. -/
def firstFailure (p : AP2.Policy) (requests : List Submission) :
    State → List Frame → Nat → Option (Nat × String)
  | _, [], _ => none
  | s, f :: fs, i =>
    match requests[f.request]? with
    | none => some (i, "unknown_request")
    | some a =>
      match attempt p s a f.exitCode with
      | none => some (i, "impossible_exit")
      | some t =>
        if t.view = f.observed then firstFailure p requests t fs (i+1)
        else some (i, diagnose t.view f.observed)

def accepts (p : AP2.Policy) (u : AP2.Usage) (requests : List Submission)
    (frames : List Frame) : Bool :=
  decide (u.spent ≤ p.budgetCents ∧ u.uses ≤ p.maxUses) &&
    (firstFailure p requests (initial u) frames 0).isNone

end Payments.Settlement
