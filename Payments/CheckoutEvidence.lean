import Payments.CheckoutSafety

/-!
Typed AP2 decisions and the actual HTTP calls of the x402 host.
Both the final SDK result and the visited request/reply pairs matter.
-/
namespace Payments.Checkout
open X402

def status : Outcome → String
  | .ready _ => "ready"
  | .pending _ => "pending"
  | .awaiting => "awaiting"
  | .reusedTx _ => "reused_tx"
  | .review => "review"

def label : Gate → String
  | .invalidIdentifier => "invalid_identifier"
  | .conflict => "conflict"
  | .duplicateRequest => "duplicate_request"
  | .unbound => "unbound"
  | .exactDenied => "exact_denied"
  | .sdkDenied => "sdk_denied"
  | .verificationFailed => "verification_failed"
  | .cached _ => "cached"
  | .admit _ => "reserved"

structure SDK where
  outcome : String
  verifyCalls : Nat
  settleCalls : Nat
  success : Option Bool := none
  amount : Option Nat := none
  network : String := ""
  transaction : String := ""
  errorReason : String := ""
  deriving DecidableEq

def sdkResult (o a : Order) (s : Script) : SDK :=
  let visited := attempts o a s
  let n := verifyCalls o a
  let code := fun (tag : String) => SDK.mk tag n visited.length none none "" "" ""
  match visited.getLast? with
  | some (.result r amt) =>
    ⟨"result", n, visited.length, some r.success, amt, r.network, r.transaction, r.errorReason⟩
  | some (.httpError r _) =>
    ⟨"SettleError", n, visited.length, none, none, r.network, r.transaction, r.errorReason⟩
  | some .timeout => code "FacilitatorTimeoutError"
  | some .malformed => code "FacilitatorResponseError"
  | none =>
    if n = 0 then code "unmatched" else
      match s.verify with
      | .denied => code "denied"
      | .httpError => code "VerifyError"
      | .timeout => code "FacilitatorTimeoutError"
      | .malformed => code "FacilitatorResponseError"
      | .valid => code "unmatched"

structure Exchange where
  required : Terms
  accepted : Order
  identifier : Identifier.Echo
  reply : Sum Verification Reply
  deriving DecidableEq

def exchanges (a : Submission) : List Exchange :=
  let r := a.purchase
  let message := Exchange.mk r.order.terms r.accepted a.echo
  if verifyCalls r.order r.accepted = 0 then [] else
    message (.inl a.script.verify) ::
      (attempts r.order r.accepted a.script).map (fun reply => message (.inr reply))

structure Reading where
  status : String
  cachedStatus : Option String
  sdk : Option SDK
  usage : AP2.Usage
  grant : Option (String × Tx)
  ap2 : Option (AP2.Usage × Bool × Nat)
  http : List Exchange
  deriving DecidableEq

def reading (p : AP2.Policy) (s : Store) (a : Submission) : Reading :=
  let g := gate p s a
  let cached := match g with | .cached o => some (status o) | _ => none
  let code := match g with | .admit _ => status (classify s a) | _ => label g
  let ap2 := match g with
    | .admit _ | .verificationFailed | .sdkDenied | .exactDenied =>
      some (s.usage, AP2.sdkCheck p s.usage a.purchase.payment, AP2.sdkCents p.budgetCents)
    | _ => none
  let called := match g with | .admit _ | .verificationFailed => true | _ => false
  let sdk := if called then some (sdkResult a.purchase.order a.purchase.accepted a.script) else none
  let grant := (permit p s a).map fun tx => (a.purchase.order.requestId, tx)
  ⟨code, cached, sdk, (advance p s a).usage, grant, ap2, if called then exchanges a else []⟩

def readings (p : AP2.Policy) (s : Store) : List Submission → List Reading
  | [] => []
  | a :: xs => reading p s a :: readings p (advance p s a) xs

structure Report where
  decisions : List Reading
  usage : AP2.Usage
  reservations : Nat
  permits : Nat
  deriving DecidableEq

def report (p : AP2.Policy) (prior : AP2.Usage) (xs : List Submission) : Report :=
  let start : Store := {usage := prior}
  let final := xs.foldl (advance p) start
  ⟨readings p start xs, final.usage, final.rows.length, final.permits.length⟩

def Supported (p : AP2.Policy) (a : Submission) (row : Reading) : Prop :=
  ∀ request tx, row.grant = some (request, tx) →
    request = a.purchase.order.requestId ∧ tx.1 = a.purchase.order.terms.network ∧
    Bound a.purchase ∧ row.http = exchanges a ∧
    row.sdk = some (sdkResult a.purchase.order a.purchase.accepted a.script) ∧
    (∃ usage, row.ap2 = some (usage, true, AP2.sdkCents p.budgetCents) ∧
      AP2.Allowed p usage a.purchase.payment) ∧
    finalAmount a = some a.purchase.order.terms.amount ∧
    (∀ r amount, .httpError r amount ∈ attempts a.purchase.order a.purchase.accepted a.script →
      r.success = false ∧ amount.all (· == a.purchase.order.terms.amount) = true) ∧
    ∃ es, receipts a.purchase.order (attempts a.purchase.order a.purchase.accepted a.script) = some es ∧
      es.flatMap settlements = [(a.purchase.order, tx.2)] ∧
      run a.purchase.quote.mandate a.purchase.order a.purchase.accepted true
        (es ++ [.deliver a.purchase.order tx.2]) = some (.delivered tx.2)

theorem reading_supported (p : AP2.Policy) (s : Store) (a : Submission) :
    Supported p a (reading p s a) := by
  intro request tx hg
  change (permit p s a).map (fun t => (a.purchase.order.requestId, t)) = some (request,tx) at hg
  obtain ⟨t, hp, same⟩ := Option.map_eq_some_iff.mp hg
  obtain ⟨rfl, rfl⟩ := Prod.mk.inj same
  obtain ⟨_, _, bound, allowed, sdk, _, _, network, amount, rest⟩ := permit_sound hp
  have admitted : ∃ id, gate p s a = .admit id := by
    unfold permit at hp
    cases h : gate p s a <;> rw [h] at hp <;> try contradiction
    exact ⟨_, rfl⟩
  obtain ⟨_, hadmit⟩ := admitted
  exact ⟨rfl, network, bound, by simp [reading, hadmit], by simp [reading, hadmit],
    ⟨s.usage, by simp [reading, hadmit, sdk], allowed⟩,
    amount, fun _ _ h => permitted_http_error hp h, rest⟩

def grants (rows : List Reading) : List Tx :=
  rows.filterMap fun row => row.grant.map Prod.snd

theorem recorded_permits (p : AP2.Policy) (s : Store) (xs : List Submission) :
    (xs.foldl (advance p) s).permits = (grants (readings p s xs)).reverse ++ s.permits := by
  induction xs generalizing s with
  | nil => simp [grants, readings]
  | cons a xs ih =>
    have h : (advance p s a).permits = (permit p s a).toList ++ s.permits := by
      unfold advance permit
      cases gate p s a <;> simp [Store.permits, reserve]
      rw [List.filterMap_cons]
      simp only [Reservation.permit]
      cases (classify s a).permit <;> rfl
    have g : grants (readings p s (a :: xs)) =
        (permit p s a).toList ++ grants (readings p (advance p s a) xs) := by
      rw [readings]
      unfold grants
      rw [List.filterMap_cons]
      simp only [reading]
      cases permit p s a <;> rfl
    rw [List.foldl_cons, ih, g, List.reverse_append, List.append_assoc, h]
    cases permit p s a <;> rfl

def AllSupported (p : AP2.Policy) : List Submission → List Reading → Prop
  | [], [] => True
  | a :: xs, row :: rows => Supported p a row ∧ AllSupported p xs rows
  | _, _ => False

theorem all_supported (p : AP2.Policy) (s : Store) (xs : List Submission) :
    AllSupported p xs (readings p s xs) := by
  induction xs generalizing s with
  | nil => exact True.intro
  | cons a xs ih => exact ⟨reading_supported p s a, ih _⟩

theorem every_usage {p : AP2.Policy} {prior : AP2.Usage} {s : Store}
    (h : Invariant p prior s) (xs : List Submission) :
    ∀ row ∈ readings p s xs, AP2.Within p row.usage := by
  induction xs generalizing s with
  | nil => simp [readings]
  | cons a xs ih =>
    have next : Invariant p prior (advance p s a) := by
      unfold advance
      cases hg : gate p s a <;> first | exact h | exact reserve_safe h hg
    rw [readings, List.forall_mem_cons]
    exact ⟨next.1, ih next⟩

def SafeReport (p : AP2.Policy) (prior : AP2.Usage) (xs : List Submission) (r : Report) : Prop :=
  AP2.Within p r.usage ∧ r.usage.uses = prior.uses + r.reservations ∧
    r.permits = (grants r.decisions).length ∧ (grants r.decisions).Nodup ∧
    (∀ row ∈ r.decisions, AP2.Within p row.usage) ∧
    AllSupported p xs r.decisions

theorem report_safe (p : AP2.Policy) (prior : AP2.Usage) (xs : List Submission)
    (h : AP2.Within p prior) : SafeReport p prior xs (report p prior xs) := by
  obtain ⟨within, _, uses, _, _, distinct⟩ := trace_safe p prior xs h
  have he := recorded_permits p {usage := prior} xs
  rw [he] at distinct
  change (_ ++ []).Nodup at distinct
  rw [List.append_nil] at distinct
  refine ⟨within, uses, ?_, distinct.perm (List.reverse_perm _), ?_, ?_⟩
  · simp only [report, he, List.length_append, List.length_reverse]
    rfl
  · apply every_usage (prior := prior)
    simp [Invariant, h, Store.keys, Store.business, Store.permits]
  · exact all_supported p _ xs

end Payments.Checkout
