import Payments.AP2
import Payments.Model

namespace Payments

abbrev Record := Order × String

def settlements : Event → List Record
  | .report a r => if r.success then [(a, r.transaction)] else []
  | _ => []

def deliveries : Event → List Record
  | .deliver a t => [(a, t)]
  | _ => []

def paid (o : Order) : Phase → List Record
  | .settled t | .delivered t => [(o, t)]
  | _ => []

def fulfilled (o : Order) : Phase → List Record
  | .delivered t => [(o, t)]
  | _ => []

theorem receive_records {o a : Order} {r : Response} {used : Bool} {q : Phase}
    (h : receive o a r used = some q) :
    settlements (.report a r) = paid o q ∧ fulfilled o q = [] := by
  unfold receive at h
  split at h
  · contradiction
  next bad =>
    have eq : o = a := by grind
    subst a
    split at h
    · split at h <;> cases h <;> simp_all [settlements, paid, fulfilled]
    · split at h <;> cases h <;> simp_all [settlements, paid, fulfilled]

theorem step_records {o : Order} {p q : Phase} {e : Event} (h : step o p e = some q) :
    paid o p ++ settlements e = paid o q ∧
    fulfilled o p ++ deliveries e = fulfilled o q := by
  cases p <;> cases e <;> simp [step] at h
  all_goals first
    | exact ⟨(receive_records h).1, (receive_records h).2.symm⟩
    | exact ⟨(receive_records h.2).1, (receive_records h.2).2.symm⟩
    | simp_all [paid, settlements, fulfilled, deliveries] <;> grind

theorem trace_records {o : Order} {p q : Phase} {es : List Event}
    (h : es.foldlM (step o) p = some q) :
    paid o p ++ es.flatMap settlements = paid o q ∧
    fulfilled o p ++ es.flatMap deliveries = fulfilled o q := by
  induction es generalizing p with
  | nil => simp at h; simp [h]
  | cons e es ih =>
    cases hs : step o p e with
    | none => simp [hs] at h
    | some v =>
      have ht := ih (p := v) (by simpa [hs] using h)
      rw [List.flatMap_cons, List.flatMap_cons, ← List.append_assoc, ← List.append_assoc,
        (step_records hs).1, (step_records hs).2]
      exact ht

theorem accepted_iff {m : Mandate} {o a : Order} {verified : Bool} {es : List Event} {p : Phase} :
    run m o a verified es = some p ↔
      Authorized m o ∧ o = a ∧ verified = true ∧ es.foldlM (step o) .awaiting = some p := by
  simp [run, start, and_assoc]

theorem journals {m : Mandate} {o a : Order} {verified : Bool} {es : List Event} {p : Phase}
    (h : run m o a verified es = some p) :
    es.flatMap settlements = paid o p ∧ es.flatMap deliveries = fulfilled o p :=
  trace_records (accepted_iff.mp h).2.2.2

theorem at_most_once {m : Mandate} {o a : Order} {v : Bool} {es : List Event} {p : Phase}
    (h : run m o a v es = some p) :
    (es.flatMap settlements).length ≤ 1 ∧ (es.flatMap deliveries).length ≤ 1 := by
  rw [(journals h).1, (journals h).2]
  cases p <;> simp [paid, fulfilled]

theorem settlement_authorized {m : Mandate} {o a actual : Order} {v : Bool}
    {es : List Event} {p : Phase} {tx : String} (h : run m o a v es = some p)
    (record : (actual, tx) ∈ es.flatMap settlements) :
    actual = a ∧ Authorized m actual := by
  rw [(journals h).1] at record
  have ha := accepted_iff.mp h
  cases p <;> simp [paid] at record <;> grind

theorem delivery_consistent {m : Mandate} {o a : Order} {v : Bool} {es : List Event}
    {p : Phase} (h : run m o a v es = some p) (d : es.flatMap deliveries ≠ []) :
    es.flatMap deliveries = es.flatMap settlements := by
  rw [(journals h).2] at d
  rw [(journals h).1, (journals h).2]
  cases p <;> simp_all [paid, fulfilled]

theorem pending_bound {o a : Order} {r : Response} {used b : Bool} {t : String}
    (h : receive o a r used = some (.pending t b)) :
    a = o ∧ t = r.transaction ∧ t ≠ "" ∧ r.network = o.terms.network ∧
    retryable r = true ∧ b = used := by
  unfold receive at h
  split at h <;> grind

theorem retry_bound {o a : Order} {p q : Phase} {t : String}
    (h : step o p (.retry a t) = some q) :
    p = .pending t false ∧ a = o ∧ q = .pending t true := by
  cases p with
  | pending tx b => cases b <;> simp [step] at h <;> grind
  | _ => simp [step] at h

theorem timeout_preserves {o : Order} {p q : Phase} (h : step o p .timeout = some q) :
    p = q := by
  cases p <;> simp [step] at h <;> assumption

theorem pinned_transaction {o a : Order} {r : Response} {tx : String} {used : Bool}
    {q : Phase} (h : step o (.pending tx used) (.report a r) = some q) :
    tx = r.transaction ∧ (q = .pending tx used ∨ q = .settled tx) := by
  simp [step, receive] at h
  grind

def retryBudget : Phase → Nat
  | .awaiting | .pending _ false => 1
  | _ => 0

def retryCost : Event → Nat
  | .retry _ _ => 1
  | _ => 0

theorem step_budget {o : Order} {p q : Phase} {e : Event} (h : step o p e = some q) :
    retryCost e + retryBudget q ≤ retryBudget p := by
  cases p with
  | awaiting =>
    cases e <;> simp [step] at h <;> cases q <;> simp [retryCost, retryBudget] <;> split <;> decide
  | pending t used =>
    cases e with
    | report a r =>
      rcases (pinned_transaction h).2 with rfl | rfl <;> simp [retryCost, retryBudget]
    | retry a tx =>
      obtain ⟨hp, _, rfl⟩ := retry_bound h
      rw [hp]
      simp [retryCost, retryBudget]
    | timeout => rw [timeout_preserves h]; simp [retryCost]
    | deliver => cases used <;> simp [step] at h
  | settled =>
    cases e <;> simp [step] at h
    obtain ⟨_, rfl⟩ := h
    exact Nat.le_refl _
  | delivered => cases e <;> simp [step] at h

theorem retry_limit {o : Order} {es : List Event} {p q : Phase}
    (h : es.foldlM (step o) p = some q) :
    (es.map retryCost).sum ≤ retryBudget p := by
  induction es generalizing p with
  | nil => simp
  | cons e es ih =>
    cases he : step o p e with
    | none => simp [he] at h
    | some v =>
      have ht := ih (p := v) (by simpa [he] using h)
      simpa using Nat.le_trans (Nat.add_le_add_left ht (retryCost e)) (step_budget he)

end Payments
