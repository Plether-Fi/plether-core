// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {CloseAccountingLib} from "@plether/perps/libraries/CloseAccountingLib.sol";
import {LiquidationAccountingLib} from "@plether/perps/libraries/LiquidationAccountingLib.sol";
import {MarginClearinghouseAccountingLib} from "@plether/perps/libraries/MarginClearinghouseAccountingLib.sol";
import {OpenAccountingLib} from "@plether/perps/libraries/OpenAccountingLib.sol";
import {PositionRiskAccountingLib} from "@plether/perps/libraries/PositionRiskAccountingLib.sol";

/// @title CfdEnginePlanTypes
/// @notice Snapshot and delta structs for the plan→apply architecture.
/// @dev Plan functions are pure over a `RawSnapshot` and return typed deltas. Apply functions consume deltas to
///      perform state mutations and external calls. Unless stated otherwise, settlement token amounts use 6 decimals, prices use
///      8 decimals, position sizes and open interest use 18 decimals, basis-point values use a 10,000 denominator,
///      and timestamps are Unix seconds.
library CfdEnginePlanTypes {

    /// @notice Carry and custody effects recorded when an order is committed.
    /// @dev Close commitments have no bounty; open-order commitments can fund one from free settlement and
    ///      record custody after both bounty and committed-margin reservations.
    struct CloseCommitment {
        uint256 carryCollectedAssets;
        uint256 carryOutstandingAssets;
        uint256 bountyFromFreeAssets;
        uint256 settlementBeforeAssets;
        uint256 settlementAfterAssets;
        uint256 freeSettlementAfterAssets;
    }

    /// @notice Failure-lifecycle classification used by router open-order policy.
    enum OpenFailurePolicyCategory {
        /// @notice The plan succeeded or the code has no open-failure policy.
        None,
        /// @notice Current inputs or state allow the router to reject the order at commit time.
        CommitTimeRejectable,
        /// @notice Execution failed because the user's order or collateral became invalid.
        ExecutionTimeUserInvalid,
        /// @notice Execution failed because protocol state changed after commitment.
        ExecutionTimeProtocolStateInvalidated
    }

    /// @notice Router classification for a failure discovered during execution.
    enum ExecutionFailurePolicyCategory {
        /// @notice The plan succeeded and no failure policy applies.
        None,
        /// @notice The order is invalid because of user-controlled inputs or collateral.
        UserInvalid,
        /// @notice The order was invalidated by changed protocol state.
        ProtocolStateInvalidated
    }

    // ──────────────────────────────────────────────
    //  SNAPSHOT (input to all plan functions)
    // ──────────────────────────────────────────────

    /// @notice Aggregate planning state for one position side.
    /// @param maxProfitAssets Maximum-profit liability envelope for the side.
    /// @param openInterest Aggregate synthetic-token size, with 18 decimals.
    /// @param entryNotional Aggregate exact entry cost scaled by `1e20`, with 26-decimal precision.
    /// @param totalMargin Aggregate canonical position margin for the side.
    struct SideSnapshot {
        uint256 maxProfitAssets;
        uint256 openInterest;
        uint256 entryNotional;
        uint256 totalMargin;
    }

    /// @notice Complete read-only engine input supplied to a planner call.
    /// @dev Some context fields are retained for plan/apply parity even when the current planner does not read them.
    ///      Callers must construct a mutually consistent snapshot; the planner does not authenticate or reload it.
    /// @param position Account's current canonical position.
    /// @param positionEntryCostAssetAtoms Exact remaining position entry basis, in 6-decimal settlement token atoms.
    /// @param account Clearinghouse account whose collateral and claims are represented.
    /// @param currentTimestamp Snapshot timestamp in Unix seconds; used by commitment-carry projection.
    /// @param lastMarkPrice Latest stored mark price; close-commitment planning checks availability and uses it for
    ///        partial-close health. Open, close-execution, and liquidation plans do not read it.
    /// @param lastMarkTime Latest stored mark publish time; close-commitment planning checks that it is nonzero.
    ///        Open, close-execution, and liquidation plans do not read it.
    /// @param carryIndex Current global cumulative carry index, scaled by 1e18.
    /// @param positionLastCarryIndex Global carry index last checkpointed for the position, scaled by 1e18.
    /// @param longSide Aggregate LONG-side state.
    /// @param shortSide Aggregate SHORT-side state.
    /// @param poolAssets Gross physical assets used for planning; VPI and skew subtract claims and positive accrued VPI.
    /// @param poolCashAssets Physical-asset basis for open solvency and cash available for payouts and fee top-ups.
    /// @param poolAdditionalReservedAssets Unassigned assets and freshly queued claimant inflows protected from fee
    ///        top-ups.
    /// @param poolDeferredPendingClaimantAssets Deferred pending claimant residual protected from fee top-ups only to
    ///        the extent it exceeds trader claims and refundable positive VPI.
    /// @param poolQueuesTradingRevenue Whether new revenue joins the pending claimant reserve until reconciliation.
    /// @param accountBuckets Aggregate clearinghouse custody buckets for `account`.
    /// @param lockedBuckets Typed clearinghouse margin buckets for `account`.
    /// @param liquidationReserveAssets Dedicated backing for the configured liquidation charge.
    /// @param actionReserveAssets Aggregate action reserve, including VPI backing and protected execution bounties.
    /// @param vpiRebateReserveAssets Dedicated backing for negative lifetime VPI, included in `actionReserveAssets`.
    /// @param protectedExecutionBountyAssets Execution-bounty reservations excluded from action-charge collection.
    /// @param protectedPositionMarginAssets Portion of active pledge protected from increases until the queue clears.
    /// @param protectedReleasedMarginAssets Released top-ups still encumbered for the pending queue and available
    ///        for carry and action charges on closes and liquidation.
    /// @param unsettledCarryAssets Carry already checkpointed but not yet collected for `account`.
    /// @param totalTraderClaimBalanceAssets Aggregate outstanding trader-claim liability.
    /// @param totalPositiveVpiAccruedAssets Aggregate refundable positive lifetime VPI held in pool cash.
    /// @param totalNegativeVpiAccruedAssets Aggregate negative lifetime VPI backed in the clearinghouse.
    /// @param traderClaimBalanceForAccount Outstanding trader claim owned by `account`.
    /// @param degradedMode Whether the engine was already in degraded mode.
    /// @param capPrice Maximum execution and risk price, with 8 decimals.
    /// @param riskParams Risk, carry, VPI, and bounty parameters.
    /// @param executionFeeBps Execution fee charged on trade notional, in basis points.
    /// @param isFadWindow Whether FAD margin policy is active.
    /// @param oracleFrozen Whether frozen-market close-spread policy is active.
    /// @param frozenCloseSpreadBps Spread charged on oracle-frozen close notional, in basis points.
    /// @param settlementBufferBps Protected headroom required per unit of maximum directional liability, in basis points.
    struct RawSnapshot {
        CfdTypes.Position position;
        uint256 positionEntryCostAssetAtoms;
        address account;

        uint256 currentTimestamp;
        uint256 lastMarkPrice;
        uint64 lastMarkTime;
        uint256 carryIndex;
        uint256 positionLastCarryIndex;

        SideSnapshot longSide;
        SideSnapshot shortSide;

        uint256 poolAssets;
        uint256 poolCashAssets;
        uint256 poolAdditionalReservedAssets;
        uint256 poolDeferredPendingClaimantAssets;
        bool poolQueuesTradingRevenue;

        IMarginClearinghouse.AccountAssetBuckets accountBuckets;
        IMarginClearinghouse.LockedMarginBuckets lockedBuckets;
        uint256 liquidationReserveAssets;
        uint256 actionReserveAssets;
        uint256 vpiRebateReserveAssets;
        uint256 protectedExecutionBountyAssets;
        uint256 protectedPositionMarginAssets;
        uint256 protectedReleasedMarginAssets;

        uint256 unsettledCarryAssets;
        uint256 totalTraderClaimBalanceAssets;
        uint256 totalPositiveVpiAccruedAssets;
        uint256 totalNegativeVpiAccruedAssets;
        uint256 traderClaimBalanceForAccount;
        bool degradedMode;

        uint256 capPrice;
        CfdTypes.RiskParams riskParams;
        uint256 executionFeeBps;
        bool isFadWindow;
        bool oracleFrozen;
        uint256 frozenCloseSpreadBps;
        uint256 settlementBufferBps;
    }

    /// @notice Projected protocol solvency state after a close or liquidation.
    /// @param effectiveAssetsAfterAssets Physical assets after planned cash flow, net of trader claims.
    /// @param maxLiabilityAfterAssets Maximum remaining side-liability envelope.
    /// @param triggersDegradedMode Whether this operation newly crosses into degraded mode.
    /// @param postOpDegradedMode Whether projected effective assets are below projected maximum liability.
    struct SolvencyPreview {
        uint256 effectiveAssetsAfterAssets;
        uint256 maxLiabilityAfterAssets;
        bool triggersDegradedMode;
        bool postOpDegradedMode;
    }

    // ──────────────────────────────────────────────
    //  OPEN DELTA
    // ──────────────────────────────────────────────

    /// @notice Typed business-rule result returned by open/increase planning.
    enum OpenRevertCode {
        /// @notice Planning completed successfully.
        OK,
        /// @notice The account has a position on the opposite side and must close it first.
        MUST_CLOSE_OPPOSING,
        /// @notice New exposure is disabled because the engine is in degraded mode.
        DEGRADED_MODE,
        /// @notice Resulting notional cannot support the configured minimum liquidation charge.
        POSITION_TOO_SMALL,
        /// @notice Post-trade side skew exceeds the configured pool-relative limit.
        SKEW_TOO_HIGH,
        /// @notice Carry, settlement debits, or planned margin locking/unlocking exceed eligible account collateral.
        MARGIN_DRAINED_BY_FEES,
        /// @notice Post-trade position margin or equity fails the initial-margin and liquidation checks.
        INSUFFICIENT_INITIAL_MARGIN,
        /// @notice Projected effective solvency assets cannot cover maximum liability plus protected settlement headroom.
        SOLVENCY_EXCEEDED,
        /// @notice Requested size is zero or not divisible by the canonical 100-token position quantum.
        INVALID_SIZE_QUANTUM,
        /// @notice Order-supplied margin cannot fund the position's required dedicated liquidation reserve.
        LIQUIDATION_RESERVE_UNFUNDED,
        /// @notice Existing VPI backing is deficient, or the order's net rebate and new pledge cannot fund the increase.
        VPI_REBATE_RESERVE_UNFUNDED,
        /// @notice The open exceeds canonical position storage or representable accounting intermediates.
        NUMERIC_DOMAIN_EXCEEDED
    }

    /// @notice Planned open/increase result and all values needed by the settlement sidecar.
    /// @dev On failure, `valid` is false and fields populated before the failing check remain diagnostic only.
    /// @param valid Whether all planning checks passed.
    /// @param revertCode Typed failure code, or `OK` on success.
    /// @param openState Detailed notional, VPI, fee, margin-requirement, and entry-price calculation.
    /// @param posSide Side of the resulting position.
    /// @param newPosSize Resulting position size, with 18 decimals.
    /// @param newPosEntryPrice Display-only average entry price from exact resulting entry cost per lot, rounded down.
    /// @param newPosEntryCostAssetAtoms Exact resulting position entry basis, in 6-decimal settlement token atoms.
    /// @param posVpiAccruedDelta Signed 6-decimal settlement token VPI added to accrual; positive is a charge, negative a rebate.
    /// @param posMaxProfitIncrease Increase in the position maximum-profit envelope, in 6-decimal settlement token.
    /// @param positionMarginAfterOpen Resulting clearinghouse position-margin bucket in 6-decimal settlement token.
    /// @param sideOiIncrease Increase in aggregate side open interest, with 18 decimals.
    /// @param sideEntryNotionalDelta Signed change in exact side entry cost scaled by `1e20`, with 26-decimal precision.
    /// @param requiredEffectiveAssetsAfterAssets Claims-net physical assets required to cover price liability,
    ///        settlement headroom, and the projected positive lifetime-VPI reserve.
    /// @param sideMaxProfitIncrease Increase in the aggregate side maximum-profit envelope, in 6-decimal settlement token.
    /// @param tradeCostAssets Signed VPI plus execution fee; positive debits the account and negative rebates it.
    /// @param marginDeltaAssets Order margin supplied for the open/increase.
    /// @param netMarginChange Exact signed change in PnL pledge after action cost and VPI/liquidation-reserve carve-outs.
    /// @param poolRebatePayoutAssets Pool-funded cash needed when `tradeCostAssets` is negative.
    /// @param executionFeeAssets Execution fee included in `tradeCostAssets`.
    /// @param pendingCarryAssets Total checkpointed and indexed carry to realize before opening.
    /// @param sideTotalMarginBefore Aggregate selected-side margin after carry and before the open, in 6-decimal settlement token.
    /// @param sideTotalMarginAfterOpen Projected aggregate selected-side margin, in 6-decimal settlement token.
    /// @param account Account copied from the order and mutated during settlement.
    /// @param sizeDelta Order size increase, with 18 decimals.
    /// @param price Execution price capped at `RawSnapshot.capPrice`, with 8 decimals.
    struct OpenDelta {
        bool valid;
        OpenRevertCode revertCode;

        OpenAccountingLib.OpenState openState;

        CfdTypes.Side posSide;
        uint256 newPosSize;
        uint256 newPosEntryPrice;
        uint256 newPosEntryCostAssetAtoms;
        int256 posVpiAccruedDelta;
        uint256 posMaxProfitIncrease;
        uint256 positionMarginAfterOpen;
        uint256 liquidationReserveBeforeAssets;
        uint256 liquidationReserveAfterAssets;

        uint256 sideOiIncrease;
        int256 sideEntryNotionalDelta;
        uint256 requiredEffectiveAssetsAfterAssets;
        uint256 sideMaxProfitIncrease;

        int256 tradeCostAssets;
        uint256 marginDeltaAssets;
        int256 netMarginChange;
        uint256 poolRebatePayoutAssets;

        uint256 executionFeeAssets;
        uint256 pendingCarryAssets;

        uint256 vpiRebateReserveBeforeAssets;
        uint256 vpiRebateReserveAfterAssets;
        uint256 vpiRebateReserveFromPledgeAssets;

        uint256 sideTotalMarginBefore;
        uint256 sideTotalMarginAfterOpen;

        address account;
        uint256 sizeDelta;
        uint256 price;
    }

    // ──────────────────────────────────────────────
    //  CLOSE DELTA
    // ──────────────────────────────────────────────

    /// @notice Typed business-rule result returned by close/decrease planning.
    enum CloseRevertCode {
        /// @notice Planning completed successfully.
        OK,
        /// @notice Requested close size exceeds the snapshot position size.
        CLOSE_SIZE_EXCEEDS,
        /// @notice A below-minimum close admitted as a projected full exit would leave a live position.
        DUST_POSITION,
        /// @notice Requested close size is zero or not divisible by the canonical 100-token position quantum.
        INVALID_SIZE_QUANTUM,
        /// @notice A partial close cannot collect every assessed action charge without touching protected collateral.
        PARTIAL_ACTION_CHARGE_UNCOLLECTIBLE,
        /// @notice Dedicated reserve does not fully back the position's negative lifetime-VPI obligation.
        VPI_REBATE_RESERVE_UNDERFUNDED,
        PARTIAL_CLOSE_UNHEALTHY,
        /// @notice The committed close direction differs from the nonzero live position.
        SIDE_MISMATCH
    }

    /// @notice Coarse close-payout classification; price PnL and action economics are settled separately.
    enum SettlementType {
        /// @notice No fresh payout, raw price loss, or collected action charge remains after isolated settlement.
        ZERO,
        /// @notice The close has a net price payout or paid action rebate, even if another component consumes collateral.
        GAIN,
        /// @notice No fresh payout is due, and the close has a raw price loss or collected action charge.
        LOSS
    }

    /// @notice Planned close/decrease result and all values needed by the settlement sidecar.
    /// @dev On failure, `valid` is false and fields populated before the failing check remain diagnostic only.
    /// @param valid Whether all planning checks passed.
    /// @param revertCode Typed failure code, or `OK` on success.
    /// @param closeState Detailed PnL, VPI, fee, spread, released-margin, and remaining-position calculation.
    /// @param postLongOi Projected LONG open interest, with 18 decimals.
    /// @param postShortOi Projected SHORT open interest, with 18 decimals.
    /// @param posMarginAfter Canonical position margin remaining after the close, in 6-decimal settlement token.
    /// @param posSizeDelta Position size removed, with 18 decimals.
    /// @param posMaxProfitReduction Reduction in the position maximum-profit envelope, in 6-decimal settlement token.
    /// @param posVpiAccruedReduction Signed proportional lifetime VPI removed, in 6-decimal settlement token.
    /// @param deletePosition Whether settlement removes the entire position.
    /// @param side Side of the position being reduced.
    /// @param sideOiDecrease Reduction in aggregate side open interest, with 18 decimals.
    /// @param sideEntryNotionalReduction Exact entry basis removed from the side, scaled by `1e20` to 26 decimals.
    /// @param sideMaxProfitReduction Reduction in aggregate side maximum-profit envelope, in 6-decimal settlement token.
    /// @param unlockMarginAssets Unconsumed close-allocated pledge released while preserving the remaining terminal cap.
    /// @param settlementType Coarse payout-first classification after price and action settlement planning.
    /// @param lossAssets Raw realized price loss before same-account claim and PnL-pledge collection.
    /// @param freshTraderPayoutAssets Net price payout plus the actually payable action rebate.
    /// @param freshPayoutIsImmediate Whether no price claim is created; also true for a valid zero-payout close.
    /// @param freshPayoutCreatesClaim Whether the net price payout creates a trader claim; action rebates never do.
    /// @param existingTraderClaimConsumedAssets Same-account claim consumed first toward raw realized price loss.
    /// @param existingTraderClaimRemainingAssets Account claim remaining after price-loss netting, before any new price claim.
    /// @param executionFeeAssets Assessed execution fee capped by eligible withheld price gain and collected action cash.
    /// @param protocolFeeTopUpAssets Additional unreserved pool cash planned for the protocol treasury fee credit.
    /// @param pendingCarryAssets Total checkpointed and indexed carry before margin-first collection and action settlement.
    /// @param totalMarginBefore Aggregate selected-side position margin after projected carry collection, in 6-decimal settlement token.
    /// @param totalMarginAfterClose Projected aggregate selected-side margin after the close, in 6-decimal settlement token.
    /// @param solvency Projected post-close solvency and degraded-mode flags.
    /// @param account Account copied from the order and mutated during settlement.
    /// @param sizeDelta Requested size reduction, with 18 decimals.
    /// @param price Execution price capped at `RawSnapshot.capPrice`, with 8 decimals.
    /// @param realizedPnlAssets Signed realized price PnL before VPI, fee, spread, and carry.
    struct CloseDelta {
        uint256 safeMarginReleaseAssets;
        uint256 actionChargeFromReleasedMarginAssets;
        uint256 netReleasedMarginAssets;
        bool valid;
        CloseRevertCode revertCode;

        CloseAccountingLib.CloseState closeState;
        uint256 postLongOi;
        uint256 postShortOi;

        uint256 posMarginAfter;
        uint256 posSizeDelta;
        uint256 posEntryPriceAfter;
        uint256 posEntryCostAfterAssetAtoms;
        uint256 liquidationReserveReleaseAssets;
        uint256 posMaxProfitReduction;
        int256 posVpiAccruedReduction;
        bool deletePosition;

        CfdTypes.Side side;
        uint256 sideOiDecrease;
        uint256 sideEntryNotionalReduction;
        uint256 sideMaxProfitReduction;

        uint256 unlockMarginAssets;

        SettlementType settlementType;
        uint256 lossAssets;

        uint256 priceGainAssets;
        uint256 priceLossAssets;
        uint256 pricePnlClaimConsumedAssets;
        uint256 pricePnlPledgeConsumedAssets;
        uint256 priceLossWrittenOffAssets;

        uint256 actionChargeAssessedAssets;
        uint256 actionChargeWithheldAssets;
        uint256 actionChargeToCollectAssets;
        uint256 actionReserveConsumedAssets;
        uint256 actionCommittedMarginConsumedAssets;
        uint256 actionChargeCollectedAssets;
        uint256 actionChargeWaivedAssets;
        uint256 actionProtocolFeeCreditedAssets;
        uint256 vpiRebateReserveBeforeAssets;
        uint256 vpiRebateReserveAfterAssets;
        uint256 vpiRebateReserveConsumedAssets;
        uint256 actionRebateAssets;
        uint256 pricePayoutAssets;
        bool pricePayoutIsImmediate;
        bool pricePayoutCreatesClaim;
        uint256 actionRebatePaidAssets;
        uint256 actionRebateWaivedAssets;

        uint256 freshTraderPayoutAssets;
        bool freshPayoutIsImmediate;
        bool freshPayoutCreatesClaim;
        uint256 existingTraderClaimConsumedAssets;
        uint256 existingTraderClaimRemainingAssets;
        uint256 executionFeeAssets;
        uint256 protocolFeeTopUpAssets;
        uint256 pendingCarryAssets;
        /// @notice Carry collected from margin and free settlement before the remaining action settlement.
        uint256 realizedCarryAssets;

        uint256 totalMarginBefore;
        uint256 totalMarginAfterClose;

        SolvencyPreview solvency;

        address account;
        uint256 sizeDelta;
        uint256 price;
        int256 realizedPnlAssets;
    }

    // ──────────────────────────────────────────────
    //  LIQUIDATION DELTA
    // ──────────────────────────────────────────────

    /// @notice Planned full-position liquidation and all values needed by the settlement sidecar.
    /// @dev When `liquidatable` is false, only pre-check diagnostic fields are authoritative.
    /// @param liquidatable Whether P+C price equity breaches the active requirement or an independent delinquency applies.
    /// @param riskState Exact price PnL, P+C equity, notional, and margin requirement; its liquidation flag also includes
    ///        uncovered-carry delinquency. Underfunded negative-VPI backing reverts before risk planning.
    /// @param liquidationState Liquidation equity and total-charge split calculation.
    /// @param side Side of the position being liquidated.
    /// @param posSize Full position size removed, with 18 decimals.
    /// @param posMargin Canonical position margin after projected carry collection, in 6-decimal settlement token.
    /// @param posMaxProfit Position maximum-profit envelope removed from aggregate liability, in 6-decimal settlement token.
    /// @param posEntryPrice Position entry price, with 8 decimals.
    /// @param sideOiDecrease Reduction in aggregate side open interest, with 18 decimals.
    /// @param sideMaxProfitDecrease Reduction in aggregate side maximum-profit envelope, in 6-decimal settlement token.
    /// @param sideEntryNotionalReduction Exact entry basis removed from the side, scaled by `1e20` to 26 decimals.
    /// @param liquidationChargeAssets Total configured liquidation charge collected from the account.
    /// @param keeperBountyAssets Configured keeper share credited through clearinghouse settlement.
    /// @param protocolLiquidationFeeAssets Configured protocol share credited to the treasury clearinghouse account.
    /// @param lpLiquidationFeeAssets Remaining LP share transferred to the HousePool.
    /// @param liquidationReachableCollateralAssets Diagnostic post-carry PnL pledge plus same-account claim and VPI reserve;
    ///        the separate liquidation reserve caps the keeper/protocol/LP charge.
    /// @param residualAssets Diagnostic price equity less the liquidation charge; does not determine isolated cash routing.
    /// @param residualPlan Full PnL-pledge unlock used by isolated liquidation settlement.
    /// @param settlementSeizedAssets Price-loss pledge plus the LP liquidation fee; excludes separately collected action cash.
    /// @param settlementRetainedAssets Projected settlement balance after all debits and any immediate price payout.
    ///        Already includes freshTraderPayoutAssets when freshPayoutIsImmediate; never add that payout a second time.
    /// @param freshTraderPayoutAssets New price gain after action-charge withholding, payable in full or recorded as a claim.
    /// @param freshPayoutIsImmediate Whether current unreserved pool cash can service the fresh payout.
    /// @param freshPayoutCreatesClaim Whether the fresh payout is expected to remain a trader-claim liability.
    /// @param existingTraderClaimConsumedAssets Existing claim value netted once against exact liquidation price loss.
    /// @param existingTraderClaimRemainingAssets Account claim balance remaining after planned netting.
    /// @param pendingCarryAssets Total checkpointed and indexed carry; only carry not directly realized enters the action path.
    /// @param solvency Projected post-liquidation solvency and degraded-mode flags.
    /// @param account Account copied from the snapshot and liquidated during settlement.
    /// @param price Liquidation price capped at `RawSnapshot.capPrice`, with 8 decimals.
    struct LiquidationDelta {
        bool liquidatable;

        PositionRiskAccountingLib.PositionRiskState riskState;
        LiquidationAccountingLib.LiquidationState liquidationState;

        CfdTypes.Side side;
        uint256 posSize;
        uint256 posMargin;
        uint256 posMaxProfit;
        uint256 posEntryPrice;
        uint256 posEntryCostAssetAtoms;

        uint256 sideOiDecrease;
        uint256 sideMaxProfitDecrease;
        uint256 sideEntryNotionalReduction;

        uint256 liquidationChargeAssets;
        uint256 keeperBountyAssets;
        uint256 protocolLiquidationFeeAssets;
        uint256 lpLiquidationFeeAssets;
        uint256 liquidationReachableCollateralAssets;

        uint256 priceGainAssets;
        uint256 priceLossAssets;
        uint256 pricePnlClaimConsumedAssets;
        uint256 pricePnlPledgeConsumedAssets;
        uint256 priceLossWrittenOffAssets;

        uint256 actionChargeAssessedAssets;
        uint256 actionChargeWithheldAssets;
        uint256 actionChargeToCollectAssets;
        uint256 actionReserveConsumedAssets;
        uint256 actionCommittedMarginConsumedAssets;
        uint256 actionChargeCollectedAssets;
        uint256 actionChargeWaivedAssets;
        uint256 vpiRebateReserveBeforeAssets;
        uint256 vpiRebateReserveAfterAssets;
        uint256 vpiRebateReserveConsumedAssets;

        int256 residualAssets;
        MarginClearinghouseAccountingLib.LiquidationResidualPlan residualPlan;

        uint256 settlementSeizedAssets;
        uint256 settlementRetainedAssets;
        uint256 freshTraderPayoutAssets;
        bool freshPayoutIsImmediate;
        bool freshPayoutCreatesClaim;
        uint256 existingTraderClaimConsumedAssets;
        uint256 existingTraderClaimRemainingAssets;

        uint256 pendingCarryAssets;
        /// @notice Carry collected from margin and free settlement before the remaining action settlement.
        uint256 realizedCarryAssets;

        SolvencyPreview solvency;

        address account;
        uint256 price;
    }

}
