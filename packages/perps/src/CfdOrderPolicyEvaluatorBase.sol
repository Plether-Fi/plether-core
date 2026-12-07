// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdMath} from "@plether/perps/CfdMath.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEnginePlanner} from "@plether/perps/interfaces/ICfdEnginePlanner.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {CfdEngineCollateralSnapshotLib} from "@plether/perps/libraries/CfdEngineCollateralSnapshotLib.sol";
import {CfdEnginePlanLib} from "@plether/perps/libraries/CfdEnginePlanLib.sol";
import {CfdEngineRawSnapshotLib} from "@plether/perps/libraries/CfdEngineRawSnapshotLib.sol";
import {MarginClearinghouseAccountingLib} from "@plether/perps/libraries/MarginClearinghouseAccountingLib.sol";
import {OpenOrderFundingLib} from "@plether/perps/libraries/OpenOrderFundingLib.sol";
import {PositionRiskAccountingLib} from "@plether/perps/libraries/PositionRiskAccountingLib.sol";

/// @dev Permissionless Engine read surface used to build policy-evaluation snapshots.
interface ICfdOrderPolicyEngineView {

    function positions(
        address account
    )
        external
        view
        returns (
            uint256 size,
            uint256 margin,
            uint256 entryPrice,
            uint256 maxProfitAssets,
            CfdTypes.Side side,
            uint64 lastUpdateTime,
            int256 vpiAccrued
        );

    function positionEntryCostAssetAtoms(
        address account
    ) external view returns (uint256);

    function positionCarryState(
        address account
    ) external view returns (uint256 maxProfitAssets, uint256 lastCarryIndex, uint64 lastCarryTimestamp);

    function sides(
        uint256 index
    ) external view returns (uint256 maxProfitAssets, uint256 openInterest, uint256 entryNotional, uint256 totalMargin);

    function currentCarryIndex() external view returns (uint256);

    function planner() external view returns (address);

    function pool() external view returns (address);

    function clearinghouse() external view returns (address);

    function orderRouter() external view returns (address);

    function lastMarkPrice() external view returns (uint256);

    function lastMarkTime() external view returns (uint64);

    function riskParams() external view returns (CfdTypes.RiskParams memory);

    function traderClaimBalanceAssets(
        address account
    ) external view returns (uint256);

    function unsettledCarryAssets(
        address account
    ) external view returns (uint256);

    function totalTraderClaimBalanceAssets() external view returns (uint256);

    function totalPositiveVpiAccruedAssets() external view returns (uint256);

    function totalNegativeVpiAccruedAssets() external view returns (uint256);

    function degradedMode() external view returns (bool);

    function CAP_PRICE() external view returns (uint256);

    function executionFeeBps() external view returns (uint256);
    function settlementBufferBps() external view returns (uint256);

    function isFadWindow() external view returns (bool);

    function isOracleFrozen() external view returns (bool);

    function frozenCloseSpreadBps() external view returns (uint256);

}

/// @title CfdOrderPolicyEvaluatorBase
/// @notice Shared policy coordinator that derives a plan or evaluates a caller-supplied plan.
/// @dev Provides internal snapshot, planner-call, and bound-check helpers for the public evaluator and close preview.
///      `_assessOrder` reads the supplied Engine and its dependencies and invokes one open or close planner. Its
///      snapshot reads the Engine's live `settlementBufferBps`, so planning enforces the configured buffer.
///      Pure helpers accept caller-supplied snapshots and deltas for deterministic simulation. Bounds follow
///      `ConstraintKind` order and equality passes. Full closes skip post-position equity and leverage bounds.
abstract contract CfdOrderPolicyEvaluatorBase {

    uint256 private constant BPS = 10_000;

    function _settlementAfterBounty(
        uint256 settlementAssets,
        uint256 bountyAssets,
        bool bountyReturnsToAccount
    ) private pure returns (uint256) {
        if (settlementAssets < bountyAssets) {
            revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__InsufficientBountyBacking(
                settlementAssets, bountyAssets
            );
        }
        return bountyReturnsToAccount ? settlementAssets : settlementAssets - bountyAssets;
    }

    struct AssessmentContext {
        address engineAddress;
        address executor;
        uint256 currentOraclePrice;
        uint256 poolDepthAssets;
        uint256 executionBountyAssets;
        bool drainsAccountQueue;
        uint256 commitmentCarryAssets;
    }

    function _assessOrder(
        AssessmentContext memory context,
        CfdTypes.Order memory order,
        OrderV3Types.ExecutionBounds memory bounds
    ) internal view returns (OrderV3Types.ExecutionAssessment memory assessment) {
        ICfdOrderPolicyEngineView engine = ICfdOrderPolicyEngineView(context.engineAddress);
        ICfdEnginePlanner planner = ICfdEnginePlanner(engine.planner());
        CfdEnginePlanTypes.RawSnapshot memory snapshot =
            _buildRawSnapshot(engine, order.account, context.poolDepthAssets);
        return _assessSnapshot(context, order, bounds, planner, snapshot, order.marginDelta);
    }

    function _assessSnapshot(
        AssessmentContext memory context,
        CfdTypes.Order memory order,
        OrderV3Types.ExecutionBounds memory bounds,
        ICfdEnginePlanner planner,
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        uint256 availableOrderMarginAssets
    ) internal pure returns (OrderV3Types.ExecutionAssessment memory) {
        if (order.isClose) {
            return _assessCloseSnapshot(context, order, bounds, planner, snapshot);
        }
        return _assessOpenSnapshot(context, order, bounds, planner, snapshot, availableOrderMarginAssets);
    }

    function _assessCloseSnapshot(
        AssessmentContext memory context,
        CfdTypes.Order memory order,
        OrderV3Types.ExecutionBounds memory bounds,
        ICfdEnginePlanner planner,
        CfdEnginePlanTypes.RawSnapshot memory snapshot
    ) private pure returns (OrderV3Types.ExecutionAssessment memory) {
        CfdEnginePlanTypes.CloseDelta memory closeDelta = planner.planClose(snapshot, order, context.currentOraclePrice);
        return _evaluateClose(
            snapshot,
            closeDelta,
            bounds,
            context.executionBountyAssets,
            context.executor == order.account,
            context.drainsAccountQueue,
            context.commitmentCarryAssets
        );
    }

    function _assessOpenSnapshot(
        AssessmentContext memory context,
        CfdTypes.Order memory order,
        OrderV3Types.ExecutionBounds memory bounds,
        ICfdEnginePlanner planner,
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        uint256 availableOrderMarginAssets
    ) private pure returns (OrderV3Types.ExecutionAssessment memory) {
        CfdEnginePlanTypes.OpenDelta memory openDelta = planner.planOpen(snapshot, order, context.currentOraclePrice);
        return _evaluateOpen(
            snapshot,
            openDelta,
            bounds,
            context.executionBountyAssets,
            context.executor == order.account,
            availableOrderMarginAssets,
            context.commitmentCarryAssets
        );
    }

    function _evaluateOpen(
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        CfdEnginePlanTypes.OpenDelta memory delta,
        OrderV3Types.ExecutionBounds memory bounds,
        uint256 executionBountyAssets,
        bool bountyReturnsToAccount,
        uint256 availableOrderMarginAssets,
        uint256 commitmentCarryAssets
    ) internal pure returns (OrderV3Types.ExecutionAssessment memory assessment) {
        _requireValidOpenDelta(delta);
        assessment.mode = _requireAllowedMode(snapshot, bounds.allowedExecutionModes);
        uint256 boundedActionChargeAssets;
        (assessment, boundedActionChargeAssets) =
            _buildOpenAssessment(snapshot, delta, executionBountyAssets, bountyReturnsToAccount, assessment.mode);
        assessment.grossAccountDebitAssets += commitmentCarryAssets;
        assessment.actionChargeAssessedAssets += commitmentCarryAssets;
        assessment.actionChargeCollectedAssets += commitmentCarryAssets;
        assessment.carryAssets += commitmentCarryAssets;
        _requireStandaloneOpenFunding(snapshot, delta, bounds, availableOrderMarginAssets);
        // Exclude execution-time accrued carry from debit/charge bounds so checkpointing carry cannot toggle fills.
        boundedActionChargeAssets += commitmentCarryAssets;
        _enforceBounds(
            assessment,
            bounds,
            executionBountyAssets,
            false,
            boundedActionChargeAssets + executionBountyAssets,
            boundedActionChargeAssets
        );
    }

    /// @dev A queued increase must satisfy its own risk policy without an earlier position, claim, or free cash.
    ///      Negative VPI is backed by its dedicated reserve, so it does not add to the new position's pledge.
    function _requireStandaloneOpenFunding(
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        CfdEnginePlanTypes.OpenDelta memory delta,
        OrderV3Types.ExecutionBounds memory bounds,
        uint256 availableOrderMarginAssets
    ) private pure {
        if (availableOrderMarginAssets < delta.marginDeltaAssets) {
            revert ICfdEngineTypes.CfdEngine__TypedOrderFailure(
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.UserInvalid,
                uint8(CfdEnginePlanTypes.OpenRevertCode.MARGIN_DRAINED_BY_FEES),
                false
            );
        }

        CfdEnginePlanTypes.OpenRevertCode fundingCode = OpenOrderFundingLib.validate(
            snapshot.riskParams,
            snapshot.isFadWindow,
            delta.openState.notionalAssets,
            delta.executionFeeAssets,
            delta.posVpiAccruedDelta,
            availableOrderMarginAssets,
            bounds
        );
        if (fundingCode != CfdEnginePlanTypes.OpenRevertCode.OK) {
            revert ICfdEngineTypes.CfdEngine__TypedOrderFailure(
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.UserInvalid, uint8(fundingCode), false
            );
        }
    }

    function _evaluateClose(
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        CfdEnginePlanTypes.CloseDelta memory delta,
        OrderV3Types.ExecutionBounds memory bounds,
        uint256 executionBountyAssets,
        bool bountyReturnsToAccount,
        bool drainsAccountQueue,
        uint256 commitmentCarryAssets
    ) internal pure returns (OrderV3Types.ExecutionAssessment memory assessment) {
        _requireValidCloseDelta(delta);
        assessment.mode = _requireAllowedMode(snapshot, bounds.allowedExecutionModes);
        uint256 boundedGrossDebitAssets;
        uint256 boundedActionChargeAssets;
        (assessment, boundedGrossDebitAssets, boundedActionChargeAssets) = _buildCloseAssessment(
            snapshot, delta, executionBountyAssets, bountyReturnsToAccount, assessment.mode, drainsAccountQueue
        );
        // The snapshot already reflects commitment carry collection. Include it in the order totals before checking bounds.
        assessment.grossAccountDebitAssets += commitmentCarryAssets;
        assessment.actionChargeAssessedAssets += commitmentCarryAssets;
        assessment.actionChargeCollectedAssets += commitmentCarryAssets;
        assessment.carryAssets += commitmentCarryAssets;
        // Exclude execution-time accrued carry (both realized and uncovered) from debit/charge bounds.
        _enforceBounds(
            assessment,
            bounds,
            executionBountyAssets,
            delta.deletePosition,
            boundedGrossDebitAssets + commitmentCarryAssets,
            boundedActionChargeAssets + commitmentCarryAssets
        );
    }

    function _buildRawSnapshot(
        ICfdOrderPolicyEngineView engine,
        address account,
        uint256 poolDepthAssets
    ) internal view returns (CfdEnginePlanTypes.RawSnapshot memory snapshot) {
        return _buildRawSnapshot(engine, account, poolDepthAssets, IHousePool(engine.pool()).totalAssets());
    }

    /// @dev Authoritative assessment already read canonical pool cash. Reuse that observation; simulation callers
    ///      may supply a different pricing depth and use the three-argument overload to read canonical settlement cash.
    function _buildRawSnapshot(
        ICfdOrderPolicyEngineView engine,
        address account,
        uint256 poolDepthAssets,
        uint256 poolCashAssets
    ) internal view returns (CfdEnginePlanTypes.RawSnapshot memory snapshot) {
        IHousePool pool = IHousePool(engine.pool());
        CfdEngineRawSnapshotLib.loadCore(snapshot, address(engine), account, pool);
        snapshot.lastMarkPrice = engine.lastMarkPrice();
        snapshot.lastMarkTime = engine.lastMarkTime();

        snapshot.poolCashAssets = poolCashAssets;
        snapshot.longSide = CfdEngineRawSnapshotLib.loadSideState(address(engine), CfdTypes.Side.LONG);
        snapshot.shortSide = CfdEngineRawSnapshotLib.loadSideState(address(engine), CfdTypes.Side.SHORT);
        snapshot.poolAssets = poolDepthAssets;

        IMarginClearinghouse clearinghouse = IMarginClearinghouse(engine.clearinghouse());
        CfdEngineCollateralSnapshotLib.load(snapshot, clearinghouse, account, false);
        CfdEngineRawSnapshotLib.loadExecutionContext(snapshot, address(engine));
    }

    function _requireValidOpenDelta(
        CfdEnginePlanTypes.OpenDelta memory delta
    ) private pure {
        if (delta.revertCode != CfdEnginePlanTypes.OpenRevertCode.OK) {
            revert ICfdEngineTypes.CfdEngine__TypedOrderFailure(
                CfdEnginePlanLib.getExecutionFailurePolicyCategory(delta.revertCode), uint8(delta.revertCode), false
            );
        }
        if (!delta.valid) {
            revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__InvalidPlannerResult();
        }
    }

    function _requireValidCloseDelta(
        CfdEnginePlanTypes.CloseDelta memory delta
    ) private pure {
        if (delta.revertCode != CfdEnginePlanTypes.CloseRevertCode.OK) {
            revert ICfdEngineTypes.CfdEngine__TypedOrderFailure(
                CfdEnginePlanLib.getExecutionFailurePolicyCategory(delta.revertCode), uint8(delta.revertCode), true
            );
        }
        if (!delta.valid) {
            revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__InvalidPlannerResult();
        }
    }

    function _requireAllowedMode(
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        uint8 allowedExecutionModes
    ) private pure returns (OrderV3Types.ExecutionMode mode) {
        if (snapshot.oracleFrozen) {
            mode = OrderV3Types.ExecutionMode.Frozen;
        } else if (snapshot.isFadWindow) {
            mode = OrderV3Types.ExecutionMode.Fad;
        } else {
            mode = OrderV3Types.ExecutionMode.Live;
        }

        uint8 modeBit = mode == OrderV3Types.ExecutionMode.Live ? 1 : mode == OrderV3Types.ExecutionMode.Fad ? 2 : 4;
        if (allowedExecutionModes & modeBit == 0) {
            revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ExecutionModeDisallowed(
                mode, allowedExecutionModes
            );
        }
    }

    function _buildOpenAssessment(
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        CfdEnginePlanTypes.OpenDelta memory delta,
        uint256 executionBountyAssets,
        bool bountyReturnsToAccount,
        OrderV3Types.ExecutionMode mode
    ) private pure returns (OrderV3Types.ExecutionAssessment memory assessment, uint256 boundedActionChargeAssets) {
        assessment.mode = mode;
        assessment.executionNotionalAssets = delta.openState.notionalAssets;
        assessment.explicitFeesAssets = delta.executionFeeAssets;
        assessment.preSettlementBalanceAssets = snapshot.accountBuckets.settlementBalanceAssets;
        {
            uint256 positiveTradeCostAssets = 0;
            uint256 tradeRebateAssets = 0;
            if (delta.tradeCostAssets >= 0) {
                positiveTradeCostAssets = uint256(delta.tradeCostAssets);
            } else {
                tradeRebateAssets = _negativeMagnitude(delta.tradeCostAssets);
            }
            boundedActionChargeAssets = positiveTradeCostAssets;

            // A zero-size snapshot deliberately does not realize an inconsistent stale carry value during Engine apply.
            // slither-disable-next-line incorrect-equality
            uint256 realizedCarryAssets = snapshot.position.size == 0 ? 0 : delta.pendingCarryAssets;

            assessment.grossAccountDebitAssets = realizedCarryAssets + positiveTradeCostAssets + executionBountyAssets;
            assessment.actionChargeAssessedAssets = _netOpenActionCharge(realizedCarryAssets, delta.tradeCostAssets);
            assessment.actionChargeCollectedAssets = realizedCarryAssets + positiveTradeCostAssets;
            assessment.carryAssets = realizedCarryAssets;

            uint256 postSettlementBalanceAssets = assessment.preSettlementBalanceAssets - realizedCarryAssets;
            if (positiveTradeCostAssets > 0) {
                postSettlementBalanceAssets -= positiveTradeCostAssets;
            } else if (tradeRebateAssets > 0) {
                postSettlementBalanceAssets += tradeRebateAssets;
            }
            assessment.postSettlementBalanceAssets =
                _settlementAfterBounty(postSettlementBalanceAssets, executionBountyAssets, bountyReturnsToAccount);
        }

        assessment.vpiAssets = delta.posVpiAccruedDelta;
        assessment.executionFeeAssets = delta.executionFeeAssets;
        assessment.preTraderClaimAssets = snapshot.traderClaimBalanceForAccount;
        assessment.postTraderClaimAssets = snapshot.traderClaimBalanceForAccount;
        assessment.postPositionSize = delta.newPosSize;
        assessment.postPositionMarginAssets = delta.positionMarginAfterOpen;

        CfdTypes.Position memory projectedPosition = snapshot.position;
        projectedPosition.side = delta.posSide;
        projectedPosition.size = delta.newPosSize;
        projectedPosition.margin = delta.positionMarginAfterOpen;
        projectedPosition.entryPrice = delta.newPosEntryPrice;
        projectedPosition.maxProfitAssets = snapshot.position.maxProfitAssets + delta.posMaxProfitIncrease;
        projectedPosition.vpiAccrued = snapshot.position.vpiAccrued + delta.posVpiAccruedDelta;

        PositionRiskAccountingLib.PositionRiskState memory riskState = PositionRiskAccountingLib.buildExactPriceRiskState(
            projectedPosition,
            delta.newPosEntryCostAssetAtoms,
            delta.price,
            snapshot.capPrice,
            assessment.postPositionMarginAssets - snapshot.protectedPositionMarginAssets
                + assessment.postTraderClaimAssets,
            0
        );
        assessment.postPositionEquityAssets = riskState.equityAssets;
        assessment.postLeverageBps = _postLeverageBps(riskState.currentNotionalAssets, riskState.equityAssets);
    }

    function _buildCloseAssessment(
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        CfdEnginePlanTypes.CloseDelta memory delta,
        uint256 executionBountyAssets,
        bool bountyReturnsToAccount,
        OrderV3Types.ExecutionMode mode,
        bool drainsAccountQueue
    )
        private
        pure
        returns (
            OrderV3Types.ExecutionAssessment memory assessment,
            uint256 boundedGrossDebitAssets,
            uint256 boundedActionChargeAssets
        )
    {
        assessment.mode = mode;
        assessment.close = OrderV3Types.CloseEconomics({
            postFreeSettlementAssets: 0,
            safeMarginReleaseAssets: delta.safeMarginReleaseAssets,
            actionChargeFromReleasedMarginAssets: delta.actionChargeFromReleasedMarginAssets,
            netReleasedMarginAssets: delta.netReleasedMarginAssets,
            priceLossAssets: delta.priceLossAssets,
            pricePnlClaimConsumedAssets: delta.pricePnlClaimConsumedAssets,
            pricePnlPledgeConsumedAssets: delta.pricePnlPledgeConsumedAssets,
            priceLossWrittenOffAssets: delta.priceLossWrittenOffAssets,
            actionChargeWithheldAssets: delta.actionChargeWithheldAssets,
            actionChargeWaivedAssets: delta.actionChargeWaivedAssets
        });
        assessment.executionNotionalAssets = CfdMath.sizeToLots(delta.sizeDelta) * delta.price;
        {
            uint256 baseGrossDebitAssets =
                delta.pricePnlClaimConsumedAssets + delta.pricePnlPledgeConsumedAssets + executionBountyAssets;
            assessment.grossAccountDebitAssets =
                baseGrossDebitAssets + delta.realizedCarryAssets + delta.actionChargeCollectedAssets;
            boundedActionChargeAssets = Math.saturatingSub(
                delta.actionChargeAssessedAssets,
                Math.saturatingSub(delta.pendingCarryAssets, delta.realizedCarryAssets)
            );
            // Bound against assessed loss and non-carry action charges so post-commit top-ups or deposits cannot
            // increase collected debits on an underwater close to trip maxGrossAccountDebitAssets.
            boundedGrossDebitAssets = baseGrossDebitAssets + delta.priceLossWrittenOffAssets
                + Math.saturatingSub(boundedActionChargeAssets, delta.actionChargeWithheldAssets);
            assessment.actionChargeAssessedAssets = _netOpenActionCharge(
                delta.realizedCarryAssets, int256(delta.actionChargeAssessedAssets) - int256(delta.actionRebateAssets)
            );
            assessment.actionChargeCollectedAssets = delta.realizedCarryAssets + delta.actionChargeCollectedAssets;
            assessment.explicitFeesAssets = delta.closeState.executionFeeAssets + delta.closeState.frozenSpreadAssets;
            assessment.preSettlementBalanceAssets = snapshot.accountBuckets.settlementBalanceAssets;

            uint256 postSettlementBalanceAssets = assessment.preSettlementBalanceAssets - delta.realizedCarryAssets
                - delta.pricePnlPledgeConsumedAssets - delta.actionChargeCollectedAssets;
            if (delta.pricePayoutIsImmediate) {
                postSettlementBalanceAssets += delta.pricePayoutAssets;
            }
            postSettlementBalanceAssets += delta.actionRebatePaidAssets;
            assessment.postSettlementBalanceAssets =
                _settlementAfterBounty(postSettlementBalanceAssets, executionBountyAssets, bountyReturnsToAccount);
        }

        assessment.realizedPnlAssets = delta.realizedPnlAssets;
        assessment.vpiAssets = delta.closeState.vpiDeltaAssets;
        assessment.carryAssets = delta.pendingCarryAssets;
        assessment.executionFeeAssets = delta.closeState.executionFeeAssets;
        assessment.frozenSpreadAssets = delta.closeState.frozenSpreadAssets;
        assessment.preTraderClaimAssets = snapshot.traderClaimBalanceForAccount;
        assessment.postTraderClaimAssets = snapshot.traderClaimBalanceForAccount - delta.pricePnlClaimConsumedAssets;
        if (delta.pricePayoutCreatesClaim) {
            assessment.postTraderClaimAssets += delta.pricePayoutAssets;
        }
        assessment.postPositionSize = delta.closeState.remainingSize;
        assessment.postPositionMarginAssets = delta.posMarginAfter;
        {
            uint256 actionReserveAfter = snapshot.actionReserveAssets - delta.actionReserveConsumedAssets
                - (delta.vpiRebateReserveBeforeAssets - delta.vpiRebateReserveAfterAssets);
            // Pure simulation may omit the reservation; canonical close assessment always authenticates it.
            actionReserveAfter =
                actionReserveAfter > executionBountyAssets ? actionReserveAfter - executionBountyAssets : 0;
            uint256 lockedAfter = delta.posMarginAfter + snapshot.liquidationReserveAssets
                - delta.liquidationReserveReleaseAssets + snapshot.lockedBuckets.committedOrderMarginAssets
                - delta.actionCommittedMarginConsumedAssets + actionReserveAfter;
            if (
                !drainsAccountQueue
                    && (snapshot.protectedPositionMarginAssets != 0 || snapshot.protectedReleasedMarginAssets != 0)
            ) {
                lockedAfter += _protectedReleasedAfterClose(snapshot, delta);
            }
            assessment.close.postFreeSettlementAssets = assessment.postSettlementBalanceAssets > lockedAfter
                ? assessment.postSettlementBalanceAssets - lockedAfter
                : 0;
        }

        if (delta.deletePosition) {
            return (assessment, boundedGrossDebitAssets, boundedActionChargeAssets);
        }

        CfdTypes.Position memory projectedPosition = snapshot.position;
        projectedPosition.size = delta.closeState.remainingSize;
        projectedPosition.margin = delta.posMarginAfter;
        projectedPosition.entryPrice = delta.posEntryPriceAfter;
        projectedPosition.maxProfitAssets = snapshot.position.maxProfitAssets - delta.posMaxProfitReduction;
        projectedPosition.vpiAccrued = snapshot.position.vpiAccrued - delta.posVpiAccruedReduction;

        PositionRiskAccountingLib.PositionRiskState memory riskState = PositionRiskAccountingLib.buildExactPriceRiskState(
            projectedPosition,
            delta.posEntryCostAfterAssetAtoms,
            delta.price,
            snapshot.capPrice,
            assessment.postPositionMarginAssets + assessment.postTraderClaimAssets,
            0
        );
        assessment.postPositionEquityAssets = riskState.equityAssets;
        assessment.postLeverageBps = _postLeverageBps(riskState.currentNotionalAssets, riskState.equityAssets);
    }

    /// @dev Reconciles the released balance using the plan's collected amounts, then adds any newly released protection.
    function _protectedReleasedAfterClose(
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        CfdEnginePlanTypes.CloseDelta memory delta
    ) private pure returns (uint256) {
        if (!delta.deletePosition) {
            return snapshot.protectedReleasedMarginAssets;
        }
        uint256 carryFromPledge = Math.min(snapshot.position.margin, delta.realizedCarryAssets);
        uint256 releasedRemaining;
        {
            uint256 carryAfterPledge = delta.realizedCarryAssets - carryFromPledge;
            uint256 freeBefore = snapshot.accountBuckets.freeSettlementAssets;
            uint256 carryFromFree = Math.min(freeBefore, carryAfterPledge);
            releasedRemaining = snapshot.protectedReleasedMarginAssets - (carryAfterPledge - carryFromFree);

            uint256 releasedVpi = delta.vpiRebateReserveBeforeAssets - delta.vpiRebateReserveAfterAssets
                - delta.vpiRebateReserveConsumedAssets;
            uint256 freeForAction = freeBefore - carryFromFree + releasedVpi + delta.liquidationReserveReleaseAssets;
            uint256 actionFromFreeAndProtected = delta.actionChargeCollectedAssets
                - delta.vpiRebateReserveConsumedAssets - delta.actionReserveConsumedAssets
                - delta.actionCommittedMarginConsumedAssets - delta.actionChargeFromReleasedMarginAssets;
            releasedRemaining -= Math.saturatingSub(actionFromFreeAndProtected, freeForAction);
        }

        uint256 pledgeAfterLoss = snapshot.position.margin - carryFromPledge - delta.pricePnlPledgeConsumedAssets;
        return releasedRemaining
            + MarginClearinghouseAccountingLib.protectedCloseRelease(
            pledgeAfterLoss,
            Math.min(pledgeAfterLoss, snapshot.protectedPositionMarginAssets),
            delta.safeMarginReleaseAssets,
            delta.actionChargeFromReleasedMarginAssets
        );
    }

    /// @dev Bound precedence is deliberately identical to the order of `ConstraintKind` values.
    function _enforceBounds(
        OrderV3Types.ExecutionAssessment memory assessment,
        OrderV3Types.ExecutionBounds memory bounds,
        uint256 executionBountyAssets,
        bool fullClose,
        uint256 boundedGrossAccountDebitAssets,
        uint256 boundedActionChargeAssets
    ) private pure {
        _requireMaximum(
            OrderV3Types.ConstraintKind.ExecutionBounty, executionBountyAssets, bounds.maxExecutionBountyAssets
        );
        _requireMaximum(
            OrderV3Types.ConstraintKind.ExecutionNotional,
            assessment.executionNotionalAssets,
            bounds.maxExecutionNotionalAssets
        );
        _requireMaximum(
            OrderV3Types.ConstraintKind.GrossAccountDebit,
            boundedGrossAccountDebitAssets,
            bounds.maxGrossAccountDebitAssets
        );
        _requireMaximum(
            OrderV3Types.ConstraintKind.ActionCharge, boundedActionChargeAssets, bounds.maxActionChargeAssets
        );
        _requireMaximum(
            OrderV3Types.ConstraintKind.ExplicitFees, assessment.explicitFeesAssets, bounds.maxExplicitFeesAssets
        );
        _requireMaximum(
            OrderV3Types.ConstraintKind.PostPositionSize, assessment.postPositionSize, bounds.maxPostPositionSize
        );
        _requireMinimum(
            OrderV3Types.ConstraintKind.PostSettlementBalance,
            assessment.postSettlementBalanceAssets,
            bounds.minPostSettlementBalanceAssets
        );

        if (fullClose) {
            return;
        }

        uint256 normalizedEquityAssets =
            assessment.postPositionEquityAssets > 0 ? uint256(assessment.postPositionEquityAssets) : 0;
        if (assessment.postPositionEquityAssets < 0 || normalizedEquityAssets < bounds.minPostPositionEquityAssets) {
            revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation(
                OrderV3Types.ConstraintKind.PostPositionEquity,
                normalizedEquityAssets,
                bounds.minPostPositionEquityAssets
            );
        }
        _requireMaximum(OrderV3Types.ConstraintKind.PostLeverage, assessment.postLeverageBps, bounds.maxPostLeverageBps);
    }

    function _requireMaximum(
        OrderV3Types.ConstraintKind constraint,
        uint256 actual,
        uint256 limit
    ) private pure {
        if (actual > limit) {
            revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation(constraint, actual, limit);
        }
    }

    function _requireMinimum(
        OrderV3Types.ConstraintKind constraint,
        uint256 actual,
        uint256 limit
    ) private pure {
        if (actual < limit) {
            revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation(constraint, actual, limit);
        }
    }

    function _netOpenActionCharge(
        uint256 pendingCarryAssets,
        int256 tradeCostAssets
    ) private pure returns (uint256 actionChargeAssets) {
        if (tradeCostAssets >= 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            return pendingCarryAssets + uint256(tradeCostAssets);
        }
        uint256 rebateAssets = _negativeMagnitude(tradeCostAssets);
        return pendingCarryAssets > rebateAssets ? pendingCarryAssets - rebateAssets : 0;
    }

    function _negativeMagnitude(
        int256 value
    ) private pure returns (uint256 magnitude) {
        return uint256(-(value + 1)) + 1;
    }

    function _postLeverageBps(
        uint256 postNotionalAssets,
        int256 postEquityAssets
    ) private pure returns (uint256 leverageBps) {
        if (postEquityAssets <= 0) {
            return type(uint256).max;
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        return Math.mulDiv(postNotionalAssets, BPS, uint256(postEquityAssets), Math.Rounding.Ceil);
    }

}
