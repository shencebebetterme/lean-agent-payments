import Payments
open Payments

def o : Order := ⟨"job", "url", ⟨"exact", "net", "asset", "seller", 50, 30⟩⟩
def m : Mandate := ⟨"job", "url", "net", "asset", "seller", 50⟩
def pending := Event.report o ⟨false, "net", "tx", "settlement_pending"⟩
def success := Event.report o ⟨true, "net", "tx", ""⟩

example : run m o o true [pending, .timeout, .retry o "tx", success, .deliver o "tx"] =
    some (.delivered "tx") := by decide
example : run m o o true [pending, .deliver o "tx"] = none := by decide
example : run m o o true [success, success] = none := by decide
example : run { m with cap := 49 } o o true [success] = none := by decide
example : run m o o true [pending, .retry o "tx", pending, .retry o "tx"] = none := by decide

example : AP2.sdkCents 100 = 100 ∧ AP2.sdkCents 29 = 28 := by decide
example : AP2.merchantMatches ⟨"1","a","b"⟩ ⟨"2","a","b"⟩ = false := by decide
example : AP2.merchantMatches ⟨"","a","b"⟩ ⟨"2","a","b"⟩ = true := by decide

example : X402.percentage 1 10001 = some 1 ∧ X402.percentage 10000 10001 = none := by decide
example : X402.Reply.retry (.httpError ⟨false,"net","tx","settlement_pending"⟩) = true := by decide
example : X402.Reply.retry .timeout = false := by decide

example : Identifier.check "pay_123456789012" = true := by decide
example : Identifier.check "pay_12345678901" = false := by decide
example : Identifier.check "pay_12345678901!" = false := by decide
example : (Identifier.Echo.info true none).requirement true = false := by decide

example : AP2.sdkCents 7036874417766401 = 7036874417766402 := AP2.sdk_upward
example (n : Nat) (h : n < 100*2^46) : AP2.sdkCents n ≤ n :=
  (AP2.budget_window _ (by omega : n < 2^53)).2.2 h
