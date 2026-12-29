import Payments.Settlement

/-! Guarantees about the *observed* payer and provider tables. We reason
about committed debits, even when there is no acknowledgement at the payer. -/
namespace Payments.Settlement
open Checkout

def usageBefore (u : AP2.Usage) (older : List Bill) : AP2.Usage :=
  ⟨u.spent + (older.map Bill.cents).sum, u.uses + older.length⟩

def AuthorizedHold (p : AP2.Policy) (usage : AP2.Usage) (requests : List Submission)
    (b : Bill) : Prop :=
  ∃ a ∈ requests,
    a.echo.validated = some b.key ∧ Identifier.Valid b.key ∧
    b = bill b.key a.purchase ∧ Bound a.purchase ∧ a.script.verify = .valid ∧
    AP2.Allowed p usage a.purchase.payment ∧ AP2.sdkCheck p usage a.purchase.payment ∧
    usage.spent + b.cents ≤ min p.budgetCents (AP2.sdkCents p.budgetCents)

/-- Each hold must pass both AP2 checks at its actual position in the payer
journal. All older reservations still count, including those with no debit. -/
def Admissions (p : AP2.Policy) (u : AP2.Usage) (requests : List Submission)
    (holds : List Bill) : Prop :=
  ∀ newer b older, holds = newer ++ b :: older →
    AuthorizedHold p (usageBefore u older) requests b

/-- The billed amount is the cents side of each charge's authorized quote.
The corresponding network, asset, destination and atomic amount must agree
with that same reservation. The opening usage may predate this history. -/
structure Covered (p : AP2.Policy) (u : AP2.Usage) (requests : List Submission)
    (v : Snapshot) : Prop where
  allowed : Admissions p u requests v.holds
  within : AP2.Within p v.usage
  reserved : v.usage.spent = u.spent + (v.holds.map Bill.cents).sum
  uses : v.usage.uses = u.uses + v.holds.length
  heldOnce : (v.holds.map Bill.key).Nodup
  heldByOrder : (v.holds.map Bill.requestId).Nodup
  backed : v.paid ⊆ v.holds
  once : (v.paid.map Bill.key).Nodup
  oncePerOrder : (v.paid.map Bill.requestId).Nodup
  charged : u.spent + (v.paid.map Bill.cents).sum ≤ v.usage.spent
  sequence : v.charges.map Charge.tx = (List.range' 1 v.charges.length).reverse
  receipted : v.acknowledgements ⊆ v.charges
  receiptOnce : v.acknowledgements.Nodup

/-- At the latest admitted hold both the exact and the SDK-rounded budget
bounds apply. An opening balance with no new admission has no SDK check. -/
theorem Covered.dual_limit {p u requests v} (h : Covered p u requests v) (has : v.holds ≠ []) :
    v.usage.spent ≤ min p.budgetCents (AP2.sdkCents p.budgetCents) := by
  cases he : v.holds with
  | nil => exact (has he).elim
  | cons b older =>
    obtain ⟨_, _, _, _, _, _, _, _, _, cap⟩ := h.allowed [] b older he
    rw [h.reserved, he, List.map_cons, List.sum_cons]
    simp only [usageBefore] at cap
    omega

/-- A later snapshot must retain every row in order, including debits whose
responses were lost. Each table is ordered independently, newest first. -/
structure Extends (earlier later : Snapshot) : Prop where
  holds : earlier.holds <:+ later.holds
  charges : earlier.charges <:+ later.charges
  receipts : earlier.acknowledgements <:+ later.acknowledgements

theorem Extends.refl (v : Snapshot) : Extends v v :=
  ⟨List.suffix_rfl, List.suffix_rfl, List.suffix_rfl⟩

theorem Extends.trans {a b c : Snapshot} (ab : Extends a b) (bc : Extends b c) : Extends a c :=
  ⟨ab.holds.trans bc.holds, ab.charges.trans bc.charges, ab.receipts.trans bc.receipts⟩

structure SafeTrace (p : AP2.Policy) (u : AP2.Usage) (requests : List Submission)
    (frames : List Frame) : Prop where
  every : ∀ f ∈ frames, Covered p u requests f.observed
  retained : frames.Pairwise (fun a b => Extends a.observed b.observed)

private theorem nodup_of_map {α β : Type} {xs : List α} {f : α → β}
    (h : (xs.map f).Nodup) : xs.Nodup := by
  rw [List.Nodup, List.pairwise_map] at h
  exact h.imp fun ne eq => ne (congrArg f eq)

private theorem unique_on {α β : Type} {xs : List α} {f : α → β}
    (distinct : (xs.map f).Nodup) :
    ∀ ⦃x⦄, x ∈ xs → ∀ ⦃y⦄, y ∈ xs → f x = f y → x = y := by
  rw [List.Nodup, List.pairwise_map] at distinct
  exact List.Pairwise.forall_of_forall_of_flip (R := fun x y => f x = f y → x = y)
    (fun _ _ _ => rfl) (distinct.imp fun h e => (h e).elim)
    (distinct.imp fun h e => (h e.symm).elim)

/-- A subset can arrive in a different order. A duplicate-free subset still
inherits each unique identity projection of the original list. -/
private theorem restrict {xs ys : List Bill} {f : Bill → String}
    (distinct : (ys.map f).Nodup) (sub : xs ⊆ ys) (once : xs.Nodup) :
    (xs.map f).Nodup := by
  rw [List.Nodup, List.pairwise_map]
  exact once.imp_of_mem fun ha hb hne eq => hne (unique_on distinct (sub ha) (sub hb) eq)

private theorem sum_perm {xs ys : List Nat} (h : xs.Perm ys) : xs.sum = ys.sum := by
  induction h with
  | nil => rfl
  | cons _ _ ih => simp only [List.sum_cons, ih]
  | swap => simp only [List.sum_cons, Nat.add_left_comm]
  | trans _ _ a b => exact a.trans b

/-- Debit order need not be a prefix, or even a subsequence, of reservation
order. Match complete rows and account for every unpaired row. -/
private theorem partition_total {α : Type} [DecidableEq α] (value : α → Nat)
    {all paid : List α} (invoices : all.Nodup) (settled : paid.Nodup) (sub : paid ⊆ all) :
    (all.map value).sum = (paid.map value).sum +
      ((all.filter (fun x => !decide (x ∈ paid))).map value).sum := by
  have matched : paid.Perm (all.filter (fun x => decide (x ∈ paid))) := by
    apply (List.perm_ext_iff_of_nodup settled (invoices.sublist List.filter_sublist)).mpr
    intro x
    simp only [List.mem_filter, decide_eq_true_eq]
    exact ⟨fun hx => ⟨sub hx, hx⟩, And.right⟩
  have same := (matched.append_right _).trans
    (List.filter_append_perm (fun x => decide (x ∈ paid)) all)
  simpa only [List.map_append, List.sum_append] using (sum_perm (same.map value)).symm

def Charge.cents (c : Charge) := c.bill.cents

/-- Committed debits with no payer receipt at this cut. -/
def Snapshot.unconfirmed (v : Snapshot) :=
  v.charges.filter (fun c => !decide (c ∈ v.acknowledgements))

/-- Reservations for which the provider has no committed debit at this cut. -/
def Snapshot.uncharged (v : Snapshot) := v.holds.filter (fun b => !decide (b ∈ v.paid))

/-- Exact accounting, including both kinds of in-flight work. -/
theorem Covered.balance {p u requests v} (h : Covered p u requests v) :
    v.usage.spent = u.spent + (v.acknowledgements.map Charge.cents).sum +
      (v.unconfirmed.map Charge.cents).sum + (v.uncharged.map Bill.cents).sum := by
  have paid := nodup_of_map h.once
  have first := partition_total Bill.cents (nodup_of_map h.heldOnce) paid h.backed
  have second := partition_total Charge.cents (nodup_of_map (f := Charge.bill) paid)
    h.receiptOnce h.receipted
  have total : (v.paid.map Bill.cents).sum = (v.charges.map Charge.cents).sum := by
    rw [Snapshot.paid, List.map_map]
    rfl
  rw [h.reserved, first, total, second]
  simp only [Snapshot.unconfirmed, Snapshot.uncharged, Nat.add_assoc]

/-- Even across different process exits, matching either identity forces
equality of the complete provider row, including transaction number. -/
theorem SafeTrace.same_charge {p u requests frames} (h : SafeTrace p u requests frames)
    {a b : Frame} (ha : a ∈ frames) (hb : b ∈ frames) {x y : Charge}
    (hx : x ∈ a.observed.charges) (hy : y ∈ b.observed.charges)
    (same : x.bill.key = y.bill.key ∨ x.bill.requestId = y.bill.requestId) : x = y := by
  let related := fun (i j : Frame) =>
    i.observed.charges ⊆ j.observed.charges ∨ j.observed.charges ⊆ i.observed.charges
  have comparable : related a b :=
    List.Pairwise.forall_of_forall_of_flip (R := related)
      (fun _ _ => .inl (List.Subset.refl _)) (h.retained.imp fun g => .inl g.charges.subset)
      (h.retained.imp fun g => .inr g.charges.subset) ha hb
  obtain ⟨f, hf, xmem, ymem⟩ : ∃ f ∈ frames, x ∈ f.observed.charges ∧ y ∈ f.observed.charges :=
    comparable.elim (fun ab => ⟨b, hb, ab hx, hy⟩) (fun ba => ⟨a, ha, hx, ba hy⟩)
  rcases same with k | id
  · have unique := (h.every f hf).once
    rw [Snapshot.paid, List.map_map] at unique
    exact unique_on unique xmem ymem k
  · have unique := (h.every f hf).oncePerOrder
    rw [Snapshot.paid, List.map_map] at unique
    exact unique_on unique xmem ymem id

private structure Inv (p : AP2.Policy) (u : AP2.Usage) (requests : List Submission)
    (s : State) : Prop where
  payer : Invariant p u s.payer
  auth : Admissions p u requests s.view.holds
  backed : s.view.paid ⊆ s.view.holds
  paidOnce : s.view.paid.Nodup
  sequence : s.charges.map Charge.tx = (List.range' 1 s.charges.length).reverse
  receipts : s.receipts ⊆ s.charges
  receiptOnce : s.receipts.Nodup

variable {p : AP2.Policy} {u : AP2.Usage} {requests : List Submission}
  {s t : State} {a : Submission} {b : Bill} {key : String} {code : Nat}

private theorem Inv.covered (hs : Inv p u requests s) : Covered p u requests s.view := by
  obtain ⟨within, spent, uses, keys, orders, _⟩ := hs.payer
  have total : s.view.usage.spent = u.spent + (s.view.holds.map Bill.cents).sum := by
    simpa only [State.view, List.map_map, Function.comp_def, bill] using spent
  have byKey : (s.view.holds.map Bill.key).Nodup := by
    simpa only [State.view, List.map_map, Function.comp_def, bill, Store.keys] using keys
  have byOrder : (s.view.holds.map Bill.requestId).Nodup := by
    simp only [State.view, List.map_map, Function.comp_def, bill]
    exact orders
  refine ⟨hs.auth, within, total, ?_, byKey, byOrder, hs.backed,
    restrict byKey hs.backed hs.paidOnce, restrict byOrder hs.backed hs.paidOnce, ?_,
    hs.sequence, hs.receipts, hs.receiptOnce⟩
  · simpa only [State.view, List.length_map] using uses
  · rw [total, partition_total Bill.cents (nodup_of_map byKey) hs.paidOnce hs.backed]
    omega

private theorem Inv.hold (hs : Inv p u requests s) (hm : a ∈ requests)
    (hg : gate p s.payer a = .admit key) :
    Inv p u requests {s with payer := reserve s.payer a key} := by
  refine ⟨reserve_safe hs.payer hg, ?_, List.subset_cons_of_subset _ hs.backed, hs.paidOnce,
    hs.sequence, hs.receipts, hs.receiptOnce⟩
  intro newer b older h
  change bill key a.purchase :: s.view.holds = newer ++ b :: older at h
  cases newer with
  | nil =>
    rw [List.nil_append] at h
    obtain ⟨rfl, rfl⟩ := List.cons.inj h
    have actual : usageBefore u s.view.holds = s.payer.usage := by
      rw [usageBefore, ← hs.covered.reserved, ← hs.covered.uses]
      rfl
    rw [actual]
    obtain ⟨id, _, _, bound, allowed, sdk, checked⟩ := (gate_iff ..).mp hg
    exact ⟨a, hm, id, ((Identifier.validated_iff ..).mp id).2,
      rfl, bound, checked, allowed, sdk, gate_budget hg⟩
  | cons _ rest => exact hs.auth rest b older (List.cons.inj h).2

private theorem Inv.reserved (hs : Inv p u requests s) (hm : a ∈ requests)
    (hr : reserveOnce p s a = some (key, t)) :
    Inv p u requests t ∧ Extends s.view t.view := by
  cases hg : gate p s.payer a <;> simp [reserveOnce, hg] at hr
  · obtain ⟨_, _, _, rfl⟩ := hr
    exact ⟨hs, .refl _⟩
  · obtain ⟨rfl, rfl⟩ := hr
    exact ⟨hs.hold hm hg, List.suffix_cons _ _, List.suffix_rfl, List.suffix_rfl⟩

private theorem Inv.debited (hs : Inv p u requests s) (held : b ∈ s.view.holds) :
    Inv p u requests (debit s b) ∧ Extends s.view (debit s b).view := by
  unfold debit
  split
  · exact ⟨hs, .refl _⟩
  · rename_i fresh
    refine ⟨⟨hs.payer, hs.auth, ?_, List.nodup_cons.mpr ⟨fresh, hs.paidOnce⟩, ?_,
      List.subset_cons_of_subset _ hs.receipts, hs.receiptOnce⟩,
      List.suffix_rfl, List.suffix_cons _ _, List.suffix_rfl⟩
    · intro x hx
      exact (List.mem_cons.mp hx).elim (fun e => e.symm ▸ held) (fun h => hs.backed h)
    · simp only [List.map_cons, List.length_cons, hs.sequence, List.range'_1_concat,
        List.reverse_append, List.reverse_singleton, List.singleton_append, Nat.add_comm 1]

private theorem Inv.confirmed (hs : Inv p u requests s) (b : Bill) :
    Inv p u requests (confirm s b) ∧ Extends s.view (confirm s b).view := by
  unfold confirm
  split
  · exact ⟨hs, .refl _⟩
  · rename_i c found
    split
    · exact ⟨hs, .refl _⟩
    · rename_i fresh
      refine ⟨⟨hs.payer, hs.auth, hs.backed, hs.paidOnce, hs.sequence, ?_,
        List.nodup_cons.mpr ⟨fresh, hs.receiptOnce⟩⟩,
        List.suffix_rfl, List.suffix_rfl, List.suffix_cons _ _⟩
      intro x hx
      rcases List.mem_cons.mp hx with rfl | old
      · exact List.mem_of_find?_eq_some found
      · exact hs.receipts old

private theorem Inv.settled (hs : Inv p u requests s) (h : settle s b code = some t) :
    Inv p u requests t ∧ Extends s.view t.view := by
  unfold settle at h
  split at h
  · contradiction
  rename_i held
  have mem : b ∈ s.view.holds := Classical.byContradiction held
  obtain ⟨paid, ext⟩ := hs.debited mem
  split at h
  · split at h <;> cases h
    exact ⟨hs, .refl _⟩
  split at h
  · cases h
    exact ⟨hs, .refl _⟩
  split at h
  · cases h
    exact ⟨paid, ext⟩
  split at h <;> cases h
  obtain ⟨done, grown⟩ := paid.confirmed b
  exact ⟨done, ext.trans grown⟩

private theorem Inv.step (hs : Inv p u requests s) (hm : a ∈ requests)
    (h : attempt p s a code = some t) :
    Inv p u requests t ∧ Extends s.view t.view := by
  unfold attempt at h
  split at h
  · split at h <;> cases h
    exact ⟨hs, .refl _⟩
  · rename_i k held hr
    obtain ⟨funded, ext⟩ := hs.reserved hm hr
    split at h
    · cases h
      exact ⟨hs, .refl _⟩
    split at h
    · cases h
      exact ⟨funded, ext⟩
    obtain ⟨paid, grown⟩ := funded.settled h
    exact ⟨paid, ext.trans grown⟩

private theorem from_state (hs : Inv p u requests s) {frames : List Frame} {i : Nat}
    (h : firstFailure p requests s frames i = none) :
    SafeTrace p u requests frames ∧ ∀ f ∈ frames, Extends s.view f.observed := by
  induction frames generalizing s i with
  | nil => exact ⟨⟨by simp, .nil⟩, by simp⟩
  | cons f fs ih =>
    rw [firstFailure] at h
    split at h
    · contradiction
    rename_i a lookup
    split at h
    · contradiction
    rename_i t ran
    split at h
    · rename_i matched
      obtain ⟨ht, grow⟩ := hs.step (List.mem_of_getElem? lookup) ran
      obtain ⟨rest, retained⟩ := ih ht h
      rw [List.forall_mem_cons]
      refine ⟨⟨?_, .cons ?_ rest.retained⟩, matched ▸ grow, ?_⟩
      · rw [List.forall_mem_cons, ← matched]
        exact ⟨ht.covered, rest.every⟩
      · rw [← matched]
        exact retained
      · exact fun x hx => grow.trans (retained x hx)
    · contradiction

/-- Accepted observations give at-most-once debits on both identities, exact
prefix reservation accounting and monotonically retained durable evidence.
No final acknowledgement, successful completion or fairness is assumed. -/
theorem sound {frames : List Frame} (h : accepts p u requests frames = true) :
    SafeTrace p u requests frames := by
  simp only [accepts, Bool.and_eq_true, decide_eq_true_eq, Option.isNone_iff_eq_none] at h
  have start : Inv p u requests (initial u) :=
    ⟨trace_safe p u [] h.1, by simp [Admissions, State.view, initial], List.Subset.refl _,
      List.nodup_nil, rfl, List.Subset.refl _, List.nodup_nil⟩
  exact (from_state start h.2).1

end Payments.Settlement
