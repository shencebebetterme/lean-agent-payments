import Payments.Checkout
import Payments.Budget

namespace Payments.Checkout
open X402

/-- A later success cannot erase an inconsistent earlier HTTP error body.
The SDK still performs the retry. The ledger must have usable evidence
for both visited responses before a permit is possible. -/
private theorem receipt_member {o : Order} {es : List Event} {xs : List Reply}
    (h : receipts o xs = some es) {reply : Reply} (member : reply ∈ xs) :
    ∃ event, reply.evidence o = some event := by
  match xs with
  | [] => simp at member
  | [x] =>
    simp [receipts, Option.bind_eq_some_iff] at h
    obtain ⟨event, he, _⟩ := h
    simp only [List.mem_singleton] at member
    exact ⟨event, member.symm ▸ he⟩
  | [x, y] =>
    simp [receipts, Option.bind_eq_some_iff] at h
    obtain ⟨first, hf, last, hl, _⟩ := h
    simp at member
    rcases member with rfl | rfl
    · exact ⟨first, hf⟩
    · exact ⟨last, hl⟩
  | _ :: _ :: _ :: _ => simp [receipts] at h

/-- Each permit has a valid identifier, live AP2 approval in both arithmetic
    profiles, a bound quote, explicit monetary evidence, and one settlement.
    The matching delivery completes the original order ledger. -/
theorem permit_sound {p : AP2.Policy} {s : Store} {a : Submission} {tx : Tx}
    (h : permit p s a = some tx) :
    let r := a.purchase
    (∃ id, a.echo.validated = some id ∧ Identifier.Valid id ∧ id ∉ s.keys) ∧
    r.order.requestId ∉ s.business ∧ Bound r ∧ AP2.Allowed p s.usage r.payment ∧
    AP2.sdkCheck p s.usage r.payment ∧ a.script.verify = .valid ∧
    tx ∉ s.seen ∧ tx.1 = r.order.terms.network ∧ finalAmount a = some r.order.terms.amount ∧
    ∃ es, receipts r.order (attempts r.order r.accepted a.script) = some es ∧
      es.flatMap settlements = [(r.order, tx.2)] ∧
      run r.quote.mandate r.order r.accepted true (es ++ [.deliver r.order tx.2]) =
        some (.delivered tx.2) := by
  unfold permit at h
  cases hg : gate p s a <;> rw [hg] at h <;> try contradiction
  obtain ⟨hi,hk,hb,hl,hp,hs,hv⟩ := (gate_iff ..).mp hg
  obtain ⟨ha,hn,hm,hf⟩ := (classify_iff ..).mp h
  obtain ⟨_,_,_,es,he,hj,_,hd⟩ := safe_delivery ha
  exact ⟨⟨_,hi,((Identifier.validated_iff ..).mp hi).2,hk⟩,hb,hl,hp,hs,hv,hf,hn,hm,es,he,hj,hd⟩

theorem permitted_http_error {p : AP2.Policy} {s : Store} {a : Submission} {tx : Tx}
    (h : permit p s a = some tx) {r : Response} {amount : Option Nat}
    (seen : .httpError r amount ∈ attempts a.purchase.order a.purchase.accepted a.script) :
    r.success = false ∧ amount.all (· == a.purchase.order.terms.amount) = true := by
  obtain ⟨_, _, _, _, _, _, _, _, _, _, hr, _⟩ := permit_sound h
  obtain ⟨_, he⟩ := receipt_member hr seen
  simp [Reply.evidence] at he
  exact he.1

/-- Every reservation, including uncertain settlement, uses at most the
    smaller of the exact and SDK-converted caps. -/
theorem gate_budget {p : AP2.Policy} {s : Store} {a : Submission} {id : String}
    (h : gate p s a = .admit id) :
    s.usage.spent + a.purchase.payment.amount ≤ min p.budgetCents (AP2.sdkCents p.budgetCents) := by
  obtain ⟨_,_,_,_,ha,hb,_⟩ := (gate_iff ..).mp h
  have hh := (AP2.conservative_iff ..).mp ⟨(AP2.check_iff ..).mpr ha,hb⟩
  exact hh.2.2.2.2.2.2.2.2

/-- The usage snapshot includes earlier host reservations at the start of this log. -/
def Invariant (p : AP2.Policy) (prior : AP2.Usage) (s : Store) : Prop :=
  AP2.Within p s.usage ∧
  s.usage.spent = prior.spent + (s.rows.map (fun e => e.purchase.payment.amount)).sum ∧
  s.usage.uses = prior.uses + s.rows.length ∧
  s.keys.Nodup ∧ s.business.Nodup ∧ s.permits.Nodup

theorem reserve_safe {p : AP2.Policy} {prior : AP2.Usage} {s : Store} {a : Submission} {id : String}
    (hs : Invariant p prior s) (hg : gate p s a = .admit id) :
    Invariant p prior (reserve s a id) := by
  obtain ⟨_,he,hu,hk,hb,ht⟩ := hs
  obtain ⟨_,hi,hr,_,hp,_,_⟩ := (gate_iff ..).mp hg
  refine ⟨?_,?_,?_,?_,?_,?_⟩
  · unfold AP2.Allowed at hp
    simp [reserve, AP2.Within, AP2.Usage.add]
    omega
  · simp [reserve, AP2.Usage.add]; omega
  · simp [reserve, AP2.Usage.add]; omega
  · exact List.nodup_cons.mpr ⟨hi,hk⟩
  · exact List.nodup_cons.mpr ⟨hr,hb⟩
  · change (List.filterMap Reservation.permit (_ :: s.rows)).Nodup
    rw [List.filterMap_cons]
    simp only [Reservation.permit]
    cases hx : (classify s a).permit with
    | none => exact ht
    | some t =>
      have hn := ((classify_iff ..).mp hx).2.2.2
      exact List.nodup_cons.mpr ⟨fun h => hn (List.mem_append_left _ h), ht⟩

theorem trace_safe (p : AP2.Policy) (prior : AP2.Usage) (xs : List Submission)
    (h : AP2.Within p prior) :
    Invariant p prior (xs.foldl (advance p) {usage := prior}) := by
  suffices ∀ s, Invariant p prior s → Invariant p prior (xs.foldl (advance p) s) by
    exact this _ (by simp [Invariant, h, Store.keys, Store.business, Store.permits])
  induction xs with
  | nil => exact fun _ h => h
  | cons a xs ih =>
    intro s hs
    apply ih
    unfold advance
    cases hg : gate p s a <;> first | exact hs | exact reserve_safe hs hg

/-- A payment ID, business request ID and observed transactions stay reserved
    across subsequent steps, including timeouts and cached responses. -/
theorem remembers (p : AP2.Policy) (s : Store) (xs : List Submission) :
    let t := xs.foldl (advance p) s
    s.keys ⊆ t.keys ∧ s.business ⊆ t.business ∧ s.seen ⊆ t.seen := by
  induction xs generalizing s with
  | nil => exact ⟨List.Subset.refl _, List.Subset.refl _, List.Subset.refl _⟩
  | cons a xs ih =>
    simp only [List.foldl_cons]
    obtain ⟨hk,hb,ht⟩ := ih (advance p s a)
    refine ⟨List.Subset.trans ?_ hk, List.Subset.trans ?_ hb, List.Subset.trans ?_ ht⟩
    · unfold advance
      cases gate p s a <;> simp [Store.keys, reserve]
    · unfold advance
      cases gate p s a <;> simp [Store.business, reserve]
    · intro tx h
      unfold advance
      cases gate p s a <;> try exact h
      simp [Store.seen, Store.permits, reserve] at h ⊢
      grind

theorem no_second_permit {p : AP2.Policy} {s : Store} {a b : Submission} {tx : Tx}
    (h : permit p s a = some tx) (xs : List Submission)
    (same : b.purchase.order.requestId = a.purchase.order.requestId) :
    let t := xs.foldl (advance p) (advance p s a)
    permit p t b = none ∧ advance p t b = t := by
  let t := xs.foldl (advance p) (advance p s a)
  have held : b.purchase.order.requestId ∈ t.business := by
    apply (remembers p (advance p s a) xs).2.1
    unfold permit at h
    unfold advance
    cases hg : gate p s a <;> rw [hg] at h <;> try contradiction
    exact List.mem_cons.mpr (.inl same)
  have no (id : String) : gate p t b ≠ .admit id :=
    fun ha => ((gate_iff ..).mp ha).2.2.1 held
  change permit p t b = none ∧ advance p t b = t
  unfold permit advance
  cases he : gate p t b <;> simp <;> exact (no _ he).elim

end Payments.Checkout
