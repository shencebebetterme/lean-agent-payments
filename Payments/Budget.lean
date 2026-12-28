import Payments.AP2

/-!
Range analysis of the AP2 arithmetic projection. Two rounds to nearest-even
are followed by integer truncation. All bounds here use integer cents.
-/
namespace Payments.AP2

def budgetBits (c : Nat) := 112 - (c * 2^60 / 100).log2

theorem precision (c : Nat) (hc : c < 2^53) :
    6 ≤ budgetBits c ∧ (c < 100*2^46 → 7 ≤ budgetBits c) := by
  unfold budgetBits
  by_cases hz : c * 2^60 / 100 = 0
  · rw [hz]
    exact ⟨by decide, fun _ => by decide⟩
  · have h : (c * 2^60 / 100).log2 < 107 := (Nat.log2_lt hz).mpr (by omega)
    refine ⟨by omega, fun hs => ?_⟩
    have : (c * 2^60 / 100).log2 < 106 := (Nat.log2_lt hz).mpr (by omega)
    omega

/-- Rounding to a grid cannot cross endpoints that lie on that grid. -/
theorem grid_bounds (l n u d : Nat) (hd : 0 < d) (hl : d ∣ l) (hu : d ∣ u)
    (h : l ≤ n ∧ n ≤ u) :
    l ≤ nearestEven n d*d ∧ nearestEven n d*d ≤ u := by
  obtain ⟨a,rfl⟩ := hl
  obtain ⟨b,rfl⟩ := hu
  have hb := nearestEven_bound n d hd
  rw [Nat.mul_comm d a, Nat.mul_comm d b] at *
  constructor
  · apply Nat.mul_le_mul_right
    by_cases hq : a ≤ nearestEven n d
    · exact hq
    · have hx := Nat.mul_le_mul_right d (show nearestEven n d + 1 ≤ a by omega)
      rw [Nat.add_mul, Nat.one_mul] at hx
      omega
  · apply Nat.mul_le_mul_right
    by_cases hq : nearestEven n d ≤ b
    · exact hq
    · have hx := Nat.mul_le_mul_right d (show b + 1 ≤ nearestEven n d by omega)
      rw [Nat.add_mul, Nat.one_mul] at hx
      omega

/-- The second rounding has a step dividing one cent. The first rounding
    error is at most 50 scaled units, strictly smaller than a cent. -/
theorem budget_window (c : Nat) (hc : c < 2^53) :
    c ≤ sdkCents c + 1 ∧ sdkCents c ≤ c+1 ∧
    (c < 100*2^46 → sdkCents c ≤ c) := by
  let k := budgetBits c
  let d := 2^k
  let n := nearestEven (c*d) 100 * 100
  let t := n.log2 - 52
  let q := 2^t
  let r := nearestEven n q*q
  change c ≤ r/d+1 ∧ r/d ≤ c+1 ∧ (c < 100*2^46 → r/d ≤ c)
  have hd : 64 ≤ d := Nat.pow_le_pow_right (by decide : 0 < 2) (precision c hc).1
  have pos : 0 < d := by omega
  have hn : 2*(c*d) ≤ 2*n+100 ∧ 2*n ≤ 2*(c*d)+100 := nearestEven_bound _ _ (by decide)
  have lower : (c-1)*d ≤ n := by rw [Nat.sub_mul, Nat.one_mul]; omega
  have upper : n < (c+1)*d := by rw [Nat.add_mul, Nat.one_mul]; omega
  have ht : t ≤ k := by
    have hn' : n < 2^(53+k) := by
      rw [Nat.pow_add]
      exact Nat.lt_of_lt_of_le upper (Nat.mul_le_mul_right _ hc)
    unfold t
    by_cases hz : n = 0
    · rw [hz]; simp
    · have := (Nat.log2_lt hz).mpr hn'
      omega
  have hq : 0 < q := Nat.pow_pos (by decide)
  have div : q ∣ d := Nat.pow_dvd_pow _ ht
  have bound : (c-1)*d ≤ r ∧ r ≤ (c+1)*d :=
    grid_bounds _ _ _ q hq (Nat.dvd_trans div (Nat.dvd_mul_left _ _))
      (Nat.dvd_trans div (Nat.dvd_mul_left _ _))
      ⟨lower,Nat.le_of_lt upper⟩
  have small : c-1 ≤ r/d := (Nat.le_div_iff_mul_le pos).mpr bound.1
  refine ⟨by omega, (Nat.div_le_iff_le_mul pos).mpr (by omega), fun hs => ?_⟩
  have big : 128 ≤ d := Nat.pow_le_pow_right (by decide : 0 < 2) ((precision c hc).2 hs)
  have le := Nat.le_of_dvd pos div
  have err : 2*r ≤ 2*n+q := (nearestEven_bound n q hq).2
  exact (Nat.div_le_iff_le_mul pos).mpr (by omega)

/-- The higher end of the profile can round up by one cent. -/
theorem sdk_upward : sdkCents 7036874417766401 = 7036874417766402 := by decide +kernel

/-- Exact-cents acceptance alone can only occur on the last cent. -/
theorem exact_only_boundary (m : Policy) (u : Usage) (p : Payment)
    (hc : m.budgetCents < 2^53) :
    check m u p = true ∧ sdkCheck m u p = false ↔
      Allowed m u p ∧ u.spent+p.amount = m.budgetCents ∧
      sdkCents m.budgetCents+1 = m.budgetCents := by
  rw [exact_only_iff]
  have := (budget_window _ hc).1
  constructor
  · rintro ⟨ha,hg⟩
    have hl : u.spent+p.amount ≤ m.budgetCents := ha.2.2.2.2.2.2.2.2
    exact ⟨ha,by omega,by omega⟩
  · rintro ⟨ha,ht,hs⟩
    exact ⟨ha,by omega⟩

/-- A decision in the opposite direction requires the upper range and a
    request exactly one cent past the integer limit. -/
theorem sdk_only_boundary (m : Policy) (u : Usage) (p : Payment)
    (hc : m.budgetCents < 2^53) :
    sdkCheck m u p = true ∧ check m u p = false ↔
      Allowed {m with budgetCents := sdkCents m.budgetCents} u p ∧
      u.spent+p.amount = m.budgetCents+1 ∧
      sdkCents m.budgetCents = m.budgetCents+1 ∧ 100*2^46 ≤ m.budgetCents := by
  unfold sdkCheck
  rw [check_iff, ← Bool.not_eq_true, check_iff]
  obtain ⟨_,upper,small⟩ := budget_window _ hc
  constructor
  · rintro ⟨ha,hn⟩
    have hl : u.spent+p.amount ≤ sdkCents m.budgetCents := ha.2.2.2.2.2.2.2.2
    have over : m.budgetCents < u.spent+p.amount := by
      obtain ⟨a,b,c,d,e,f,g,h,_⟩ := ha
      exact Nat.lt_of_not_ge fun le => hn ⟨a,b,c,d,e,f,g,h,le⟩
    exact ⟨ha,by omega,by omega,by omega⟩
  · rintro ⟨ha,hg,_,_⟩
    refine ⟨ha,fun h => ?_⟩
    have hl := h.2.2.2.2.2.2.2.2
    omega

/-- The combined checkout gate implements the smaller of the two budgets. -/
theorem conservative_iff (m : Policy) (u : Usage) (p : Payment) :
    check m u p = true ∧ sdkCheck m u p = true ↔
      Allowed {m with budgetCents := min m.budgetCents (sdkCents m.budgetCents)} u p := by
  unfold sdkCheck
  rw [check_iff, check_iff]
  constructor
  · rintro ⟨⟨a,b,c,d,e,f,g,h,i⟩,sdk⟩
    exact ⟨a,b,c,d,e,f,g,h,Nat.le_min.mpr ⟨i,sdk.2.2.2.2.2.2.2.2⟩⟩
  · rintro ⟨a,b,c,d,e,f,g,h,i⟩
    obtain ⟨u,v⟩ := Nat.le_min.mp i
    exact ⟨⟨a,b,c,d,e,f,g,h,u⟩,⟨a,b,c,d,e,f,g,h,v⟩⟩

end Payments.AP2
