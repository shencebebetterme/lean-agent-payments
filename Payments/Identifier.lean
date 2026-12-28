import Std

namespace Payments.Identifier

def ascii (c : Char) : Bool :=
  ('A' ≤ c && c ≤ 'Z') || ('a' ≤ c && c ≤ 'z') ||
  ('0' ≤ c && c ≤ '9') || c == '-' || c == '_'

def Valid (s : String) : Prop :=
  16 ≤ s.length ∧ s.length ≤ 128 ∧ ∀ c ∈ s.toList, ascii c

def check (s : String) : Bool :=
  16 ≤ s.length && s.length ≤ 128 && s.toList.all ascii

theorem check_iff (s : String) : check s = true ↔ Valid s := by
  simp [check, Valid, and_assoc]

/-- No extension, malformed extension, or an info object with an optional string ID.
    The server requirement is a separate input independent of the client echo. -/
inductive Echo where
  | absent
  | malformed (rawId : Option String)
  | info (required : Bool) (id : Option String)
  deriving Repr, DecidableEq

def Echo.raw : Echo → Option String
  | .absent => none
  | .malformed i | .info _ i => i

def Echo.valid : Echo → Bool
  | .absent => true
  | .malformed _ => false
  | .info _ i => i.all check

def Echo.extracted (e : Echo) : Option String := e.raw.filter check

def Echo.requirement (e : Echo) (serverRequired : Bool) := !serverRequired || e.extracted.isSome

def Echo.validated (e : Echo) : Option String := if e.valid then e.raw else none

/-- The checkout profile requires a well-formed extension and an actual ID. -/
theorem validated_iff (e : Echo) (id : String) :
    e.validated = some id ↔ (∃ required, e = .info required (some id)) ∧ Valid id := by
  cases e with
  | absent => simp [Echo.validated, Echo.valid, Echo.raw]
  | malformed => simp [Echo.validated, Echo.valid]
  | info b i => cases i <;> simp [Echo.validated, Echo.valid, Echo.raw] <;> grind [check_iff]

theorem required_iff (e : Echo) :
    e.requirement true = true ↔ ∃ id, e.raw = some id ∧ Valid id := by
  unfold Echo.requirement Echo.extracted
  cases e.raw <;> simp [check_iff]

theorem optional_does_not_validate (s : String) (h : ¬Valid s) :
    let e := Echo.info false (some s)
    e.requirement false = true ∧ e.valid = false := by
  simp [Echo.requirement, Echo.valid, ← Bool.not_eq_true, check_iff, h]

end Payments.Identifier
