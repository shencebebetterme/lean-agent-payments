import Payments.Durable

namespace Payments.Durable
open Checkout

variable {p : AP2.Policy} {prior : AP2.Usage} {d d' : Database}
  {s : Runtime} {w : Write} {log : List Write} {t : Ticket}

theorem restore_cons (p : AP2.Policy) (prior : AP2.Usage) (w : Write) (log : List Write) :
    restore p prior (w :: log) = (restore p prior log).bind (fun db => persist p db w) := by
  simp [restore, List.foldlM_append]

/-- A replayable journal refines the original checkout in reservation commit
    order. The receiver and acknowledgement projections record exactly their
    successful operations, so duplicate entries cannot hide in a summary. -/
theorem serializable (h : restore p prior log = some d) :
    d.store = (log.filterMap Write.checkout).reverse.foldl (advance p) {usage := prior} ∧
    d.received = log.filterMap Write.receipt ∧ d.acked = log.filterMap Write.acknowledgement := by
  induction log generalizing d with
  | nil =>
    simp [restore] at h
    subst d
    simp [initial]
  | cons w log ih =>
    rw [restore_cons, Option.bind_eq_some_iff] at h
    obtain ⟨before, hb, h⟩ := h
    obtain ⟨hh,hr,ha⟩ := ih hb
    cases w with
    | reserve a =>
      cases hg : gate p before.store a.body <;> simp [persist, hg] at h
      subst d
      simp [List.filterMap_cons, Write.checkout, Write.receipt, Write.acknowledgement, hr, ha,
        List.foldl_append, ← hh, advance, hg]
    | receive t | ack t =>
      simp only [persist] at h
      split at h <;> simp at h
      subst d
      simp [List.filterMap_cons, Write.checkout, Write.receipt, Write.acknowledgement, hh, hr, ha]

/-- A ticket is bound to an actual first admission with matching settlement
    evidence. The store is the snapshot at that admission, before its debit. -/
def Backed (p : AP2.Policy) (t : Ticket) : Prop :=
  ∃ (s : Store) (a : Submission) (key : String) (tx : Tx),
    gate p s a = .admit key ∧ permit p s a = some tx ∧ t = ticket key a.purchase tx

theorem Backed.authorized (h : Backed p t) :
    ∃ (s : Store) (a : Submission),
      a.echo.validated = some t.key ∧ t.key ∉ s.keys ∧
      t.requestId = a.purchase.order.requestId ∧ t.requestId ∉ s.business ∧
      t.resource = a.purchase.order.resource ∧ t.method = a.purchase.method ∧
      t.operationRef = a.purchase.operationRef ∧ Bound a.purchase ∧
      AP2.Allowed p s.usage a.purchase.payment ∧ AP2.sdkCheck p s.usage a.purchase.payment ∧
      a.script.verify = .valid ∧ auditPhase a = some (.settled t.transaction) ∧
      finalAmount a = some a.purchase.order.terms.amount ∧ t.tx ∉ s.seen ∧
      t.network = a.purchase.order.terms.network := by
  obtain ⟨s,a,key,tx,hg,hp,rfl⟩ := h
  obtain ⟨hi,hk,hb,hl,ha,hs,hv⟩ := (gate_iff ..).mp hg
  simp only [permit, hg] at hp
  obtain ⟨he,hn,hm,hf⟩ := (classify_iff ..).mp hp
  exact ⟨s,a,hi,hk,rfl,hb,rfl,rfl,rfl,hl,ha,hs,hv,he,hm,hf,hn⟩

structure Sound (p : AP2.Policy) (prior : AP2.Usage) (d : Database) : Prop where
  checkout : Invariant p prior d.store
  backed : ∀ t ∈ d.issued, Backed p t
  issued_first : d.received ⊆ d.issued
  received_first : d.acked ⊆ d.received
  received_once : d.received.Nodup
  acked_once : d.acked.Nodup

theorem Sound.persisted (hs : Sound p prior d) (h : persist p d w = some d') :
    Sound p prior d' := by
  cases w with
  | reserve a =>
    cases hg : gate p d.store a.body <;> simp [persist, hg] at h
    rename_i key
    subst d'
    refine ⟨reserve_safe hs.checkout hg, ?_, ?_, hs.received_first,
      hs.received_once, hs.acked_once⟩
    · intro t ht
      obtain ⟨row,hrow,hgrant⟩ := List.mem_filterMap.mp ht
      rcases List.mem_cons.mp hrow with rfl | old
      · obtain ⟨tx, hp, rfl⟩ := Option.map_eq_some_iff.mp hgrant
        exact ⟨d.store, a.body, key, tx, hg, by simp only [permit, hg]; exact hp, rfl⟩
      · exact hs.backed _ (List.mem_filterMap.mpr ⟨_,old,hgrant⟩)
    · intro t ht
      obtain ⟨row,hrow,hgrant⟩ := List.mem_filterMap.mp (hs.issued_first ht)
      exact List.mem_filterMap.mpr ⟨row,List.mem_cons_of_mem _ hrow,hgrant⟩
  | receive t =>
    simp only [persist] at h
    split at h <;> simp at h
    rename_i hg
    subst d'
    refine ⟨hs.checkout,hs.backed,?_,List.subset_cons_of_subset _ hs.received_first,
      List.nodup_cons.mpr ⟨hg.2,hs.received_once⟩,hs.acked_once⟩
    intro a ha
    rcases List.mem_cons.mp ha with rfl | h'
    · exact hg.1
    · exact hs.issued_first h'
  | ack t =>
    simp only [persist] at h
    split at h <;> simp at h
    rename_i hg
    subst d'
    refine ⟨hs.checkout,hs.backed,hs.issued_first,?_,hs.received_once,
      List.nodup_cons.mpr ⟨hg.2,hs.acked_once⟩⟩
    intro a ha
    rcases List.mem_cons.mp ha with rfl | h'
    · exact hg.1
    · exact hs.received_first h'

theorem restore_sound (hu : AP2.Within p prior) (h : restore p prior log = some d) :
    Sound p prior d := by
  induction log generalizing d with
  | nil =>
    simp [restore] at h
    subst d
    exact ⟨trace_safe p prior [] hu, by simp [Database.issued, initial],
      by simp [initial], by simp [initial], by simp [initial], by simp [initial]⟩
  | cons w log ih =>
    rw [restore_cons, Option.bind_eq_some_iff] at h
    obtain ⟨before,hb,hw⟩ := h
    exact (ih hb).persisted hw

private theorem grant_fields (xs : List Reservation) :
    ((xs.filterMap grant).map Ticket.key).Sublist (xs.map Reservation.key) ∧
    ((xs.filterMap grant).map Ticket.requestId).Sublist (xs.map Reservation.business) ∧
    (xs.filterMap grant).map Ticket.tx = xs.filterMap Reservation.permit := by
  induction xs with
  | nil => simp
  | cons x xs ih =>
    obtain ⟨key, business, tx⟩ := ih
    cases h : x.permit with
    | none =>
      simp only [List.filterMap_cons, grant, h, Option.map_none, List.map_cons]
      exact ⟨key.cons _, business.cons _, tx⟩
    | some t =>
      simp only [List.filterMap_cons, grant, h, Option.map_some, List.map_cons, tx]
      exact ⟨key.cons_cons _, business.cons_cons _, rfl⟩

def Unique (ts : List Ticket) : Prop :=
  (ts.map Ticket.key).Nodup ∧ (ts.map Ticket.requestId).Nodup ∧ (ts.map Ticket.tx).Nodup

/-- Each permission is unique by payment ID, business request ID and
    (network, transaction), independently. -/
theorem Sound.unique_grants (h : Sound p prior d) : Unique d.issued := by
  obtain ⟨a,b,c⟩ := grant_fields d.store.rows
  obtain ⟨_,_,_,hk,hb,ht⟩ := h.checkout
  exact ⟨hk.sublist a, hb.sublist b, by rw [Database.issued, c]; exact ht⟩

private theorem unique_on {α β : Type} {xs : List α} {f : α → β} {a b : α}
    (nd : (xs.map f).Nodup) (ha : a ∈ xs) (hb : b ∈ xs) (he : f a = f b) : a = b := by
  induction xs with
  | nil => simp at ha
  | cons x xs ih =>
    rw [List.map_cons, List.nodup_cons] at nd
    rcases List.mem_cons.mp ha with rfl | ha' <;> rcases List.mem_cons.mp hb with rfl | hb'
    · rfl
    · exact (nd.1 (he.symm ▸ List.mem_map_of_mem hb')).elim
    · exact (nd.1 (he ▸ List.mem_map_of_mem ha')).elim
    · exact ih nd.2 ha' hb'

private theorem submap {α β : Type} {xs ys : List α} {f : α → β}
    (nd : (xs.map f).Nodup) (sub : ys ⊆ xs) (once : ys.Nodup) : (ys.map f).Nodup := by
  rw [List.Nodup, List.pairwise_map]
  exact once.imp_of_mem fun ha hb hne he => hne (unique_on nd (sub ha) (sub hb) he)

private theorem Unique.restrict {xs ys : List Ticket} (h : Unique xs)
    (sub : ys ⊆ xs) (once : ys.Nodup) : Unique ys :=
  ⟨submap h.1 sub once,submap h.2.1 sub once,submap h.2.2 sub once⟩

/-- Receiver order is independent of reservation order. Each identity can
    contribute at most one committed effect, even with out-of-order retries. -/
theorem Sound.unique_effects (h : Sound p prior d) : Unique d.received ∧ Unique d.acked :=
  let once := h.unique_grants.restrict h.issued_first h.received_once
  ⟨once,once.restrict h.received_first h.acked_once⟩

theorem Sound.pending_iff (h : Sound p prior d) (t : Ticket) :
    (t ∈ d.outbox ∨ t ∈ d.acked) ↔ t ∈ d.issued := by
  simp only [Database.outbox, List.mem_filter, decide_eq_true_eq]
  have : t ∈ d.acked → t ∈ d.issued := fun ht => h.issued_first (h.received_first ht)
  grind

end Payments.Durable
