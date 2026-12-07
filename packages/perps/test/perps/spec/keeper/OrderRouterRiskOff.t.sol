// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../../BasePerpTest.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";

import {ICfdEngineLens} from "@plether/perps/interfaces/ICfdEngineLens.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {IPerpsKeeper} from "@plether/perps/interfaces/IPerpsKeeper.sol";
import {IPositionProtectionActions} from "@plether/perps/interfaces/IPositionProtectionActions.sol";
import {ITerminalNavBookV2} from "@plether/perps/interfaces/ITerminalNavBookV2.sol";
import {PositionProtectionTypes} from "@plether/perps/interfaces/PositionProtectionTypes.sol";
import {OrderExecutionSettlement} from "@plether/perps/router/OrderExecutionSettlement.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Focused regressions for the Router's persistent emergency risk-off order semantics.
contract OrderRouterRiskOffTest is BasePerpTest {

    using stdStorage for StdStorage;

    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant KEEPER = address(0xE0EC);
    address internal constant RESTORED = address(0xC0FFEE);

    uint256 internal constant MARK_PRICE = 1e8;
    uint256 internal constant UNSAFE_LONG_PRICE = 1.98e8;
    uint256 internal constant SATURDAY_NOON = 1_710_021_600;

    bytes32 internal constant CARRY_REALIZED_TOPIC =
        keccak256("CarryRealized(address,uint256,uint256,uint256,uint256)");
    bytes32 internal constant CARRY_CHECKPOINTED_TOPIC = keccak256("CarryCheckpointed(address,uint256,uint256)");
    bytes32 internal constant BOUNTY_CREDITED_TOPIC = keccak256("BountyCredited(address,address,uint256)");
    bytes32 internal constant RESERVED_SETTLEMENT_TRANSFERRED_TOPIC =
        keccak256("ReservedSettlementTransferred(address,address,uint256)");
    bytes32 internal constant LIQUIDATION_BATCH_ITEM_TOPIC =
        keccak256("LiquidationBatchItem(uint256,address,uint8,uint256,bytes4)");

    event OrderFailed(uint64 indexed orderId, OrderExecutionSettlement.OrderFailReason reason);

    struct NoCheckpointSnapshot {
        bytes32 positionHash;
        bytes32 carryHash;
        bytes32 bookHash;
        bytes32 curveHash;
        bytes32 bucketsHash;
        uint256 settlementBalanceAssets;
        uint256 poolAssets;
        uint256 clearinghouseAssets;
        uint256 markPrice;
        uint64 markTime;
    }

    function setUp() public override {
        super.setUp();
        _fundTrader(ALICE, 300_000e6);
        _fundTrader(BOB, 300_000e6);
    }

    function test_TargetedNonHeadRefundAndInvalidTargets() public {
        _open(ALICE, CfdTypes.Side.LONG, 20_000e18, 5000e6, MARK_PRICE);

        uint64 headOpenId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        uint64 nonHeadOpenId = _commitOpen(BOB, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        uint64 closeId = _commitClose(ALICE, CfdTypes.Side.LONG, 20_000e18);
        uint256 nonHeadRefund = _remainingCommittedMargin(nonHeadOpenId) + _executionBountyReserve(nonHeadOpenId);
        uint256 bobFreeBefore = _freeSettlementAssets(BOB);
        uint256 keeperBefore = _settlementBalance(KEEPER);

        routerAdmin.pause();
        vm.prank(KEEPER);
        IPerpsKeeper(address(router)).clearRiskOffOrder(nonHeadOpenId);

        assertEq(router.nextExecuteId(), headOpenId, "targeted cleanup must not disturb the global head");
        assertEq(_freeSettlementAssets(BOB) - bobFreeBefore, nonHeadRefund, "trader receives the exact refund");
        assertEq(_settlementBalance(KEEPER), keeperBefore, "targeted cleaner receives no bounty");
        assertEq(uint256(_orderRecord(nonHeadOpenId).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(uint256(_orderRecord(closeId).status), uint256(IOrderRouterAccounting.OrderStatus.Pending));

        vm.expectRevert(IOrderRouterErrors.OrderRouter__OrderNotRiskOff.selector);
        router.clearRiskOffOrder(closeId);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__OrderNotRiskOff.selector);
        router.clearRiskOffOrder(nonHeadOpenId);

        routerAdmin.unpause();
        uint64 postCutoffOpenId = _commitOpen(BOB, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__OrderNotRiskOff.selector);
        router.clearRiskOffOrder(postCutoffOpenId);
    }

    function test_RiskOffPrecedesExpiryWithoutOracleOrKeeperBounty() public {
        uint64 orderId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        uint256 expectedRefund = _remainingCommittedMargin(orderId) + _executionBountyReserve(orderId);
        uint256 traderFreeBefore = _freeSettlementAssets(ALICE);
        uint256 keeperBefore = _settlementBalance(KEEPER);
        uint256 pythCallsBefore = baseMockPyth.updatePriceFeedsCallCount();

        routerAdmin.pause();
        vm.warp(SATURDAY_NOON);
        assertTrue(engine.isOracleFrozen(), "setup must overlap the FAD close-only window");

        vm.expectEmit(true, false, false, true, address(router));
        emit OrderFailed(orderId, OrderExecutionSettlement.OrderFailReason.RiskOff);
        vm.prank(KEEPER);
        router.executeOrder(orderId, new bytes[](0));

        assertEq(baseMockPyth.updatePriceFeedsCallCount(), pythCallsBefore, "risk-off cleanup must precede oracle work");
        assertEq(_settlementBalance(KEEPER), keeperBefore, "expiry bounty policy must not override risk-off refund");
        assertEq(_freeSettlementAssets(ALICE) - traderFreeBefore, expectedRefund, "margin and bounty return to trader");
        assertEq(uint256(_orderRecord(orderId).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
    }

    function test_RiskOffRefundReleasesProtectedTopUpAndPreservesAccruedCarry() public {
        _open(ALICE, CfdTypes.Side.LONG, 20_000e18, 5000e6, MARK_PRICE);
        uint64 orderId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        uint256 topUp = 1500e6;
        vm.prank(ALICE);
        engine.addMargin(ALICE, topUp);
        (uint256 pledged, uint256 released) = clearinghouse.protectedTopUps(ALICE);
        assertEq(pledged, topUp);
        assertEq(released, 0);

        routerAdmin.pause();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 accruedCarry = _expectedIndexedCarryAssets(ALICE);
        assertGt(accruedCarry, 0);
        uint256 eligiblePledgeBefore = clearinghouse.eligiblePositionMarginAssets(ALICE);
        uint256 expectedRefund = _remainingCommittedMargin(orderId) + _executionBountyReserve(orderId);
        uint256 freeBefore = _freeSettlementAssets(ALICE);
        uint256 keeperBefore = _settlementBalance(KEEPER);
        uint256 pythCallsBefore = baseMockPyth.updatePriceFeedsCallCount();
        NoCheckpointSnapshot memory beforeRefund = _noCheckpointSnapshot(ALICE);

        vm.prank(KEEPER);
        router.clearRiskOffOrder(orderId);

        assertEq(
            uint8(router.lifecycleBook().terminalOutcome(orderId).reason), uint8(OrderV3Types.TerminalReason.RiskOff)
        );
        assertEq(router.pendingOrderCounts(ALICE), 0);
        (pledged, released) = clearinghouse.protectedTopUps(ALICE);
        assertEq(pledged + released, 0);
        assertEq(_positionHash(ALICE), beforeRefund.positionHash);
        assertEq(clearinghouse.eligiblePositionMarginAssets(ALICE), eligiblePledgeBefore + topUp);
        assertEq(_freeSettlementAssets(ALICE), freeBefore + expectedRefund);
        assertEq(_settlementBalance(ALICE), beforeRefund.settlementBalanceAssets);
        assertEq(_settlementBalance(KEEPER), keeperBefore);
        assertEq(settlementToken.balanceOf(address(pool)), beforeRefund.poolAssets);
        assertEq(settlementToken.balanceOf(address(clearinghouse)), beforeRefund.clearinghouseAssets);
        assertEq(baseMockPyth.updatePriceFeedsCallCount(), pythCallsBefore);
        assertEq(_carryHash(ALICE), beforeRefund.carryHash);
        assertEq(_expectedIndexedCarryAssets(ALICE), accruedCarry);
    }

    function test_Exactly64Of65RiskOffHeadsRefundThenResume() public {
        uint64[] memory orderIds = new uint64[](65);
        for (uint256 i; i < orderIds.length; ++i) {
            address account = address(uint160(0x10000 + i));
            _fundTrader(account, 2000e6);
            orderIds[i] = _commitOpen(account, CfdTypes.Side.LONG, 10_000e18, 1000e6);
        }
        routerAdmin.pause();
        uint256 pythCallsBefore = baseMockPyth.updatePriceFeedsCallCount();

        vm.prank(KEEPER);
        OrderV3Types.BatchResult memory firstResult = router.executeOrderBatch(orderIds[64], new bytes[](0));

        assertEq(
            uint256(firstResult.stopReason),
            uint256(OrderV3Types.PendingReason.CleanupLimit),
            "the first call must expose the cleanup work cap"
        );

        for (uint256 i; i < 64; ++i) {
            assertEq(
                uint256(_orderRecord(orderIds[i]).status),
                uint256(IOrderRouterAccounting.OrderStatus.Failed),
                "the first call must refund each of the first 64 heads"
            );
        }
        assertEq(
            uint256(_orderRecord(orderIds[64]).status),
            uint256(IOrderRouterAccounting.OrderStatus.Pending),
            "the 65th order must remain resumable"
        );
        assertEq(router.nextExecuteId(), orderIds[64], "cursor must stop exactly at the first unrefunded head");
        assertEq(baseMockPyth.updatePriceFeedsCallCount(), pythCallsBefore, "neither refund pass needs Pyth");

        vm.prank(KEEPER);
        router.executeOrderBatch(orderIds[64], new bytes[](0));
        assertEq(uint256(_orderRecord(orderIds[64]).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(router.nextExecuteId(), 0, "the second call must finish the queue");
        assertEq(baseMockPyth.updatePriceFeedsCallCount(), pythCallsBefore, "resume also remains oracle-independent");
    }

    function test_OldInvalidationSurvivesUnpauseAndNewOpenExecutes() public {
        uint64 oldOrderId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        routerAdmin.pause();
        uint64 cutoff = routerAdmin.riskOffOrderCutoff();
        routerAdmin.unpause();
        uint64 newOrderId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);

        vm.prank(KEEPER);
        router.executeOrder(oldOrderId, new bytes[](0));
        assertEq(uint256(_orderRecord(oldOrderId).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(_positionSize(ALICE), 0, "historically invalidated open must never reach the Engine");

        bytes[] memory newOrderUpdate = _mockPythUpdateData();
        vm.prank(KEEPER);
        router.executeOrder(newOrderId, newOrderUpdate);
        assertEq(uint256(_orderRecord(newOrderId).status), uint256(IOrderRouterAccounting.OrderStatus.Executed));
        assertEq(_positionSize(ALICE), 10_000e18, "post-cutoff open remains executable");
        assertEq(routerAdmin.riskOffOrderCutoff(), cutoff, "healthy execution must not rewrite incident history");
    }

    function test_OpenCloseOpenProjectionIgnoresBothInvalidatedOpens() public {
        _open(ALICE, CfdTypes.Side.LONG, 20_000e18, 5000e6, MARK_PRICE);
        uint64 firstOpenId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        uint64 closeId = _commitClose(ALICE, CfdTypes.Side.LONG, 20_000e18);
        uint64 secondOpenId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        uint256 closeBounty = _executionBountyReserve(closeId);
        uint256 keeperBefore = _settlementBalance(KEEPER);
        routerAdmin.pause();

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__NoQueuedPosition.selector);
        router.commitOrder(CfdTypes.Side.LONG, 100e18, 0, 0, true);

        bytes[] memory closeUpdate = _mockPythUpdateData();
        vm.prank(KEEPER);
        router.executeOrderBatch(secondOpenId, closeUpdate);

        assertEq(uint256(_orderRecord(firstOpenId).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(uint256(_orderRecord(closeId).status), uint256(IOrderRouterAccounting.OrderStatus.Executed));
        assertEq(uint256(_orderRecord(secondOpenId).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(_positionSize(ALICE), 0, "the valid close must execute through invalid opens");
        assertEq(_settlementBalance(KEEPER) - keeperBefore, closeBounty, "only the live close bounty is paid");
    }

    function test_LivePositionRefundHasNoCheckpointOrNavSideEffects() public {
        _open(ALICE, CfdTypes.Side.LONG, 100_000e18, 5000e6, MARK_PRICE);
        uint64 orderId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        routerAdmin.pause();
        vm.warp(block.timestamp + 30 days);

        IOrderRouterAccounting.AccountReservationView memory reservationBefore = router.getAccountReservations(ALICE);
        IMarginClearinghouse.PnlIsolationBuckets memory bucketsBefore = clearinghouse.getPnlIsolationBuckets(ALICE);
        NoCheckpointSnapshot memory beforeState = _noCheckpointSnapshot(ALICE);
        uint256 keeperBefore = _settlementBalance(KEEPER);

        vm.recordLogs();
        vm.prank(KEEPER);
        router.clearRiskOffOrder(orderId);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        NoCheckpointSnapshot memory afterState = _noCheckpointSnapshot(ALICE);
        IMarginClearinghouse.PnlIsolationBuckets memory bucketsAfter = clearinghouse.getPnlIsolationBuckets(ALICE);
        uint256 released = reservationBefore.committedMarginAssets + reservationBefore.executionBountyAssets;

        assertEq(afterState.positionHash, beforeState.positionHash, "position state must not mutate");
        assertEq(afterState.carryHash, beforeState.carryHash, "carry state must not checkpoint");
        assertEq(afterState.bookHash, beforeState.bookHash, "Terminal NAV aggregate must not mutate");
        assertEq(afterState.curveHash, beforeState.curveHash, "account curve must not resynchronize");
        assertEq(afterState.markPrice, beforeState.markPrice, "cached mark price must not mutate");
        assertEq(afterState.markTime, beforeState.markTime, "cached mark time must not mutate");
        assertEq(afterState.settlementBalanceAssets, beforeState.settlementBalanceAssets, "gross settlement unchanged");
        assertEq(afterState.poolAssets, beforeState.poolAssets, "pool custody unchanged");
        assertEq(afterState.clearinghouseAssets, beforeState.clearinghouseAssets, "clearinghouse custody unchanged");
        assertEq(_settlementBalance(KEEPER), keeperBefore, "cleaner receives no settlement");

        assertEq(bucketsAfter.settlementBalanceAssets, bucketsBefore.settlementBalanceAssets);
        assertEq(bucketsAfter.pnlPledgeAssets, bucketsBefore.pnlPledgeAssets);
        assertEq(bucketsAfter.liquidationReserveAssets, bucketsBefore.liquidationReserveAssets);
        assertEq(
            bucketsBefore.orderMarginAssets - bucketsAfter.orderMarginAssets, reservationBefore.committedMarginAssets
        );
        assertEq(
            bucketsBefore.actionReserveAssets - bucketsAfter.actionReserveAssets,
            reservationBefore.executionBountyAssets
        );
        assertEq(bucketsAfter.vpiRebateReserveAssets, bucketsBefore.vpiRebateReserveAssets);
        assertEq(bucketsBefore.totalLockedAssets - bucketsAfter.totalLockedAssets, released);
        assertEq(bucketsAfter.freeSettlementAssets - bucketsBefore.freeSettlementAssets, released);
        _assertNoCheckpointLogs(logs);

        uint64 deferredCarryTimestamp = _lastCarryTimestamp(ALICE);
        _fundTrader(ALICE, 1);
        assertGt(
            _lastCarryTimestamp(ALICE),
            deferredCarryTimestamp,
            "a later ordinary settlement mutation must checkpoint the carry deferred by risk-off refund"
        );
    }

    function test_ForcedClearinghouseFailureRollsBackAllRouterEffects() public {
        uint64 orderId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        routerAdmin.pause();

        bytes32 orderHashBefore = keccak256(abi.encode(_orderRecord(orderId)));
        bytes32 reservationHashBefore = keccak256(abi.encode(clearinghouse.getOrderReservation(orderId)));
        bytes32 accountReservationHashBefore = keccak256(abi.encode(router.getAccountReservations(ALICE)));
        uint64 nextExecuteBefore = router.nextExecuteId();
        uint64 globalTailBefore = router.globalTailOrderId();
        uint64 accountHeadBefore = router.accountHeadOrderId(ALICE);

        vm.mockCallRevert(
            address(clearinghouse),
            abi.encodeWithSelector(IMarginClearinghouse.releaseInvalidatedOrderReserves.selector),
            bytes("forced clearinghouse failure")
        );
        vm.expectRevert(bytes("forced clearinghouse failure"));
        router.clearRiskOffOrder(orderId);
        vm.clearMockedCalls();

        assertEq(keccak256(abi.encode(_orderRecord(orderId))), orderHashBefore, "order record must roll back");
        assertEq(
            keccak256(abi.encode(clearinghouse.getOrderReservation(orderId))),
            reservationHashBefore,
            "canonical margin reservation must remain active"
        );
        assertEq(
            keccak256(abi.encode(router.getAccountReservations(ALICE))),
            accountReservationHashBefore,
            "account aggregates must roll back"
        );
        assertEq(router.nextExecuteId(), nextExecuteBefore, "global head must roll back");
        assertEq(router.globalTailOrderId(), globalTailBefore, "global tail must roll back");
        assertEq(router.accountHeadOrderId(ALICE), accountHeadBefore, "account links must roll back");
    }

    function test_CleanupFirstAndEmbeddedSingleLiquidationAreEconomicallyEquivalent() public {
        _open(ALICE, CfdTypes.Side.LONG, 100_000e18, 2000e6, MARK_PRICE);
        uint64 invalidOpenId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        uint64 liveCloseId = _commitClose(ALICE, CfdTypes.Side.LONG, 10_000e18);
        routerAdmin.pause();
        assertTrue(engineLens.isLiquidatableAt(ALICE, UNSAFE_LONG_PRICE, pool.totalAssets()));
        uint256 branch = vm.snapshotState();

        vm.prank(KEEPER);
        router.clearRiskOffOrder(invalidOpenId);
        bytes[] memory cleanupFirstUpdate = _mockPythUpdateData(UNSAFE_LONG_PRICE);
        vm.prank(KEEPER);
        router.executeLiquidation(ALICE, cleanupFirstUpdate);
        bytes32 cleanupFirst = _liquidationOutcomeHash(ALICE, invalidOpenId, liveCloseId);

        vm.revertToState(branch);
        bytes[] memory embeddedUpdate = _mockPythUpdateData(UNSAFE_LONG_PRICE);
        vm.prank(KEEPER);
        router.executeLiquidation(ALICE, embeddedUpdate);
        bytes32 embedded = _liquidationOutcomeHash(ALICE, invalidOpenId, liveCloseId);

        assertEq(embedded, cleanupFirst, "embedded refund must match explicit cleanup then liquidation");
        assertEq(_positionSize(ALICE), 0, "unsafe position must liquidate");
    }

    function test_RouterPreviewRefundsOnlyCutoffOpensAndMatchesPostCleanupEconomics() public {
        _open(ALICE, CfdTypes.Side.LONG, 100_000e18, 2000e6, MARK_PRICE);
        uint64 invalidOpenId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        _commitClose(ALICE, CfdTypes.Side.LONG, 10_000e18);
        routerAdmin.pause();
        routerAdmin.unpause();
        uint64 laterOpenId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 3000e6);
        bytes32 bucketsBefore = _bucketsHash(ALICE);
        uint256 pendingBefore = router.pendingOrderCounts(ALICE);
        (IOrderRouterAccounting.PendingOrderView memory pending,) = router.getPendingOrderView(invalidOpenId);
        ICfdEngineLens.RouterLiquidationPreview memory preview =
            engineLens.previewRouterLiquidation(ALICE, UNSAFE_LONG_PRICE);
        assertTrue(preview.liquidation.liquidatable, "Price loss must still require liquidation after refunds");
        assertEq(preview.riskOffCutoff, routerAdmin.riskOffOrderCutoff());
        assertLt(preview.riskOffCutoff, laterOpenId);
        assertEq(preview.refundedOrderCount, 1, "Close and post-cutoff open must not be refunded");
        assertEq(preview.releasedCommittedMarginAssets, 2000e6);
        assertEq(preview.releasedBountyAssets, pending.executionBountyAssets);
        assertEq(_bucketsHash(ALICE), bucketsBefore, "Preview must not unlock live custody");
        assertEq(router.pendingOrderCounts(ALICE), pendingBefore, "Preview must not mutate the queue");
        router.clearRiskOffOrder(invalidOpenId);
        assertEq(
            keccak256(abi.encode(preview.liquidation)),
            keccak256(abi.encode(engineLens.previewLiquidation(ALICE, UNSAFE_LONG_PRICE))),
            "All liquidation fields must match actual cleanup followed by canonical planning"
        );
        uint256 keeperBefore = clearinghouse.balanceAssets(KEEPER);
        bytes[] memory update = _mockPythUpdateData(UNSAFE_LONG_PRICE);
        vm.prank(KEEPER);
        router.executeLiquidation(ALICE, update);
        assertEq(_positionSize(ALICE), 0);
        assertEq(clearinghouse.balanceAssets(KEEPER) - keeperBefore, preview.liquidation.keeperBountyAssets);
        assertEq(clearinghouse.balanceAssets(ALICE), preview.liquidation.settlementRetainedAssets);
        assertEq(engine.traderClaimBalanceAssets(ALICE), preview.liquidation.traderClaimBalanceAssets);
    }

    function test_RouterPreviewMatchesCleanupOfBothProtectedBalances() public {
        _open(ALICE, CfdTypes.Side.LONG, 100_000e18, 2000e6, MARK_PRICE);
        uint64 closeId = _commitClose(ALICE, CfdTypes.Side.LONG, 100_000e18);
        uint64 reopenId = _commitOpen(ALICE, CfdTypes.Side.LONG, 50_000e18, 2000e6);
        uint64 openId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        vm.prank(ALICE);
        engine.addMargin(ALICE, 6000e6);
        bytes[] memory markUpdate = _mockPythUpdateData(MARK_PRICE);
        vm.prank(KEEPER);
        router.executeOrder(closeId, markUpdate);
        vm.prank(KEEPER);
        router.executeOrder(reopenId, markUpdate);
        vm.prank(ALICE);
        engine.addMargin(ALICE, 6000e6);
        assertEq(_positionSize(ALICE), 50_000e18);

        (uint256 pledged, uint256 released) = clearinghouse.protectedTopUps(ALICE);
        assertGt(pledged, 0);
        assertGt(released, 0);
        routerAdmin.pause();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        ICfdEngineLens.RouterLiquidationPreview memory preview =
            engineLens.previewRouterLiquidation(ALICE, UNSAFE_LONG_PRICE);
        assertEq(preview.refundedOrderCount, 1);
        assertTrue(preview.liquidation.liquidatable);

        router.clearRiskOffOrder(openId);
        (pledged, released) = clearinghouse.protectedTopUps(ALICE);
        assertEq(pledged + released, 0);
        assertEq(
            keccak256(abi.encode(preview.liquidation)),
            keccak256(abi.encode(engineLens.previewLiquidation(ALICE, UNSAFE_LONG_PRICE)))
        );
    }

    function test_RouterPreviewIncludesPendingProtectionRefundInSyntheticPositionState() public {
        router.updateMarkPrice(_mockPythUpdateData(MARK_PRICE));
        OrderV3Types.OrderRequest memory request;
        request.clientOrderId = bytes32(uint256(1));
        request.bounds = OrderV3Types.ExecutionBounds({
            submitBy: uint64(block.timestamp + router.maxExecutionWindowSeconds()),
            executionWindowSeconds: uint32(router.maxExecutionWindowSeconds()),
            allowedExecutionModes: 1 | 2 | 4,
            expectedConfigHash: router.lifecycleBook().currentExecutionConfigHash(),
            maxExecutionBountyAssets: type(uint256).max,
            maxExecutionNotionalAssets: type(uint256).max,
            maxGrossAccountDebitAssets: type(uint256).max,
            maxActionChargeAssets: type(uint256).max,
            maxExplicitFeesAssets: type(uint256).max,
            maxPostPositionSize: type(uint256).max,
            minPostSettlementBalanceAssets: 0,
            minPostPositionEquityAssets: 0,
            maxPostLeverageBps: type(uint32).max
        });
        request.side = CfdTypes.Side.LONG;
        request.sizeDelta = 10_000e18;
        request.marginDelta = 2000e6;
        request.targetPrice = 1;
        PositionProtectionTypes.PositionProtectionParams memory params;
        params.takeProfitTriggerPrice = 90_000_000;
        params.stopLossTriggerPrice = 110_000_000;
        params.closeLimits = PositionProtectionTypes.CloseFinancialLimits({
            maxExecutionNotionalAssets: type(uint256).max,
            maxGrossAccountDebitAssets: type(uint256).max,
            maxActionChargeAssets: type(uint256).max,
            maxExplicitFeesAssets: type(uint256).max
        });
        IPositionProtectionActions protectionActions =
            IPositionProtectionActions(address(router.positionProtectionBook()));
        vm.prank(ALICE);
        (uint64 orderId, uint64 protectionId) = protectionActions.commitOpenOrderWithProtection(request, params);
        uint256 protectionBounty =
            clearinghouse.getBountyReservation(IMarginClearinghouse.BountyKind.ProtectionTrigger, protectionId)
        .amountAssets;
        assertGt(protectionBounty, 0, "Fixture must exercise the protection refund");
        uint256 orderBounty = _executionBountyReserve(orderId);
        // Public protected-open commitment requires a flat account. Direct Engine setup intentionally isolates
        // the preview's pending-protection branch without claiming this interleaving is publicly reachable.
        _open(ALICE, CfdTypes.Side.LONG, 100_000e18, 2000e6, MARK_PRICE);
        routerAdmin.pause();
        ICfdEngineLens.RouterLiquidationPreview memory preview =
            engineLens.previewRouterLiquidation(ALICE, UNSAFE_LONG_PRICE);
        assertEq(preview.refundedOrderCount, 1);
        assertEq(preview.releasedBountyAssets, orderBounty + protectionBounty);
        uint256 freeBefore = _freeSettlementAssets(ALICE);
        router.clearRiskOffOrder(orderId);
        assertEq(_freeSettlementAssets(ALICE) - freeBefore, 2000e6 + preview.releasedBountyAssets);
        assertEq(
            keccak256(abi.encode(preview.liquidation)),
            keccak256(abi.encode(engineLens.previewLiquidation(ALICE, UNSAFE_LONG_PRICE)))
        );
    }

    function test_RouterPreviewWithoutRiskOffMatchesKernelAndEmptyPositionIsInactive() public {
        _open(ALICE, CfdTypes.Side.LONG, 100_000e18, 2000e6, MARK_PRICE);
        _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        ICfdEngineLens.RouterLiquidationPreview memory preview =
            engineLens.previewRouterLiquidation(ALICE, UNSAFE_LONG_PRICE);
        assertEq(preview.refundedOrderCount, 0);
        assertEq(preview.releasedBountyAssets, 0);
        assertEq(
            keccak256(abi.encode(preview.liquidation)),
            keccak256(abi.encode(engineLens.previewLiquidation(ALICE, UNSAFE_LONG_PRICE)))
        );
        preview = engineLens.previewRouterLiquidation(RESTORED, 3e8);
        assertFalse(preview.liquidation.liquidatable);
        assertEq(preview.liquidation.oraclePrice, 2e8);
        assertEq(preview.refundedOrderCount, 0);
    }

    function _seedCarryDelinquencyWithPriceClaim() private {
        // Margin is exhausted by carry both before and after refund. A prior same-account price claim keeps price
        // health solvent once the refunded free settlement covers the residual carry obligation.
        bytes32 oldHash = terminalNavBook.curveHashOf(RESTORED);
        stdstore.target(address(engine)).sig("traderClaimBalanceAssets(address)").with_key(RESTORED)
            .checked_write(1000e6);
        stdstore.target(address(engine)).sig("totalTraderClaimBalanceAssets()").checked_write(1000e6);
        stdstore.target(address(engine)).sig("unsettledCarryAssets(address)").with_key(RESTORED)
            .checked_write(clearinghouse.pnlPledgeAssets(RESTORED) + 20e6);
        vm.prank(address(engine));
        terminalNavBook.syncFromEngine(RESTORED, oldHash);
    }

    function test_EmbeddedRefundCanRestoreSolvencyWithoutRollingBackRefund() public {
        _fundTrader(RESTORED, 300e6);
        _open(RESTORED, CfdTypes.Side.LONG, 10_000e18, 250e6, MARK_PRICE);
        uint64 invalidOpenId = _commitOpen(RESTORED, CfdTypes.Side.LONG, 100e18, 49e6);
        routerAdmin.pause();
        // $10,000 maximum profit at 5% annually accrues $1.369863 in one day.
        // Together with the seeded $20 shortfall, this is covered by the $49 margin refund.
        vm.warp(block.timestamp + 1 days);
        assertEq(_expectedIndexedCarryAssets(RESTORED), 1_369_863);
        _seedCarryDelinquencyWithPriceClaim();

        assertTrue(
            engineLens.isLiquidatableAt(RESTORED, MARK_PRICE, pool.totalAssets()),
            "locked order funds must leave accrued carry delinquent before refund"
        );
        ICfdEngineLens.RouterLiquidationPreview memory routerPreview =
            engineLens.previewRouterLiquidation(RESTORED, MARK_PRICE);
        assertFalse(routerPreview.liquidation.liquidatable, "Router preview must include carry-covering refunds");
        assertEq(routerPreview.refundedOrderCount, 1);
        assertEq(routerPreview.releasedCommittedMarginAssets, 49e6);
        uint256 branch = vm.snapshotState();

        router.clearRiskOffOrder(invalidOpenId);
        assertEq(
            keccak256(abi.encode(routerPreview.liquidation)),
            keccak256(abi.encode(engineLens.previewLiquidation(RESTORED, MARK_PRICE))),
            "Router-aware preview must match the kernel after actual refunds"
        );
        assertFalse(
            engineLens.isLiquidatableAt(RESTORED, MARK_PRICE, pool.totalAssets()),
            "risk-off refund must make enough settlement reachable for carry"
        );
        bytes32 cleanupBuckets = _bucketsHash(RESTORED);
        bytes32 cleanupOrder = keccak256(abi.encode(_orderRecord(invalidOpenId)));

        vm.revertToState(branch);
        bytes[] memory restoredUpdate = _freshPythUpdateData(MARK_PRICE);
        vm.prank(KEEPER);
        router.executeLiquidation(RESTORED, restoredUpdate);

        assertGt(_positionSize(RESTORED), 0, "restored-solvency account must not liquidate");
        assertEq(uint256(_orderRecord(invalidOpenId).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(_bucketsHash(RESTORED), cleanupBuckets, "embedded path must preserve the exact explicit refund");
        assertEq(
            keccak256(abi.encode(_orderRecord(invalidOpenId))),
            cleanupOrder,
            "embedded refund must retain the same terminal order record"
        );
    }

    function test_BatchLiquidationAppliesRiskOffRefundBeforeLiquidating() public {
        _open(ALICE, CfdTypes.Side.LONG, 100_000e18, 2000e6, MARK_PRICE);
        uint64 invalidOpenId = _commitOpen(ALICE, CfdTypes.Side.LONG, 10_000e18, 2000e6);
        routerAdmin.pause();
        uint256 keeperBefore = _settlementBalance(KEEPER);
        address[] memory accounts = new address[](1);
        accounts[0] = ALICE;

        bytes[] memory liquidationUpdate = _mockPythUpdateData(UNSAFE_LONG_PRICE);
        vm.prank(KEEPER);
        uint256 nextIndex = router.executeLiquidationBatch(accounts, liquidationUpdate);

        assertEq(nextIndex, 1, "batch must attempt the account");
        assertEq(_positionSize(ALICE), 0, "unsafe account must liquidate through the sidecar path");
        assertEq(uint256(_orderRecord(invalidOpenId).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(
            uint256(clearinghouse.getOrderReservation(invalidOpenId).status),
            uint256(IMarginClearinghouse.ReservationStatus.Released),
            "invalidated order margin must use the refund path"
        );
        assertGe(_settlementBalance(KEEPER), keeperBefore, "batch must never debit the original caller");
    }

    function test_BatchRefundRestoresSolvencyAndEmitsCanonicalSkip() public {
        _fundTrader(RESTORED, 300e6);
        _open(RESTORED, CfdTypes.Side.LONG, 10_000e18, 250e6, MARK_PRICE);
        uint64 invalidOpenId = _commitOpen(RESTORED, CfdTypes.Side.LONG, 100e18, 49e6);
        routerAdmin.pause();
        // $10,000 maximum profit at 5% annually accrues $1.369863 in one day.
        // Together with the seeded $20 shortfall, this is covered by the $49 margin refund.
        vm.warp(block.timestamp + 1 days);
        assertEq(_expectedIndexedCarryAssets(RESTORED), 1_369_863);
        _seedCarryDelinquencyWithPriceClaim();

        assertTrue(
            engineLens.isLiquidatableAt(RESTORED, MARK_PRICE, pool.totalAssets()),
            "setup must be liquidatable only while the carry-covering order funds remain locked"
        );
        assertFalse(
            engineLens.previewRouterLiquidation(RESTORED, MARK_PRICE).liquidation.liquidatable,
            "Router-aware preview must predict the batch refund-and-skip result"
        );
        IOrderRouterAccounting.AccountReservationView memory reservationBefore = router.getAccountReservations(RESTORED);
        uint256 freeBefore = _freeSettlementAssets(RESTORED);
        uint256 keeperBefore = _settlementBalance(KEEPER);
        uint256 treasuryBefore = _settlementBalance(engine.protocolTreasury());
        address[] memory accounts = new address[](1);
        accounts[0] = RESTORED;
        bytes[] memory updateData = _freshPythUpdateData(MARK_PRICE);

        vm.recordLogs();
        vm.prank(KEEPER);
        uint256 nextIndex = router.executeLiquidationBatch(accounts, updateData);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(nextIndex, 1, "solvency-restored item must advance the batch cursor");
        assertGt(_positionSize(RESTORED), 0, "refund-restored position must remain open");
        assertEq(uint256(_orderRecord(invalidOpenId).status), uint256(IOrderRouterAccounting.OrderStatus.Failed));
        assertEq(
            uint256(clearinghouse.getOrderReservation(invalidOpenId).status),
            uint256(IMarginClearinghouse.ReservationStatus.Released),
            "embedded refund must remain committed under delegatecall"
        );
        assertEq(
            _freeSettlementAssets(RESTORED) - freeBefore,
            reservationBefore.committedMarginAssets + reservationBefore.executionBountyAssets,
            "batch skip must preserve the complete risk-off refund"
        );
        assertEq(_settlementBalance(KEEPER), keeperBefore, "solvent skip pays no liquidation bounty");
        assertEq(
            _settlementBalance(engine.protocolTreasury()), treasuryBefore, "solvent skip forfeits no remaining value"
        );
        assertFalse(
            engineLens.isLiquidatableAt(RESTORED, MARK_PRICE, pool.totalAssets()),
            "post-refund account must remain canonically nonliquidatable"
        );
        _assertRestoredSolvencyBatchEvent(logs, RESTORED);
    }

    function _commitOpen(
        address account,
        CfdTypes.Side side,
        uint256 size,
        uint256 margin
    ) internal returns (uint64 orderId) {
        orderId = router.nextCommitId();
        vm.prank(account);
        router.commitOrder(side, size, margin, MARK_PRICE, false);
    }

    function _freshPythUpdateData(
        uint256 price
    ) internal returns (bytes[] memory updateData) {
        vm.roll(block.number + 1);
        baseMockPyth.setAllPrices(_basePythFeedIds(), int64(uint64(price)), int32(-8), block.timestamp);
        updateData = new bytes[](1);
        updateData[0] = abi.encode(price);
    }

    function _commitClose(
        address account,
        CfdTypes.Side side,
        uint256 size
    ) internal returns (uint64 orderId) {
        orderId = router.nextCommitId();
        vm.prank(account);
        router.commitOrder(side, size, 0, 0, true);
    }

    function _positionSize(
        address account
    ) internal view returns (uint256 size) {
        (size,,,,,,) = engine.positions(account);
    }

    function _positionHash(
        address account
    ) internal view returns (bytes32) {
        bytes32 coreHash;
        {
            (
                uint256 size,
                uint256 margin,
                uint256 entryPrice,
                uint256 maxProfitAssets,
                CfdTypes.Side side,
                uint64 lastUpdateTime,
                int256 vpiAccrued
            ) = engine.positions(account);
            coreHash =
                keccak256(abi.encode(size, margin, entryPrice, maxProfitAssets, side, lastUpdateTime, vpiAccrued));
        }
        return keccak256(abi.encode(coreHash, engine.positionEntryCostAssetAtoms(account)));
    }

    function _carryHash(
        address account
    ) internal view returns (bytes32) {
        (uint256 maxProfitAssets, uint256 carryIndex, uint64 carryTimestamp) = engine.positionCarryState(account);
        return keccak256(
            abi.encode(
                maxProfitAssets,
                carryIndex,
                carryTimestamp,
                engine.unsettledCarryAssets(account),
                engine.carryIndex(),
                engine.carryTimestamp()
            )
        );
    }

    function _bookHash() internal view returns (bytes32) {
        ITerminalNavBookV2.BookState memory state = terminalNavBook.bookState();
        return keccak256(abi.encode(state));
    }

    function _bucketsHash(
        address account
    ) internal view returns (bytes32) {
        return keccak256(abi.encode(clearinghouse.getPnlIsolationBuckets(account)));
    }

    function _noCheckpointSnapshot(
        address account
    ) internal view returns (NoCheckpointSnapshot memory state) {
        state.positionHash = _positionHash(account);
        state.carryHash = _carryHash(account);
        state.bookHash = _bookHash();
        state.curveHash = terminalNavBook.curveHashOf(account);
        state.bucketsHash = _bucketsHash(account);
        state.settlementBalanceAssets = clearinghouse.balanceAssets(account);
        state.poolAssets = settlementToken.balanceOf(address(pool));
        state.clearinghouseAssets = settlementToken.balanceOf(address(clearinghouse));
        state.markPrice = engine.lastMarkPrice();
        state.markTime = engine.lastMarkTime();
    }

    function _assertNoCheckpointLogs(
        Vm.Log[] memory logs
    ) internal pure {
        for (uint256 i; i < logs.length; ++i) {
            bytes32 topic = logs[i].topics[0];
            assertTrue(topic != CARRY_REALIZED_TOPIC, "refund must not collect carry");
            assertTrue(topic != CARRY_CHECKPOINTED_TOPIC, "refund must not checkpoint carry");
            assertTrue(topic != BOUNTY_CREDITED_TOPIC, "refund must not route through Engine bounty credit");
            assertTrue(
                topic != RESERVED_SETTLEMENT_TRANSFERRED_TOPIC, "refund must not transfer settlement to an executor"
            );
        }
    }

    function _liquidationOutcomeHash(
        address account,
        uint64 invalidOpenId,
        uint64 liveCloseId
    ) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                _positionHash(account),
                _bucketsHash(account),
                _bookHash(),
                terminalNavBook.curveHashOf(account),
                _orderRecord(invalidOpenId),
                _orderRecord(liveCloseId),
                router.getAccountReservations(account),
                router.accountHeadOrderId(account),
                router.pendingOrderCounts(account),
                clearinghouse.balanceAssets(KEEPER),
                clearinghouse.balanceAssets(engine.protocolTreasury()),
                settlementToken.balanceOf(address(pool))
            )
        );
    }

    function _assertRestoredSolvencyBatchEvent(
        Vm.Log[] memory logs,
        address account
    ) internal {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter != address(router) || logs[i].topics.length != 3
                    || logs[i].topics[0] != LIQUIDATION_BATCH_ITEM_TOPIC
            ) {
                continue;
            }
            uint256 index = uint256(logs[i].topics[1]);
            address eventAccount = address(uint160(uint256(logs[i].topics[2])));
            (IOrderRouterErrors.LiquidationBatchResult result, uint256 keeperBountyAssets, bytes4 errorSelector) =
                abi.decode(logs[i].data, (IOrderRouterErrors.LiquidationBatchResult, uint256, bytes4));
            if (index == 0 && eventAccount == account) {
                assertEq(
                    uint256(result),
                    uint256(IOrderRouterErrors.LiquidationBatchResult.SkippedSolvent),
                    "restored solvency must use the canonical batch classification"
                );
                assertEq(keeperBountyAssets, 0, "restored-solvency sentinel must not report a bounty");
                assertEq(errorSelector, bytes4(0), "sentinel classification must not report a revert selector");
                return;
            }
        }
        fail("Router must emit the restored-solvency batch item");
    }

}
