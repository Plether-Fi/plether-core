// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEngineCore} from "@plether/perps/interfaces/ICfdEngineCore.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {IOrderRouterExecutionHost} from "@plether/perps/interfaces/IOrderRouterExecutionHost.sol";

interface IRecoveryEngineClaims {

    function traderClaimBalanceAssets(
        address account
    ) external view returns (uint256);

}

/// @notice Immutable, storage-free expiry and externally settled receipt logic delegated by the execution sidecar.
contract OrderRecoverySidecar is IOrderRouterErrors {

    uint256 private constant MAX_BULK_CLEANUP_IDS = 64;
    uint256 private constant CLEANUP_RETURN_GAS = 1_000_000;
    // Covers integer-floor jitter across execution fee, pre-skew cost, post-skew cost, and peak-price estimation.
    uint256 private constant CONCAVE_VPI_ROUNDING_SLACK_ASSETS = 3;

    /// @notice Settled receipt evidence does not match the risk-off or liquidation terminal reason.
    error OrderRecoverySidecar__InvalidSettledReason();
    /// @notice The settled order identity or bounty disagrees with its lifecycle-book intent.
    error OrderRecoverySidecar__OrderIdentityMismatch(uint64 orderId);

    address private immutable SELF = address(this);
    error RecoveryUnauthorized();
    error RecoveryIdentityMismatch();

    modifier delegated() {
        if (address(this) == SELF) {
            revert RecoveryUnauthorized();
        }
        _;
    }

    modifier routerSelf() {
        if (address(this) == SELF || msg.sender != address(this)) {
            revert RecoveryUnauthorized();
        }
        _;
    }

    function validateOpenToleranceBand(
        uint64 orderId,
        CfdTypes.Side side,
        uint256 targetPrice,
        uint256 commitPrice
    ) external view delegated {
        IOrderRouterExecutionHost host = IOrderRouterExecutionHost(address(this));
        ICfdEngineCore engine = ICfdEngineCore(host.engine());
        uint256 toleranceBps = engine.minOpenSlippageToleranceBps();
        if (toleranceBps == 0) {
            return;
        }
        uint256 capPrice = engine.CAP_PRICE();
        // `commitPrice <= CAP_PRICE <= type(uint32).max` and `toleranceBps <= 500`, so neither product can overflow.
        uint256 lowPrice = (commitPrice * (10_000 - toleranceBps)) / 10_000;
        if (lowPrice == 0) {
            lowPrice = 1;
        }
        uint256 highPrice = (commitPrice * (10_000 + toleranceBps) + 9999) / 10_000;
        if (highPrice > capPrice) {
            highPrice = capPrice;
        }

        if (side == CfdTypes.Side.LONG) {
            if (targetPrice > lowPrice) {
                revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__SlippageToleranceTooTight(
                    targetPrice, lowPrice
                );
            }
        } else if (targetPrice < highPrice) {
            revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__SlippageToleranceTooTight(targetPrice, highPrice);
        }

        ICfdOrderPolicyEvaluator evaluator = ICfdOrderPolicyEvaluator(host.policyEvaluator());
        _assessOpenToleranceBand(
            evaluator, IOrderLifecycleBook(host.lifecycleBook()), address(engine), orderId, side, lowPrice, highPrice
        );
    }

    struct PendingShift {
        uint256 extraSameOi;
        uint256 reducedOppOi;
        uint256 closePayoutAssets;
    }

    function _assessOpenToleranceBand(
        ICfdOrderPolicyEvaluator evaluator,
        IOrderLifecycleBook book,
        address engineAddress,
        uint64 orderId,
        CfdTypes.Side side,
        uint256 lowPrice,
        uint256 highPrice
    ) private view {
        _assessBandAtShift(evaluator, book, engineAddress, orderId, lowPrice, highPrice, PendingShift(0, 0, 0));
        // `registerPending` has already added this order's lots to `unexpiredOpenLots()`.
        uint8 pendingSkewCode = book.pendingOpenSkewRevertCode(side, 0, highPrice);
        if (pendingSkewCode != uint8(CfdEnginePlanTypes.OpenRevertCode.OK)) {
            revert ICfdEngineTypes.CfdEngine__TypedOrderFailure(
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.ProtocolStateInvalidated, pendingSkewCode, false
            );
        }

        PendingShift memory shift = _pendingWorstCaseShift(book, orderId, side);
        if (shift.extraSameOi != 0 || shift.reducedOppOi != 0 || shift.closePayoutAssets != 0) {
            _assessBandAtShift(evaluator, book, engineAddress, orderId, lowPrice, highPrice, shift);
        }
    }

    function _pendingWorstCaseShift(
        IOrderLifecycleBook book,
        uint64 orderId,
        CfdTypes.Side side
    ) private view returns (PendingShift memory shift) {
        (IOrderRouterAccounting.PendingOrderView memory viewOrder,) =
            IOrderRouterAccounting(address(this)).getPendingOrderView(orderId);
        uint256 orderLots = viewOrder.sizeDelta / CfdTypes.SIZE_QUANTUM;
        (uint256 openLong, uint256 openShort) = book.unexpiredOpenLots();
        (uint256 closeLong, uint256 closeShort) = book.unexpiredCloseLots();
        uint256 sameOpenLots = side == CfdTypes.Side.LONG ? openLong : openShort;
        shift.extraSameOi = (sameOpenLots > orderLots ? sameOpenLots - orderLots : 0) * CfdTypes.SIZE_QUANTUM;
        shift.reducedOppOi = (side == CfdTypes.Side.LONG ? closeShort : closeLong) * CfdTypes.SIZE_QUANTUM;
        shift.closePayoutAssets = book.unexpiredClosePayoutAssets();
    }

    function _assessBandAtShift(
        ICfdOrderPolicyEvaluator evaluator,
        IOrderLifecycleBook book,
        address engineAddress,
        uint64 orderId,
        uint256 lowPrice,
        uint256 highPrice,
        PendingShift memory shift
    ) private view {
        OrderV3Types.ExecutionAssessment memory lowAssessment =
            _assessBandPoint(evaluator, engineAddress, orderId, lowPrice, shift);
        OrderV3Types.ExecutionAssessment memory highAssessment = highPrice == lowPrice
            ? lowAssessment
            : _assessBandPoint(evaluator, engineAddress, orderId, highPrice, shift);
        if (highPrice == lowPrice || highAssessment.vpiAssets >= 0) {
            return;
        }

        // Under counter-skew (`vpiAssets < 0`), `fee(p) + vpi(p) = a*p - b*p^2` is concave with peak `p* = a / (2b)`.
        uint256 negVpiHigh = _negativeMagnitude(highAssessment.vpiAssets);
        uint256 peakPrice = Math.mulDiv(highPrice, highAssessment.executionFeeAssets, 2 * negVpiHigh);
        OrderV3Types.ExecutionAssessment memory peakAssessment;
        if (peakPrice <= lowPrice) {
            peakAssessment = lowAssessment;
        } else if (peakPrice >= highPrice) {
            peakAssessment = highAssessment;
        } else {
            peakAssessment = _assessBandPoint(evaluator, engineAddress, orderId, peakPrice, shift);
        }

        _enforceConcaveVpiRoundingSlack(book.pendingIntent(orderId), peakAssessment);
    }

    function _assessBandPoint(
        ICfdOrderPolicyEvaluator evaluator,
        address engineAddress,
        uint64 orderId,
        uint256 price,
        PendingShift memory shift
    ) private view returns (OrderV3Types.ExecutionAssessment memory) {
        if (shift.extraSameOi == 0 && shift.reducedOppOi == 0 && shift.closePayoutAssets == 0) {
            return evaluator.assessCommittedOrder(engineAddress, orderId, address(0), price);
        }
        return evaluator.assessCommittedOpenWithPendingShift(
            engineAddress, orderId, price, shift.extraSameOi, shift.reducedOppOi, shift.closePayoutAssets
        );
    }

    function _enforceConcaveVpiRoundingSlack(
        OrderV3Types.PendingIntent memory pending,
        OrderV3Types.ExecutionAssessment memory peakAssessment
    ) private pure {
        uint256 feeWithSlack = peakAssessment.executionFeeAssets + CONCAVE_VPI_ROUNDING_SLACK_ASSETS;
        uint256 negVpiPeak = peakAssessment.vpiAssets < 0 ? _negativeMagnitude(peakAssessment.vpiAssets) : 0;
        if (feeWithSlack > negVpiPeak) {
            uint256 worstActionCharge = pending.commitment.carryCollectedAssets + (feeWithSlack - negVpiPeak);
            uint256 worstGrossDebit = worstActionCharge + pending.executionBountyAssets;
            if (worstGrossDebit > pending.bounds.maxGrossAccountDebitAssets) {
                revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation(
                    OrderV3Types.ConstraintKind.GrossAccountDebit,
                    worstGrossDebit,
                    pending.bounds.maxGrossAccountDebitAssets
                );
            }
            if (worstActionCharge > pending.bounds.maxActionChargeAssets) {
                revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation(
                    OrderV3Types.ConstraintKind.ActionCharge, worstActionCharge, pending.bounds.maxActionChargeAssets
                );
            }
        }

        uint256 minPostSettlement = pending.bounds.minPostSettlementBalanceAssets;
        if (minPostSettlement != 0) {
            uint256 worstPostSettlement =
                Math.saturatingSub(peakAssessment.postSettlementBalanceAssets, CONCAVE_VPI_ROUNDING_SLACK_ASSETS);
            if (worstPostSettlement < minPostSettlement) {
                revert ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation(
                    OrderV3Types.ConstraintKind.PostSettlementBalance, worstPostSettlement, minPostSettlement
                );
            }
        }
    }

    function _negativeMagnitude(
        int256 value
    ) private pure returns (uint256) {
        // Safe for all `value < 0`, including `type(int256).min`.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(-(value + 1)) + 1;
    }

    function expireOrder(
        uint64 orderId
    ) external delegated returns (OrderV3Types.ExecutionResult memory) {
        IOrderRouterExecutionHost host = IOrderRouterExecutionHost(address(this));
        OrderV3Types.PendingIntent memory pending = IOrderLifecycleBook(host.lifecycleBook()).pendingIntent(orderId);
        if (pending.account == address(0)) {
            revert OrderRouter__OrderNotPending();
        }
        if (block.timestamp <= pending.timing.executionDeadline) {
            revert OrderRouter__OrderNotExpired();
        }
        IOrderRouterExecutionHost.ItemRequest memory request = _cleanupRequest(
            host, orderId, true, IOrderLifecycleBook(host.lifecycleBook()).currentExecutionConfigHash()
        );
        return host.executeOrderItemFromSidecar(request);
    }

    /// @notice Removes independently invalid orders by id while preserving the Router's per-item rollback boundary.
    function clearInvalidOrders(
        uint64[] calldata orderIds
    ) external delegated returns (uint256 nextIndex, uint256 cleared) {
        IOrderRouterExecutionHost host = IOrderRouterExecutionHost(address(this));
        uint256 maximum = host.maxPruneOrdersPerCall();
        if (maximum > MAX_BULK_CLEANUP_IDS) {
            maximum = MAX_BULK_CLEANUP_IDS;
        }
        if (orderIds.length > maximum) {
            revert OrderRouter__TooManyCleanupIds(maximum);
        }

        IOrderLifecycleBook book = IOrderLifecycleBook(host.lifecycleBook());
        for (; nextIndex < orderIds.length; ++nextIndex) {
            if (gasleft() <= 2 * CLEANUP_RETURN_GAS) {
                break;
            }
            uint64 orderId = orderIds[nextIndex];
            OrderV3Types.PendingIntent memory pending = book.pendingIntent(orderId);
            if (pending.account == address(0)) {
                continue;
            }

            bytes32 observedConfigHash = book.currentExecutionConfigHash();
            bool expired = block.timestamp > pending.timing.executionDeadline;
            bool configInvalid = pending.bounds.expectedConfigHash != bytes32(0)
                && pending.bounds.expectedConfigHash != observedConfigHash;
            if (!expired && !configInvalid) {
                continue;
            }

            IOrderRouterExecutionHost.ItemRequest memory request =
                _cleanupRequest(host, orderId, expired, observedConfigHash);
            uint256 available = gasleft();
            if (available <= 2 * CLEANUP_RETURN_GAS) {
                break;
            }
            try host.executeOrderItemFromSidecar{gas: available - CLEANUP_RETURN_GAS}(request) returns (
                OrderV3Types.ExecutionResult memory result
            ) {
                if (result.status == OrderV3Types.LifecycleStatus.Pending) {
                    break;
                }
                ++cleared;
            } catch {
                break;
            }
        }
    }

    function _cleanupRequest(
        IOrderRouterExecutionHost host,
        uint64 orderId,
        bool expired,
        bytes32 observedConfigHash
    ) private view returns (IOrderRouterExecutionHost.ItemRequest memory request) {
        ICfdEngineCore engine = ICfdEngineCore(host.engine());
        request.orderId = orderId;
        request.action =
            expired ? IOrderRouterExecutionHost.ItemAction.Expire : IOrderRouterExecutionHost.ItemAction.ConfigMismatch;
        request.executor = msg.sender;
        request.observedConfigHash = observedConfigHash;
        uint256 mark = engine.lastMarkPrice();
        request.neutralMarkPrice = mark;
        request.poolDepthAssets = IHousePool(engine.pool()).totalAssets();
        request.bountyAccountingPrice = mark == 0 ? 1e8 : mark;
        uint256 cap = engine.CAP_PRICE();
        if (request.bountyAccountingPrice > cap) {
            request.bountyAccountingPrice = cap;
        }
        request.bountyAccountingPublishTime = engine.lastMarkTime();
    }

    function recoverExpiredItem(
        IOrderRouterExecutionHost.ItemRequest calldata request
    ) external routerSelf returns (OrderV3Types.ExecutionResult memory) {
        IOrderRouterExecutionHost host = IOrderRouterExecutionHost(address(this));
        IOrderLifecycleBook book = IOrderLifecycleBook(host.lifecycleBook());
        OrderV3Types.PendingIntent memory pending = book.pendingIntent(request.orderId);
        if (pending.account == address(0) || block.timestamp <= pending.timing.executionDeadline) {
            revert RecoveryIdentityMismatch();
        }
        OrderV3Types.OrderReceipt memory receipt = _receipt(request.orderId, pending, request.executor);
        _copyContext(receipt, request);
        receipt.reason = OrderV3Types.TerminalReason.ExpiredReservationMismatch;
        _state(host, receipt, true);
        IMarginClearinghouse.BountyRecovery memory recovery = host.expireMismatchedOrderFromSidecar(request.orderId);
        receipt.bountyAssets = recovery.freeAssets;
        receipt.bounty.bountyRefundedAssets = receipt.bountyAssets;
        receipt.bounty.discrepancy = OrderV3Types.ReservationDiscrepancy(recovery.discrepancy);
        if (receipt.bountyAssets != 0) {
            receipt.bountyRecipient = pending.account;
            receipt.bountyDisposition = OrderV3Types.BountyDisposition.RefundedToAccount;
        }
        _state(host, receipt, false);
        return _finalize(book, receipt);
    }

    function settleNonEngine(
        IOrderRouterExecutionHost.ItemRequest calldata request,
        OrderV3Types.TerminalReason reason,
        OrderV3Types.FailureDetails calldata failure
    ) external routerSelf returns (OrderV3Types.ExecutionResult memory) {
        IOrderRouterExecutionHost host = IOrderRouterExecutionHost(address(this));
        IOrderLifecycleBook book = IOrderLifecycleBook(host.lifecycleBook());
        OrderV3Types.PendingIntent memory pending = book.pendingIntent(request.orderId);
        if (pending.account == address(0)) {
            revert RecoveryIdentityMismatch();
        }
        OrderV3Types.OrderReceipt memory receipt = _receipt(request.orderId, pending, request.executor);
        receipt.reason = reason;
        _copyContext(receipt, request);
        receipt.failure = failure;
        _state(host, receipt, true);
        IOrderRouterExecutionHost.BountySettlement memory settled = _settle(host, request, reason);
        if (settled.bountyAssets != pending.executionBountyAssets) {
            revert RecoveryIdentityMismatch();
        }
        receipt.bountyAssets = settled.bountyAssets;
        receipt.bountyDisposition = settled.bountyDisposition;
        receipt.bountyRecipient = settled.bountyRecipient;
        receipt.bounty.bountyRefundedAssets = settled.bountyRefundedAssets;
        if (settled.bountyDisposition == OrderV3Types.BountyDisposition.Paid) {
            receipt.bounty.bountyPaidAssets = settled.bountyAssets - settled.bountyRefundedAssets;
        }
        _state(host, receipt, false);
        return _finalize(book, receipt);
    }

    /// @dev Retain authenticated observations even when expiry uses reservation-mismatch recovery.
    ///      Cached mark/depth provide context; absent oracle execution fields remain absent.
    function _copyContext(
        OrderV3Types.OrderReceipt memory receipt,
        IOrderRouterExecutionHost.ItemRequest calldata request
    ) private pure {
        receipt.observedConfigHash = request.observedConfigHash;
        receipt.executionMode = request.executionMode;
        receipt.priceSource = request.priceSource;
        receipt.executionPrice = request.executionPrice;
        receipt.neutralMarkPrice = request.neutralMarkPrice;
        receipt.poolDepthAssets = request.poolDepthAssets;
        receipt.oraclePublishTime = request.oraclePublishTime;
    }

    function _settle(
        IOrderRouterExecutionHost host,
        IOrderRouterExecutionHost.ItemRequest calldata request,
        OrderV3Types.TerminalReason reason
    ) private returns (IOrderRouterExecutionHost.BountySettlement memory) {
        return host.settleOrderFromSidecar(
            request.orderId,
            false,
            reason,
            request.executor,
            request.executionPrice,
            request.bountyAccountingPrice,
            request.bountyAccountingPublishTime
        );
    }

    function recordSettledTerminal(
        IOrderRouterExecutionHost.SettledTerminalInput calldata input
    ) external routerSelf returns (OrderV3Types.ExecutionResult memory) {
        if (
            input.reason != OrderV3Types.TerminalReason.RiskOff
                && input.reason != OrderV3Types.TerminalReason.AccountLiquidated
        ) {
            revert OrderRecoverySidecar__InvalidSettledReason();
        }
        IOrderRouterExecutionHost host = IOrderRouterExecutionHost(address(this));
        IOrderLifecycleBook book = IOrderLifecycleBook(host.lifecycleBook());
        OrderV3Types.PendingIntent memory pending = book.pendingIntent(input.orderId);
        if (pending.account == address(0) || input.bountyAssets != pending.executionBountyAssets) {
            revert OrderRecoverySidecar__OrderIdentityMismatch(input.orderId);
        }
        _validateSettledTerminalInput(host, pending, input);
        OrderV3Types.OrderReceipt memory receipt = _receipt(input.orderId, pending, input.executor);
        receipt.reason = input.reason;
        receipt.observedConfigHash = input.observedConfigHash;
        receipt.executionMode = input.executionMode;
        receipt.priceSource = input.priceSource;
        receipt.executionPrice = input.executionPrice;
        receipt.neutralMarkPrice = input.neutralMarkPrice;
        receipt.poolDepthAssets = input.poolDepthAssets;
        receipt.oraclePublishTime = input.oraclePublishTime;
        receipt.priceReachedEngine = input.priceReachedEngine;
        receipt.bountyAssets = input.bountyAssets;
        receipt.bountyRecipient = input.bountyRecipient;
        receipt.bountyDisposition = input.bountyDisposition;
        receipt.failure = input.failure;
        receipt.bounty.bountyRefundedAssets = input.bountyRefundedAssets;
        receipt.bounty.bountyForfeitedAssets = input.bountyAssets - input.bountyRefundedAssets;
        _state(host, receipt, true);
        _state(host, receipt, false);
        // The lifecycle book independently checks reason, evidence, recipient, entitlement and disposition.
        return _finalize(book, receipt);
    }

    // Retain the upstream settled-evidence checks at the delegated recovery boundary.
    function _validateSettledTerminalInput(
        IOrderRouterExecutionHost host,
        OrderV3Types.PendingIntent memory pending,
        IOrderRouterExecutionHost.SettledTerminalInput calldata input
    ) private view {
        bool failureIsEmpty = input.failure.selector == bytes4(0) && input.failure.category == 0
            && input.failure.code == 0 && input.failure.constraint == OrderV3Types.ConstraintKind.None
            && input.failure.actual == 0 && input.failure.limit == 0 && input.failure.revertDataHash == bytes32(0);
        if (!failureIsEmpty) {
            revert OrderRecoverySidecar__InvalidSettledReason();
        }
        uint256 refund = input.reason == OrderV3Types.TerminalReason.RiskOff ? input.bountyAssets : 0;
        OrderV3Types.BountyDisposition disposition;
        address recipient;
        if (input.bountyAssets != 0) {
            uint256 forfeited = input.bountyAssets - refund;
            recipient = forfeited == 0 ? pending.account : ICfdEngineCore(host.engine()).protocolTreasury();
            disposition = refund == 0
                ? OrderV3Types.BountyDisposition.Forfeited
                : OrderV3Types.BountyDisposition.RefundedToAccount;
        }
        if (
            input.bountyRefundedAssets != refund || input.bountyDisposition != disposition
                || input.bountyRecipient != recipient
        ) {
            revert OrderRecoverySidecar__InvalidSettledReason();
        }

        if (input.reason == OrderV3Types.TerminalReason.RiskOff) {
            if (
                input.executionMode != OrderV3Types.ExecutionMode.None
                    || input.priceSource != OrderV3Types.PriceSource.None || input.executionPrice != 0
                    || input.oraclePublishTime != 0 || input.priceReachedEngine
            ) {
                revert OrderRecoverySidecar__InvalidSettledReason();
            }
            return;
        }
        if (input.priceSource != OrderV3Types.PriceSource.Liquidation || input.priceReachedEngine) {
            revert OrderRecoverySidecar__InvalidSettledReason();
        }
    }

    function _receipt(
        uint64 id,
        OrderV3Types.PendingIntent memory pending,
        address executor
    ) private pure returns (OrderV3Types.OrderReceipt memory receipt) {
        receipt.orderId = id;
        receipt.account = pending.account;
        receipt.clientOrderId = pending.clientOrderId;
        receipt.intentHash = pending.intentHash;
        receipt.expectedConfigHash = pending.bounds.expectedConfigHash;
        receipt.commitment = pending.commitment;
        receipt.timing = pending.timing;
        receipt.bounty.bountyEntitlementAssets = pending.executionBountyAssets;
        receipt.status = OrderV3Types.LifecycleStatus.Failed;
        receipt.executor = executor;
    }

    function _state(
        IOrderRouterExecutionHost host,
        OrderV3Types.OrderReceipt memory receipt,
        bool beforeState
    ) private view {
        ICfdEngineCore engine = ICfdEngineCore(host.engine());
        uint256 balance = IMarginClearinghouse(engine.clearinghouse()).balanceAssets(receipt.account);
        uint256 claim = IRecoveryEngineClaims(address(engine)).traderClaimBalanceAssets(receipt.account);
        if (beforeState) {
            receipt.economics.preSettlementBalanceAssets = balance;
            receipt.economics.preTraderClaimBalanceAssets = claim;
        } else {
            receipt.economics.postSettlementBalanceAssets = balance;
            receipt.economics.postTraderClaimBalanceAssets = claim;
            (receipt.economics.postPositionSize, receipt.economics.postPositionMarginAssets,,,,,) =
                engine.positions(receipt.account);
        }
    }

    function _finalize(
        IOrderLifecycleBook book,
        OrderV3Types.OrderReceipt memory receipt
    ) private returns (OrderV3Types.ExecutionResult memory result) {
        result.orderId = receipt.orderId;
        result.status = receipt.status;
        result.terminalReason = receipt.reason;
        result.receiptHash = book.finalize(receipt);
    }

}
