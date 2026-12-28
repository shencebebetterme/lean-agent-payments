import Payments.Model

namespace Payments.X402

/-- Object nodes carry none. A leaf (including a whole array) has a canonical
    JSON value. Object paths are lists, so a key containing a dot is unambiguous. -/
structure Field where
  path : List String
  value : Option String
  deriving DecidableEq, Repr

structure Offer where
  core : Terms
  extra : List Field
  deriving DecidableEq, Repr

def Field.dynamic (keys : List String) (f : Field) :=
  f.path.head?.any keys.contains

def accepts (keys : List String) (echo req : Offer) : Bool :=
  termsMatch req.core echo.core &&
    req.extra.all (fun f => f.dynamic keys || echo.extra.contains f)

def Permitted (keys : List String) (echo req : Offer) : Prop :=
  req.core = echo.core ∧ ∀ f ∈ req.extra, f.dynamic keys = false → f ∈ echo.extra

theorem accepts_iff (keys : List String) (echo req : Offer) :
    accepts keys echo req = true ↔ Permitted keys echo req := by
  simp [accepts, termsMatch, Permitted]
  grind

def select (keys : List String) (echo : Offer) (offers : List Offer) :=
  offers.findIdx? (accepts keys echo)

theorem select_first (keys : List String) (echo : Offer) (offers : List Offer) (i : Nat) :
    select keys echo offers = some i ↔
      ∃ h : i < offers.length, Permitted keys echo offers[i] ∧
        ∀ j, ∀ hj : j < i, ¬ Permitted keys echo offers[j] := by
  simp [select, List.findIdx?_eq_some_iff_getElem, accepts_iff]

/-- SDK percentage override after parsing a nonnegative percentage to basis points.
    The comparison against the ceiling is on the rounded atomic amount. -/
def percentage (base bps : Nat) : Option Nat :=
  let n := base * bps / 10000
  if n ≤ base then some n else none

theorem percentage_iff (base bps n : Nat) :
    percentage base bps = some n ↔
      n ≤ base ∧ n*10000 ≤ base*bps ∧ base*bps < (n+1)*10000 := by
  simp only [percentage]
  have hlo := Nat.div_mul_le_self (base*bps) 10000
  have hhi := (Nat.div_lt_iff_lt_mul (show 0 < 10000 by decide)).mp
    (Nat.lt_succ_self (base*bps/10000))
  split <;> simp <;> omega

theorem within_cap (base bps : Nat) (h : bps ≤ 10000) :
    percentage base bps = some (base*bps/10000) := by
  have hb := Nat.mul_le_mul_left base h
  have hq : base*bps/10000 ≤ base := Nat.le_trans (Nat.div_le_div_right hb)
    (Nat.le_of_eq (Nat.mul_div_cancel _ (by decide)))
  simp [percentage, hq]

end Payments.X402
