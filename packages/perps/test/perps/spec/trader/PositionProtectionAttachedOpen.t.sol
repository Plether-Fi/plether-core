// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {PositionProtectionFixture} from "../../shared/PositionProtectionFixture.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {PositionProtectionBook} from "@plether/perps/PositionProtectionBook.sol";
import {ICfdEngineCore} from "@plether/perps/interfaces/ICfdEngineCore.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterAdminHost} from "@plether/perps/interfaces/IOrderRouterAdminHost.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {IPletherOracle} from "@plether/perps/interfaces/IPletherOracle.sol";
import {IPositionProtectionActions} from "@plether/perps/interfaces/IPositionProtectionActions.sol";
import {PositionProtectionTypes} from "@plether/perps/interfaces/PositionProtectionTypes.sol";
import {Vm} from "forge-std/Vm.sol";

contract PositionProtectionAttachedOpenTest is PositionProtectionFixture {

    function test_AttachedOpen_InheritsSettlementBufferAdmissionAtCommit() public {
        _startRecordingLogs();
        uint256 size = 100_000e18;
        uint256 marginAssets = 5000e6;
        _open(BOB, CfdTypes.Side.SHORT, size, marginAssets, MARK_PRICE);

        uint256 maxLiabilityAssets = _maxLiability();
        uint256 settlementBufferAssets = _settlementBufferTargetAssets(maxLiabilityAssets);
        uint256 underBufferedAssets = maxLiabilityAssets + settlementBufferAssets - 1;
        _drainPoolTo(underBufferedAssets);

        assertGe(pool.totalAssets(), maxLiabilityAssets, "setup must remain raw solvent");
        assertLt(
            pool.totalAssets(),
            maxLiabilityAssets + settlementBufferAssets,
            "setup must miss only the settlement-buffer admission target"
        );
        assertEq(
            engineLens.previewOpenRevertCode(ALICE, CfdTypes.Side.LONG, size, marginAssets, MARK_PRICE),
            uint8(CfdEnginePlanTypes.OpenRevertCode.SOLVENCY_EXCEEDED),
            "the attached parent must inherit the ordinary open buffer gate"
        );

        uint256 freeBefore = _freeSettlementAssets(ALICE);
        OrderV3Types.OrderRequest memory request = _boundedOpenRequest(CfdTypes.Side.LONG, size, marginAssets, 0);
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                uint8(CfdEnginePlanTypes.OpenRevertCode.SOLVENCY_EXCEEDED)
            )
        );
        protectionActions.commitOpenOrderWithProtection(request, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        assertEq(_freeSettlementAssets(ALICE), freeBefore, "commit rejection must roll back every tentative lock");
        assertEq(
            PositionProtectionBook(address(protectionBook)).nextPositionProtectionId(),
            1,
            "commit rejection must not allocate a protection id"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "commit rejection must not create a trade lock");
        assertEq(router.pendingOrderCounts(ALICE), 0, "commit rejection must not enqueue a parent order");
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets, 0, "commit rejection must reserve no bounty"
        );
    }

    function test_AttachedOpen_PostCommitBufferInvalidationRefundsAndUnlocksProtection() public {
        _startRecordingLogs();
        uint256 size = 100_000e18;
        uint256 marginAssets = 5000e6;
        _open(BOB, CfdTypes.Side.SHORT, size, marginAssets, MARK_PRICE);

        uint256 freeBefore = _freeSettlementAssets(ALICE);
        vm.startPrank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) = protectionActions.commitOpenOrderWithProtection(
            _boundedOpenRequest(CfdTypes.Side.LONG, size, marginAssets, 0), _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS)
        );
        vm.stopPrank();
        uint256 parentBountyAssets = _executionBountyReserve(parentOrderId);

        uint256 maxLiabilityAssets = _maxLiability();
        uint256 settlementBufferAssets = _settlementBufferTargetAssets(maxLiabilityAssets);
        _drainPoolTo(maxLiabilityAssets + settlementBufferAssets - 1);
        assertGe(pool.totalAssets(), maxLiabilityAssets, "post-commit drift must remain raw solvent");
        assertLt(
            pool.totalAssets(),
            maxLiabilityAssets + settlementBufferAssets,
            "post-commit drift must leave the parent one atom below its buffer target"
        );

        uint256 branch = vm.snapshotState();
        vm.prank(address(router));
        clearinghouse.releaseOrderReservationForTerminalCleanup(parentOrderId);
        assertEq(
            engineLens.previewOpenRevertCode(ALICE, CfdTypes.Side.LONG, size, marginAssets, MARK_PRICE),
            uint8(CfdEnginePlanTypes.OpenRevertCode.SOLVENCY_EXCEEDED),
            "execution-time revalidation must classify the headroom loss as solvency exceeded"
        );
        vm.revertToState(branch);

        uint256 keeperBefore = _settlementBalance(EXECUTION_KEEPER);
        bytes[] memory executionData = _mockPythUpdateData(MARK_PRICE);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(parentOrderId, executionData);

        PositionProtectionTypes.PositionProtectionView memory failed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(_orderRecord(parentOrderId).status),
            uint8(IOrderRouterAccounting.OrderStatus.Failed),
            "under-buffer parent must terminally fail"
        );
        assertEq(
            uint8(failed.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Failed),
            "terminal parent invalidation must fail its attached protection"
        );
        assertEq(failed.triggerBountyAssets, 0, "invalidation must refund the trigger bounty");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "invalidation must release the trade lock");
        assertEq(router.pendingOrderCounts(ALICE), 0, "invalidation must remove the parent from the queue");
        assertEq(router.getAccountReservations(ALICE).committedMarginAssets, 0, "parent margin must be unlocked");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "all bounty reservations must clear");
        assertEq(
            _freeSettlementAssets(ALICE),
            freeBefore - parentBountyAssets,
            "margin and protection bounties must return while the existing parent-bounty policy pays the keeper"
        );
        assertEq(
            _settlementBalance(EXECUTION_KEEPER) - keeperBefore,
            parentBountyAssets,
            "the ordinary parent execution bounty must follow the existing terminal-failure policy"
        );
        (uint256 liveSize,,,,,,) = engine.positions(ALICE);
        assertEq(liveSize, 0, "invalidated attached open must create no position");
    }

    function test_AttachedOpen_SuccessArmsProtectionAtomically() public {
        _startRecordingLogs();
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS);
        params.closeLimits = PositionProtectionTypes.CloseFinancialLimits({
            maxExecutionNotionalAssets: 13_333e6,
            maxGrossAccountDebitAssets: 9999e6,
            maxActionChargeAssets: 888e6,
            maxExplicitFeesAssets: 77e6
        });

        vm.startPrank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) = protectionActions.commitOpenOrderWithProtection(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0), params
        );
        vm.stopPrank();

        PositionProtectionTypes.PositionProtectionView memory staged =
            protectionViews.getPositionProtection(protectionId);
        assertEq(staged.parentOrderId, parentOrderId, "parent link");
        assertEq(
            uint8(staged.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.PendingOpen),
            "protection should stage before parent execution"
        );
        assertEq(router.pendingOrderCounts(ALICE), 1, "only parent should count as pending");
        _assertStoredCloseLimits(protectionId, params.closeLimits);
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            _totalProtectionBountyAssets() + _executionBountyReserve(parentOrderId),
            "view should include parent and staged-protection bounties"
        );

        PositionProtectionTypes.PositionProtectionParams memory replacement = _params(85_000_000, 115_000_000);
        replacement.closeLimits = PositionProtectionTypes.CloseFinancialLimits({
            maxExecutionNotionalAssets: 14_444e6,
            maxGrossAccountDebitAssets: 8888e6,
            maxActionChargeAssets: 666e6,
            maxExplicitFeesAssets: 55e6
        });
        vm.prank(ALICE);
        protectionActions.replacePositionProtection(protectionId, replacement);
        _assertStoredCloseLimits(protectionId, replacement.closeLimits);
        PositionProtectionTypes.PositionProtectionView memory replacedPending =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(replacedPending.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.PendingOpen),
            "staged replacement should remain dormant until parent execution"
        );
        assertEq(replacedPending.takeProfitTriggerPrice, replacement.takeProfitTriggerPrice, "staged replacement TP");
        assertEq(replacedPending.stopLossTriggerPrice, replacement.stopLossTriggerPrice, "staged replacement SL");
        assertEq(replacedPending.armedAt, 0, "staged replacement must not start trigger timing");
        assertEq(replacedPending.armedBlock, 0, "staged replacement must not start block separation");

        bytes[] memory executionData = _mockPythUpdateData(MARK_PRICE);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(parentOrderId, executionData);

        PositionProtectionTypes.PositionProtectionView memory armed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(armed.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "successful parent should atomically arm protection"
        );
        assertEq(armed.size, POSITION_SIZE, "armed size should match actual position");
        assertEq(uint8(armed.side), uint8(CfdTypes.Side.LONG), "armed side should match actual position");
        assertEq(protectionViews.activePositionProtectionId(ALICE), protectionId, "active id after parent success");
        assertEq(router.pendingOrderCounts(ALICE), 0, "parent should be terminal");
        _assertStoredCloseLimits(protectionId, replacement.closeLimits);
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            _totalProtectionBountyAssets(),
            "only protection bounties should remain after opening bounty payment"
        );
        (uint256 liveSize,,,,,,) = engine.positions(ALICE);
        assertEq(liveSize, POSITION_SIZE, "parent should open the position");

        uint64 linkedOrderId = _triggerAt(protectionId, replacement.takeProfitTriggerPrice);
        _assertPendingCloseLimits(linkedOrderId, replacement.closeLimits);
    }

    function test_AttachedOpen_ValidFillSurvivesIfAcceptedMarkIsAheadOfEngine() public {
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS);
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        vm.prank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) = protectionActions.commitOpenOrderWithProtection(request, params);

        uint64 commitTime = uint64(block.timestamp);
        vm.warp(commitTime + 2);
        // Reproduce a valid accepted basket that has not yet been installed by the Router.
        bytes[] memory liveData = _livePriceData(MARK_PRICE);
        vm.prank(address(router));
        pletherOracle.updatePrice(address(this), liveData, IPletherOracle.PriceMode.MarkRefresh);
        assertEq(engine.lastMarkTime(), commitTime, "oracle acceptance alone must not update Engine");

        bytes[] memory executionData = _mockPythUpdateData(MARK_PRICE);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(parentOrderId, executionData);

        PositionProtectionTypes.PositionProtectionView memory protection =
            protectionViews.getPositionProtection(protectionId);
        assertEq(uint8(_orderRecord(parentOrderId).status), uint8(IOrderRouterAccounting.OrderStatus.Executed));
        assertEq(uint8(protection.status), uint8(PositionProtectionTypes.PositionProtectionStatus.Failed));
        assertEq(protection.triggerBountyAssets, 0, "unarmed trigger bounty must be released");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "failed protection must release lock");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "bounty reserve must clear");
        (uint256 liveSize,,,,,,) = engine.positions(ALICE);
        assertEq(liveSize, POSITION_SIZE, "valid parent fill must survive protection failure");
    }

    function test_AttachedOpen_RetainsCallerBoundedRequestAndPublicIdentity() public {
        _startRecordingLogs();
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        request.clientOrderId = keccak256("bounded-protected-parent");
        request.bounds.submitBy = uint64(block.timestamp + 1);
        request.bounds.allowedExecutionModes = 1;

        vm.prank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) =
            protectionActions.commitOpenOrderWithProtection(request, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        OrderV3Types.ClientIntent memory intent = router.lifecycleBook().clientIntent(ALICE, request.clientOrderId);
        OrderV3Types.PendingIntent memory pending = router.lifecycleBook().pendingIntent(parentOrderId);
        (IOrderRouterAccounting.PendingOrderView memory parent,) = router.getPendingOrderView(parentOrderId);
        assertFalse(OrderV3Types.isProtocolClientOrderId(request.clientOrderId), "parent must use public id namespace");
        assertEq(intent.orderId, parentOrderId, "client id must resolve to parent");
        assertEq(intent.intentHash, router.lifecycleBook().hashOrderRequest(ALICE, request), "caller request hash");
        assertEq(pending.account, ALICE, "pending account");
        assertEq(pending.clientOrderId, request.clientOrderId, "pending client id");
        assertEq(pending.intentHash, intent.intentHash, "pending intent hash");
        assertEq(keccak256(abi.encode(pending.bounds)), keccak256(abi.encode(request.bounds)), "exact bounds");
        assertEq(uint8(parent.side), uint8(request.side), "parent side");
        assertEq(parent.sizeDelta, request.sizeDelta, "parent size");
        assertEq(parent.marginDelta, request.marginDelta, "parent margin");
        assertEq(parent.targetPrice, request.targetPrice, "parent target");
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.PendingOpen),
            "bounded parent must stage protection"
        );
    }

    function test_AttachedOpen_RejectsMalformedOrUnboundedParentAndRollsBack() public {
        _startRecordingLogs();
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        bytes32 currentConfigHash = request.bounds.expectedConfigHash;

        request.bounds.expectedConfigHash = bytes32(0);
        _expectAttachedOpenCommitRevert(
            request,
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__ExecutionConfigMismatch.selector, bytes32(0), currentConfigHash
            )
        );

        request = _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        request.targetPrice = 0;
        _expectAttachedOpenCommitRevert(
            request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ZeroTargetPrice.selector)
        );

        request = _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        request.isClose = true;
        _expectAttachedOpenCommitRevert(
            request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__Unauthorized.selector)
        );

        request = _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        request.clientOrderId = OrderV3Types.protocolClientOrderId(keccak256("protected-parent"));
        _expectAttachedOpenCommitRevert(
            request,
            abi.encodeWithSelector(
                IOrderLifecycleBook.OrderLifecycleBook__ClientIdDomainMismatch.selector, request.clientOrderId, false
            )
        );

        request = _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        uint256 executionBountyAssets = _quoteOpenOrderExecutionBountyAssets(POSITION_SIZE);
        request.bounds.maxExecutionBountyAssets = executionBountyAssets - 1;
        _expectAttachedOpenCommitRevert(
            request,
            abi.encodeWithSelector(
                IOrderLifecycleBook.OrderLifecycleBook__ExecutionBountyAboveBound.selector,
                executionBountyAssets,
                executionBountyAssets - 1
            )
        );
    }

    function test_AttachedOpen_RejectsShortExecutionWindowAndRollsBack() public {
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        request.bounds.executionWindowSeconds = 2;
        _expectAttachedOpenCommitRevert(
            request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__InvalidExecutionWindow.selector)
        );
    }

    function test_AttachedOpen_RejectsStaleConfigAtCommitAndRollsBack() public {
        _startRecordingLogs();
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        bytes32 staleConfigHash = request.bounds.expectedConfigHash;
        _setRouterConfig(_routerConfig());
        _refreshMark(MARK_PRICE);
        request.bounds.submitBy = uint64(block.timestamp + router.maxExecutionWindowSeconds());
        request.bounds.executionWindowSeconds =
            uint32(uint256(uint64(block.timestamp + router.maxExecutionWindowSeconds())) - block.timestamp);
        bytes32 currentConfigHash = router.lifecycleBook().currentExecutionConfigHash();
        assertTrue(staleConfigHash != currentConfigHash, "finalized config must change the digest");

        _expectAttachedOpenCommitRevert(
            request,
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__ExecutionConfigMismatch.selector, staleConfigHash, currentConfigHash
            )
        );
    }

    function test_AttachedOpen_ConfigDriftTerminallyFailsParentAndProtection() public {
        _startRecordingLogs();
        IOrderRouterAdminHost.RouterConfig memory config = _routerConfig();
        routerAdmin.proposeRouterConfig(config);
        uint256 activationTime = routerAdmin.routerConfigActivationTime();
        vm.warp(activationTime - 1);
        _refreshMark(MARK_PRICE);

        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        vm.prank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) =
            protectionActions.commitOpenOrderWithProtection(request, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        vm.warp(activationTime);
        routerAdmin.finalizeRouterConfig();
        assertTrue(
            request.bounds.expectedConfigHash != router.lifecycleBook().currentExecutionConfigHash(),
            "finalized config must invalidate the parent"
        );

        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(parentOrderId, new bytes[](0));

        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Failed), "parent lifecycle");
        assertEq(
            uint8(result.terminalReason), uint8(OrderV3Types.TerminalReason.ConfigMismatch), "parent failure reason"
        );
        _assertAttachedOpenTerminalFailure(parentOrderId, protectionId);
    }

    function test_AttachedOpen_WithoutLiveModeRejectsParentAndProtectionAtAdmission() public {
        _startRecordingLogs();
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        request.bounds.allowedExecutionModes = 2;
        uint64 expectedParentId = router.nextCommitId();
        uint64 expectedProtectionId = PositionProtectionBook(address(protectionBook)).nextPositionProtectionId();
        bytes32 protectionAndIdentityBefore = _manualExitStateHash(expectedProtectionId, request.clientOrderId);
        bytes32 orderAndCustodyBefore = _protectionRecoveryStateHash(expectedProtectionId, expectedParentId);
        uint256 keeperBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);

        _expectAttachedOpenCommitRevert(
            request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ImpossibleExecutionRequest.selector)
        );

        assertEq(
            _manualExitStateHash(expectedProtectionId, request.clientOrderId),
            protectionAndIdentityBefore,
            "rejection restores protection, reserves, queue pointers and client identity"
        );
        assertEq(
            _protectionRecoveryStateHash(expectedProtectionId, expectedParentId),
            orderAndCustodyBefore,
            "rejection restores custody, pending intent, parent reservation and protection linkage"
        );
        assertEq(router.lifecycleBook().terminalOutcome(expectedParentId).receiptHash, bytes32(0));
        assertEq(clearinghouse.balanceAssets(EXECUTION_KEEPER), keeperBefore, "rejection pays no cleanup bounty");
        (uint256 liveSize,,,,,,) = engine.positions(ALICE);
        assertEq(liveSize, 0, "rejected parent must not create position");
    }

    function test_AttachedOpen_FinancialBoundFailureFailsParentAndProtection() public {
        _startRecordingLogs();
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        uint256 executionNotionalAssets = (POSITION_SIZE * MARK_PRICE) / 1e20;
        request.bounds.maxExecutionNotionalAssets = executionNotionalAssets - 1;

        vm.prank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) =
            protectionActions.commitOpenOrderWithProtection(request, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        bytes[] memory updateData = _mockPythUpdateData(MARK_PRICE);
        uint256 keeperBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
        uint256 expectedBounty = _orderRecord(parentOrderId).executionBountyAssets;
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(parentOrderId, updateData);
        assertEq(clearinghouse.balanceAssets(EXECUTION_KEEPER) - keeperBefore, expectedBounty, "parent cleaner credit");
        OrderV3Types.CompactOutcome memory outcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), parentOrderId);
        assertEq(outcome.executor, EXECUTION_KEEPER, "parent terminal executor");
        assertEq(outcome.bountyRecipient, EXECUTION_KEEPER, "parent bounty recipient");

        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Failed), "parent lifecycle");
        assertEq(
            uint8(result.terminalReason),
            uint8(OrderV3Types.TerminalReason.ConstraintViolation),
            "parent failure reason"
        );
        assertEq(
            uint8(
                _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), parentOrderId).failedConstraint
            ),
            uint8(OrderV3Types.ConstraintKind.ExecutionNotional),
            "failed bound"
        );
        _assertAttachedOpenTerminalFailure(parentOrderId, protectionId);
    }

    function test_AttachedOpen_ExactReplayAndClientIdConflictAreRejectedWithoutMutation() public {
        _startRecordingLogs();
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS);
        vm.prank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) = protectionActions.commitOpenOrderWithProtection(request, params);

        uint256 freeBefore = _freeSettlementAssets(ALICE);
        uint64 nextParentBefore = router.nextCommitId();
        uint64 nextProtectionBefore = PositionProtectionBook(address(protectionBook)).nextPositionProtectionId();
        bytes32 protectionHash = keccak256(abi.encode(protectionViews.getPositionProtection(protectionId)));

        vm.expectRevert(PositionProtectionBook.PositionProtectionBook__InvalidHostResponse.selector);
        vm.prank(ALICE);
        protectionActions.commitOpenOrderWithProtection(request, params);

        OrderV3Types.OrderRequest memory conflict =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        conflict.clientOrderId = request.clientOrderId;
        conflict.bounds.maxExplicitFeesAssets -= 1;
        bytes32 existingIntentHash = router.lifecycleBook().hashOrderRequest(ALICE, request);
        bytes32 suppliedIntentHash = router.lifecycleBook().hashOrderRequest(ALICE, conflict);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOrderLifecycleBook.OrderLifecycleBook__ClientIdConflict.selector,
                ALICE,
                request.clientOrderId,
                existingIntentHash,
                suppliedIntentHash
            )
        );
        vm.prank(ALICE);
        protectionActions.commitOpenOrderWithProtection(conflict, params);

        assertEq(router.nextCommitId(), nextParentBefore, "retry must not allocate parent");
        assertEq(
            PositionProtectionBook(address(protectionBook)).nextPositionProtectionId(),
            nextProtectionBefore,
            "retry must not allocate protection"
        );
        assertEq(_freeSettlementAssets(ALICE), freeBefore, "retry must roll back tentative bounty locks");
        assertEq(
            keccak256(abi.encode(protectionViews.getPositionProtection(protectionId))),
            protectionHash,
            "retry must not mutate protection"
        );
        assertEq(router.lifecycleBook().clientIntent(ALICE, request.clientOrderId).orderId, parentOrderId);
    }

    function test_AttachedOpen_LegacyScalarSelectorIsUnavailable() public {
        _startRecordingLogs();
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS);
        bytes4 legacySelector =
            bytes4(keccak256("commitOpenOrderWithProtection(uint8,uint256,uint256,uint256,(uint256,uint256))"));
        assertTrue(legacySelector != IPositionProtectionActions.commitOpenOrderWithProtection.selector);

        vm.prank(ALICE);
        (bool success,) = address(protectionBook)
            .call(
                abi.encodeWithSelector(
                    legacySelector, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, uint256(0), params
                )
            );

        assertFalse(success, "legacy scalar selector must be unavailable");
        assertEq(router.pendingOrderCounts(ALICE), 0, "legacy call must not commit an order");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "legacy call must not create protection");
    }

    function test_Trigger_PublicRawIdPreclaimCannotPoisonProtocolClose() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);

        uint64 protectionId = PositionProtectionBook(address(protectionBook)).nextPositionProtectionId();
        uint64 poisonOrderId = router.nextCommitId();
        uint64 predictedLinkedOrderId = poisonOrderId + 1;
        bytes32 rawTriggerDigest = keccak256(
            abi.encode(
                "PLETHER_POSITION_PROTECTION_TRIGGER_V3",
                block.chainid,
                address(router),
                ALICE,
                protectionId,
                predictedLinkedOrderId
            )
        );
        bytes32 protocolClientOrderId = OrderV3Types.protocolClientOrderId(rawTriggerDigest);

        OrderV3Types.OrderRequest memory poisonRequest = _publicBoundedRequest(rawTriggerDigest, true);
        poisonRequest.bounds.submitBy = uint64(block.timestamp + 1);
        vm.prank(ALICE);
        assertEq(router.commitOrder(poisonRequest), poisonOrderId, "public preclaim order id");

        vm.warp(uint256(router.lifecycleBook().orderTiming(poisonOrderId).executionDeadline) + 1);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory poisonResult = router.executeOrder(poisonOrderId, new bytes[](0));
        assertEq(uint8(poisonResult.terminalReason), uint8(OrderV3Types.TerminalReason.Expired));
        _refreshMark(MARK_PRICE);

        vm.prank(ALICE);
        assertEq(
            protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS)),
            protectionId,
            "fixture protection id"
        );
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);

        assertEq(linkedOrderId, predictedLinkedOrderId, "fixture must target the formerly colliding close");
        assertTrue(OrderV3Types.isProtocolClientOrderId(protocolClientOrderId));
        assertEq(router.lifecycleBook().clientIntent(ALICE, rawTriggerDigest).orderId, poisonOrderId);
        assertEq(router.lifecycleBook().clientIntent(ALICE, protocolClientOrderId).orderId, linkedOrderId);
        _assertTriggered(
            protectionId,
            linkedOrderId,
            PositionProtectionTypes.PositionProtectionTriggerLeg.TakeProfit,
            LONG_TAKE_PROFIT
        );
    }

    function test_AttachedOpen_ThresholdCrossedBeforeFillArmsThenTriggersOnLaterTick() public {
        _startRecordingLogs();
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, 0);

        vm.startPrank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) = protectionActions.commitOpenOrderWithProtection(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0), params
        );
        vm.stopPrank();

        uint256 crossedTakeProfit = LONG_TAKE_PROFIT - 2;
        bytes[] memory executionData = _mockPythUpdateData(crossedTakeProfit);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(parentOrderId, executionData);

        PositionProtectionTypes.PositionProtectionView memory armed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(armed.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "a crossed staged threshold must not leave the filled position naked"
        );
        assertEq(armed.size, POSITION_SIZE, "activation should bind the actual full position");

        vm.roll(uint256(armed.armedBlock) + 1);
        baseMockPyth.setAllPrices(
            _basePythFeedIds(), int64(uint64(crossedTakeProfit)), 0, int32(-8), engine.lastMarkTime()
        );
        bytes[] memory fillPublicationData = new bytes[](1);
        fillPublicationData[0] = hex"01";
        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__TriggerPublishTimeNotAdvanced.selector);
        protectionActions.triggerPositionProtection(protectionId, fillPublicationData);

        uint64 linkedOrderId = _triggerAt(protectionId, crossedTakeProfit);
        _assertTriggered(
            protectionId,
            linkedOrderId,
            PositionProtectionTypes.PositionProtectionTriggerLeg.TakeProfit,
            crossedTakeProfit
        );
    }

    function test_AttachedOpen_StageAndPendingReplacementRejectCrossedCurrentOracle() public {
        vm.warp(uint256(engine.lastMarkTime()) + 1);
        vm.prank(address(router));
        pletherOracle.updatePrice(BOB, _priceData(LONG_TAKE_PROFIT), IPletherOracle.PriceMode.MarkRefresh);
        assertEq(engine.lastMarkPrice(), MARK_PRICE, "oracle update must not refresh the engine mark");
        _expectAttachedOpenCommitRevert(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0),
            abi.encodeWithSelector(PositionProtectionBook.PositionProtectionBook__OracleMarkAhead.selector)
        );
        router.updateMarkPrice(new bytes[](0));

        _expectAttachedOpenCommitRevert(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0),
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ProtectionTriggerAlreadyMet.selector)
        );

        vm.warp(uint256(engine.lastMarkTime()) + 1);
        router.updateMarkPrice(_livePriceData(MARK_PRICE));
        OrderV3Types.OrderRequest memory request =
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0);
        vm.prank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) =
            protectionActions.commitOpenOrderWithProtection(request, _params(80_000_000, LONG_STOP_LOSS));

        vm.warp(uint256(engine.lastMarkTime()) + 1);
        vm.prank(address(router));
        pletherOracle.updatePrice(BOB, _priceData(LONG_TAKE_PROFIT), IPletherOracle.PriceMode.MarkRefresh);
        router.updateMarkPrice(new bytes[](0));
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionTriggerAlreadyMet.selector);
        protectionActions.replacePositionProtection(protectionId, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        PositionProtectionTypes.PositionProtectionView memory pending =
            protectionViews.getPositionProtection(protectionId);
        assertEq(uint8(pending.status), uint8(PositionProtectionTypes.PositionProtectionStatus.PendingOpen));
        assertEq(pending.takeProfitTriggerPrice, 80_000_000, "failed replacement must preserve staged threshold");
        assertEq(pending.parentOrderId, parentOrderId, "failed replacement must preserve parent");
        assertEq(router.pendingOrderCounts(ALICE), 1, "failed replacement must leave parent queued");
    }

    function test_AttachedOpen_SlippageFailureRefundsProtectionBounties() public {
        _startRecordingLogs();
        uint256 freeBefore = _freeSettlementAssets(ALICE);
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS);

        vm.startPrank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) = protectionActions.commitOpenOrderWithProtection(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, LONG_STOP_LOSS), params
        );
        vm.stopPrank();
        uint256 parentBountyAssets = _executionBountyReserve(parentOrderId);

        bytes[] memory executionData = _mockPythUpdateData(MARK_PRICE);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(parentOrderId, executionData);

        PositionProtectionTypes.PositionProtectionView memory failed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(failed.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Failed),
            "terminal parent failure should fail attached protection"
        );
        assertEq(failed.triggerBountyAssets, 0, "failed attached protection should release trigger bounty");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "failure should clear active protection");
        assertEq(router.pendingOrderCounts(ALICE), 0, "failed parent should leave no order");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "failure should clear all reserves");
        assertEq(
            _freeSettlementAssets(ALICE),
            freeBefore - parentBountyAssets,
            "only the ordinary parent clearer bounty should remain spent"
        );
        (uint256 liveSize,,,,,,) = engine.positions(ALICE);
        assertEq(liveSize, 0, "slippage-failed parent must not create a position");
    }

    function test_AttachedOpen_RiskOffRefundFailsProtectionAndReleasesAllReservesExactlyOnce() public {
        _startRecordingLogs();
        RiskOffRefundFixture memory fixture;
        fixture.freeBefore = _freeSettlementAssets(ALICE);
        fixture.settlementBefore = _settlementBalance(ALICE);
        fixture.cleanerSettlementBefore = _settlementBalance(CAROL);

        vm.startPrank(ALICE);
        (fixture.parentOrderId, fixture.protectionId) = protectionActions.commitOpenOrderWithProtection(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0),
            _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS)
        );
        vm.stopPrank();

        fixture.parentMarginAssets = _remainingCommittedMargin(fixture.parentOrderId);
        fixture.parentBountyAssets = _executionBountyReserve(fixture.parentOrderId);
        fixture.protectionBountiesAssets = _totalProtectionBountyAssets();

        {
            uint256 totalReservedAssets =
                fixture.parentMarginAssets + fixture.parentBountyAssets + fixture.protectionBountiesAssets;
            IOrderRouterAccounting.AccountReservationView memory stagedReservations =
                router.getAccountReservations(ALICE);

            assertEq(
                fixture.freeBefore - _freeSettlementAssets(ALICE),
                totalReservedAssets,
                "setup must lock every reserve exactly"
            );
            assertEq(_settlementBalance(ALICE), fixture.settlementBefore, "reservation must not debit gross settlement");
            assertEq(stagedReservations.committedMarginAssets, fixture.parentMarginAssets, "parent margin reserve");
            assertEq(
                stagedReservations.executionBountyAssets,
                fixture.parentBountyAssets + fixture.protectionBountiesAssets,
                "parent and protection bounty reserves"
            );
            assertEq(stagedReservations.pendingOrderCount, 1, "only the parent open should be queued");
        }
        assertEq(
            uint8(protectionViews.getPositionProtection(fixture.protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.PendingOpen),
            "protection must be pending on its parent"
        );

        routerAdmin.pause();
        assertTrue(routerAdmin.paused(), "risk-off must pause new risk");
        assertEq(routerAdmin.riskOffOrderCutoff(), fixture.parentOrderId, "cutoff must include the attached parent");

        vm.mockCallRevert(
            address(engine),
            abi.encodeCall(ICfdEngineCore.realizeCarryBeforeMarginChange, (ALICE)),
            bytes("risk-off must not checkpoint carry")
        );
        _startRecordingLogs();
        vm.prank(CAROL);
        router.clearRiskOffOrder(fixture.parentOrderId);
        {
            Vm.Log[] memory riskOffLogs = _takeRecordedLogs();
            vm.clearMockedCalls();
            _assertSingleRiskOffRefund(
                riskOffLogs,
                ALICE,
                fixture.parentMarginAssets,
                fixture.parentBountyAssets + fixture.protectionBountiesAssets
            );
        }

        assertEq(
            uint8(_orderRecord(fixture.parentOrderId).status),
            uint8(IOrderRouterAccounting.OrderStatus.Failed),
            "risk-off parent must fail"
        );
        assertEq(_orderRecord(fixture.parentOrderId).executionBountyAssets, 0, "parent must retain no unpaid bounty");
        assertFalse(_orderRecord(fixture.parentOrderId).inAccountQueue, "parent must leave the account queue");
        assertFalse(_orderRecord(fixture.parentOrderId).inMarginQueue, "parent must leave the margin queue");
        assertEq(_orderRecord(fixture.parentOrderId).nextGlobalOrderId, 0, "parent global next link");
        assertEq(_orderRecord(fixture.parentOrderId).prevGlobalOrderId, 0, "parent global previous link");
        assertEq(_orderRecord(fixture.parentOrderId).nextAccountOrderId, 0, "parent account next link");
        assertEq(_orderRecord(fixture.parentOrderId).prevAccountOrderId, 0, "parent account previous link");
        assertEq(_orderRecord(fixture.parentOrderId).nextMarginOrderId, 0, "parent margin next link");
        assertEq(_orderRecord(fixture.parentOrderId).prevMarginOrderId, 0, "parent margin previous link");
        assertEq(router.nextExecuteId(), 0, "global queue must be empty");
        assertEq(router.globalTailOrderId(), 0, "global tail must be empty");
        assertEq(router.accountHeadOrderId(ALICE), 0, "account queue must be empty");
        assertEq(router.marginHeadOrderId(ALICE), 0, "margin queue head must be empty");
        assertEq(router.marginTailOrderId(ALICE), 0, "margin queue tail must be empty");
        assertEq(router.pendingOrderCounts(ALICE), 0, "parent must no longer count as pending");

        {
            PositionProtectionTypes.PositionProtectionView memory failed =
                protectionViews.getPositionProtection(fixture.protectionId);
            assertEq(
                uint8(failed.status),
                uint8(PositionProtectionTypes.PositionProtectionStatus.Failed),
                "risk-off parent must fail its staged protection"
            );
            assertEq(failed.parentOrderId, fixture.parentOrderId, "terminal protection should retain its parent id");
            assertEq(failed.linkedOrderId, 0, "failed staged protection must never create a close");
            assertEq(failed.triggerBountyAssets, 0, "risk-off must refund the trigger bounty");
        }
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "risk-off must clear the active protection");

        {
            IMarginClearinghouse.OrderReservation memory releasedParent =
                clearinghouse.getOrderReservation(fixture.parentOrderId);
            assertEq(
                uint8(releasedParent.status),
                uint8(IMarginClearinghouse.ReservationStatus.Released),
                "parent margin reservation must be released"
            );
            assertEq(
                releasedParent.originalAmountAssets,
                fixture.parentMarginAssets,
                "parent original margin must be retained"
            );
            assertEq(releasedParent.remainingAmountAssets, 0, "parent margin must have no remainder");
        }
        {
            IOrderRouterAccounting.AccountReservationView memory clearedReservations =
                router.getAccountReservations(ALICE);
            assertEq(clearedReservations.committedMarginAssets, 0, "no parent margin may remain reserved");
            assertEq(clearedReservations.executionBountyAssets, 0, "no parent or protection bounty may remain reserved");
            assertEq(clearedReservations.pendingOrderCount, 0, "no parent order may remain live");
        }
        assertEq(_freeSettlementAssets(ALICE), fixture.freeBefore, "every reserve must return to free settlement");
        assertEq(_settlementBalance(ALICE), fixture.settlementBefore, "risk-off refund must preserve gross settlement");
        assertEq(
            _settlementBalance(CAROL), fixture.cleanerSettlementBefore, "permissionless cleaner must receive no bounty"
        );

        vm.prank(CAROL);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__OrderNotRiskOff.selector);
        router.clearRiskOffOrder(fixture.parentOrderId);

        assertEq(_freeSettlementAssets(ALICE), fixture.freeBefore, "retry must not double-release reserves");
        assertEq(_settlementBalance(CAROL), fixture.cleanerSettlementBefore, "retry must not credit the cleaner");
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            0,
            "retry must leave all bounty reserves cleared"
        );
        assertEq(
            clearinghouse.getOrderReservation(fixture.parentOrderId).remainingAmountAssets,
            0,
            "retry must release no margin"
        );
    }

    function test_AttachedOpen_RiskOffClearinghouseFailureRollsBackProtectionAndRouter() public {
        _startRecordingLogs();
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS);
        vm.startPrank(ALICE);
        (uint64 parentOrderId, uint64 protectionId) = protectionActions.commitOpenOrderWithProtection(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0), params
        );
        vm.stopPrank();
        routerAdmin.pause();

        bytes32 orderHashBefore = keccak256(abi.encode(_orderRecord(parentOrderId)));
        bytes32 reservationHashBefore = keccak256(abi.encode(clearinghouse.getOrderReservation(parentOrderId)));
        bytes32 accountReservationsHashBefore = keccak256(abi.encode(router.getAccountReservations(ALICE)));
        bytes32 protectionHashBefore = keccak256(abi.encode(protectionViews.getPositionProtection(protectionId)));
        uint64 activeProtectionIdBefore = protectionViews.activePositionProtectionId(ALICE);
        uint64 nextExecuteBefore = router.nextExecuteId();
        uint64 globalTailBefore = router.globalTailOrderId();
        uint64 accountHeadBefore = router.accountHeadOrderId(ALICE);
        uint256 freeSettlementBefore = _freeSettlementAssets(ALICE);

        vm.mockCallRevert(
            address(clearinghouse),
            abi.encodeWithSelector(IMarginClearinghouse.releaseInvalidatedOrderReserves.selector),
            bytes("forced clearinghouse failure")
        );
        vm.expectRevert(bytes("forced clearinghouse failure"));
        vm.prank(CAROL);
        router.clearRiskOffOrder(parentOrderId);
        vm.clearMockedCalls();

        assertEq(keccak256(abi.encode(_orderRecord(parentOrderId))), orderHashBefore, "order must roll back");
        assertEq(
            keccak256(abi.encode(clearinghouse.getOrderReservation(parentOrderId))),
            reservationHashBefore,
            "margin reservation must roll back"
        );
        assertEq(
            keccak256(abi.encode(router.getAccountReservations(ALICE))),
            accountReservationsHashBefore,
            "router reservation aggregates must roll back"
        );
        assertEq(
            keccak256(abi.encode(protectionViews.getPositionProtection(protectionId))),
            protectionHashBefore,
            "protection lifecycle and bounties must roll back"
        );
        assertEq(
            protectionViews.activePositionProtectionId(ALICE),
            activeProtectionIdBefore,
            "active protection must roll back"
        );
        assertEq(router.nextExecuteId(), nextExecuteBefore, "global head must roll back");
        assertEq(router.globalTailOrderId(), globalTailBefore, "global tail must roll back");
        assertEq(router.accountHeadOrderId(ALICE), accountHeadBefore, "account head must roll back");
        assertEq(_freeSettlementAssets(ALICE), freeSettlementBefore, "free settlement must roll back");
    }

    function test_AttachedOpen_ParentExpiryBatchFailsProtectionsAndRefundsTheirBounties() public {
        _startRecordingLogs();
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS);

        vm.startPrank(ALICE);
        (uint64 aliceParentId, uint64 aliceProtectionId) = protectionActions.commitOpenOrderWithProtection(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0), params
        );
        vm.stopPrank();
        vm.startPrank(BOB);
        (uint64 bobParentId, uint64 bobProtectionId) = protectionActions.commitOpenOrderWithProtection(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0), params
        );
        vm.stopPrank();
        assertEq(aliceParentId, 1, "Alice parent queue id");
        assertEq(bobParentId, 2, "Bob parent queue id");

        vm.warp(block.timestamp + router.maxExecutionWindowSeconds() + 1);
        bytes[] memory empty = new bytes[](0);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrderBatch(bobParentId, empty);

        _assertExpiredAttachedProtection(ALICE, aliceParentId, aliceProtectionId);
        _assertExpiredAttachedProtection(BOB, bobParentId, bobProtectionId);
        assertEq(router.nextExecuteId(), 0, "batch expiry should fully drain the parent queue");
    }

}
