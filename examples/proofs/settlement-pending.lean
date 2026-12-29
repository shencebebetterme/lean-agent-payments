import Payments.SettlementSafety

-- scripts/verify_settlement.py checks the byte digest outside Lean.
-- Recording SHA-256 8fe58da9e849829eb26c771726dd3661ebcda147c6ee23704250bd73e94a19c9
open Payments Payments.Settlement
namespace SettlementReplay
set_option maxRecDepth 16384
set_option maxHeartbeats 8000000

def limits : AP2.Policy := ⟨"USD", 1, 50, 100, 4, [⟨"m-17", "Data Lab", "https://example.org"⟩], ["synthetic-1"], "checkout-1"⟩
def prior : AP2.Usage := ⟨0, 0⟩
def requests : List Checkout.Submission := [
  ⟨(.info true (some "pay_sqlite_test_0")),
    ⟨⟨⟨"job-0", "https://example.org/data/0", "eip155:8453", "token-A", "merchant-1", 100⟩, "m-17", "synthetic-1", "checkout-1", 29, 50, "POST", "normalized-job-0"⟩,
      ⟨"USD", 29, ⟨"m-17", "Data Lab", "https://example.org"⟩, "synthetic-1", "checkout-1"⟩,
      ⟨"job-0", "https://example.org/data/0", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩,
      ⟨"job-0", "https://example.org/data/0", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 50, 60⟩⟩,
      "POST",
      "normalized-job-0"⟩,
    ⟨.valid, .timeout, .timeout⟩⟩,
  ⟨(.info true (some "pay_sqlite_test_1")),
    ⟨⟨⟨"job-1", "https://example.org/data/1", "eip155:8453", "token-A", "merchant-1", 100⟩, "m-17", "synthetic-1", "checkout-1", 45, 90, "POST", "normalized-job-1"⟩,
      ⟨"USD", 45, ⟨"m-17", "Data Lab", "https://example.org"⟩, "synthetic-1", "checkout-1"⟩,
      ⟨"job-1", "https://example.org/data/1", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 90, 60⟩⟩,
      ⟨"job-1", "https://example.org/data/1", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 90, 60⟩⟩,
      "POST",
      "normalized-job-1"⟩,
    ⟨.valid, .timeout, .timeout⟩⟩,
  ⟨(.info true (some "pay_sqlite_test_2")),
    ⟨⟨⟨"job-2", "https://example.org/data/2", "eip155:8453", "token-A", "merchant-1", 100⟩, "m-17", "synthetic-1", "checkout-1", 35, 70, "POST", "normalized-job-2"⟩,
      ⟨"USD", 35, ⟨"m-17", "Data Lab", "https://example.org"⟩, "synthetic-1", "checkout-1"⟩,
      ⟨"job-2", "https://example.org/data/2", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 70, 60⟩⟩,
      ⟨"job-2", "https://example.org/data/2", ⟨"exact", "eip155:8453", "token-A", "merchant-1", 70, 60⟩⟩,
      "POST",
      "normalized-job-2"⟩,
    ⟨.valid, .timeout, .timeout⟩⟩]

def row0 : Bill := ⟨"pay_sqlite_test_0", "job-0", "normalized-job-0", "eip155:8453", "token-A", "merchant-1", 50, 29⟩
def row1 : Bill := ⟨"pay_sqlite_test_1", "job-1", "normalized-job-1", "eip155:8453", "token-A", "merchant-1", 90, 45⟩

-- Request slot, process exit code and post-exit journal projections.
def sample : List Frame := [
  ⟨0, 73, ⟨⟨29, 1⟩, [row0], [⟨1, row0⟩], []⟩⟩,
  ⟨1, 72, ⟨⟨74, 2⟩, [row1, row0], [⟨1, row0⟩], []⟩⟩,
  ⟨2, 10, ⟨⟨74, 2⟩, [row1, row0], [⟨1, row0⟩], []⟩⟩,
  ⟨0, 0, ⟨⟨74, 2⟩, [row1, row0], [⟨1, row0⟩], [⟨1, row0⟩]⟩⟩]

theorem checked : accepts limits prior requests sample = true := by decide +kernel

theorem insured : SafeTrace limits prior requests sample :=
  Payments.Settlement.sound checked

theorem balanced (f : Frame) (hf : f ∈ sample) :
    let v := f.observed
    v.usage.spent = prior.spent + (v.acknowledgements.map Charge.cents).sum +
      (v.unconfirmed.map Charge.cents).sum + (v.uncharged.map Bill.cents).sum :=
  (insured.every f hf).balance

theorem sameCharge {a b : Frame} (ha : a ∈ sample) (hb : b ∈ sample) {x y : Charge}
    (hx : x ∈ a.observed.charges) (hy : y ∈ b.observed.charges)
    (same : x.bill.key = y.bill.key ∨ x.bill.requestId = y.bill.requestId) : x = y :=
  insured.same_charge ha hb hx hy same

#print axioms checked
#print axioms insured
#print axioms balanced
#print axioms sameCharge
end SettlementReplay
