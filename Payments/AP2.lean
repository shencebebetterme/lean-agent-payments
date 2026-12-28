import Std

/-!
Normalized subset of google-agentic-commerce/AP2's Python check_payment_constraints.
The exact policy is expressed in nonnegative minor units. A separate executable
calculation mirrors conversion through the SDK's binary64 budget field.
-/
namespace Payments.AP2

structure Merchant where
  id : String
  name : String
  website : String
  deriving Repr, DecidableEq

def merchantMatches (a b : Merchant) : Bool :=
  if a.id != "" && b.id != "" then a.id == b.id
  else a.name != "" && a.name == b.name && a.website != "" && a.website == b.website

theorem merchant_id {a b : Merchant} (ha : a.id ≠ "") (hb : b.id ≠ "") :
    merchantMatches a b = true ↔ a.id = b.id := by
  simp [merchantMatches, ha, hb]

theorem merchant_fallback {a b : Merchant} (h : a.id = "" ∨ b.id = "") :
    merchantMatches a b = true ↔
      a.name ≠ "" ∧ a.name = b.name ∧ a.website ≠ "" ∧ a.website = b.website := by
  rcases h with h | h <;> simp [merchantMatches, h, and_assoc]

structure Policy where
  currency : String
  minimum : Nat
  maximum : Nat
  budgetCents : Nat
  maxUses : Nat
  allowedPayees : List Merchant
  allowedInstruments : List String
  reference : String
  deriving Repr

structure Payment where
  currency : String
  amount : Nat
  payee : Merchant
  instrument : String
  openCheckoutHash : String
  deriving Repr

structure Usage where
  spent : Nat
  uses : Nat
  deriving Repr, DecidableEq

def Usage.add (u : Usage) (p : Payment) := Usage.mk (u.spent+p.amount) (u.uses+1)

def Allowed (m : Policy) (u : Usage) (p : Payment) : Prop :=
  p.currency = m.currency ∧ m.minimum ≤ p.amount ∧ p.amount ≤ m.maximum ∧
  (∃ payee ∈ m.allowedPayees, merchantMatches payee p.payee) ∧
  p.instrument ∈ m.allowedInstruments ∧
  p.openCheckoutHash ≠ "" ∧ p.openCheckoutHash = m.reference ∧
  u.uses < m.maxUses ∧ u.spent + p.amount ≤ m.budgetCents

def check (m : Policy) (u : Usage) (p : Payment) : Bool :=
  p.currency == m.currency && m.minimum ≤ p.amount && p.amount ≤ m.maximum &&
  m.allowedPayees.any (merchantMatches · p.payee) && m.allowedInstruments.contains p.instrument &&
  p.openCheckoutHash != "" && p.openCheckoutHash == m.reference &&
  u.uses < m.maxUses && u.spent+p.amount ≤ m.budgetCents

theorem check_iff (m : Policy) (u : Usage) (p : Payment) :
    check m u p = true ↔ Allowed m u p := by
  simp [check, Allowed, and_assoc]

/-- The SDK consumes a usage context supplied by the application. This host policy
    reserves one use and the full approved amount after a successful decision. -/
def approve (m : Policy) (u : Usage) (p : Payment) : Option Usage :=
  if check m u p then some (u.add p) else none

def Within (m : Policy) (u : Usage) := u.spent ≤ m.budgetCents ∧ u.uses ≤ m.maxUses

theorem trace_budget {m : Policy} {u v : Usage} {ps : List Payment}
    (hu : Within m u) (h : ps.foldlM (approve m) u = some v) :
    Within m v ∧ v.spent = u.spent + (ps.map Payment.amount).sum ∧ v.uses = u.uses + ps.length := by
  induction ps generalizing u with
  | nil => simp at h; subst v; simp [hu]
  | cons p ps ih =>
    cases hc : check m u p with
    | false => simp [approve, hc] at h
    | true =>
      have ha := (check_iff ..).mp hc
      have hs : Within m (u.add p) := by
        unfold Allowed at ha
        simp [Within, Usage.add]; omega
      have ht := ih hs (by simpa [approve,hc] using h)
      simp [Usage.add] at ht
      simp [ht, Nat.add_assoc]; omega

/-- Round a nonnegative rational to the nearest integer, breaking exact ties to even. -/
def nearestEven (n d : Nat) : Nat :=
  let q := n/d
  let r := n%d
  if 2*r < d ∨ (2*r = d ∧ q%2 = 0) then q else q+1

theorem nearestEven_bound (n d : Nat) (hd : 0 < d) :
    2*n ≤ 2*(nearestEven n d*d)+d ∧ 2*(nearestEven n d*d) ≤ 2*n+d := by
  have h := Nat.div_add_mod n d
  rw [Nat.mul_comm d] at h
  have hr := Nat.mod_lt n hd
  simp only [nearestEven]
  split
  · omega
  · rw [Nat.add_mul, Nat.one_mul]; omega

/-- Integer simulation of int(float(decimal major units) * 100) for
    two-decimal inputs below 2^53 cents. k is the fractional-bit count for
    the first 53-bit significand, t removes excess bits after multiplication. -/
def sdkCents (cents : Nat) : Nat :=
  let k := 112 - (cents * 2^60 / 100).log2
  let scaled := nearestEven (cents * 2^k) 100 * 100
  let t := scaled.log2 - 52
  nearestEven scaled (2^t) * 2^t / 2^k

theorem sdk_boundary : sdkCents 29 = 28 := by decide

def sdkCheck (m : Policy) (u : Usage) (p : Payment) :=
  check {m with budgetCents := sdkCents m.budgetCents} u p

theorem sdk_agrees {m : Policy} (h : sdkCents m.budgetCents = m.budgetCents)
    (u : Usage) (p : Payment) : sdkCheck m u p = check m u p := by
  simp [sdkCheck, h]


/-- Exact reason for the one-way disagreement observed in boundary fixtures. -/
theorem exact_only_iff (m : Policy) (u : Usage) (p : Payment) :
    check m u p = true ∧ sdkCheck m u p = false ↔
      Allowed m u p ∧ sdkCents m.budgetCents < u.spent + p.amount := by
  rw [check_iff]
  unfold sdkCheck
  rw [← Bool.not_eq_true, check_iff]
  constructor
  · rintro ⟨h, rejected⟩
    refine ⟨h, Nat.lt_of_not_ge ?_⟩
    intro bound
    obtain ⟨a,b,c,d,e,f,g,i,_⟩ := h
    exact rejected ⟨a,b,c,d,e,f,g,i,bound⟩
  · rintro ⟨h, gt⟩
    refine ⟨h, ?_⟩
    rintro ⟨_,_,_,_,_,_,_,_,bound⟩
    exact Nat.not_le_of_gt gt bound

end Payments.AP2
