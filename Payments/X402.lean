import Payments.Ledger

/-!
Public x402ResourceServer calls in the authorization flow. The first and second
slots are possible facilitator observations. Only the slots the SDK actually
visits contribute to the evidence for delivery.
-/
namespace Payments.X402

inductive Verification where
  | valid | denied | httpError | timeout | malformed
  deriving DecidableEq, Repr

inductive Reply where
  | result (r : Response) (amount : Option Nat)
  | httpError (r : Response) (amount : Option Nat := none)
  | timeout | malformed
  deriving DecidableEq, Repr

/-- HTTPFacilitatorClient turns structured non-2xx replies into SettleError.
    The exception carries reason, network and transaction, but no success flag. -/
def Reply.retry : Reply → Bool
  | .result r _ => retryable r
  | .httpError r _ => r.errorReason == "settlement_pending" && r.transaction != ""
  | .timeout | .malformed => false

structure Script where
  verify : Verification
  first : Reply
  second : Reply
  deriving Repr

def verifyCalls (o a : Order) := if termsMatch o.terms a.terms then 1 else 0

def attempts (o a : Order) (s : Script) : List Reply :=
  if termsMatch o.terms a.terms && s.verify == .valid then
    if s.first.retry then [s.first, s.second] else [s.first]
  else []

theorem at_most_two (o a : Order) (s : Script) : (attempts o a s).length ≤ 2 := by
  unfold attempts
  split <;> simp_all <;> split <;> simp

theorem two_iff (o a : Order) (s : Script) :
    (attempts o a s).length = 2 ↔
      o.terms = a.terms ∧ s.verify = .valid ∧ s.first.retry = true := by
  unfold attempts termsMatch
  split <;> simp_all <;> grind

theorem no_settlement_iff (o a : Order) (s : Script) :
    attempts o a s = [] ↔ o.terms ≠ a.terms ∨ s.verify ≠ .valid := by
  unfold attempts termsMatch
  split <;> simp_all <;> grind

/-- Evidence retained at the HTTP boundary, including a first pending error
    that would be lost if only settlePayment's last result were recorded. -/
def Reply.evidence (o : Order) : Reply → Option Event
  | .result r amount =>
    if amount.all (· == o.terms.amount) then some (.report o r) else none
  | .httpError r amount =>
    if !r.success && amount.all (· == o.terms.amount) then some (.report o r) else none
  | .timeout => some .timeout
  | .malformed => none

def Reply.tx : Reply → String
  | .result r _ | .httpError r _ => r.transaction
  | .timeout | .malformed => ""

def receipts (o : Order) (xs : List Reply) : Option (List Event) := do
  match xs with
  | [r] => return [← r.evidence o]
  | [r,t] => return [← r.evidence o, .retry o r.tx, ← t.evidence o]
  | _ => none

def audit (m : Mandate) (o a : Order) (s : Script) : Option Phase := do
  let es ← receipts o (attempts o a s)
  run m o a (s.verify == .valid) es

/-- A settled verdict authorizes one matching delivery in the original ledger.
    This construction never sends a payment or marks a service delivered. -/
theorem safe_delivery {m : Mandate} {o a : Order} {s : Script} {tx : String}
    (h : audit m o a s = some (.settled tx)) :
    Authorized m o ∧ o = a ∧ s.verify = .valid ∧
    ∃ es, receipts o (attempts o a s) = some es ∧
      es.flatMap settlements = [(o,tx)] ∧ es.flatMap deliveries = [] ∧
      run m o a true (es ++ [.deliver o tx]) = some (.delivered tx) := by
  simp [audit, Option.bind_eq_some_iff] at h
  obtain ⟨es, he, hr⟩ := h
  obtain ⟨ha, ho, hv, ht⟩ := accepted_iff.mp hr
  refine ⟨ha, ho, beq_iff_eq.mp hv, es, he, (journals hr).1, (journals hr).2,
    accepted_iff.mpr ⟨ha, ho, rfl, ?_⟩⟩
  simp [List.foldlM_append, ht, step]

theorem mismatch_rejects (m : Mandate) (o a : Order) (s : Script) (h : o ≠ a) :
    audit m o a s = none := by
  unfold audit
  cases receipts o (attempts o a s) <;> simp [run, start, h]

theorem changed_tx_rejects (m : Mandate) (o a : Order) (s : Script)
    (h : s.first.retry = true) (r : Response) (amt : Option Nat)
    (hr : s.second = .result r amt) (ht : s.first.tx ≠ r.transaction) :
    audit m o a s = none := by
  cases hh : audit m o a s with
  | none => rfl
  | some q =>
    simp [audit, Option.bind_eq_some_iff] at hh
    obtain ⟨es, he, hv⟩ := hh
    obtain ⟨_, rfl, valid, steps⟩ := accepted_iff.mp hv
    have second : (Reply.result r amt).evidence o =
        if amt.all (· == o.terms.amount) then some (.report o r) else none := rfl
    simp [attempts, termsMatch, valid, h, hr, receipts, second, Option.bind_eq_some_iff] at he
    obtain ⟨first, _, last, ⟨_, rfl⟩, rfl⟩ := he
    simp [Option.bind_eq_some_iff] at steps
    obtain ⟨p, _, v, hx, hy⟩ := steps
    rw [(retry_bound hx).2.2] at hy
    exact (ht (pinned_transaction hy).1).elim


theorem wrong_amount_rejects (m : Mandate) (o a : Order) (s : Script)
    (r : Response) (amount : Nat) (hne : amount ≠ o.terms.amount)
    (h : (attempts o a s).getLast? = some (.result r (some amount))) :
    audit m o a s = none := by
  unfold audit
  have hb := at_most_two o a s
  generalize attempts o a s = xs at *
  match xs with
  | [] => simp at h
  | [x] | [_,x] =>
    simp at h
    subst x
    simp [receipts, Reply.evidence, hne]
  | _ :: _ :: _ :: _ => simp at hb

end Payments.X402
