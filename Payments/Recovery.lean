import Payments.DurableSafety

/-!
Recovery, optimistic worker conflicts and replay after the receiver has
committed but the acknowledgement was lost.
-/
namespace Payments.Durable
open Checkout

variable {p : AP2.Policy} {prior : AP2.Usage} {s : Runtime}
  {d d' : Database} {w : Write} {log : List Write} {t : Ticket}

theorem boot_consistent (h : boot p prior log = some s) : Runtime.consistent p prior s := by
  obtain ⟨d,hd,rfl⟩ := Option.map_eq_some_iff.mp h
  exact hd

theorem step_consistent (h : Runtime.consistent p prior s) (e : Action) :
    Runtime.consistent p prior (step p s e) := by
  unfold step
  cases plan s e with
  | quiet => exact h
  | write workers change =>
    cases hw : persist p s.db change with
    | none => simpa only [execute, hw] using
        (show Runtime.consistent p prior {s with workers} from h)
    | some after =>
      unfold Runtime.consistent at *
      simp [execute,hw,restore_cons,h]

theorem run_consistent (h : Runtime.consistent p prior s) (es : List Action) :
    Runtime.consistent p prior (run p s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih (step_consistent h e)

/-- This includes all prefixes, unfinished attempts and any number of restarts. -/
theorem run_safe (hu : AP2.Within p prior) (hb : boot p prior log = some s) (es : List Action) :
    Sound p prior (run p s es).db :=
  restore_sound hu (run_consistent (boot_consistent hb) es)

/-- The model can forget all volatile work at restart. Reopening the journal
    reconstructs exactly that state. -/
theorem reboot_exact (h : Runtime.consistent p prior s) :
    boot p prior s.log = some (step p s .restart) := by
  unfold Runtime.consistent at h
  simp [boot,h]
  rfl

/-- A new process can replay any suffix from a checkpoint taken at the cut. -/
theorem cut_resume (h : Runtime.consistent p prior s) (xs ys : List Action) :
    (boot p prior (run p s xs).log).map (fun r => run p r ys) =
      some (run p s (xs ++ .restart :: ys)) := by
  rw [reboot_exact (run_consistent h xs)]
  simp [run,List.foldl_append]

theorem commit_wins {who key : String} {a : Input}
    (staged : s.workers who = some ⟨s.db.version, a⟩)
    (admit : gate p s.db.store a.body = .admit key) :
    step p s (.commit who a.origin) =
      ⟨{s.db with store := reserve s.db.store a.body key},
        .reserve a :: s.log, put s.workers who none⟩ := by
  simp [step,plan,staged,execute,persist,admit]

theorem stale_discards {who : String} {q : Prepared}
    (staged : s.workers who = some q) (changed : q.atVersion ≠ s.db.version) :
    step p s (.commit who q.input.origin) = {s with workers := put s.workers who none} := by
  simp [step,plan,staged,changed,execute]

/-- Two workers prepared against the same budget version. Once one succeeds,
    consuming the other's stale attempt cannot reserve or emit anything, even
    if its payment key and business ID are distinct. -/
theorem race_lost {who rival key : String} {a b : Input}
    (hne : rival ≠ who) (first : s.workers who = some ⟨s.db.version, a⟩)
    (second : s.workers rival = some ⟨s.db.version, b⟩)
    (admit : gate p s.db.store a.body = .admit key) :
    let won := step p s (.commit who a.origin)
    step p won (.commit rival b.origin) = {won with workers := put won.workers rival none} := by
  rw [commit_wins first admit]
  apply stale_discards (q := ⟨s.db.version,b⟩)
  · simp [put,hne,second]
  · simp [Database.version,reserve]

theorem crash_discards (p : AP2.Policy) (s : Runtime) (who : String) (slot : Nat) :
    step p (step p s (.crash who)) (.commit who slot) = step p s (.crash who) := by
  simp [step,plan,execute,put]

private theorem receipt_grows (h : persist p d w = some d') : d.received ⊆ d'.received := by
  cases w with
  | reserve a =>
    cases hg : gate p d.store a.body <;> simp [persist, hg] at h
    subst d'
    exact List.Subset.refl _
  | receive t | ack t =>
    simp only [persist] at h
    split at h <;> simp at h
    subst d'
    first | exact List.Subset.refl _ | exact List.subset_cons_of_subset _ (List.Subset.refl _)

theorem remembers_receipts (p : AP2.Policy) (s : Runtime) (es : List Action) :
    s.db.received ⊆ (run p s es).db.received := by
  induction es generalizing s with
  | nil => exact List.Subset.refl _
  | cons e es ih =>
    refine List.Subset.trans ?_ (ih (step p s e))
    unfold step
    cases plan s e with
    | quiet => exact List.Subset.refl _
    | write workers change =>
      cases hw : persist p s.db change with
      | none =>
        simp only [execute, hw]
        exact List.Subset.refl _
      | some after =>
        simp only [execute, hw]
        exact receipt_grows hw

/-- A crash between delivery and acknowledgement permits redelivery of
    the ticket. No new receiver effect can occur, even after other writes. -/
theorem retry_no_effect (p : AP2.Policy) (h : t ∈ s.db.received) (es : List Action) :
    step p (run p s es) (.receive t) = run p s es := by
  have seen := remembers_receipts p s es h
  simp [step,plan,execute,persist,seen]

theorem early_ack (p : AP2.Policy) (h : t ∉ s.db.received) :
    step p s (.ack t) = s := by
  simp [step,plan,execute,persist,h]

theorem reconcile (p : AP2.Policy) (h : t ∈ s.db.received) (openAck : t ∉ s.db.acked) :
    (step p s (.ack t)).db = {s.db with acked := t :: s.db.acked} ∧
    t ∉ (step p s (.ack t)).db.outbox := by
  simp [step,plan,execute,persist,h,openAck,Database.outbox]

/-- A fresh permit in a step response. Replaying a cached ready order does
    not emit the original permit a second time. -/
def emitted (p : AP2.Policy) (s : Runtime) (e : Action) : Option Ticket :=
  match plan s e with
  | .write _ (.reserve a) =>
    match gate p s.db.store a.body with
    | .admit key => (classify s.db.store a.body).permit.map (ticket key a.body.purchase)
    | _ => none
  | _ => none

theorem issued_step (p : AP2.Policy) (s : Runtime) (e : Action) :
    (step p s e).db.issued = (emitted p s e).toList ++ s.db.issued := by
  unfold step emitted
  cases plan s e with
  | quiet => rfl
  | write workers w =>
    cases w with
    | reserve a =>
      cases hg : gate p s.db.store a.body <;> simp [execute,persist,hg]
      simp only [Database.issued, reserve, List.filterMap_cons, grant, Reservation.permit]
      cases (classify s.db.store a.body).permit <;> rfl
    | receive t | ack t =>
      simp only [execute,persist]
      split
      · rfl
      · rename_i hw
        split at hw <;> cases hw
        rfl

def emissions (p : AP2.Policy) (s : Runtime) : List Action → List Ticket
  | [] => []
  | e :: es => (emitted p s e).toList ++ emissions p (step p s e) es

theorem issued_trace (p : AP2.Policy) (s : Runtime) (es : List Action) :
    (run p s es).db.issued = (emissions p s es).reverse ++ s.db.issued := by
  induction es generalizing s with
  | nil => simp [run,emissions]
  | cons e es ih =>
    change (run p (step p s e) es).db.issued = _
    rw [ih,issued_step]
    simp [emissions]
    cases emitted p s e <;> rfl

/-- Uniqueness holds across a checkpoint boundary and for the actual permit
    sequence shown in the timeline, including any worker crashes and retries. -/
theorem permit_once (hu : AP2.Within p prior) (hb : boot p prior log = some s)
    (es : List Action) : Unique ((emissions p s es).reverse ++ s.db.issued) := by
  rw [← issued_trace]
  exact (run_safe hu hb es).unique_grants

end Payments.Durable
