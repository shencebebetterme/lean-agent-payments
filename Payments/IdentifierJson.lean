import Payments.Identifier
import Lean.Data.Json

namespace Payments.Identifier
open Lean

/-- Normalized projection of the standard payment-identifier info field.
    Schema evaluation is delegated to the SDK in differential tests. -/
def echo (j : Json) : Except String Echo := do
  if j == .null then return .absent
  let obj ← j.getObj?
  if obj.any (fun k _ => k != "info") then throw "supply only the standard extension info"
  let .ok info := j.getObjVal? "info" | return .malformed none
  let .ok _ := info.getObj? | return .malformed none
  let id ← match info.getObjVal? "id" with
    | .error _ => pure none
    | .ok (.str value) => pure (some value)
    | .ok _ => return .malformed none
  let .ok required := info.getObjValAs? Bool "required" | return .malformed id
  return .info required id

def inspect (j : Json) : Except String Json := do
  let e ← echo (← j.getObjVal? "extension")
  let server ← j.getObjValAs? Bool "serverRequired"
  return Json.mkObj [("valid", toJson e.valid), ("extracted", toJson e.extracted),
    ("validated", toJson e.validated), ("requirement", toJson (e.requirement server))]

end Payments.Identifier
