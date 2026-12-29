import Payments.CheckoutEvidence

-- scripts/verify_checkout.py checks the byte digests outside Lean.
-- Input SHA-256 66460f9e88e93239a6a8e83d17c0d40c067c92a8300e450d7defea3e37f3de71
-- SDK transcript SHA-256 f29148d407ec84d2550a06607b0870a6a8782876125256023379fa1b0aaf385b
open Payments Payments.Checkout
namespace ConcreteCheckout
set_option maxRecDepth 8192
set_option maxHeartbeats 4000000

def limits : AP2.Policy := ⟨"USD", 1, 50, 100, 4, [⟨"m-17", "Data Lab", "https://example.org"⟩], ["synthetic-1"], "checkout-1"⟩
def prior : AP2.Usage := ⟨0, 0⟩
def submissions : List Submission := [
  ⟨(.info true (some "pay_0123456789ABCDEF")),
    ⟨⟨⟨"job-9", "https://example.org/data/9", "eip155:8453", "token-A", "merchant-1", 75⟩, "m-17", "synthetic-1", "checkout-1", 29, 50, "POST", "normalized-job-9"⟩,
      ⟨"USD", 29, ⟨"m-17", "Data Lab", "https://example.org"⟩, "synthetic-1", "checkout-1"⟩,
      ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩,
      ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩,
      "POST",
      "normalized-job-9"⟩,
    ⟨.valid, (.httpError ⟨false, "eip155:8453", "tx-42", "settlement_pending"⟩ none), (.result ⟨true, "eip155:8453", "tx-42", ""⟩ (some 50))⟩⟩]

-- Actual host decisions, usage, permits, AP2 evaluations and visited HTTP exchanges.
def observed : Report := ⟨[
  ⟨"ready",
    none,
    (some ⟨"result", 1, 2, (some true), (some 50), "eip155:8453", "tx-42", ""⟩),
    ⟨29, 1⟩,
    (some ("job-9", "eip155:8453", "tx-42")),
    (some (⟨0, 0⟩, true, 100)),
    [⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_0123456789ABCDEF")), .inl .valid⟩,
      ⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_0123456789ABCDEF")), .inr (.httpError ⟨false, "eip155:8453", "tx-42", "settlement_pending"⟩ none)⟩,
      ⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_0123456789ABCDEF")), .inr (.result ⟨true, "eip155:8453", "tx-42", ""⟩ (some 50))⟩]⟩],
  ⟨29, 1⟩, 1, 1⟩

theorem agrees : report limits prior submissions = observed := by decide +kernel

theorem accounted : SafeReport limits prior submissions observed := by
  rw [← agrees]
  exact report_safe limits prior submissions (by unfold AP2.Within; decide +kernel)

theorem reserved :
    let final := submissions.foldl (advance limits) ({usage := prior} : Store)
    observed.usage.spent = prior.spent + (final.rows.map (fun e => e.purchase.payment.amount)).sum := by
  rw [← agrees]
  exact (trace_safe limits prior submissions (by unfold AP2.Within; decide +kernel)).2.1

#print axioms agrees
#print axioms accounted
#print axioms reserved
end ConcreteCheckout
