import Payments.CheckoutEvidence

-- scripts/verify_checkout.py checks the byte digests outside Lean.
-- Input SHA-256 6cfbf82f68b5f04d6a15337fc6373a103c4ac39e63a57eb461e3b047507f04d9
-- SDK transcript SHA-256 5607d8a4fbaee6848decfa4d467eaae437ef8560df2d4f14e934f6497163007f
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
    ⟨.valid, (.httpError ⟨false, "eip155:8453", "tx-42", "settlement_pending"⟩ (some 49)), (.result ⟨true, "eip155:8453", "tx-42", ""⟩ (some 50))⟩⟩,
  ⟨(.info true (some "pay_0123456789ABCDEF")),
    ⟨⟨⟨"job-9", "https://example.org/data/9", "eip155:8453", "token-A", "merchant-1", 75⟩, "m-17", "synthetic-1", "checkout-1", 29, 50, "POST", "normalized-job-9"⟩,
      ⟨"USD", 29, ⟨"m-17", "Data Lab", "https://example.org"⟩, "synthetic-1", "checkout-1"⟩,
      ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩,
      ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩,
      "POST",
      "normalized-job-9"⟩,
    ⟨.valid, (.httpError ⟨false, "eip155:8453", "tx-42", "settlement_pending"⟩ none), (.result ⟨true, "eip155:8453", "tx-42", ""⟩ (some 50))⟩⟩,
  ⟨(.info true (some "pay_123456789ABCDEFG")),
    ⟨⟨⟨"job-10", "https://example.org/data/9", "eip155:8453", "token-A", "merchant-1", 75⟩, "m-17", "synthetic-1", "checkout-1", 29, 50, "POST", "normalized-job-10"⟩,
      ⟨"USD", 29, ⟨"m-17", "Data Lab", "https://example.org"⟩, "synthetic-1", "checkout-1"⟩,
      ⟨"job-10", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩,
      ⟨"job-10", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩,
      "POST",
      "normalized-job-10"⟩,
    ⟨.valid, (.httpError ⟨false, "eip155:8453", "tx-42", "settlement_pending"⟩ none), (.result ⟨true, "eip155:8453", "tx-42", ""⟩ (some 50))⟩⟩]

-- Actual host decisions, usage, permits, AP2 evaluations and visited HTTP exchanges.
def observed : Report := ⟨[
  ⟨"review",
    none,
    (some ⟨"result", 1, 2, (some true), (some 50), "eip155:8453", "tx-42", ""⟩),
    ⟨29, 1⟩,
    none,
    (some (⟨0, 0⟩, true, 100)),
    [⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_0123456789ABCDEF")), .inl .valid⟩,
      ⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_0123456789ABCDEF")), .inr (.httpError ⟨false, "eip155:8453", "tx-42", "settlement_pending"⟩ (some 49))⟩,
      ⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-9", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_0123456789ABCDEF")), .inr (.result ⟨true, "eip155:8453", "tx-42", ""⟩ (some 50))⟩]⟩,
  ⟨"cached",
    (some "review"),
    none,
    ⟨29, 1⟩,
    none,
    none,
    []⟩,
  ⟨"reused_tx",
    none,
    (some ⟨"result", 1, 2, (some true), (some 50), "eip155:8453", "tx-42", ""⟩),
    ⟨58, 2⟩,
    none,
    (some (⟨29, 1⟩, true, 100)),
    [⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-10", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_123456789ABCDEFG")), .inl .valid⟩,
      ⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-10", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_123456789ABCDEFG")), .inr (.httpError ⟨false, "eip155:8453", "tx-42", "settlement_pending"⟩ none)⟩,
      ⟨⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩, ⟨"job-10", "https://example.org/data/9", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩, (.info true (some "pay_123456789ABCDEFG")), .inr (.result ⟨true, "eip155:8453", "tx-42", ""⟩ (some 50))⟩]⟩],
  ⟨58, 2⟩, 2, 0⟩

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
