// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../BasePerpTest.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {PositionProtectionBook} from "@plether/perps/PositionProtectionBook.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {IPletherOracle} from "@plether/perps/interfaces/IPletherOracle.sol";
import {IPositionProtectionActions} from "@plether/perps/interfaces/IPositionProtectionActions.sol";
import {IPositionProtectionBook} from "@plether/perps/interfaces/IPositionProtectionBook.sol";
import {IPositionProtectionViews} from "@plether/perps/interfaces/IPositionProtectionViews.sol";
import {PositionProtectionTypes} from "@plether/perps/interfaces/PositionProtectionTypes.sol";
import {SolvencyAccountingLib} from "@plether/perps/libraries/SolvencyAccountingLib.sol";
import {MockPyth} from "@plether/test-utils/MockPyth.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {Vm} from "forge-std/Vm.sol";

abstract contract PositionProtectionFixture is BasePerpTest {

    using stdStorage for StdStorage;

    struct RiskBoundaryFixture {
        uint256 requirementAssets;
        uint256 exactOpeningMarginDeltaAssets;
        uint256 plusOneOpeningMarginDeltaAssets;
        uint256 protectionBountiesAssets;
    }

    struct RiskOffRefundFixture {
        uint256 freeBefore;
        uint256 settlementBefore;
        uint256 cleanerSettlementBefore;
        uint256 parentMarginAssets;
        uint256 parentBountyAssets;
        uint256 protectionBountiesAssets;
        uint64 parentOrderId;
        uint64 protectionId;
    }

    IPositionProtectionBook internal protectionBook;
    IPositionProtectionActions internal protectionActions;
    IPositionProtectionViews internal protectionViews;

    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant TRIGGER_KEEPER = address(0x7106);
    address internal constant EXECUTION_KEEPER = address(0xE0EC);
    address internal constant CAROL = address(0xCA201);
    address internal constant RISK_EXACT = address(0xB0A0D1);
    address internal constant RISK_PLUS_ONE = address(0xB0A0D2);

    uint256 internal constant MARK_PRICE = 1e8;
    uint256 internal constant POST_MARK_PRICE = MARK_PRICE + 2;
    uint256 internal constant POSITION_SIZE = 10_000e18;
    uint256 internal constant POSITION_MARGIN_ASSETS = 2000e6;
    uint256 internal constant LONG_TAKE_PROFIT = 90_000_000;
    uint256 internal constant LONG_STOP_LOSS = 110_000_000;
    uint256 internal constant SHORT_TAKE_PROFIT = 110_000_000;
    uint256 internal constant SHORT_STOP_LOSS = 90_000_000;
    uint256 internal constant FRIDAY_FAD_START = 1_709_934_600;
    bytes32 internal constant RISK_OFF_RESERVES_REFUNDED_TOPIC =
        keccak256("RiskOffOrderReservesRefunded(address,uint256,uint256)");

    function setUp() public override {
        super.setUp();

        protectionBook = router.positionProtectionBook();
        protectionActions = IPositionProtectionActions(address(protectionBook));
        protectionViews = IPositionProtectionViews(address(protectionBook));

        _fundTrader(ALICE, 20_000e6);
        _fundTrader(BOB, 20_000e6);
        _fundTrader(CAROL, 20_000e6);

        _refreshMark(MARK_PRICE);
    }

    function _protectionRecoveryStateHash(
        uint64 protectionId,
        uint64 attemptId
    ) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                protectionViews.getPositionProtection(protectionId),
                protectionViews.activePositionProtectionId(ALICE),
                _orderRecord(attemptId),
                router.lifecycleBook().pendingIntent(attemptId),
                clearinghouse.getBountyReservation(IMarginClearinghouse.BountyKind.Order, attemptId),
                clearinghouse.getAccountAssetBuckets(ALICE),
                router.pendingOrderCounts(ALICE),
                router.pendingCloseSize(ALICE),
                router.nextExecuteId(),
                router.accountHeadOrderId(ALICE),
                router.globalTailOrderId()
            )
        );
    }

    function _assertCancelAndCommitCloseExecutes(
        CfdTypes.Side side,
        bool frozen
    ) internal {
        _startRecordingLogs();
        uint64 protectionId =
            _createSingleLegProtection(side, side == CfdTypes.Side.LONG ? LONG_TAKE_PROFIT : SHORT_TAKE_PROFIT, 0);
        if (frozen) {
            // Frozen execution replays the last mark installed while the market was live.
            vm.warp(FRIDAY_FAD_START - 1);
            _refreshMark(95_000_000);
            uint64 publication = engine.lastMarkTime();
            vm.warp(FRIDAY_FAD_START + 3 hours);
            assertTrue(engine.isOracleFrozen(), "frozen calendar fixture");
            // A different Pyth storage price must not replace the frozen engine mark.
            baseMockPyth.setAllPrices(_basePythFeedIds(), int64(105_000_000), 0, int32(-8), publication);
            assertGt(
                block.timestamp - publication,
                pletherOracle.orderExecutionStalenessLimit(),
                "quote stale under live rules"
            );
            assertLe(block.timestamp - publication, engine.fadMaxStaleness(), "quote allowed under frozen rules");
            vm.prank(TRIGGER_KEEPER);
            vm.expectRevert(IOrderRouterErrors.OrderRouter__ConditionalTriggerFrozen.selector);
            protectionActions.triggerPositionProtection(protectionId, _priceData(95_000_000));
            routerAdmin.pause();
            stdstore.target(address(engine)).sig("degradedMode()").checked_write(true);
        }
        OrderV3Types.OrderRequest memory request = _manualCloseRequest(side);
        request.bounds.allowedExecutionModes = frozen ? 4 : 1;
        uint256 freeBefore = _freeSettlementAssets(ALICE);
        uint256 refund = protectionViews.getPositionProtection(protectionId).triggerBountyAssets;
        uint256 triggerKeeperBefore = clearinghouse.balanceAssets(TRIGGER_KEEPER);
        uint256 executorBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionActive.selector);
        router.commitOrder(request);
        vm.prank(ALICE);
        uint64 orderId = protectionActions.cancelPositionProtectionAndCommitClose(protectionId, request);
        assertEq(_freeSettlementAssets(ALICE), freeBefore + refund, "unpaid trigger bounty refunded atomically");
        assertEq(clearinghouse.balanceAssets(TRIGGER_KEEPER), triggerKeeperBefore, "trigger keeper not paid");
        assertFalse(router.lifecycleBook().isProtectionAttempt(orderId), "ordinary manual close");
        _assertManualExitProtectionCancelled(protectionId);

        bytes[] memory updateData;
        uint64 expectedPublication;
        if (frozen) {
            IPletherOracle.PriceSnapshot memory quote =
                pletherOracle.getLatestPrice(IPletherOracle.PriceMode.OrderExecution);
            assertEq(quote.price, 95_000_000, "asymmetric frozen engine mark");
            expectedPublication = quote.publishTime;
            vm.roll(block.number + 1);
            vm.warp(block.timestamp + 1);
            updateData = new bytes[](1);
            updateData[0] = hex"01";
        } else {
            updateData = _mockPythUpdateData(95_000_000);
        }
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(orderId, updateData);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed), "manual close executes");
        OrderV3Types.CompactOutcome memory outcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), orderId);
        assertEq(
            uint8(outcome.executionMode),
            uint8(frozen ? OrderV3Types.ExecutionMode.Frozen : OrderV3Types.ExecutionMode.Live),
            "authorized execution mode"
        );
        assertEq(outcome.executionPrice, 95_000_000, "execution uses validated basket price");
        if (frozen) {
            assertEq(outcome.oraclePublishTime, expectedPublication, "frozen execution accepts pre-commit stale quote");
        }
        assertEq(uint8(outcome.bountyDisposition), uint8(OrderV3Types.BountyDisposition.None), "no execution bounty");
        assertEq(clearinghouse.balanceAssets(EXECUTION_KEEPER), executorBefore, "executor receives no bounty");
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, 0, "entire position closed");
        assertEq(router.pendingOrderCounts(ALICE), 0, "completed close leaves queue");
        assertEq(router.pendingCloseSize(ALICE), 0, "completed size released");
        _assertManualExitProtectionCancelled(protectionId);
    }

    function _manualCloseRequest(
        CfdTypes.Side side
    ) internal view returns (OrderV3Types.OrderRequest memory request) {
        request = _publicBoundedRequest(keccak256(abi.encode("manual-protected-exit", router.nextCommitId())), true);
        request.side = side;
        request.targetPrice = side == CfdTypes.Side.LONG ? engine.CAP_PRICE() : 1;
    }

    function _assertManualExitProtectionCancelled(
        uint64 protectionId
    ) internal view {
        PositionProtectionTypes.PositionProtectionView memory protection =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(protection.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Cancelled),
            "protection remains cancelled"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "active protection cleared");
        assertEq(protection.triggerBountyAssets, 0, "trigger reserve released");
        assertEq(protection.linkedOrderId, 0, "manual close does not become a trigger child");
        assertEq(
            uint8(protection.triggeredLeg),
            uint8(PositionProtectionTypes.PositionProtectionTriggerLeg.None),
            "no trigger recorded"
        );
    }

    function _expectCancelAndCommitCloseRevert(
        uint64 protectionId,
        OrderV3Types.OrderRequest memory request,
        bytes memory expectedRevert
    ) internal {
        bytes32 beforeState = _manualExitStateHash(protectionId, request.clientOrderId);
        vm.prank(ALICE);
        vm.expectRevert(expectedRevert);
        protectionActions.cancelPositionProtectionAndCommitClose(protectionId, request);
        assertEq(
            _manualExitStateHash(protectionId, request.clientOrderId),
            beforeState,
            "failed atomic exit rolls back all protection, reserve, queue and identity state"
        );
    }

    function _manualExitStateHash(
        uint64 protectionId,
        bytes32 clientOrderId
    ) internal view returns (bytes32) {
        bytes32 protectionHash = keccak256(
            abi.encode(
                protectionViews.getPositionProtection(protectionId),
                protectionViews.closeFinancialLimits(protectionId),
                protectionViews.activePositionProtectionId(ALICE),
                PositionProtectionBook(address(protectionBook)).nextPositionProtectionId()
            )
        );
        bytes32 accountHash = keccak256(
            abi.encode(
                clearinghouse.balanceAssets(ALICE),
                _freeSettlementAssets(ALICE),
                clearinghouse.actionReserveAssets(ALICE),
                router.getAccountReservations(ALICE),
                router.pendingCloseSize(ALICE),
                router.accountHeadOrderId(ALICE)
            )
        );
        bytes32 queueHash = keccak256(
            abi.encode(
                router.nextCommitId(),
                router.nextExecuteId(),
                router.globalTailOrderId(),
                router.lifecycleBook().clientIntent(ALICE, clientOrderId)
            )
        );
        return keccak256(abi.encode(protectionHash, accountHash, queueHash));
    }

    function _createSingleLegProtection(
        CfdTypes.Side side,
        uint256 takeProfit,
        uint256 stopLoss
    ) internal returns (uint64 protectionId) {
        return _createProtectionFor(ALICE, side, POSITION_SIZE, POSITION_MARGIN_ASSETS, takeProfit, stopLoss);
    }

    function _createProtectionFor(
        address account,
        CfdTypes.Side side,
        uint256 size,
        uint256 marginAssets,
        uint256 takeProfit,
        uint256 stopLoss
    ) internal returns (uint64 protectionId) {
        _open(account, side, size, marginAssets, MARK_PRICE);
        vm.prank(account);
        protectionId = protectionActions.createPositionProtection(_params(takeProfit, stopLoss));
    }

    function _triggerAt(
        uint64 protectionId,
        uint256 price
    ) internal returns (uint64 linkedOrderId) {
        _mockPythUpdateData(price);
        bytes[] memory updateData = _livePriceData(price);
        vm.prank(TRIGGER_KEEPER);
        linkedOrderId = protectionActions.triggerPositionProtection(protectionId, updateData);
    }

    function _mockUniquePythUpdateDataAt(
        uint256 price,
        uint64 publishTime,
        uint64 previousPublishTime
    ) internal returns (bytes[] memory updateData) {
        baseMockPyth.setAllUniquePrices(
            _basePythFeedIds(), int64(uint64(price)), 0, int32(-8), publishTime, previousPublishTime
        );
        updateData = new bytes[](1);
        updateData[0] = abi.encode(price);
    }

    function _mockArbitrumBlockNumber(
        uint256 l2Block
    ) internal {
        vm.clearMockedCalls();
        vm.mockCall(address(100), abi.encodeWithSignature("arbBlockNumber()"), abi.encode(l2Block));
    }

    function _expireProtectionAttempt(
        uint64 orderId,
        address cleaner
    ) internal returns (OrderV3Types.ExecutionResult memory result) {
        uint64 submitBy = router.lifecycleBook().orderTiming(orderId).executionDeadline;
        assertGt(submitBy, block.timestamp, "fixture requires a live attempt before expiry");
        vm.warp(uint256(submitBy) + 1);
        vm.prank(cleaner);
        result = router.executeOrder(orderId, new bytes[](0));
    }

    function _expectTriggerNotMet(
        uint64 protectionId,
        uint256 price
    ) internal {
        _mockPythUpdateData(price);
        bytes[] memory updateData = _livePriceData(price);
        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__TriggerNotMet.selector);
        protectionActions.triggerPositionProtection(protectionId, updateData);
    }

    function _assertTriggered(
        uint64 protectionId,
        uint64 linkedOrderId,
        PositionProtectionTypes.PositionProtectionTriggerLeg expectedLeg,
        uint256 expectedMark
    ) internal view {
        PositionProtectionTypes.PositionProtectionView memory protection =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(protection.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "triggered lifecycle"
        );
        assertEq(uint8(protection.triggeredLeg), uint8(expectedLeg), "triggered leg");
        assertEq(protection.triggerMarkPrice, expectedMark, "neutral trigger mark");
        assertEq(protection.linkedOrderId, linkedOrderId, "linked order id");
        assertEq(router.pendingOrderCounts(ALICE), 1, "linked close should enter account queue");
    }

    function _refreshMark(
        uint256 price
    ) internal {
        if (block.timestamp <= engine.lastMarkTime()) {
            vm.warp(uint256(engine.lastMarkTime()) + 1);
        }
        router.updateMarkPrice(_livePriceData(price));
    }

    function _livePriceData(
        uint256 price
    ) internal view returns (bytes[] memory updateData) {
        bytes32[] memory ids = _basePythFeedIds();
        MockPyth.FeedUpdate[] memory ticks = new MockPyth.FeedUpdate[](ids.length);
        uint256 previous = engine.lastMarkTime();
        for (uint256 i; i < ids.length; ++i) {
            ticks[i] =
                MockPyth.FeedUpdate(ids[i], MockPyth.MockPrice(int64(uint64(price)), 0, -8, block.timestamp, previous));
        }
        updateData = new bytes[](1);
        updateData[0] = abi.encode(ticks);
    }

    function _priceData(
        uint256 price
    ) internal pure returns (bytes[] memory updateData) {
        updateData = new bytes[](1);
        updateData[0] = abi.encode(price);
    }

    function _params(
        uint256 takeProfit,
        uint256 stopLoss
    ) internal pure returns (PositionProtectionTypes.PositionProtectionParams memory params) {
        params.takeProfitTriggerPrice = takeProfit;
        params.stopLossTriggerPrice = stopLoss;
        params.closeLimits = PositionProtectionTypes.CloseFinancialLimits({
            maxExecutionNotionalAssets: type(uint256).max,
            maxGrossAccountDebitAssets: type(uint256).max,
            maxActionChargeAssets: type(uint256).max,
            maxExplicitFeesAssets: type(uint256).max
        });
    }

    function _assertStoredCloseLimits(
        uint64 protectionId,
        PositionProtectionTypes.CloseFinancialLimits memory expected
    ) internal view {
        PositionProtectionTypes.CloseFinancialLimits memory actual = protectionViews.closeFinancialLimits(protectionId);
        assertEq(actual.maxExecutionNotionalAssets, expected.maxExecutionNotionalAssets, "stored notional ceiling");
        assertEq(actual.maxGrossAccountDebitAssets, expected.maxGrossAccountDebitAssets, "stored gross debit ceiling");
        assertEq(actual.maxActionChargeAssets, expected.maxActionChargeAssets, "stored action charge ceiling");
        assertEq(actual.maxExplicitFeesAssets, expected.maxExplicitFeesAssets, "stored explicit fees ceiling");
    }

    function _assertPendingCloseLimits(
        uint64 orderId,
        PositionProtectionTypes.CloseFinancialLimits memory expected
    ) internal view {
        OrderV3Types.ExecutionBounds memory policy = router.lifecycleBook().pendingPolicy(orderId);
        assertEq(policy.maxExecutionNotionalAssets, expected.maxExecutionNotionalAssets, "pending notional ceiling");
        assertEq(policy.maxGrossAccountDebitAssets, expected.maxGrossAccountDebitAssets, "pending gross debit ceiling");
        assertEq(policy.maxActionChargeAssets, expected.maxActionChargeAssets, "pending action charge ceiling");
        assertEq(policy.maxExplicitFeesAssets, expected.maxExplicitFeesAssets, "pending explicit fees ceiling");
    }

    function _publicBoundedRequest(
        bytes32 clientOrderId,
        bool isClose
    ) internal view returns (OrderV3Types.OrderRequest memory request) {
        request.clientOrderId = clientOrderId;
        request.side = CfdTypes.Side.LONG;
        request.sizeDelta = POSITION_SIZE;
        request.marginDelta = isClose ? 0 : POSITION_MARGIN_ASSETS;
        request.targetPrice = isClose ? engine.CAP_PRICE() : 1;
        request.isClose = isClose;
        request.bounds = OrderV3Types.ExecutionBounds({
            submitBy: uint64(block.timestamp + router.maxExecutionWindowSeconds()),
            executionWindowSeconds: uint32(
                uint256(uint64(block.timestamp + router.maxExecutionWindowSeconds())) - block.timestamp
            ),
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
    }

    function _boundedOpenRequest(
        CfdTypes.Side side,
        uint256 sizeDelta,
        uint256 marginDelta,
        uint256 targetPrice
    ) internal view returns (OrderV3Types.OrderRequest memory request) {
        request = _publicBoundedRequest(bytes32(uint256(router.nextCommitId())), false);
        request.side = side;
        request.sizeDelta = sizeDelta;
        request.marginDelta = marginDelta;
        request.targetPrice = targetPrice == 0 ? (side == CfdTypes.Side.LONG ? 1 : engine.CAP_PRICE()) : targetPrice;
    }

    function _expectAttachedOpenCommitRevert(
        OrderV3Types.OrderRequest memory request,
        bytes memory revertData
    ) internal {
        uint256 freeBefore = _freeSettlementAssets(ALICE);
        uint64 nextParentBefore = router.nextCommitId();
        uint64 nextProtectionBefore = PositionProtectionBook(address(protectionBook)).nextPositionProtectionId();

        vm.expectRevert(revertData);
        vm.prank(ALICE);
        protectionActions.commitOpenOrderWithProtection(request, _params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        assertEq(router.nextCommitId(), nextParentBefore, "rejection must not allocate parent");
        assertEq(
            PositionProtectionBook(address(protectionBook)).nextPositionProtectionId(),
            nextProtectionBefore,
            "rejection must not allocate protection"
        );
        assertEq(_freeSettlementAssets(ALICE), freeBefore, "rejection must roll back protection bounty locks");
        assertEq(router.pendingOrderCounts(ALICE), 0, "rejection must not queue parent");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "rejection must not stage protection");
    }

    /// @dev The fixture opens 10,000 settlement token notional with a 10 bps reserve and a 50% keeper share.
    function _liquidateProtectedPositionAsKeeper() internal {
        _mockPythUpdateData(150_000_000);
        bytes[] memory updateData = _livePriceData(150_000_000);
        uint256 expectedReserve = ((POSITION_SIZE * MARK_PRICE) / 1e20) * 10 / 10_000;
        assertEq(clearinghouse.liquidationReserveAssets(ALICE), expectedReserve, "funded opening reserve");
        uint256 keeperBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
        uint256 harnessBefore = clearinghouse.balanceAssets(address(this));
        vm.prank(EXECUTION_KEEPER);
        router.executeLiquidation(ALICE, updateData);
        assertEq(
            clearinghouse.balanceAssets(EXECUTION_KEEPER) - keeperBefore,
            expectedReserve / 2,
            "liquidation keeper receives the reserve-capped share"
        );
        assertEq(clearinghouse.balanceAssets(address(this)), harnessBefore, "fixture cannot receive keeper credit");
    }

    function _assertAttachedOpenTerminalFailure(
        uint64 parentOrderId,
        uint64 protectionId
    ) internal view {
        PositionProtectionTypes.PositionProtectionView memory failed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(_orderRecord(parentOrderId).status),
            uint8(IOrderRouterAccounting.OrderStatus.Failed),
            "parent must fail"
        );
        assertEq(
            uint8(failed.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Failed),
            "protection must fail with parent"
        );
        assertEq(failed.triggerBountyAssets, 0, "trigger bounty must clear");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "trade lock must clear");
        assertEq(router.pendingOrderCounts(ALICE), 0, "parent must leave queue");
        (uint256 liveSize,,,,,,) = engine.positions(ALICE);
        assertEq(liveSize, 0, "failed parent must not create position");
    }

    function _totalProtectionBountyAssets() internal view returns (uint256) {
        return router.positionProtectionTriggerBountyAssets();
    }

    function _settlementBufferTargetAssets(
        uint256 maxLiabilityAssets
    ) internal view returns (uint256) {
        return SolvencyAccountingLib.settlementBufferTargetAssets(maxLiabilityAssets, engine.settlementBufferBps());
    }

    function _drainPoolTo(
        uint256 targetAssets
    ) internal {
        uint256 assets = pool.totalAssets();
        assertGt(assets, targetAssets, "fixture must have drainable pool assets");
        vm.prank(address(pool));
        settlementToken.transfer(address(0xDEAD), assets - targetAssets);
        assertEq(pool.totalAssets(), targetAssets, "fixture must reach the requested pool assets");
    }

    function _riskBoundaryFixture(
        CfdTypes.RiskParams memory riskParams,
        uint256 requiredMarginBps
    ) internal view returns (RiskBoundaryFixture memory fixture) {
        uint256 notionalAssets = (POSITION_SIZE * MARK_PRICE) / 1e20;
        fixture.requirementAssets = (notionalAssets * requiredMarginBps) / 10_000;
        fixture.exactOpeningMarginDeltaAssets = fixture.requirementAssets
            + _engineExecutionFeeAssets(POSITION_SIZE, MARK_PRICE)
            + _liquidationReserveTargetAssets(notionalAssets, riskParams);
        fixture.plusOneOpeningMarginDeltaAssets = fixture.exactOpeningMarginDeltaAssets + 1;
        fixture.protectionBountiesAssets = _totalProtectionBountyAssets();
    }

    function _postMarkInitialMarginBoundaryFixture(
        CfdTypes.RiskParams memory riskParams
    ) internal view returns (RiskBoundaryFixture memory fixture) {
        fixture = _riskBoundaryFixture(riskParams, riskParams.initMarginBps);
        uint256 lots = POSITION_SIZE / CfdTypes.SIZE_QUANTUM;
        uint256 postMarkRequirement = lots * POST_MARK_PRICE * riskParams.initMarginBps / 10_000;
        uint256 openingSurplus = lots * (POST_MARK_PRICE - MARK_PRICE) + postMarkRequirement - fixture.requirementAssets;
        fixture.exactOpeningMarginDeltaAssets += openingSurplus;
        fixture.plusOneOpeningMarginDeltaAssets += openingSurplus;
        fixture.requirementAssets = postMarkRequirement;
    }

    function _liquidationReserveTargetAssets(
        uint256 notionalAssets,
        CfdTypes.RiskParams memory riskParams
    ) internal pure returns (uint256 reserveTargetAssets) {
        reserveTargetAssets = (notionalAssets * riskParams.bountyBps) / 10_000;
        if (reserveTargetAssets < riskParams.minBountyAssets) {
            reserveTargetAssets = riskParams.minBountyAssets;
        }
    }

    function _seedAuthenticatedTraderClaim(
        address account,
        uint256 claimAssets
    ) internal {
        bytes32 oldCurveHash = terminalNavBook.curveHashOf(account);
        uint256 oldAccountClaimAssets = engine.traderClaimBalanceAssets(account);
        uint256 oldTotalClaimAssets = engine.totalTraderClaimBalanceAssets();
        stdstore.target(address(engine)).sig("traderClaimBalanceAssets(address)").with_key(account)
            .checked_write(claimAssets);
        stdstore.target(address(engine)).sig("totalTraderClaimBalanceAssets()")
            .checked_write(oldTotalClaimAssets - oldAccountClaimAssets + claimAssets);
        vm.prank(address(engine));
        terminalNavBook.syncFromEngine(account, oldCurveHash);
        vm.prank(address(engine));
        terminalNavBook.authenticateEngineState(account);
    }

    function _withdrawAllFreeSettlement(
        address account
    ) internal {
        uint256 freeSettlementAssets = _freeSettlementAssets(account);
        vm.prank(account);
        clearinghouse.withdraw(account, freeSettlementAssets);
    }

    function _assertExpiredAttachedProtection(
        address account,
        uint64 parentOrderId,
        uint64 protectionId
    ) internal view {
        PositionProtectionTypes.PositionProtectionView memory failed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(failed.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Failed),
            "expired parent should fail its staged protection"
        );
        assertEq(failed.triggerBountyAssets, 0, "expiry should refund the staged trigger bounty");
        assertEq(protectionViews.activePositionProtectionId(account), 0, "expiry should clear the trade lock");
        assertEq(
            uint8(_orderRecord(parentOrderId).status),
            uint8(IOrderRouterAccounting.OrderStatus.Failed),
            "expired parent should be terminally failed"
        );
        assertEq(router.pendingOrderCounts(account), 0, "expiry should clear the account queue");
        assertEq(router.getAccountReservations(account).executionBountyAssets, 0, "expiry should clear every reserve");
    }

    function _assertSingleRiskOffRefund(
        Vm.Log[] memory logs,
        address expectedAccount,
        uint256 expectedMarginAssets,
        uint256 expectedBountyAssets
    ) internal view {
        uint256 matches;
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (
                entry.emitter != address(clearinghouse) || entry.topics.length < 2
                    || entry.topics[0] != RISK_OFF_RESERVES_REFUNDED_TOPIC
            ) {
                continue;
            }
            ++matches;
            assertEq(address(uint160(uint256(entry.topics[1]))), expectedAccount, "risk-off refund account");
            (uint256 releasedMarginAssets, uint256 refundableBountyAssets) = abi.decode(entry.data, (uint256, uint256));
            assertEq(releasedMarginAssets, expectedMarginAssets, "risk-off released margin");
            assertEq(refundableBountyAssets, expectedBountyAssets, "risk-off aggregate bounty refund");
        }
        assertEq(matches, 1, "exactly one aggregate risk-off refund event");
    }

}
