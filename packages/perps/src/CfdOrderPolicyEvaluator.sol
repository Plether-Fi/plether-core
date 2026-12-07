// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdOrderPolicyEvaluatorBase, ICfdOrderPolicyEngineView} from "@plether/perps/CfdOrderPolicyEvaluatorBase.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEngineLens} from "@plether/perps/interfaces/ICfdEngineLens.sol";
import {ICfdEnginePlanner} from "@plether/perps/interfaces/ICfdEnginePlanner.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {IPletherOracle} from "@plether/perps/interfaces/IPletherOracle.sol";
import {OpenOrderFundingLib} from "@plether/perps/libraries/OpenOrderFundingLib.sol";
import {OracleFreshnessPolicyLib} from "@plether/perps/libraries/OracleFreshnessPolicyLib.sol";
import {OrderFailurePolicyLib} from "@plether/perps/libraries/OrderFailurePolicyLib.sol";

interface ICommittedPolicyRouter {

    function engine() external view returns (ICfdOrderPolicyEngineView);
    function engineLensForCommit() external view returns (ICfdEngineLens);
    function pletherOracle() external view returns (IPletherOracle);
    function lifecycleBook() external view returns (IOrderLifecycleBook);

}

/// @notice Public policy evaluator; internal snapshot and assessment logic is shared with read-only lenses.
contract CfdOrderPolicyEvaluator is CfdOrderPolicyEvaluatorBase, ICfdOrderPolicyEvaluator {

    /// @inheritdoc ICfdOrderPolicyEvaluator
    function validateOpenCommit(
        address account,
        OrderV3Types.OrderRequest calldata request,
        uint256 commitPrice,
        uint256 executionBountyAssets
    ) external view {
        ICommittedPolicyRouter router = ICommittedPolicyRouter(msg.sender);
        ICfdOrderPolicyEngineView engine = router.engine();
        ICfdEngineLens lens = router.engineLensForCommit();
        ICfdEngineTypes.OpenPreview memory preview =
            lens.previewOpen(account, request.side, request.sizeDelta, request.marginDelta, commitPrice);
        CfdEnginePlanTypes.OpenRevertCode code = CfdEnginePlanTypes.OpenRevertCode(
            lens.previewOpenCommitRevertCode(
                account, request.side, request.sizeDelta, request.marginDelta, commitPrice, executionBountyAssets
            )
        );
        // Pending opens reserve pool capacity immediately. Enforce opposing-position, pool-risk, and numeric failures
        // even on a stale mark.
        if (OrderFailurePolicyLib.isPredictablyInvalidOpen(uint8(code), false)) {
            revert IOrderRouterErrors.OrderRouter__PredictableOpenInvalid(uint8(code));
        }
        if (OrderFailurePolicyLib.isPredictablyInvalidOpen(uint8(code), true)) {
            uint64 markTime = engine.lastMarkTime();
            if (
                markTime != 0
                    && !OracleFreshnessPolicyLib.isStale(
                        markTime, router.pletherOracle().getOrderExecutionPolicy(false).maxStaleness, block.timestamp
                    )
            ) {
                revert IOrderRouterErrors.OrderRouter__PredictableOpenInvalid(uint8(code));
            }
        }

        uint8 pendingSkewCode =
            router.lifecycleBook().pendingOpenSkewRevertCode(request.side, request.sizeDelta, commitPrice);
        if (pendingSkewCode != uint8(CfdEnginePlanTypes.OpenRevertCode.OK)) {
            revert IOrderRouterErrors.OrderRouter__PredictableOpenInvalid(pendingSkewCode);
        }
        _validateOpenCommitFunding(engine, request, commitPrice, preview.vpiAssets);
    }

    function _validateOpenCommitFunding(
        ICfdOrderPolicyEngineView engine,
        OrderV3Types.OrderRequest calldata request,
        uint256 commitPrice,
        int256 previewVpiAssets
    ) private view {
        CfdTypes.RiskParams memory riskParams = engine.riskParams();
        uint256 notionalAssets = request.sizeDelta / CfdTypes.SIZE_QUANTUM * commitPrice;
        CfdEnginePlanTypes.OpenRevertCode fundingCode = OpenOrderFundingLib.validate(
            riskParams,
            engine.isFadWindow(),
            notionalAssets,
            notionalAssets * engine.executionFeeBps() / 10_000,
            previewVpiAssets,
            request.marginDelta,
            request.bounds
        );
        if (fundingCode != CfdEnginePlanTypes.OpenRevertCode.OK) {
            revert IOrderRouterErrors.OrderRouter__PredictableOpenInvalid(uint8(fundingCode));
        }
    }

    struct CommittedAssessmentRequest {
        address engineAddress;
        uint64 orderId;
        address executor;
        uint256 executionPrice;
        uint256 extraSameOi;
        uint256 reducedOppOi;
        uint256 closePayoutAssets;
    }

    function assessCommittedOrder(
        address engineAddress,
        uint64 orderId,
        address executor,
        uint256 executionPrice
    ) external view returns (OrderV3Types.ExecutionAssessment memory assessment) {
        return
            _assessCommittedOrder(CommittedAssessmentRequest(engineAddress, orderId, executor, executionPrice, 0, 0, 0));
    }

    /// @inheritdoc ICfdOrderPolicyEvaluator
    function assessCommittedOpenWithPendingShift(
        address engineAddress,
        uint64 orderId,
        uint256 executionPrice,
        uint256 extraSameOi,
        uint256 reducedOppOi,
        uint256 pendingClosePayoutAssets
    ) external view returns (OrderV3Types.ExecutionAssessment memory assessment) {
        return _assessCommittedOrder(
            CommittedAssessmentRequest(
                engineAddress, orderId, address(0), executionPrice, extraSameOi, reducedOppOi, pendingClosePayoutAssets
            )
        );
    }

    function _assessCommittedOrder(
        CommittedAssessmentRequest memory req
    ) private view returns (OrderV3Types.ExecutionAssessment memory assessment) {
        ICfdOrderPolicyEngineView engine = ICfdOrderPolicyEngineView(req.engineAddress);
        address router = engine.orderRouter();
        IOrderLifecycleBook book = ICommittedPolicyRouter(router).lifecycleBook();
        OrderV3Types.PendingIntent memory pending = _pending(book, req.orderId);
        book.validateBountyFunding(req.orderId);
        (IOrderRouterAccounting.PendingOrderView memory viewOrder,) =
            IOrderRouterAccounting(router).getPendingOrderView(req.orderId);
        CfdTypes.Order memory order = CfdTypes.Order({
            account: pending.account,
            sizeDelta: viewOrder.sizeDelta,
            marginDelta: viewOrder.marginDelta,
            targetPrice: viewOrder.targetPrice,
            commitTime: viewOrder.commitTime,
            commitBlock: viewOrder.commitBlock,
            orderId: req.orderId,
            side: viewOrder.side,
            isClose: viewOrder.isClose
        });
        AssessmentContext memory context = AssessmentContext(
            req.engineAddress,
            req.executor,
            req.executionPrice,
            IHousePool(engine.pool()).totalAssets(),
            pending.executionBountyAssets,
            order.isClose && IOrderRouterAccounting(router).pendingOrderCounts(order.account) == 1,
            pending.commitment.carryCollectedAssets
        );
        ICfdEnginePlanner planner = ICfdEnginePlanner(engine.planner());
        CfdEnginePlanTypes.RawSnapshot memory snapshot =
            _buildRawSnapshot(engine, order.account, context.poolDepthAssets, context.poolDepthAssets);
        if (!order.isClose && (req.extraSameOi != 0 || req.reducedOppOi != 0 || req.closePayoutAssets != 0)) {
            _applyPendingShift(snapshot, order.side, req);
        }
        // Execution assesses before releasing this order's reservation. Project that release for planner parity.
        uint256 release = viewOrder.committedMarginAssets;
        snapshot.lockedBuckets.committedOrderMarginAssets -= release;
        snapshot.lockedBuckets.totalLockedMarginAssets -= release;
        snapshot.accountBuckets.otherLockedMarginAssets -= release;
        snapshot.accountBuckets.totalLockedMarginAssets -= release;
        snapshot.accountBuckets.freeSettlementAssets += release;
        assessment = _assessSnapshot(context, order, pending.bounds, planner, snapshot, viewOrder.committedMarginAssets);
        if (order.isClose) {
            if (assessment.postPositionSize != 0 && book.closeRequiresFullExit(order.orderId)) {
                revert ICfdEngineTypes.CfdEngine__TypedOrderFailure(
                    CfdEnginePlanTypes.ExecutionFailurePolicyCategory.UserInvalid,
                    uint8(CfdEnginePlanTypes.CloseRevertCode.DUST_POSITION),
                    true
                );
            }
        } else {
            _enforceCommittedSkewCap(
                book.openCommitMaxSkewAssets(order.orderId), order, snapshot, context.currentOraclePrice
            );
        }
    }

    /// @dev Projects earlier pending same-side opens, opposing closes, and close payouts into the band snapshot.
    function _applyPendingShift(
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        CfdTypes.Side side,
        CommittedAssessmentRequest memory req
    ) private pure {
        uint256 price = req.executionPrice > snapshot.capPrice ? snapshot.capPrice : req.executionPrice;
        uint256 extraLots = req.extraSameOi / CfdTypes.SIZE_QUANTUM;
        if (side == CfdTypes.Side.LONG) {
            snapshot.longSide.openInterest += req.extraSameOi;
            snapshot.longSide.maxProfitAssets += extraLots * price;
            snapshot.shortSide.openInterest = snapshot.shortSide.openInterest > req.reducedOppOi
                ? snapshot.shortSide.openInterest - req.reducedOppOi
                : 0;
        } else {
            snapshot.shortSide.openInterest += req.extraSameOi;
            snapshot.shortSide.maxProfitAssets += extraLots * (snapshot.capPrice - price);
            snapshot.longSide.openInterest = snapshot.longSide.openInterest > req.reducedOppOi
                ? snapshot.longSide.openInterest - req.reducedOppOi
                : 0;
        }
        if (req.closePayoutAssets != 0) {
            snapshot.poolAssets =
                snapshot.poolAssets > req.closePayoutAssets ? snapshot.poolAssets - req.closePayoutAssets : 0;
            snapshot.poolCashAssets =
                snapshot.poolCashAssets > req.closePayoutAssets ? snapshot.poolCashAssets - req.closePayoutAssets : 0;
        }
    }

    /// @dev Prevents post-commit pool depth growth (such as `settleLpEpoch`) from loosening a pending open's skew cap.
    function _enforceCommittedSkewCap(
        uint256 maxSkewAssets,
        CfdTypes.Order memory order,
        CfdEnginePlanTypes.RawSnapshot memory snapshot,
        uint256 executionPrice
    ) private pure {
        if (maxSkewAssets == 0) {
            return;
        }
        uint256 longLots = snapshot.longSide.openInterest / CfdTypes.SIZE_QUANTUM;
        uint256 shortLots = snapshot.shortSide.openInterest / CfdTypes.SIZE_QUANTUM;
        uint256 samePost =
            (order.side == CfdTypes.Side.LONG ? longLots : shortLots) + order.sizeDelta / CfdTypes.SIZE_QUANTUM;
        uint256 oppLots = order.side == CfdTypes.Side.LONG ? shortLots : longLots;
        uint256 price = executionPrice > snapshot.capPrice ? snapshot.capPrice : executionPrice;
        if (samePost > oppLots && (samePost - oppLots) * price > maxSkewAssets) {
            revert ICfdEngineTypes.CfdEngine__TypedOrderFailure(
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.ProtocolStateInvalidated,
                uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH),
                false
            );
        }
    }

    function _pending(
        IOrderLifecycleBook book,
        uint64 orderId
    ) private view returns (OrderV3Types.PendingIntent memory pending) {
        pending = book.pendingIntent(orderId);
        if (pending.account == address(0)) {
            revert CfdOrderPolicyEvaluator__ReservationMismatch(orderId);
        }
        if (
            block.timestamp > pending.timing.executionDeadline
                || (pending.bounds.expectedConfigHash != bytes32(0)
                    && book.currentExecutionConfigHash() != pending.bounds.expectedConfigHash)
        ) {
            revert CfdOrderPolicyEvaluator__CommittedPolicyChanged(orderId);
        }
    }

    /// @inheritdoc ICfdOrderPolicyEvaluator
    function assessOrder(
        address engineAddress,
        CfdTypes.Order calldata order,
        address executor,
        uint256 currentOraclePrice,
        uint256 poolDepthAssets,
        OrderV3Types.ExecutionBounds calldata bounds,
        uint256 executionBountyAssets
    ) external view returns (OrderV3Types.ExecutionAssessment memory assessment) {
        AssessmentContext memory context;
        context.engineAddress = engineAddress;
        context.executor = executor;
        context.currentOraclePrice = currentOraclePrice;
        context.poolDepthAssets = poolDepthAssets;
        context.executionBountyAssets = executionBountyAssets;
        return _assessOrder(context, order, bounds);
    }

    /// @inheritdoc ICfdOrderPolicyEvaluator
    function evaluateOpen(
        CfdEnginePlanTypes.RawSnapshot calldata snapshot,
        CfdEnginePlanTypes.OpenDelta calldata delta,
        OrderV3Types.ExecutionBounds calldata bounds,
        uint256 executionBountyAssets
    ) external pure returns (OrderV3Types.ExecutionAssessment memory assessment) {
        CfdEnginePlanTypes.RawSnapshot memory snapshotCopy = snapshot;
        CfdEnginePlanTypes.OpenDelta memory deltaCopy = delta;
        OrderV3Types.ExecutionBounds memory boundsCopy = bounds;
        return _evaluateOpen(
            snapshotCopy, deltaCopy, boundsCopy, executionBountyAssets, false, deltaCopy.marginDeltaAssets, 0
        );
    }

    /// @inheritdoc ICfdOrderPolicyEvaluator
    function evaluateClose(
        CfdEnginePlanTypes.RawSnapshot calldata snapshot,
        CfdEnginePlanTypes.CloseDelta calldata delta,
        OrderV3Types.ExecutionBounds calldata bounds,
        uint256 executionBountyAssets
    ) external pure returns (OrderV3Types.ExecutionAssessment memory assessment) {
        CfdEnginePlanTypes.RawSnapshot memory snapshotCopy = snapshot;
        CfdEnginePlanTypes.CloseDelta memory deltaCopy = delta;
        OrderV3Types.ExecutionBounds memory boundsCopy = bounds;
        return _evaluateClose(snapshotCopy, deltaCopy, boundsCopy, executionBountyAssets, false, false, 0);
    }

}
