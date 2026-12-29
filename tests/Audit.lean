import Payments
import Main
import Lean

#print axioms Payments.receive_records
#print axioms Payments.step_records
#print axioms Payments.trace_records
#print axioms Payments.accepted_iff
#print axioms Payments.journals
#print axioms Payments.at_most_once
#print axioms Payments.settlement_authorized
#print axioms Payments.delivery_consistent
#print axioms Payments.pending_bound
#print axioms Payments.retry_bound
#print axioms Payments.timeout_preserves
#print axioms Payments.pinned_transaction
#print axioms Payments.step_budget
#print axioms Payments.retry_limit
#print axioms Payments.AP2.merchant_id
#print axioms Payments.AP2.merchant_fallback
#print axioms Payments.AP2.check_iff
#print axioms Payments.AP2.trace_budget
#print axioms Payments.AP2.nearestEven_bound
#print axioms Payments.AP2.sdk_boundary
#print axioms Payments.AP2.sdk_agrees
#print axioms Payments.AP2.exact_only_iff
#print axioms Payments.X402.at_most_two
#print axioms Payments.X402.two_iff
#print axioms Payments.X402.no_settlement_iff
#print axioms Payments.X402.safe_delivery
#print axioms Payments.X402.mismatch_rejects
#print axioms Payments.X402.changed_tx_rejects
#print axioms Payments.X402.accepts_iff
#print axioms Payments.X402.select_first
#print axioms Payments.X402.percentage_iff
#print axioms Payments.X402.within_cap
#print axioms Payments.X402.wrong_amount_rejects
#print axioms Payments.Identifier.check_iff
#print axioms Payments.Identifier.validated_iff
#print axioms Payments.Identifier.required_iff
#print axioms Payments.Identifier.optional_does_not_validate
#print axioms Payments.Checkout.gate_iff
#print axioms Payments.Checkout.replay
#print axioms Payments.Checkout.classify_iff
#print axioms Payments.Checkout.permit_sound
#print axioms Payments.Checkout.reserve_safe
#print axioms Payments.Checkout.trace_safe
#print axioms Payments.Checkout.remembers
#print axioms Payments.Checkout.no_second_permit
#print axioms Payments.Checkout.permitted_http_error
#print axioms Payments.Checkout.reading_supported
#print axioms Payments.Checkout.recorded_permits
#print axioms Payments.Checkout.all_supported
#print axioms Payments.Checkout.every_usage
#print axioms Payments.Checkout.report_safe

#print axioms Payments.AP2.precision
#print axioms Payments.AP2.grid_bounds
#print axioms Payments.AP2.budget_window
#print axioms Payments.AP2.sdk_upward
#print axioms Payments.AP2.exact_only_boundary
#print axioms Payments.AP2.sdk_only_boundary
#print axioms Payments.AP2.conservative_iff
#print axioms Payments.Checkout.gate_budget

#print axioms Payments.Durable.serializable
#print axioms Payments.Durable.Backed.authorized
#print axioms Payments.Durable.restore_sound
#print axioms Payments.Durable.Sound.unique_grants
#print axioms Payments.Durable.Sound.unique_effects
#print axioms Payments.Durable.Sound.pending_iff
#print axioms Payments.Durable.run_safe
#print axioms Payments.Durable.reboot_exact
#print axioms Payments.Durable.cut_resume
#print axioms Payments.Durable.commit_wins
#print axioms Payments.Durable.stale_discards
#print axioms Payments.Durable.race_lost
#print axioms Payments.Durable.crash_discards
#print axioms Payments.Durable.retry_no_effect
#print axioms Payments.Durable.early_ack
#print axioms Payments.Durable.reconcile
#print axioms Payments.Durable.permit_once

#print axioms Payments.Settlement.sound
#print axioms Payments.Settlement.Covered.balance
#print axioms Payments.Settlement.Covered.dual_limit
#print axioms Payments.Settlement.SafeTrace.same_charge

-- Select declarations by their defining modules. This also checks private
-- helpers and generated lemmas absent from the human-readable list above.
open Lean in
run_cmd do
  let header := (← getEnv).header
  let mut count : Nat := 0
  for mod in header.moduleNames, data in header.moduleData do
    if mod.getRoot == `Payments || mod == `Main then
      for info in data.constants do
        if info.isAxiom then throwError "unproved declaration {info.name}"
        if info.isTheorem then
          count := count + 1
          for dep in ← collectAxioms info.name do
            unless [``propext, ``Classical.choice, ``Quot.sound].contains dep do
              throwError "unexpected axiom {dep} in {info.name}"
  if count == 0 then throwError "no theorems imported"
  logInfo m!"Checked dependencies of {count} theorems including generated declarations"
