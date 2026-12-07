// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {PositionProtectionFixture} from "../../shared/PositionProtectionFixture.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {PositionProtectionBook} from "@plether/perps/PositionProtectionBook.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {IPletherOracle} from "@plether/perps/interfaces/IPletherOracle.sol";
import {IPositionProtectionActions} from "@plether/perps/interfaces/IPositionProtectionActions.sol";
import {PositionProtectionTypes} from "@plether/perps/interfaces/PositionProtectionTypes.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";

contract PositionProtectionCancelAndRiskTest is PositionProtectionFixture {

    using stdStorage for StdStorage;

    function test_CancelPositionProtection_RefundsExactReserveAndClearsTradeLock() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        uint256 freeBefore = _freeSettlementAssets(ALICE);

        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));
        assertEq(_freeSettlementAssets(ALICE), freeBefore - _totalProtectionBountyAssets(), "reserve after create");

        vm.prank(ALICE);
        protectionActions.cancelPositionProtection(protectionId);

        PositionProtectionTypes.PositionProtectionView memory cancelled =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(cancelled.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Cancelled),
            "cancelled lifecycle"
        );
        assertEq(cancelled.triggerBountyAssets, 0, "cancel should clear trigger bounty ownership");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "cancel should clear active id");
        assertEq(_freeSettlementAssets(ALICE), freeBefore, "cancel should refund exact reserve");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "reservation view after cancel");
    }

    function test_CancelAndCommitClose_LongLiveExecutes() public {
        _assertCancelAndCommitCloseExecutes(CfdTypes.Side.LONG, false);
    }

    function test_CancelAndCommitClose_ShortLiveExecutes() public {
        _assertCancelAndCommitCloseExecutes(CfdTypes.Side.SHORT, false);
    }

    function test_CancelAndCommitClose_LongFrozenUsesAllowedStaleQuote() public {
        _assertCancelAndCommitCloseExecutes(CfdTypes.Side.LONG, true);
    }

    function test_CancelAndCommitClose_ShortFrozenUsesAllowedStaleQuote() public {
        _assertCancelAndCommitCloseExecutes(CfdTypes.Side.SHORT, true);
    }

    function test_CancelAndCommitClose_HostRejectsDirectSidecarAndForeignDelegateCalls() public {
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        bytes memory callData = abi.encodeCall(router.commitProtectedClose, (ALICE, request, uint256(0)));
        bytes memory unauthorized = abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        address sidecar = router.liquidationBatchSidecar();
        (bool directSuccess, bytes memory directRevert) = sidecar.call(callData);
        assertFalse(directSuccess, "direct sidecar call forbidden");
        assertEq(directRevert, unauthorized, "direct sidecar caller must fail binding");
        (bool foreignSuccess, bytes memory foreignRevert) = sidecar.delegatecall(callData);
        assertFalse(foreignSuccess, "foreign delegatecall forbidden");
        assertEq(foreignRevert, unauthorized, "foreign delegate context must fail binding");
    }

    function test_CancelAndCommitClose_PreservesBoundedIntentAndFifo() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        vm.prank(BOB);
        router.commitOrder(CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0, false);
        uint64 head = router.nextExecuteId();
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.targetPrice = 105_000_000;
        request.bounds.allowedExecutionModes = 1;
        request.bounds.maxExecutionBountyAssets = 0;
        request.bounds.maxExecutionNotionalAssets = 12_345e6;
        request.bounds.maxGrossAccountDebitAssets = 678e6;
        request.bounds.maxActionChargeAssets = 123e6;
        request.bounds.maxExplicitFeesAssets = 45e6;
        request.bounds.maxPostPositionSize = 0;
        request.bounds.minPostPositionEquityAssets = 0;
        request.bounds.maxPostLeverageBps = type(uint32).max;
        uint64 nextBefore = router.nextCommitId();
        uint256 refund = protectionViews.getPositionProtection(protectionId).triggerBountyAssets;
        uint256 freeBefore = _freeSettlementAssets(ALICE);
        uint256 keeperBefore = clearinghouse.balanceAssets(TRIGGER_KEEPER);

        vm.prank(ALICE);
        uint64 orderId = protectionActions.cancelPositionProtectionAndCommitClose(protectionId, request);

        assertEq(orderId, nextBefore, "fresh ordinary order id");
        assertEq(router.nextCommitId(), nextBefore + 1, "one new id");
        assertEq(router.nextExecuteId(), head, "foreign FIFO head retained");
        assertEq(router.globalTailOrderId(), orderId, "manual close joins FIFO tail");
        assertEq(_orderRecord(head).nextGlobalOrderId, orderId, "head links to close");
        assertEq(_orderRecord(orderId).prevGlobalOrderId, head, "close links to head");
        OrderV3Types.PendingIntent memory pending = router.lifecycleBook().pendingIntent(orderId);
        assertEq(pending.account, ALICE, "caller account retained");
        assertEq(pending.clientOrderId, request.clientOrderId, "public client id retained");
        assertEq(pending.intentHash, router.lifecycleBook().hashOrderRequest(ALICE, request), "request hash retained");
        assertEq(keccak256(abi.encode(pending.bounds)), keccak256(abi.encode(request.bounds)), "all bounds retained");
        assertEq(router.lifecycleBook().clientIntent(ALICE, request.clientOrderId).orderId, orderId, "client id bound");
        CfdTypes.Order memory order = _orderRecord(orderId).core;
        assertEq(order.targetPrice, request.targetPrice, "target retained");
        assertEq(order.sizeDelta, POSITION_SIZE, "full size retained");
        assertEq(order.marginDelta, 0, "close has no margin delta");
        assertTrue(order.isClose, "ordinary reduce-only close");
        assertFalse(router.lifecycleBook().isProtectionAttempt(orderId), "manual close has no trigger-attempt marker");
        assertEq(router.pendingOrderCounts(ALICE), 1, "exactly one close");
        assertEq(router.pendingCloseSize(ALICE), POSITION_SIZE, "full close reserved");
        assertEq(_freeSettlementAssets(ALICE), freeBefore + refund, "trigger reserve refunded");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "zero-bounty close");
        assertEq(clearinghouse.balanceAssets(TRIGGER_KEEPER), keeperBefore, "manual exit pays no trigger bounty");
        _assertManualExitProtectionCancelled(protectionId);

        bytes[] memory updateData = _mockPythUpdateData(95_000_000);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__OrderNotQueueHead.selector);
        router.executeOrder(orderId, updateData);
    }

    function test_CancelAndCommitClose_RejectsUnauthorizedAndMalformedPositionRequest() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        vm.prank(BOB);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        protectionActions.cancelPositionProtectionAndCommitClose(protectionId, request);

        request.isClose = false;
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__NotCloseOrder.selector)
        );
        request.isClose = true;
        request.side = CfdTypes.Side.SHORT;
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__PositionChanged.selector)
        );
        request.side = CfdTypes.Side.LONG;
        request.sizeDelta = POSITION_SIZE / 2;
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__PositionChanged.selector)
        );
        request.sizeDelta = POSITION_SIZE + 100e18;
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__PositionChanged.selector)
        );
        request.sizeDelta = POSITION_SIZE;
        request.marginDelta = 1;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__CloseWithPositiveMargin.selector)
        );
    }

    function test_CancelAndCommitClose_RejectsChangedOrMissingLivePosition() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        _close(ALICE, CfdTypes.Side.LONG, POSITION_SIZE / 2, MARK_PRICE);
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__PositionChanged.selector)
        );
        _close(ALICE, CfdTypes.Side.LONG, POSITION_SIZE / 2, MARK_PRICE);
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__PositionChanged.selector)
        );
        _open(ALICE, CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__PositionChanged.selector)
        );
    }

    function test_CancelAndCommitClose_RejectsPendingOrdersWithoutMutation() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        vm.mockCall(
            address(router), abi.encodeWithSignature("pendingOrderCounts(address)", ALICE), abi.encode(uint256(1))
        );
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__PendingOrdersExist.selector)
        );
        vm.clearMockedCalls();
    }

    function test_CancelAndCommitClose_RejectsPendingOpenTriggeredLatchedAndCancelled() public {
        _startRecordingLogs();
        OrderV3Types.OrderRequest memory openRequest =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        vm.prank(ALICE);
        (uint64 parentId, uint64 pendingId) =
            protectionActions.commitOpenOrderWithProtection(openRequest, _params(LONG_TAKE_PROFIT, 0));
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        _expectCancelAndCommitCloseRevert(
            pendingId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ProtectionNotArmed.selector)
        );
        vm.prank(ALICE);
        protectionActions.cancelPositionProtection(pendingId);
        _expectCancelAndCommitCloseRevert(
            pendingId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ProtectionNotFound.selector)
        );
        bytes[] memory openData = _mockPythUpdateData(MARK_PRICE);
        router.executeOrder(parentId, openData);
        _refreshMark(MARK_PRICE);
        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));
        uint64 attemptId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ProtectionNotArmed.selector)
        );
        _expireProtectionAttempt(attemptId, EXECUTION_KEEPER);
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ProtectionNotArmed.selector)
        );
    }

    function test_CancelAndCommitClose_InvalidCommitRollsBackCancellationAndRefund() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        bytes32 configHash = request.bounds.expectedConfigHash;
        request.bounds.expectedConfigHash = bytes32(0);
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__ExecutionConfigMismatch.selector, bytes32(0), configHash
            )
        );
        request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.targetPrice = 0;
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ZeroTargetPrice.selector)
        );
        request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.clientOrderId = bytes32(0);
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ZeroClientOrderId.selector)
        );
        request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.allowedExecutionModes = 0;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__InvalidExecutionModeMask.selector)
        );
        request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.submitBy = uint64(block.timestamp - 1);
        _expectCancelAndCommitCloseRevert(
            protectionId, request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__InvalidSubmitBy.selector)
        );
        request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.executionWindowSeconds = 0;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__InvalidExecutionWindow.selector)
        );
        request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.maxPostLeverageBps = 0;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ZeroPostLeverageBound.selector)
        );
        request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.minPostPositionEquityAssets = 1;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector)
        );
        request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.maxPostLeverageBps = type(uint32).max - 1;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector)
        );
    }

    function test_CancelAndCommitClose_StaleConfigRollsBackCancellationAndRefund() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        bytes32 previousConfig = router.lifecycleBook().currentExecutionConfigHash();
        _setRouterConfig(_routerConfig());
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        bytes32 currentConfig = request.bounds.expectedConfigHash;
        assertTrue(previousConfig != currentConfig, "configuration must have changed");
        request.bounds.expectedConfigHash = previousConfig;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__ExecutionConfigMismatch.selector, previousConfig, currentConfig
            )
        );
    }

    function test_CancelAndCommitClose_ShortExecutionWindowRollsBackCancellationAndRefund() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.executionWindowSeconds = 3;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__InvalidExecutionWindow.selector)
        );
    }

    function test_CancelAndCommitClose_HistoricalReplayAndConflictRollBackCancellation() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        OrderV3Types.OrderRequest memory historical = _manualCloseRequest(CfdTypes.Side.LONG);
        historical.targetPrice = 1;
        vm.prank(ALICE);
        uint64 historicalId = router.commitOrder(historical);
        bytes[] memory executionData = _mockPythUpdateData(95_000_000);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(historicalId, executionData);
        assertEq(
            uint8(result.terminalReason), uint8(OrderV3Types.TerminalReason.Slippage), "historical close must fail"
        );
        _refreshMark(95_000_000);
        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));

        _expectCancelAndCommitCloseRevert(
            protectionId,
            historical,
            abi.encodeWithSelector(PositionProtectionBook.PositionProtectionBook__InvalidHostResponse.selector)
        );
        bytes32 originalHash = router.lifecycleBook().hashOrderRequest(ALICE, historical);
        historical.bounds.maxExplicitFeesAssets -= 1;
        bytes32 conflictHash = router.lifecycleBook().hashOrderRequest(ALICE, historical);
        _expectCancelAndCommitCloseRevert(
            protectionId,
            historical,
            abi.encodeWithSelector(
                IOrderLifecycleBook.OrderLifecycleBook__ClientIdConflict.selector,
                ALICE,
                historical.clientOrderId,
                originalHash,
                conflictHash
            )
        );
        assertEq(
            router.lifecycleBook().clientIntent(ALICE, historical.clientOrderId).orderId,
            historicalId,
            "historical identity retained"
        );
    }

    function test_CancelAndCommitClose_AccruedCarryCannotBypassGrossDebitBound() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        vm.warp(block.timestamp + 1 hours);
        uint256 carry = _expectedIndexedCarryAssets(ALICE);
        assertGt(carry, 0, "fixture must accrue carry before cancellation");
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.maxGrossAccountDebitAssets = 0;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(
                IOrderLifecycleBook.OrderLifecycleBook__CommitmentBoundExceeded.selector,
                OrderV3Types.ConstraintKind.GrossAccountDebit,
                carry,
                uint256(0)
            )
        );
        assertEq(_expectedIndexedCarryAssets(ALICE), carry, "rejected close must not checkpoint accrued carry");
    }

    function test_CancelAndCommitClose_AccruedCarryCannotBypassActionChargeBound() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        vm.warp(block.timestamp + 1 hours);
        uint256 carry = _expectedIndexedCarryAssets(ALICE);
        assertGt(carry, 0, "fixture must accrue carry before cancellation");
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.maxActionChargeAssets = 0;
        _expectCancelAndCommitCloseRevert(
            protectionId,
            request,
            abi.encodeWithSelector(
                IOrderLifecycleBook.OrderLifecycleBook__CommitmentBoundExceeded.selector,
                OrderV3Types.ConstraintKind.ActionCharge,
                carry,
                uint256(0)
            )
        );
        assertEq(_expectedIndexedCarryAssets(ALICE), carry, "rejected close must not checkpoint accrued carry");
    }

    function test_CancelAndCommitClose_ExactCarryBoundsRetainCommitmentAndTerminalReceipt() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        vm.warp(block.timestamp + 1 hours);
        uint256 carry = _expectedIndexedCarryAssets(ALICE);
        uint256 settlementBefore = clearinghouse.balanceAssets(ALICE);
        assertGt(carry, 0, "fixture must accrue carry before cancellation");
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.maxGrossAccountDebitAssets = carry;
        request.bounds.maxActionChargeAssets = carry;
        vm.prank(ALICE);
        uint64 orderId = protectionActions.cancelPositionProtectionAndCommitClose(protectionId, request);
        CfdEnginePlanTypes.CloseCommitment memory commitment = router.lifecycleBook().pendingIntent(orderId).commitment;
        assertEq(commitment.carryCollectedAssets, carry, "full cancellation-time carry included in bounded commitment");
        assertEq(commitment.carryOutstandingAssets, 0, "funded carry fully collected");
        assertEq(commitment.settlementBeforeAssets, settlementBefore, "commitment starts before carry debit");
        assertEq(commitment.settlementAfterAssets, settlementBefore - carry, "commitment records full carry debit");
        assertEq(clearinghouse.balanceAssets(ALICE), settlementBefore - carry, "carry debited once");
        assertEq(_expectedIndexedCarryAssets(ALICE), 0, "commitment checkpoints carry");
        _assertManualExitProtectionCancelled(protectionId);

        OrderV3Types.ExecutionResult memory result = _expireProtectionAttempt(orderId, EXECUTION_KEEPER);
        assertEq(uint8(result.terminalReason), uint8(OrderV3Types.TerminalReason.Expired), "close expires ordinarily");
        OrderV3Types.OrderReceipt memory receipt =
            _verifiedReceipt(IOrderLifecycleBook(address(router.lifecycleBook())), orderId);
        assertEq(
            keccak256(abi.encode(receipt.commitment)),
            keccak256(abi.encode(commitment)),
            "authenticated terminal receipt retains bounded carry effects"
        );
        assertEq(clearinghouse.balanceAssets(ALICE), settlementBefore - carry, "expiry does not charge carry again");
        _assertManualExitProtectionCancelled(protectionId);
    }

    function test_CancelAndCommitClose_FinancialFailureDoesNotRearmProtection() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        // The bound is feasible at a lower price but violated at the observed execution price.
        request.bounds.maxExecutionNotionalAssets = (POSITION_SIZE / CfdTypes.SIZE_QUANTUM) * 95_000_000 - 1;
        vm.prank(ALICE);
        uint64 orderId = protectionActions.cancelPositionProtectionAndCommitClose(protectionId, request);
        bytes[] memory updateData = _mockPythUpdateData(95_000_000);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(orderId, updateData);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Failed), "bounded close fails");
        assertEq(
            uint8(result.terminalReason), uint8(OrderV3Types.TerminalReason.ConstraintViolation), "bound is enforced"
        );
        assertEq(
            uint8(_verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), orderId).failedConstraint),
            uint8(OrderV3Types.ConstraintKind.ExecutionNotional),
            "notional ceiling enforced"
        );
        _assertManualExitProtectionCancelled(protectionId);
        (uint256 size,,,,,,) = engine.positions(ALICE);
        assertEq(size, POSITION_SIZE, "failed close preserves position");
        assertEq(router.pendingOrderCounts(ALICE), 0, "failed close leaves queue");
    }

    function test_CancelAndCommitClose_FrozenExecutionHonorsModeMask() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        vm.warp(FRIDAY_FAD_START - 1);
        _refreshMark(95_000_000);
        vm.warp(FRIDAY_FAD_START + 3 hours);
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        request.bounds.allowedExecutionModes = 1;
        vm.prank(ALICE);
        uint64 orderId = protectionActions.cancelPositionProtectionAndCommitClose(protectionId, request);
        bytes[] memory updateData = _mockPythUpdateData(95_000_000);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(orderId, updateData);
        assertEq(
            uint8(result.terminalReason),
            uint8(OrderV3Types.TerminalReason.ExecutionModeDisallowed),
            "frozen must remain disallowed by caller"
        );
        _assertManualExitProtectionCancelled(protectionId);
        (uint256 size,,,,,,) = engine.positions(ALICE);
        assertEq(size, POSITION_SIZE, "mode rejection preserves position");
    }

    function test_CancelAndCommitClose_ExpiryDoesNotRearmOrPermitProtectionRetry() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(CfdTypes.Side.LONG);
        vm.prank(ALICE);
        uint64 orderId = protectionActions.cancelPositionProtectionAndCommitClose(protectionId, request);
        OrderV3Types.ExecutionResult memory result = _expireProtectionAttempt(orderId, EXECUTION_KEEPER);
        assertEq(uint8(result.terminalReason), uint8(OrderV3Types.TerminalReason.Expired), "ordinary close expires");
        _assertManualExitProtectionCancelled(protectionId);
        assertEq(router.pendingOrderCounts(ALICE), 0, "expired close leaves queue");
        assertEq(router.pendingCloseSize(ALICE), 0, "expired size released");
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionNotFound.selector);
        protectionActions.retryPositionProtectionClose(protectionId);
        (uint256 size,,,,,,) = engine.positions(ALICE);
        assertEq(size, POSITION_SIZE, "expiry preserves position");
    }

    function test_PostLockRisk_RejectsInitialMarginEqualityAndAcceptsOneMicroAssetsAboveBoundary() public {
        _assertInitialMarginBoundary(false);
    }

    function test_PostLockRisk_DegradedRetainsInitialMarginBoundary() public {
        _assertInitialMarginBoundary(true);
    }

    function _assertInitialMarginBoundary(
        bool degraded
    ) internal {
        _startRecordingLogs();
        CfdTypes.RiskParams memory riskParams = _riskParams();
        riskParams.baseCarryBps = 0;
        _setRiskParams(riskParams);
        RiskBoundaryFixture memory fixture = _postMarkInitialMarginBoundaryFixture(riskParams);

        _fundTrader(RISK_EXACT, fixture.exactOpeningMarginDeltaAssets + fixture.protectionBountiesAssets);
        _fundTrader(RISK_PLUS_ONE, fixture.plusOneOpeningMarginDeltaAssets + fixture.protectionBountiesAssets);
        _open(RISK_EXACT, CfdTypes.Side.LONG, POSITION_SIZE, fixture.exactOpeningMarginDeltaAssets, MARK_PRICE);
        _open(RISK_PLUS_ONE, CfdTypes.Side.LONG, POSITION_SIZE, fixture.plusOneOpeningMarginDeltaAssets, MARK_PRICE);
        _refreshMark(POST_MARK_PRICE);
        assertEq(engine.lastMarkPrice(), POST_MARK_PRICE, "adverse basket mark installed");

        stdstore.target(address(engine)).sig("degradedMode()").checked_write(degraded);

        assertEq(
            clearinghouse.pnlPledgeAssets(RISK_EXACT) - (POSITION_SIZE / CfdTypes.SIZE_QUANTUM)
                * (POST_MARK_PRICE - MARK_PRICE),
            fixture.requirementAssets,
            "exact marked equity boundary"
        );
        assertEq(
            clearinghouse.pnlPledgeAssets(RISK_PLUS_ONE) - (POSITION_SIZE / CfdTypes.SIZE_QUANTUM)
                * (POST_MARK_PRICE - MARK_PRICE),
            fixture.requirementAssets + 1,
            "one-atom marked equity surplus"
        );

        uint256 exactFreeBefore = _freeSettlementAssets(RISK_EXACT);
        assertEq(
            exactFreeBefore,
            fixture.protectionBountiesAssets,
            "exact account should fund both bounties from free settlement"
        );
        vm.prank(RISK_EXACT);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InsufficientFreeEquity.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));
        assertEq(_freeSettlementAssets(RISK_EXACT), exactFreeBefore, "risk failure must roll back the bounty lock");
        assertEq(protectionViews.activePositionProtectionId(RISK_EXACT), 0, "risk failure must not create protection");

        vm.prank(RISK_PLUS_ONE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "one micro-settlementToken above the inclusive initial-margin boundary should arm"
        );
    }

    function test_PostLockRisk_FreeSettlementCannotCureExactPriceRisk() public {
        _startRecordingLogs();
        CfdTypes.RiskParams memory riskParams = _riskParams();
        riskParams.baseCarryBps = 0;
        _setRiskParams(riskParams);
        RiskBoundaryFixture memory fixture = _postMarkInitialMarginBoundaryFixture(riskParams);
        uint256 surplusFreeSettlementAssets = 5000e6;

        _fundTrader(
            RISK_EXACT,
            fixture.exactOpeningMarginDeltaAssets + fixture.protectionBountiesAssets + surplusFreeSettlementAssets
        );
        _open(RISK_EXACT, CfdTypes.Side.LONG, POSITION_SIZE, fixture.exactOpeningMarginDeltaAssets, MARK_PRICE);
        _refreshMark(POST_MARK_PRICE);
        assertEq(engine.lastMarkPrice(), POST_MARK_PRICE, "adverse basket mark installed");

        assertEq(
            clearinghouse.pnlPledgeAssets(RISK_EXACT) - (POSITION_SIZE / CfdTypes.SIZE_QUANTUM)
                * (POST_MARK_PRICE - MARK_PRICE),
            fixture.requirementAssets,
            "price equity at equality"
        );
        assertEq(
            _freeSettlementAssets(RISK_EXACT),
            fixture.protectionBountiesAssets + surplusFreeSettlementAssets,
            "fixture must have abundant generic free settlement"
        );

        vm.prank(RISK_EXACT);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InsufficientFreeEquity.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        assertEq(
            _freeSettlementAssets(RISK_EXACT),
            fixture.protectionBountiesAssets + surplusFreeSettlementAssets,
            "failed protection must roll back the temporary bounty lock"
        );
        assertEq(protectionViews.activePositionProtectionId(RISK_EXACT), 0, "free cash must not create price backing");
    }

    function test_PostLockRisk_SameAccountClaimProvidesOneAtomOfExactPriceCollateral() public {
        _startRecordingLogs();
        CfdTypes.RiskParams memory riskParams = _riskParams();
        riskParams.baseCarryBps = 0;
        _setRiskParams(riskParams);
        RiskBoundaryFixture memory fixture = _postMarkInitialMarginBoundaryFixture(riskParams);

        _fundTrader(RISK_EXACT, fixture.exactOpeningMarginDeltaAssets + fixture.protectionBountiesAssets);
        _open(RISK_EXACT, CfdTypes.Side.LONG, POSITION_SIZE, fixture.exactOpeningMarginDeltaAssets, MARK_PRICE);
        _refreshMark(POST_MARK_PRICE);
        assertEq(engine.lastMarkPrice(), POST_MARK_PRICE, "adverse basket mark installed");
        assertEq(
            clearinghouse.pnlPledgeAssets(RISK_EXACT) - (POSITION_SIZE / CfdTypes.SIZE_QUANTUM)
                * (POST_MARK_PRICE - MARK_PRICE),
            fixture.requirementAssets,
            "marked equity starts at equality"
        );

        vm.prank(RISK_EXACT);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InsufficientFreeEquity.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        _seedAuthenticatedTraderClaim(RISK_EXACT, 1);
        vm.prank(RISK_EXACT);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        assertEq(engine.traderClaimBalanceAssets(RISK_EXACT), 1, "fixture must add one same-account claim atom");
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "one claim atom above equality should arm"
        );
    }

    function test_PostLockRisk_UsesStricterFadBoundary() public {
        _startRecordingLogs();
        CfdTypes.RiskParams memory riskParams = _riskParams();
        riskParams.baseCarryBps = 0;
        _setRiskParams(riskParams);

        RiskBoundaryFixture memory fixture = _riskBoundaryFixture(riskParams, riskParams.fadMarginBps);
        assertGt(
            fixture.requirementAssets,
            ((POSITION_SIZE * MARK_PRICE) / 1e20) * riskParams.initMarginBps / 10_000,
            "fixture requires FAD to be stricter than initial"
        );

        vm.warp(FRIDAY_FAD_START - 2);
        _mockPythUpdateData(MARK_PRICE);
        router.updateMarkPrice(_livePriceData(MARK_PRICE));
        assertFalse(engine.isFadWindow(), "positions should open immediately before the FAD boundary");

        _fundTrader(RISK_EXACT, fixture.exactOpeningMarginDeltaAssets + fixture.protectionBountiesAssets);
        _fundTrader(RISK_PLUS_ONE, fixture.plusOneOpeningMarginDeltaAssets + fixture.protectionBountiesAssets);
        _open(RISK_EXACT, CfdTypes.Side.LONG, POSITION_SIZE, fixture.exactOpeningMarginDeltaAssets, MARK_PRICE);
        _open(RISK_PLUS_ONE, CfdTypes.Side.LONG, POSITION_SIZE, fixture.plusOneOpeningMarginDeltaAssets, MARK_PRICE);

        assertEq(clearinghouse.pnlPledgeAssets(RISK_EXACT), fixture.requirementAssets, "exact FAD pledge boundary");
        assertEq(
            clearinghouse.pnlPledgeAssets(RISK_PLUS_ONE), fixture.requirementAssets + 1, "one-atom FAD pledge surplus"
        );

        vm.warp(FRIDAY_FAD_START);
        _mockPythUpdateData(MARK_PRICE);
        router.updateMarkPrice(_livePriceData(MARK_PRICE));
        assertTrue(engine.isFadWindow(), "post-lock risk should use the stricter FAD requirement");

        uint256 exactFreeBefore = _freeSettlementAssets(RISK_EXACT);
        assertGe(exactFreeBefore, fixture.protectionBountiesAssets, "exact-boundary account can fund the bounty itself");
        vm.prank(RISK_EXACT);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InsufficientFreeEquity.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));
        assertEq(_freeSettlementAssets(RISK_EXACT), exactFreeBefore, "risk failure must roll back the bounty lock");

        vm.prank(RISK_PLUS_ONE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "one micro-settlementToken above the inclusive risk boundary should arm"
        );
    }

    function test_PostLockRisk_RejectsUnderfundedNegativeVpiReserveIndependently() public {
        _startRecordingLogs();
        CfdTypes.RiskParams memory riskParams = _riskParams();
        riskParams.vpiFactor = 0.05e18;
        riskParams.baseCarryBps = 0;
        _setRiskParams(riskParams);

        uint256 size = 100_000e18;
        uint256 depth = pool.totalAssets();
        _open(ALICE, CfdTypes.Side.SHORT, size, 5000e6, MARK_PRICE, depth);
        _open(BOB, CfdTypes.Side.LONG, size, 5000e6, MARK_PRICE, depth);
        (,,,,,, int256 vpiAccrued) = engine.positions(BOB);
        assertLt(vpiAccrued, 0, "rebate-side fixture must have negative lifetime VPI");

        uint256 reserveTargetAssets = uint256(-(vpiAccrued + 1)) + 1;
        assertEq(clearinghouse.vpiRebateReserveAssets(BOB), reserveTargetAssets, "reserve starts exactly funded");
        vm.prank(address(engine));
        clearinghouse.releaseVpiRebateReserve(BOB, 1);

        uint256 freeBefore = _freeSettlementAssets(BOB);
        _refreshMark(MARK_PRICE);
        vm.prank(BOB);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InsufficientFreeEquity.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        assertEq(
            clearinghouse.vpiRebateReserveAssets(BOB),
            reserveTargetAssets - 1,
            "failed action must not repair VPI backing"
        );
        assertEq(_freeSettlementAssets(BOB), freeBefore, "failed action must roll back its bounty lock");
        assertEq(protectionViews.activePositionProtectionId(BOB), 0, "VPI delinquency must fail closed");
    }

    function test_PostLockRisk_RejectsCarryLeftUncoveredByLockCheckpoint() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        _withdrawAllFreeSettlement(ALICE);

        stdstore.target(address(router)).sig("positionProtectionTriggerBountyAssets()").checked_write(uint256(0));

        // An exact number of weeks preserves the fixture's live oracle window.
        vm.warp(block.timestamp + 1001 * 365 days);
        _refreshMark(MARK_PRICE);
        assertGt(
            _expectedIndexedCarryAssets(ALICE),
            clearinghouse.pnlPledgeAssets(ALICE),
            "fixture must exhaust both position margin and free settlement"
        );

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InsufficientFreeEquity.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        assertEq(
            engine.unsettledCarryAssets(ALICE),
            0,
            "risk failure must roll back the lock-time carry checkpoint with the rest of the action"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "uncovered carry must fail closed");
    }

    function test_Pause_BlocksNewAndReplacementButAllowsCancelAndTrigger() public {
        _startRecordingLogs();
        uint64 cancelledProtectionId = _createProtectionFor(
            ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, LONG_TAKE_PROFIT, LONG_STOP_LOSS
        );
        uint64 triggeredProtectionId =
            _createProtectionFor(BOB, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, LONG_TAKE_PROFIT, 0);

        routerAdmin.pause();

        vm.prank(ALICE);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        protectionActions.replacePositionProtection(cancelledProtectionId, _params(LONG_TAKE_PROFIT - 1, 0));

        OrderV3Types.OrderRequest memory pausedRequest =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        vm.prank(CAROL);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        protectionActions.commitOpenOrderWithProtection(pausedRequest, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        vm.prank(ALICE);
        protectionActions.cancelPositionProtection(cancelledProtectionId);
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "pause must not block cancellation");

        uint64 linkedOrderId = _triggerAt(triggeredProtectionId, LONG_TAKE_PROFIT);
        assertEq(
            uint8(protectionViews.getPositionProtection(triggeredProtectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "pause must not block a safety trigger"
        );
        assertEq(router.accountHeadOrderId(BOB), linkedOrderId, "paused trigger should append the close normally");
    }

    function test_DefaultDeployment_AllowsProtectionWithoutRouterConfigProposal() public {
        _startRecordingLogs();
        assertEq(routerAdmin.activeConfigVersion(), 1, "fresh Router must use its constructor configuration");
        assertEq(routerAdmin.routerConfigActivationTime(), 0, "protection must not require an activation proposal");
        uint64 cancelledProtectionId = _createProtectionFor(
            ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, LONG_TAKE_PROFIT, LONG_STOP_LOSS
        );
        uint64 triggeredProtectionId =
            _createProtectionFor(BOB, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, LONG_TAKE_PROFIT, 0);

        vm.prank(ALICE);
        protectionActions.replacePositionProtection(cancelledProtectionId, _params(LONG_TAKE_PROFIT - 1, 0));
        assertEq(
            protectionViews.getPositionProtection(cancelledProtectionId).takeProfitTriggerPrice,
            LONG_TAKE_PROFIT - 1,
            "fresh deployment must allow replacement"
        );

        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        vm.prank(CAROL);
        (, uint64 attachedProtectionId) =
            protectionActions.commitOpenOrderWithProtection(request, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));
        assertEq(
            uint8(protectionViews.getPositionProtection(attachedProtectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.PendingOpen),
            "fresh deployment must allow attached protection"
        );

        vm.prank(ALICE);
        protectionActions.cancelPositionProtection(cancelledProtectionId);
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "cancellation must clear protection");

        uint64 linkedOrderId = _triggerAt(triggeredProtectionId, LONG_TAKE_PROFIT);
        assertEq(
            uint8(protectionViews.getPositionProtection(triggeredProtectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "fresh deployment must allow triggering"
        );
        assertEq(router.accountHeadOrderId(BOB), linkedOrderId, "trigger should append the close normally");
        assertEq(routerAdmin.activeConfigVersion(), 1, "protection must not change the Router configuration");
        assertEq(routerAdmin.routerConfigActivationTime(), 0, "no activation proposal should be pending");
    }

    function test_ReplacePositionProtection_RemainsAvailableInDegradedMode() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        stdstore.target(address(engine)).sig("degradedMode()").checked_write(true);
        assertTrue(engine.degradedMode(), "setup should enter degraded mode");

        PositionProtectionTypes.PositionProtectionParams memory replacementParams = _params(LONG_TAKE_PROFIT - 1, 0);
        replacementParams.closeLimits = PositionProtectionTypes.CloseFinancialLimits({
            maxExecutionNotionalAssets: 11_111e6,
            maxGrossAccountDebitAssets: 8888e6,
            maxActionChargeAssets: 777e6,
            maxExplicitFeesAssets: 66e6
        });
        vm.prank(ALICE);
        protectionActions.replacePositionProtection(protectionId, replacementParams);
        _assertStoredCloseLimits(protectionId, replacementParams.closeLimits);

        PositionProtectionTypes.PositionProtectionView memory replaced =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(replaced.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "geometry-only replacement should remain available in degraded mode"
        );
        assertEq(replaced.takeProfitTriggerPrice, LONG_TAKE_PROFIT - 1, "replacement threshold");
        assertEq(replaced.armedAt, block.timestamp, "replacement should restart time separation");
        assertEq(replaced.armedBlock, block.number, "replacement should restart block separation");
        assertEq(
            replaced.triggerBountyAssets,
            _totalProtectionBountyAssets(),
            "replacement should retain the snapshotted reserve"
        );
    }

    function test_ReplacePositionProtection_UsesCurrentOracleAndResetsPublishBaseline() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        PositionProtectionTypes.PositionProtectionView memory beforeReplacement =
            protectionViews.getPositionProtection(protectionId);
        uint256 bountyBefore = router.getAccountReservations(ALICE).executionBountyAssets;

        vm.warp(block.timestamp + 1);
        vm.prank(address(router));
        IPletherOracle.PriceSnapshot memory current =
            pletherOracle.updatePrice(BOB, _priceData(94_000_000), IPletherOracle.PriceMode.MarkRefresh);
        assertEq(engine.lastMarkPrice(), MARK_PRICE, "engine mark must remain cached");

        vm.prank(ALICE);
        vm.expectRevert(PositionProtectionBook.PositionProtectionBook__OracleMarkAhead.selector);
        protectionActions.replacePositionProtection(protectionId, _params(95_000_000, 0));
        router.updateMarkPrice(new bytes[](0));

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionTriggerAlreadyMet.selector);
        protectionActions.replacePositionProtection(protectionId, _params(95_000_000, 0));
        PositionProtectionTypes.PositionProtectionView memory afterRevert =
            protectionViews.getPositionProtection(protectionId);
        assertEq(afterRevert.takeProfitTriggerPrice, beforeReplacement.takeProfitTriggerPrice, "threshold unchanged");
        assertEq(afterRevert.armedAt, beforeReplacement.armedAt, "failed replacement must not rearm");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, bountyBefore, "bounty unchanged");

        vm.prank(ALICE);
        protectionActions.replacePositionProtection(protectionId, _params(93_000_000, 0));
        assertEq(protectionViews.getPositionProtection(protectionId).takeProfitTriggerPrice, 93_000_000);

        vm.roll(block.number + 1);
        baseMockPyth.setAllUniquePrices(_basePythFeedIds(), int64(94_000_000), 0, int32(-8), current.publishTime, 0);
        bytes[] memory samePublicationData = new bytes[](1);
        samePublicationData[0] = hex"01";
        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__TriggerPublishTimeNotAdvanced.selector);
        protectionActions.triggerPositionProtection(protectionId, samePublicationData);
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "nonadvancing publication must preserve armed protection"
        );
    }

    function test_ProtectionBook_NonTriggerActionsRejectEthAndNeverCustodyIt() public {
        _startRecordingLogs();
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS);
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        bytes[] memory calls = new bytes[](5);
        calls[0] = abi.encodeCall(IPositionProtectionActions.createPositionProtection, (params));
        calls[1] = abi.encodeCall(IPositionProtectionActions.replacePositionProtection, (uint64(1), params));
        calls[2] = abi.encodeCall(IPositionProtectionActions.cancelPositionProtection, (uint64(1)));
        calls[3] = abi.encodeCall(IPositionProtectionActions.commitOpenOrderWithProtection, (request, params));
        calls[4] =
            abi.encodeCall(IPositionProtectionActions.cancelPositionProtectionAndCommitClose, (uint64(1), request));

        vm.deal(ALICE, calls.length);
        for (uint256 i; i < calls.length; ++i) {
            uint256 callerEthBefore = ALICE.balance;
            vm.prank(ALICE);
            (bool success,) = address(protectionBook).call{value: 1}(calls[i]);
            assertFalse(success, "every non-trigger action must remain nonpayable");
            assertEq(ALICE.balance, callerEthBefore, "reverted ETH must remain with the caller");
            assertEq(address(protectionBook).balance, 0, "the Book must never retain native value");
        }
    }

    function test_ProtectionBook_LifecycleHooksRejectNonRouterCallers() public {
        _startRecordingLogs();
        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        protectionBook.activate(1, MARK_PRICE, uint64(block.timestamp), 1);

        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        protectionBook.afterOrderTerminal(1, ALICE, IOrderRouterAccounting.OrderStatus.Failed);

        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        protectionBook.handleFailedProtectionAttempt(1, ALICE, OrderV3Types.TerminalReason.Expired);

        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        protectionBook.failPendingOpenForRiskOff(1, ALICE);

        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        protectionBook.forfeitOnLiquidation(ALICE);

        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        router.commitProtectionCloseAttempt(1, ALICE, CfdTypes.Side.LONG, POSITION_SIZE);
    }

    function test_ProtectionBook_FailedAttemptHookValidatesAttemptAccountAndReason() public {
        _startRecordingLogs();

        vm.prank(address(router));
        assertFalse(
            protectionBook.handleFailedProtectionAttempt(404, ALICE, OrderV3Types.TerminalReason.Expired),
            "unknown attempts should be ignored"
        );

        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);

        vm.prank(address(router));
        vm.expectRevert(IOrderRouterErrors.OrderRouter__PositionChanged.selector);
        protectionBook.handleFailedProtectionAttempt(linkedOrderId, BOB, OrderV3Types.TerminalReason.Expired);

        vm.prank(address(router));
        vm.expectRevert(PositionProtectionBook.PositionProtectionBook__InvalidTerminalReason.selector);
        protectionBook.handleFailedProtectionAttempt(linkedOrderId, ALICE, OrderV3Types.TerminalReason.Executed);

        assertTrue(
            router.lifecycleBook().isProtectionAttempt(linkedOrderId), "rejected callbacks keep live attempt state"
        );
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "rejected callbacks must not alter the durable protection"
        );
    }

    function test_Router_RejectsUntrustedProtectionHostMetadata() public {
        _startRecordingLogs();
        OrderV3Types.OrderRequest memory protectedOpenRequest;
        vm.prank(BOB);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        router.commitProtectedOpen(ALICE, protectedOpenRequest);

        vm.prank(BOB);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        router.commitProtectedClose(ALICE, protectedOpenRequest, 0);

        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        _mockPythUpdateData(LONG_TAKE_PROFIT);
        bytes memory refreshCall =
            abi.encodeWithSelector(router.updateMarkPrice.selector, _livePriceData(LONG_TAKE_PROFIT));
        vm.prank(CAROL);
        (bool refreshSuccess,) =
            address(router).call(abi.encodePacked(refreshCall, abi.encode(CAROL, uint256(protectionId))));
        assertTrue(refreshSuccess, "ordinary mark refresh should accept harmless trailing bytes");
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "only the Book may use trailing trigger metadata"
        );
        assertEq(router.pendingOrderCounts(ALICE), 0, "spoofed metadata must not append a protection close");
    }

    function test_TriggerPositionProtection_RefundsUnusedEthAndLeavesBookBalanceZero() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        _mockPythUpdateData(LONG_TAKE_PROFIT);
        bytes[] memory updateData = _livePriceData(LONG_TAKE_PROFIT);
        vm.deal(TRIGGER_KEEPER, 1 ether);
        uint256 keeperEthBefore = TRIGGER_KEEPER.balance;

        vm.prank(TRIGGER_KEEPER);
        uint64 linkedOrderId = protectionActions.triggerPositionProtection{value: 1 ether}(protectionId, updateData);

        assertEq(TRIGGER_KEEPER.balance, keeperEthBefore, "unused oracle ETH should return to the original keeper");
        assertEq(address(protectionBook).balance, 0, "the Book must only forward native value transiently");
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "ETH forwarding should preserve trigger lifecycle"
        );
        assertEq(router.accountHeadOrderId(ALICE), linkedOrderId, "trigger should still append the linked close");
    }

    function test_ActiveProtection_BlocksDiscretionaryOrdersButAllowsAddMargin() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionActive.selector);
        router.commitOrder(CfdTypes.Side.LONG, POSITION_SIZE, 0, 0, true);

        (, uint256 marginBefore,,,,,) = engine.positions(ALICE);
        vm.prank(ALICE);
        engine.addMargin(ALICE, 100e6);
        (, uint256 marginAfter,,,,,) = engine.positions(ALICE);
        assertEq(marginAfter, marginBefore + 100e6, "protection should not block add-margin safety action");

        _triggerAt(protectionId, LONG_TAKE_PROFIT);
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionActive.selector);
        router.commitOrder(CfdTypes.Side.LONG, POSITION_SIZE, 0, 0, true);
    }

    function test_ActiveProtection_BlocksAttachedOpenWithCanonicalSelector() public {
        _startRecordingLogs();
        _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);

        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionActive.selector);
        protectionActions.commitOpenOrderWithProtection(request, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));
    }

    function test_Liquidation_ArmedProtectionForfeitsTriggerBountyAndTerminalizes() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, 0, LONG_STOP_LOSS);
        _withdrawAllFreeSettlement(ALICE);

        uint256 treasuryBefore = clearinghouse.balanceAssets(engine.protocolTreasury());
        _liquidateProtectedPositionAsKeeper();

        PositionProtectionTypes.PositionProtectionView memory liquidated =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(liquidated.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Liquidated),
            "armed protection should terminalize as liquidated"
        );
        assertEq(liquidated.triggerBountyAssets, 0, "liquidation should consume the unpaid trigger bounty");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "liquidation should clear active protection");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "no bounty reservation should remain");
        assertEq(
            clearinghouse.balanceAssets(engine.protocolTreasury()) - treasuryBefore,
            _totalProtectionBountyAssets(),
            "unpaid trigger bounty should be forfeited exactly once"
        );
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, 0, "liquidation should remove the protected position");
    }

    function test_Liquidation_TriggeredProtectionForfeitsLinkedCloseBountyExactlyOnce() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, 0, LONG_STOP_LOSS);
        _withdrawAllFreeSettlement(ALICE);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_STOP_LOSS);

        uint256 treasuryBefore = clearinghouse.balanceAssets(engine.protocolTreasury());
        _liquidateProtectedPositionAsKeeper();

        PositionProtectionTypes.PositionProtectionView memory liquidated =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(liquidated.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Liquidated),
            "triggered protection should remain liquidated after linked-order cleanup"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "liquidation should clear active protection");
        assertEq(
            uint8(_orderRecord(linkedOrderId).status),
            uint8(IOrderRouterAccounting.OrderStatus.Failed),
            "liquidation should terminally fail the queued linked close"
        );
        assertEq(_orderRecord(linkedOrderId).executionBountyAssets, 0, "linked order bounty should be consumed");
        assertEq(router.pendingOrderCounts(ALICE), 0, "liquidation should unlink the generated close");
        assertEq(router.pendingCloseSize(ALICE), 0, "liquidation should clear generated close size");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "no bounty reservation should remain");
        assertEq(
            clearinghouse.balanceAssets(engine.protocolTreasury()) - treasuryBefore,
            0,
            "only the unpaid linked-close bounty should be forfeited at liquidation"
        );
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, 0, "liquidation should remove the protected position");
    }

    function test_Liquidation_LatchedProtectionHasNoCloseBountyToForfeit() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, 0, LONG_STOP_LOSS);
        _withdrawAllFreeSettlement(ALICE);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_STOP_LOSS);
        _expireProtectionAttempt(linkedOrderId, EXECUTION_KEEPER);

        PositionProtectionTypes.PositionProtectionView memory latched =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(latched.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Latched),
            "fixture should hold a durable latched protection"
        );
        assertEq(latched.linkedOrderId, linkedOrderId, "latch retains the last attempt identity");
        assertEq(router.pendingOrderCounts(ALICE), 0, "latched protection should have no live child");

        uint256 treasuryBefore = clearinghouse.balanceAssets(engine.protocolTreasury());
        _liquidateProtectedPositionAsKeeper();

        PositionProtectionTypes.PositionProtectionView memory liquidated =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(liquidated.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Liquidated),
            "liquidation should terminalize the latch"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "liquidation should clear the trade lock");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "no bounty reserve should remain");
        assertEq(
            clearinghouse.balanceAssets(engine.protocolTreasury()) - treasuryBefore,
            0,
            "latched zero-bounty close must not credit the treasury"
        );
        OrderV3Types.CompactOutcome memory expiredOutcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), linkedOrderId);
        assertEq(
            uint8(expiredOutcome.bountyDisposition),
            uint8(OrderV3Types.BountyDisposition.None),
            "liquidation must not rewrite the prior attempt receipt"
        );
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, 0, "liquidation should remove the protected position");
    }

    function test_Liquidation_LiveRetriedChildCleansLatestLinkageAndBountyExactlyOnce() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, 0, LONG_STOP_LOSS);
        _withdrawAllFreeSettlement(ALICE);
        uint64 firstOrderId = _triggerAt(protectionId, LONG_STOP_LOSS);
        _expireProtectionAttempt(firstOrderId, EXECUTION_KEEPER);

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        assertEq(
            protectionViews.getPositionProtection(protectionId).linkedOrderId,
            retryOrderId,
            "retry should be the latest live linkage"
        );
        assertEq(_orderRecord(retryOrderId).executionBountyAssets, 0, "retry child must remain zero bounty");

        uint256 treasuryBefore = clearinghouse.balanceAssets(engine.protocolTreasury());
        _liquidateProtectedPositionAsKeeper();

        PositionProtectionTypes.PositionProtectionView memory liquidated =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(liquidated.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Liquidated),
            "liquidation should terminalize retried protection"
        );
        assertEq(liquidated.linkedOrderId, retryOrderId, "terminal history should retain the latest retry id");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "liquidation should clear active linkage");
        assertEq(uint8(_orderRecord(retryOrderId).status), uint8(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(_orderRecord(retryOrderId).executionBountyAssets, 0, "latest child bounty should be consumed");
        assertEq(router.pendingOrderCounts(ALICE), 0, "latest child should be removed from account queue");
        assertEq(router.pendingCloseSize(ALICE), 0, "latest child should be removed from close aggregate");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "all bounty reserve should clear");
        assertEq(
            clearinghouse.balanceAssets(engine.protocolTreasury()) - treasuryBefore,
            0,
            "liquidating a zero-bounty retry must not credit the treasury"
        );

        OrderV3Types.CompactOutcome memory retryOutcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), retryOrderId);
        assertEq(
            uint8(retryOutcome.reason),
            uint8(OrderV3Types.TerminalReason.AccountLiquidated),
            "latest child should receive liquidation terminal evidence"
        );
        assertEq(
            uint8(retryOutcome.bountyDisposition),
            uint8(OrderV3Types.BountyDisposition.None),
            "latest child receipt should authenticate forfeiture"
        );
        assertEq(retryOutcome.bountyRecipient, address(0), "unpaid liquidation has no bounty recipient");
        assertFalse(router.lifecycleBook().isProtectionAttempt(retryOrderId), "liquidation should clear attempt marker");
    }

}
