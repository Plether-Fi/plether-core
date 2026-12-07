// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEngineCore} from "@plether/perps/interfaces/ICfdEngineCore.sol";
import {ICfdEngineRiskParamsView} from "@plether/perps/interfaces/ICfdEngineRiskParamsView.sol";
import {ICfdEngineSettlementSidecar} from "@plether/perps/interfaces/ICfdEngineSettlementSidecar.sol";
import {ICfdOrderAdmissionValidator} from "@plether/perps/interfaces/ICfdOrderAdmissionValidator.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterEmergencyAdmin} from "@plether/perps/interfaces/IOrderRouterEmergencyAdmin.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {CfdEnginePlanLib} from "@plether/perps/libraries/CfdEnginePlanLib.sol";
import {OrderValidationLib} from "@plether/perps/libraries/OrderValidationLib.sol";

interface IAdmissionEngineSidecarView {

    function settlementSidecar() external view returns (ICfdEngineSettlementSidecar);

}

interface IAdmissionRouter is IOrderRouterAccounting {

    function lifecycleBook() external view returns (IOrderLifecycleBook);
    function admin() external view returns (address);

}

/// @notice Fixed feasibility and eligible queue projection, isolated from Router/lens deployment-size budgets.
/// @dev Reads only the permanently bound engine and its canonical Router. It never releases actual reservations.
contract CfdOrderAdmissionValidator is ICfdOrderAdmissionValidator, IOrderRouterErrors {

    ICfdEngineCore public immutable engine;

    struct QueuedPosition {
        bool exists;
        bool liveExists;
        bool exitedLivePosition;
        CfdTypes.Side side;
        uint256 size;
        uint256 closeableSize;
        // Worst-case size per side assuming every queued close fails: live size plus eligible queued opens.
        uint256[2] reachableSize;
        bool hasLivePendingOrder;
    }

    constructor(
        address engine_
    ) {
        engine = ICfdEngineCore(engine_);
    }

    /// @inheritdoc ICfdOrderAdmissionValidator
    function validateRequest(
        OrderV3Types.OrderRequest calldata request
    ) external view {
        (OrderValidationLib.ExecutionDomain memory domain,) = _domainAndRiskParams(0);
        _validateRequest(request, domain);
    }

    /// @inheritdoc ICfdOrderAdmissionValidator
    function validateOpen(
        address account,
        OrderV3Types.OrderRequest calldata request,
        uint256 bountyAssets
    ) external view {
        (OrderValidationLib.ExecutionDomain memory domain, CfdTypes.RiskParams memory riskParams) =
            _domainAndRiskParams(bountyAssets);
        _validateRequest(request, domain);
        QueuedPosition memory position = _queuedPosition(account, domain, riskParams);
        domain.executionBountyAssets = bountyAssets;
        uint8 otherSide = request.side == CfdTypes.Side.LONG ? uint8(CfdTypes.Side.SHORT) : uint8(CfdTypes.Side.LONG);
        if (position.reachableSize[otherSide] != 0) {
            revert OrderRouter__PredictableOpenInvalid(uint8(CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING));
        }
        // Queued closes may fail while later opens still fill, so they receive no credit against maxPostPositionSize.
        if (position.reachableSize[uint8(request.side)] > request.bounds.maxPostPositionSize - request.sizeDelta) {
            revert OrderRouter__ImpossibleExecutionRequest();
        }
        // With the open band on, post-position bounds are evaluated on live state only; disallow tight post-position
        // equity/leverage bounds when an earlier live pending order can change the account's pre-open position.
        if (
            position.hasLivePendingOrder && engine.minOpenSlippageToleranceBps() != 0
                && (request.bounds.minPostPositionEquityAssets != 0
                    || request.bounds.maxPostLeverageBps != type(uint32).max)
        ) {
            revert OrderRouter__ImpossibleExecutionRequest();
        }
        (uint256 minimumPrice, uint256 maximumPrice) = OrderValidationLib.executionPriceRange(
            request.side, false, request.sizeDelta, request.targetPrice, request.bounds, domain
        );
        if (position.exitedLivePosition) {
            uint8 exitCode =
                IAdmissionEngineSidecarView(address(engine)).settlementSidecar().queuedExitOpenRevertCode(account);
            if (exitCode != uint8(CfdEnginePlanTypes.OpenRevertCode.OK)) {
                revert OrderRouter__PredictableOpenInvalid(exitCode);
            }
        }
        CfdEnginePlanTypes.OpenRevertCode code = CfdEnginePlanLib.getQueuedOpenRevertCode(
            position.size,
            request.sizeDelta,
            request.marginDelta,
            minimumPrice,
            maximumPrice,
            domain.vpiDisabled ? domain.executionFeeBps : 0,
            riskParams
        );
        if (code != CfdEnginePlanTypes.OpenRevertCode.OK) {
            revert OrderRouter__PredictableOpenInvalid(uint8(code));
        }
    }

    /// @inheritdoc ICfdOrderAdmissionValidator
    function queuedPosition(
        address account
    ) external view returns (bool exists, CfdTypes.Side side, uint256 size, uint256 closeableSize) {
        (OrderValidationLib.ExecutionDomain memory domain, CfdTypes.RiskParams memory riskParams) =
            _domainAndRiskParams(0);
        QueuedPosition memory position = _queuedPosition(account, domain, riskParams);
        return (position.exists, position.side, position.size, position.closeableSize);
    }

    /// @inheritdoc ICfdOrderAdmissionValidator
    function prepareOpenCommitSnapshot(
        CfdEnginePlanTypes.RawSnapshot memory snap,
        uint256 executionBountyAssets
    ) external pure returns (CfdEnginePlanTypes.RawSnapshot memory) {
        // Match the clearinghouse's carry checkpoint before locking reserved settlement.
        CfdEnginePlanLib.projectCloseCommitCarry(snap);
        if (snap.accountBuckets.freeSettlementAssets < executionBountyAssets) {
            revert OrderRouter__InsufficientFreeEquity();
        }
        snap.accountBuckets.freeSettlementAssets -= executionBountyAssets;
        snap.accountBuckets.otherLockedMarginAssets += executionBountyAssets;
        snap.accountBuckets.totalLockedMarginAssets += executionBountyAssets;
        snap.lockedBuckets.reservedSettlementAssets += executionBountyAssets;
        snap.lockedBuckets.totalLockedMarginAssets += executionBountyAssets;
        snap.actionReserveAssets += executionBountyAssets;
        snap.protectedExecutionBountyAssets += executionBountyAssets;
        return snap;
    }

    function _validateRequest(
        OrderV3Types.OrderRequest calldata request,
        OrderValidationLib.ExecutionDomain memory domain
    ) private pure {
        OrderValidationLib.validateBaseCommit(request.sizeDelta, request.marginDelta, request.isClose);
        // Defer to Router precedence for ZeroPostLeverageBound (0) and SettlementFloorUnsupported (positive floor).
        if (
            request.isClose && request.bounds.minPostSettlementBalanceAssets == 0
                && request.bounds.maxPostLeverageBps != 0
                && (request.bounds.minPostPositionEquityAssets != 0
                    || request.bounds.maxPostLeverageBps != type(uint32).max)
        ) {
            revert OrderRouter__ClosePositionBoundsUnsupported();
        }
        if (
            !request.isClose
                && (request.sizeDelta / CfdTypes.SIZE_QUANTUM > type(uint112).max
                    || request.marginDelta > uint256(type(int256).max))
        ) {
            revert OrderRouter__PredictableOpenInvalid(uint8(CfdEnginePlanTypes.OpenRevertCode.NUMERIC_DOMAIN_EXCEEDED));
        }
        if (!OrderValidationLib.isRequestFeasible(
                request.side, request.isClose, request.sizeDelta, request.targetPrice, request.bounds, domain
            )) {
            revert OrderRouter__ImpossibleExecutionRequest();
        }
    }

    struct QueueScan {
        IAdmissionRouter router;
        IOrderLifecycleBook book;
        uint64 riskOffCutoff;
        bytes32 currentConfigHash;
        CfdTypes.Side liveSide;
    }

    function _queuedPosition(
        address account,
        OrderValidationLib.ExecutionDomain memory domain,
        CfdTypes.RiskParams memory riskParams
    ) private view returns (QueuedPosition memory position) {
        (position.size,,,, position.side,,) = engine.positions(account);
        position.exists = position.size != 0;
        position.liveExists = position.exists;
        position.closeableSize = position.size;
        QueueScan memory scan;
        scan.liveSide = position.side;
        position.reachableSize[uint8(scan.liveSide)] = position.size;
        scan.router = IAdmissionRouter(engine.orderRouter());
        uint64 orderId = scan.router.accountHeadOrderId(account);
        if (orderId == 0) {
            return position;
        }
        scan.riskOffCutoff = IOrderRouterEmergencyAdmin(scan.router.admin()).riskOffOrderCutoff();
        scan.book = scan.router.lifecycleBook();
        scan.currentConfigHash = scan.book.currentExecutionConfigHash();
        for (; orderId != 0;) {
            (IOrderRouterAccounting.PendingOrderView memory pending, uint64 nextOrderId) =
                scan.router.getPendingOrderView(orderId);
            OrderV3Types.PendingIntent memory intent = scan.book.pendingIntent(orderId);
            if (
                (scan.riskOffCutoff == 0 || orderId > scan.riskOffCutoff || pending.isClose)
                    && block.timestamp <= intent.timing.executionDeadline
                    && (intent.bounds.expectedConfigHash == bytes32(0)
                        || intent.bounds.expectedConfigHash == scan.currentConfigHash)
            ) {
                domain.executionBountyAssets = intent.executionBountyAssets;
                position = _projectPendingOrder(
                    position,
                    scan.liveSide,
                    pending,
                    intent,
                    pending.isClose && scan.book.closeRequiresFullExit(orderId),
                    domain,
                    riskParams
                );
            }
            orderId = nextOrderId;
        }
    }

    function _projectPendingOrder(
        QueuedPosition memory position,
        CfdTypes.Side liveSide,
        IOrderRouterAccounting.PendingOrderView memory pending,
        OrderV3Types.PendingIntent memory intent,
        bool fullExitOnly,
        OrderValidationLib.ExecutionDomain memory domain,
        CfdTypes.RiskParams memory riskParams
    ) private pure returns (QueuedPosition memory) {
        OrderV3Types.ExecutionBounds memory bounds = intent.bounds;
        uint256 carry = intent.commitment.carryCollectedAssets;
        if (carry > bounds.maxActionChargeAssets || carry > bounds.maxGrossAccountDebitAssets) {
            return position;
        }
        if (domain.vpiDisabled) {
            // The collected carry is added to the bounded debit and action charge at execution.
            bounds.maxActionChargeAssets -= carry;
            bounds.maxGrossAccountDebitAssets -= carry;
        } else if (!pending.isClose && domain.executionBountyAssets > bounds.maxGrossAccountDebitAssets - carry) {
            return position;
        }
        if (!OrderValidationLib.isRequestFeasible(
                pending.side, pending.isClose, pending.sizeDelta, pending.targetPrice, bounds, domain
            )) {
            return position;
        }
        if (pending.isClose) {
            if (
                position.exists && pending.side == position.side && pending.sizeDelta <= position.size
                    && (!fullExitOnly || pending.sizeDelta == position.size)
                    && position.size - pending.sizeDelta <= bounds.maxPostPositionSize
                    && (position.size == pending.sizeDelta
                        || bounds.minPostPositionEquityAssets <= uint256(type(int256).max))
            ) {
                position.hasLivePendingOrder = true;
                position.size -= pending.sizeDelta;
                position.exists = position.size != 0;
                if (pending.side == liveSide) {
                    position.closeableSize =
                        position.closeableSize > pending.sizeDelta ? position.closeableSize - pending.sizeDelta : 0;
                }
                if (position.liveExists && !position.exists) {
                    position.exitedLivePosition = true;
                }
            }
            return position;
        }
        return _projectPendingOpen(position, pending, bounds, domain, riskParams);
    }

    function _projectPendingOpen(
        QueuedPosition memory position,
        IOrderRouterAccounting.PendingOrderView memory pending,
        OrderV3Types.ExecutionBounds memory bounds,
        OrderValidationLib.ExecutionDomain memory domain,
        CfdTypes.RiskParams memory riskParams
    ) private pure returns (QueuedPosition memory) {
        uint256 sideIdx = uint8(pending.side);
        (uint256 minimumPrice, uint256 maximumPrice) = OrderValidationLib.executionPriceRange(
            pending.side, false, pending.sizeDelta, pending.targetPrice, bounds, domain
        );
        if (
            position.reachableSize[1 - sideIdx] == 0
                && position.reachableSize[sideIdx] <= bounds.maxPostPositionSize - pending.sizeDelta
                && CfdEnginePlanLib.getQueuedOpenRevertCode(
                        position.reachableSize[sideIdx],
                        pending.sizeDelta,
                        pending.marginDelta,
                        minimumPrice,
                        maximumPrice,
                        domain.vpiDisabled ? domain.executionFeeBps : 0,
                        riskParams
                    ) == CfdEnginePlanTypes.OpenRevertCode.OK
        ) {
            position.hasLivePendingOrder = true;
            position.reachableSize[sideIdx] += pending.sizeDelta;
        }
        if (
            (position.exists && pending.side != position.side)
                || position.size > bounds.maxPostPositionSize - pending.sizeDelta
                || CfdEnginePlanLib.getQueuedOpenRevertCode(
                        position.size,
                        pending.sizeDelta,
                        pending.marginDelta,
                        minimumPrice,
                        maximumPrice,
                        domain.vpiDisabled ? domain.executionFeeBps : 0,
                        riskParams
                    ) != CfdEnginePlanTypes.OpenRevertCode.OK
        ) {
            return position;
        }
        position.hasLivePendingOrder = true;
        position.exists = true;
        position.side = pending.side;
        position.size += pending.sizeDelta;
        if (position.size > position.reachableSize[sideIdx]) {
            position.reachableSize[sideIdx] = position.size;
        }
        return position;
    }

    function _domainAndRiskParams(
        uint256 bountyAssets
    ) private view returns (OrderValidationLib.ExecutionDomain memory domain, CfdTypes.RiskParams memory riskParams) {
        ICfdEngineRiskParamsView riskView = ICfdEngineRiskParamsView(address(engine));
        riskParams = riskView.riskParams();
        domain.capPrice = engine.CAP_PRICE();
        domain.executionFeeBps = riskView.executionFeeBps();
        domain.vpiDisabled = riskParams.vpiFactor == 0;
        domain.executionBountyAssets = bountyAssets;
    }

}
