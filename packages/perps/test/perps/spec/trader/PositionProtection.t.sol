// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {PositionProtectionFixture} from "../../shared/PositionProtectionFixture.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {PositionProtectionBook} from "@plether/perps/PositionProtectionBook.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterAdminHost} from "@plether/perps/interfaces/IOrderRouterAdminHost.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {IPletherOracle} from "@plether/perps/interfaces/IPletherOracle.sol";
import {IPositionProtectionActions} from "@plether/perps/interfaces/IPositionProtectionActions.sol";
import {PositionProtectionTypes} from "@plether/perps/interfaces/PositionProtectionTypes.sol";
import {MockPyth} from "@plether/test-utils/MockPyth.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";

contract PositionProtectionTest is PositionProtectionFixture {

    using stdStorage for StdStorage;

    function test_ZeroBountyProtectionExpiryAndRetryUsesExplicitReservation() public {
        _startRecordingLogs();
        IOrderRouterAdminHost.RouterConfig memory config = _routerConfig();
        _setRouterConfig(config);
        _refreshMark(MARK_PRICE);
        test_RetryPositionProtectionClose_StaysZeroBountyAfterTriggerConfigChangeWithoutFreshFunds();
    }

    function test_Constructor_RejectsZeroRouterOrEngine() public {
        _startRecordingLogs();
        vm.expectRevert(PositionProtectionBook.PositionProtectionBook__ZeroAddress.selector);
        new PositionProtectionBook(address(0), address(engine));

        vm.expectRevert(PositionProtectionBook.PositionProtectionBook__ZeroAddress.selector);
        new PositionProtectionBook(address(router), address(0));
    }

    function test_CreatePositionProtection_RejectsNoPositionIncludingDegradedMode() public {
        for (uint256 i; i < 2; ++i) {
            stdstore.target(address(engine)).sig("degradedMode()").checked_write(i != 0);
            vm.prank(ALICE);
            vm.expectRevert(IOrderRouterErrors.OrderRouter__NoOpenPosition.selector);
            protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));
            assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "failed creation releases reserve");
        }
    }

    function test_CreatePositionProtection_DegradedLongCanArmAndTrigger() public {
        _assertDegradedPositionCanArmAndTrigger(CfdTypes.Side.LONG);
    }

    function test_CreatePositionProtection_DegradedShortCanArmAndTrigger() public {
        _assertDegradedPositionCanArmAndTrigger(CfdTypes.Side.SHORT);
    }

    function _assertDegradedPositionCanArmAndTrigger(
        CfdTypes.Side side
    ) internal {
        _refreshMark(95_000_000);
        _open(ALICE, side, POSITION_SIZE, POSITION_MARGIN_ASSETS, 95_000_000);
        stdstore.target(address(engine)).sig("degradedMode()").checked_write(true);
        uint256 freeBefore = _freeSettlementAssets(ALICE);
        (uint256 sizeBefore, uint256 marginBefore,,,,,) = engine.positions(ALICE);
        uint256 triggerPrice = side == CfdTypes.Side.LONG ? LONG_TAKE_PROFIT : SHORT_TAKE_PROFIT;

        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(triggerPrice, 0));
        PositionProtectionTypes.PositionProtectionView memory protection =
            protectionViews.getPositionProtection(protectionId);
        assertEq(uint8(protection.status), uint8(PositionProtectionTypes.PositionProtectionStatus.Armed));
        assertEq(protection.size, sizeBefore, "protects the entire existing position");
        assertEq(uint8(protection.side), uint8(side));
        assertEq(router.pendingOrderCounts(ALICE), 0, "arming creates no ordinary order");
        assertEq(_freeSettlementAssets(ALICE), freeBefore - _totalProtectionBountyAssets(), "bounty remains funded");
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, _totalProtectionBountyAssets());
        (uint256 sizeAfter, uint256 marginAfter,,,,,) = engine.positions(ALICE);
        assertEq(sizeAfter, sizeBefore, "arming does not expand exposure");
        assertEq(marginAfter, marginBefore, "arming preserves pledged margin");
        assertTrue(engine.degradedMode(), "arming must not clear containment");

        uint64 attemptId = _triggerAt(protectionId, triggerPrice);
        assertEq(protectionViews.getPositionProtection(protectionId).linkedOrderId, attemptId);
        assertEq(router.pendingCloseSize(ALICE), sizeBefore, "new protection can queue a full close");
        assertTrue(engine.degradedMode(), "trigger must not clear containment");
    }

    function test_CreatePositionProtection_DegradedRetainsPauseFreshnessAndFrozenGuards() public {
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        stdstore.target(address(engine)).sig("degradedMode()").checked_write(true);
        uint256 freeBefore = _freeSettlementAssets(ALICE);
        routerAdmin.pause();
        vm.prank(ALICE);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));
        routerAdmin.unpause();

        vm.warp(uint256(engine.lastMarkTime()) + pletherOracle.orderExecutionStalenessLimit() + 1);
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionMarkTooStale.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));

        vm.warp(FRIDAY_FAD_START + 3 hours);
        assertTrue(engine.isOracleFrozen());
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ConditionalTriggerFrozen.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "rejections release temporary reserve");
        assertEq(_freeSettlementAssets(ALICE), freeBefore, "rejections roll back carry and lock");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0);
    }

    function test_AttachedOpen_DegradedStillRejectsNewExposure() public {
        stdstore.target(address(engine)).sig("degradedMode()").checked_write(true);
        _expectAttachedOpenCommitRevert(
            _boundedOpenRequest(CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0),
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__DegradedMode.selector)
        );
    }

    function test_CreatePositionProtection_RejectsEmptyOrAboveCapThresholds() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InvalidProtectionPrices.selector);
        protectionActions.createPositionProtection(_params(0, 0));

        uint256 capPrice = engine.CAP_PRICE();
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InvalidProtectionPrices.selector);
        protectionActions.createPositionProtection(_params(capPrice + 1, 0));

        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            0,
            "invalid protection prices must roll back both bounty locks"
        );
    }

    function test_CreatePositionProtection_ValidatesLongGeometryAndArmsOffQueue() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InvalidProtectionPrices.selector);
        protectionActions.createPositionProtection(_params(LONG_STOP_LOSS, LONG_TAKE_PROFIT));

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionTriggerAlreadyMet.selector);
        protectionActions.createPositionProtection(_params(MARK_PRICE, 0));

        uint256 freeBefore = _freeSettlementAssets(ALICE);
        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, LONG_STOP_LOSS));

        PositionProtectionTypes.PositionProtectionView memory protection =
            protectionViews.getPositionProtection(protectionId);
        assertEq(protectionId, 1, "first protection id");
        assertEq(protectionViews.activePositionProtectionId(ALICE), protectionId, "active protection id");
        assertEq(protection.account, ALICE, "protection owner");
        assertEq(uint8(protection.side), uint8(CfdTypes.Side.LONG), "protected side");
        assertEq(protection.size, POSITION_SIZE, "full position size");
        assertEq(protection.takeProfitTriggerPrice, LONG_TAKE_PROFIT, "take-profit threshold");
        assertEq(protection.stopLossTriggerPrice, LONG_STOP_LOSS, "stop-loss threshold");
        assertEq(
            uint8(protection.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "protection should arm immediately"
        );
        assertEq(router.pendingOrderCounts(ALICE), 0, "armed protection must not be an ordinary order");
        assertEq(router.pendingCloseSize(ALICE), 0, "armed protection must not reserve queued close size");
        assertEq(router.nextCommitId(), 1, "armed protection must not consume an order id");
        assertEq(
            _freeSettlementAssets(ALICE),
            freeBefore - _totalProtectionBountyAssets(),
            "both protection bounties should be reserved"
        );
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            _totalProtectionBountyAssets(),
            "reservation view should include dormant protection bounties"
        );
    }

    function test_CreatePositionProtection_ValidatesShortGeometry() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__InvalidProtectionPrices.selector);
        protectionActions.createPositionProtection(_params(SHORT_STOP_LOSS, SHORT_TAKE_PROFIT));

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionTriggerAlreadyMet.selector);
        protectionActions.createPositionProtection(_params(MARK_PRICE, 0));

        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(SHORT_TAKE_PROFIT, SHORT_STOP_LOSS));

        PositionProtectionTypes.PositionProtectionView memory protection =
            protectionViews.getPositionProtection(protectionId);
        assertEq(uint8(protection.side), uint8(CfdTypes.Side.SHORT), "protected side");
        assertEq(
            uint8(protection.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "short protection should arm"
        );
    }

    function test_CreatePositionProtection_RejectsThresholdCrossedByCurrentOracleButNotCachedMark() public {
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        uint256 cachedMark = engine.lastMarkPrice();
        uint64 nextProtectionId = PositionProtectionBook(address(protectionBook)).nextPositionProtectionId();

        vm.warp(uint256(engine.lastMarkTime()) + 1);
        vm.prank(address(router));
        IPletherOracle.PriceSnapshot memory current =
            pletherOracle.updatePrice(BOB, _priceData(LONG_TAKE_PROFIT), IPletherOracle.PriceMode.MarkRefresh);
        assertEq(current.markPrice, LONG_TAKE_PROFIT, "oracle must see the crossed price");
        assertEq(engine.lastMarkPrice(), cachedMark, "direct oracle update must leave the engine mark cached");

        vm.prank(ALICE);
        vm.expectRevert(PositionProtectionBook.PositionProtectionBook__OracleMarkAhead.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));
        router.updateMarkPrice(new bytes[](0));

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionTriggerAlreadyMet.selector);
        protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "crossed create must leave no protection");
        assertEq(
            PositionProtectionBook(address(protectionBook)).nextPositionProtectionId(),
            nextProtectionId,
            "crossed create must not consume an id"
        );
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "crossed create must release bounty");

        vm.warp(uint256(engine.lastMarkTime()) + 1);
        router.updateMarkPrice(_livePriceData(MARK_PRICE));
        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));
        assertEq(protectionId, nextProtectionId, "uncrossed current price should allow creation");
    }

    function test_CreateAndReplacePositionProtection_SucceedAfterEngineMarkAdvancesAheadOfOracleCache() public {
        // Advance the Engine mark via order execution while leaving PletherOracle's accepted live cache behind.
        vm.warp(uint256(engine.lastMarkTime()) + 2);
        uint256 fillPrice = 96_000_000;
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, fillPrice);

        (bool accepted,, uint64 acceptedTime) = pletherOracle.getAcceptedBasketMark();
        assertTrue(accepted, "setup should have an older accepted oracle basket");
        assertLt(acceptedTime, engine.lastMarkTime(), "engine mark must be strictly newer than oracle cache");

        // Trigger already met at the newer Engine mark must still be rejected.
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionTriggerAlreadyMet.selector);
        protectionActions.createPositionProtection(_params(fillPrice, 0));

        // Standalone creation succeeds without an intervening updateMarkPrice call and arms at Engine mark time.
        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(94_000_000, 0));
        PositionProtectionTypes.PositionProtectionView memory created =
            protectionViews.getPositionProtection(protectionId);
        assertEq(uint8(created.status), uint8(PositionProtectionTypes.PositionProtectionStatus.Armed));
        assertEq(created.armedAt, vm.getBlockTimestamp());

        // Another live order fill advances Engine mark further ahead; replacement still succeeds without mark refresh.
        vm.warp(uint256(engine.lastMarkTime()) + 2);
        _open(BOB, CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, 95_000_000);
        uint64 latestEngineMarkTime = engine.lastMarkTime();
        assertLt(acceptedTime, latestEngineMarkTime);

        vm.prank(ALICE);
        protectionActions.replacePositionProtection(protectionId, _params(93_000_000, 0));
        PositionProtectionTypes.PositionProtectionView memory replaced =
            protectionViews.getPositionProtection(protectionId);
        assertEq(replaced.takeProfitTriggerPrice, 93_000_000);
        assertEq(replaced.armedAt, vm.getBlockTimestamp());

        // Trigger publication at the Engine mark baseline must be rejected as not advanced.
        vm.roll(vm.getBlockNumber() + 1);
        baseMockPyth.setAllUniquePrices(_basePythFeedIds(), int64(95_000_000), 0, int32(-8), latestEngineMarkTime, 0);
        bytes[] memory samePublicationData = new bytes[](1);
        samePublicationData[0] = hex"01";
        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__TriggerPublishTimeNotAdvanced.selector);
        protectionActions.triggerPositionProtection(protectionId, samePublicationData);

        // A strictly newer publication at the TP threshold triggers cleanly.
        vm.warp(uint256(latestEngineMarkTime) + 1);
        baseMockPyth.setAllUniquePrices(
            _basePythFeedIds(), int64(93_000_000), 0, int32(-8), latestEngineMarkTime + 1, 0
        );
        vm.prank(TRIGGER_KEEPER);
        protectionActions.triggerPositionProtection(protectionId, samePublicationData);
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered)
        );
    }

    function test_LongTakeProfit_TriggersAtEqualityAndRejectsWrongDirection() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);

        _expectTriggerNotMet(protectionId, LONG_TAKE_PROFIT + 2);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);

        _assertTriggered(
            protectionId,
            linkedOrderId,
            PositionProtectionTypes.PositionProtectionTriggerLeg.TakeProfit,
            LONG_TAKE_PROFIT
        );
    }

    function test_LongStopLoss_TriggersAtEqualityAndRejectsWrongDirection() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, 0, LONG_STOP_LOSS);

        _expectTriggerNotMet(protectionId, LONG_STOP_LOSS - 1);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_STOP_LOSS);

        _assertTriggered(
            protectionId, linkedOrderId, PositionProtectionTypes.PositionProtectionTriggerLeg.StopLoss, LONG_STOP_LOSS
        );
    }

    function test_ShortTakeProfit_TriggersAtEqualityAndRejectsWrongDirection() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.SHORT, SHORT_TAKE_PROFIT, 0);

        _expectTriggerNotMet(protectionId, SHORT_TAKE_PROFIT - 1);
        uint64 linkedOrderId = _triggerAt(protectionId, SHORT_TAKE_PROFIT);

        _assertTriggered(
            protectionId,
            linkedOrderId,
            PositionProtectionTypes.PositionProtectionTriggerLeg.TakeProfit,
            SHORT_TAKE_PROFIT
        );
        assertEq(
            _orderRecord(linkedOrderId).core.targetPrice,
            1,
            "linked close should use the canonical unbounded SHORT-close sentinel"
        );
    }

    function test_ShortProtection_InvalidConfidencePreservesAttemptAndAllowsExpiryRetry() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.SHORT, SHORT_TAKE_PROFIT, 0);
        uint64 linkedOrderId = _triggerAt(protectionId, SHORT_TAKE_PROFIT);
        CfdTypes.Order memory order = _orderRecord(linkedOrderId).core;
        uint256 balanceBefore = _settlementBalance(ALICE);
        uint256 keeperBefore = _settlementBalance(EXECUTION_KEEPER);
        uint256 markBefore = engine.lastMarkPrice();
        uint64 markTimeBefore = engine.lastMarkTime();
        vm.warp(uint256(order.commitTime) + 1);
        vm.roll(block.number + 1);
        baseMockPyth.setAllUniquePrices(
            _basePythFeedIds(), 100_000_000, 50_000_000, -8, order.commitTime + 1, order.commitTime
        );
        bytes[] memory data = new bytes[](1);
        data[0] = hex"01";

        vm.prank(EXECUTION_KEEPER);
        vm.expectPartialRevert(IPletherOracle.PletherOracle__BasketConfidenceTooWide.selector);
        router.executeOrder(linkedOrderId, data);

        assertEq(router.nextExecuteId(), linkedOrderId, "invalid observation leaves the close queued");
        assertEq(router.pendingOrderCounts(ALICE), 1, "attempt remains pending");
        assertEq(protectionViews.activePositionProtectionId(ALICE), protectionId, "protection remains active");
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "invalid observation does not terminalize or relatch the attempt"
        );
        (uint256 size,,,,,,) = engine.positions(ALICE);
        assertEq(size, POSITION_SIZE, "position unchanged");
        assertEq(_settlementBalance(ALICE), balanceBefore, "trader balance unchanged");
        assertEq(_settlementBalance(EXECUTION_KEEPER), keeperBefore, "no keeper payout");
        assertEq(engine.lastMarkPrice(), markBefore, "engine mark unchanged");
        assertEq(engine.lastMarkTime(), markTimeBefore, "engine publication unchanged");

        _expireProtectionAttempt(linkedOrderId, EXECUTION_KEEPER);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        bytes[] memory retryData = _mockPythUpdateData(SHORT_TAKE_PROFIT);
        vm.roll(uint256(_orderRecord(retryOrderId).core.commitBlock) + 1);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(retryOrderId, retryData);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed), "positive-price retry executes");
        (size,,,,,,) = engine.positions(ALICE);
        assertEq(size, 0, "retry closes the protected short");
    }

    function test_ShortStopLoss_TriggersAtEqualityAndRejectsWrongDirection() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.SHORT, 0, SHORT_STOP_LOSS);

        _expectTriggerNotMet(protectionId, SHORT_STOP_LOSS + 2);
        uint64 linkedOrderId = _triggerAt(protectionId, SHORT_STOP_LOSS);

        _assertTriggered(
            protectionId, linkedOrderId, PositionProtectionTypes.PositionProtectionTriggerLeg.StopLoss, SHORT_STOP_LOSS
        );
    }

    function test_TriggeredProtection_RejectsReplacementAndCancellation() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);

        vm.startPrank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionNotArmed.selector);
        protectionActions.replacePositionProtection(protectionId, _params(LONG_TAKE_PROFIT - 1, 0));
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionNotArmed.selector);
        protectionActions.cancelPositionProtection(protectionId);
        vm.stopPrank();

        PositionProtectionTypes.PositionProtectionView memory triggered =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(triggered.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "rejected mutations must preserve triggered lifecycle"
        );
        assertEq(triggered.linkedOrderId, linkedOrderId, "rejected mutations must preserve the linked close");
        assertEq(
            protectionViews.activePositionProtectionId(ALICE),
            protectionId,
            "rejected mutations must preserve the active trade lock"
        );
    }

    function test_TriggerPositionProtection_RejectsSameBlockAndOldPublishTime() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        PositionProtectionTypes.PositionProtectionView memory armed =
            protectionViews.getPositionProtection(protectionId);

        vm.warp(block.timestamp + 1);
        bytes[] memory sameBlockData = _livePriceData(LONG_TAKE_PROFIT);
        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__SameBlockTrigger.selector);
        protectionActions.triggerPositionProtection(protectionId, sameBlockData);

        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        baseMockPyth.setAllPrices(_basePythFeedIds(), int64(uint64(LONG_TAKE_PROFIT)), 0, int32(-8), armed.armedAt - 60);
        bytes[] memory oldPublishData = new bytes[](1);
        oldPublishData[0] = hex"01";

        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(bytes("outside range"));
        protectionActions.triggerPositionProtection(protectionId, oldPublishData);

        PositionProtectionTypes.PositionProtectionView memory afterReverts =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(afterReverts.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Armed),
            "timing reverts must preserve armed protection"
        );
        assertEq(afterReverts.linkedOrderId, 0, "timing reverts must not create a close");
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            _totalProtectionBountyAssets(),
            "timing reverts must preserve both bounties"
        );
    }

    function test_TriggerPositionProtection_AcceptsNewOracleTickBehindArmingWallClock() public {
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        uint64 observedPublishTime = engine.lastMarkTime();
        vm.warp(block.timestamp + 5);

        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));
        uint64 armedAt = protectionViews.getPositionProtection(protectionId).armedAt;
        assertLt(observedPublishTime + 1, armedAt, "fixture requires oracle publication to lag arming time");

        vm.roll(block.number + 1);
        baseMockPyth.setAllPrices(
            _basePythFeedIds(), int64(uint64(LONG_TAKE_PROFIT)), 0, int32(-8), observedPublishTime + 1
        );
        bytes[] memory alreadyStoredData = new bytes[](1);
        alreadyStoredData[0] = hex"01";
        vm.prank(TRIGGER_KEEPER);
        uint64 linkedOrderId = protectionActions.triggerPositionProtection(protectionId, alreadyStoredData);

        _assertTriggered(
            protectionId,
            linkedOrderId,
            PositionProtectionTypes.PositionProtectionTriggerLeg.TakeProfit,
            LONG_TAKE_PROFIT
        );
        assertEq(
            protectionViews.getPositionProtection(protectionId).triggerPublishTime,
            observedPublishTime + 1,
            "trigger must use the newer oracle observation"
        );
    }

    function test_ArbitrumTrigger_UsesL2BlockWhileL1BlockStaysConstant() public {
        vm.chainId(421_614);
        _mockArbitrumBlockNumber(10_000);
        uint256 l1Block = block.number;

        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        PositionProtectionTypes.PositionProtectionView memory armed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(armed.armedBlock, 10_000, "protection must store the L2 block");

        vm.warp(block.timestamp + 1);
        bytes[] memory freshData = _mockUniquePythUpdateDataAt(LONG_TAKE_PROFIT, armed.armedAt + 1, armed.armedAt);
        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__SameBlockTrigger.selector);
        protectionActions.triggerPositionProtection(protectionId, freshData);
        assertEq(block.number, l1Block, "L1 block must remain fixed after same-L2 rejection");

        _mockArbitrumBlockNumber(10_001);
        baseMockPyth.setAllUniquePrices(_basePythFeedIds(), int64(uint64(MARK_PRICE)), 0, int32(-8), armed.armedAt, 0);
        bytes[] memory oldPublishData = new bytes[](1);
        oldPublishData[0] = hex"01";
        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__TriggerPublishTimeNotAdvanced.selector);
        protectionActions.triggerPositionProtection(protectionId, oldPublishData);

        freshData = _mockUniquePythUpdateDataAt(LONG_TAKE_PROFIT, armed.armedAt + 1, armed.armedAt);
        vm.prank(TRIGGER_KEEPER);
        uint64 linkedOrderId = protectionActions.triggerPositionProtection(protectionId, freshData);

        _assertTriggered(
            protectionId,
            linkedOrderId,
            PositionProtectionTypes.PositionProtectionTriggerLeg.TakeProfit,
            LONG_TAKE_PROFIT
        );
        assertEq(_orderRecord(linkedOrderId).core.commitBlock, 10_001, "linked close must store the L2 block");
        assertEq(block.number, l1Block, "trigger must not require an L1 block change");
    }

    function test_ArbitrumTriggeredClose_ExecutesInLaterL2BlockWithoutL1BlockChange() public {
        vm.chainId(421_614);
        _mockArbitrumBlockNumber(20_000);
        uint256 l1Block = block.number;

        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 armedAt = protectionViews.getPositionProtection(protectionId).armedAt;
        vm.warp(block.timestamp + 1);
        _mockArbitrumBlockNumber(20_001);
        bytes[] memory triggerData = _mockUniquePythUpdateDataAt(LONG_TAKE_PROFIT, armedAt + 1, armedAt);
        vm.prank(TRIGGER_KEEPER);
        uint64 linkedOrderId = protectionActions.triggerPositionProtection(protectionId, triggerData);
        assertEq(_orderRecord(linkedOrderId).core.commitBlock, 20_001, "close must commit at the trigger L2 block");
        uint64 closeCommittedAt = _orderRecord(linkedOrderId).core.commitTime;

        vm.warp(uint256(closeCommittedAt) + 1);
        bytes[] memory executionData =
            _mockUniquePythUpdateDataAt(LONG_TAKE_PROFIT, closeCommittedAt + 1, closeCommittedAt);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory sameBlock = router.executeOrder(linkedOrderId, executionData);
        assertEq(
            uint8(sameBlock.status), uint8(OrderV3Types.LifecycleStatus.Pending), "same-L2 close must remain pending"
        );
        assertEq(uint8(sameBlock.pendingReason), uint8(OrderV3Types.PendingReason.SameBlock));
        assertEq(router.nextExecuteId(), linkedOrderId, "same-L2 attempt must keep the close queued");

        _mockArbitrumBlockNumber(20_002);
        vm.warp(uint256(closeCommittedAt) + 2);
        executionData = _mockUniquePythUpdateDataAt(LONG_TAKE_PROFIT, closeCommittedAt + 2, closeCommittedAt);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory laterBlock = router.executeOrder(linkedOrderId, executionData);
        assertEq(uint8(laterBlock.status), uint8(OrderV3Types.LifecycleStatus.Executed), "later-L2 close must execute");
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Executed),
            "successful close must terminalize protection"
        );
        assertEq(block.number, l1Block, "close execution must not require an L1 block change");
    }

    function test_ArbitrumOrdinaryOrder_UsesL2BlockForSameBlockExecutionShield() public {
        vm.chainId(421_614);
        _mockArbitrumBlockNumber(30_000);
        uint256 l1Block = block.number;

        vm.prank(BOB);
        uint64 orderId = router.commitOrder(CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0, false);
        assertEq(_orderRecord(orderId).core.commitBlock, 30_000, "ordinary order must store the L2 block");
        uint64 committedAt = _orderRecord(orderId).core.commitTime;

        vm.warp(uint256(committedAt) + 1);
        bytes[] memory executionData = _mockUniquePythUpdateDataAt(MARK_PRICE, committedAt + 1, committedAt);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory sameBlock = router.executeOrder(orderId, executionData);
        assertEq(
            uint8(sameBlock.status), uint8(OrderV3Types.LifecycleStatus.Pending), "same-L2 order must remain pending"
        );
        assertEq(uint8(sameBlock.pendingReason), uint8(OrderV3Types.PendingReason.SameBlock));

        _mockArbitrumBlockNumber(30_001);
        vm.warp(uint256(committedAt) + 2);
        executionData = _mockUniquePythUpdateDataAt(MARK_PRICE, committedAt + 2, committedAt);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory laterBlock = router.executeOrder(orderId, executionData);
        assertEq(uint8(laterBlock.status), uint8(OrderV3Types.LifecycleStatus.Executed), "later-L2 order must execute");
        assertEq(block.number, l1Block, "ordinary order must execute without an L1 block change");
    }

    function test_TriggerUsesArmedOracleTimeWhenSignedTickPredatesWallClockArm() public {
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        uint64 armedOracleTime = engine.lastMarkTime();
        vm.warp(uint256(armedOracleTime) + 5);
        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(_params(LONG_TAKE_PROFIT, 0));
        uint64 armedAt = protectionViews.getPositionProtection(protectionId).armedAt;
        assertLt(armedOracleTime + 1, armedAt);

        vm.roll(block.number + 1);
        vm.warp(uint256(armedAt) + 1);
        bytes32[] memory ids = _basePythFeedIds();
        MockPyth.FeedUpdate[] memory ticks = new MockPyth.FeedUpdate[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            ticks[i] = MockPyth.FeedUpdate(
                ids[i], MockPyth.MockPrice(int64(uint64(LONG_TAKE_PROFIT)), 0, -8, armedOracleTime + 1, armedOracleTime)
            );
        }
        bytes[] memory data = new bytes[](1);
        data[0] = abi.encode(ticks);
        vm.prank(TRIGGER_KEEPER);
        uint64 linkedOrderId = protectionActions.triggerPositionProtection(protectionId, data);
        assertGt(linkedOrderId, 0);
        assertEq(protectionViews.getPositionProtection(protectionId).triggerPublishTime, armedOracleTime + 1);
    }

    function test_TriggeredClose_AppendsToGlobalFifoAndExecutesThroughOrdinaryPath() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);

        vm.prank(BOB);
        router.commitOrder(CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0, false);
        assertEq(router.nextExecuteId(), 1, "foreign order should be queue head");

        uint256 triggerKeeperBefore = clearinghouse.balanceAssets(TRIGGER_KEEPER);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        assertEq(linkedOrderId, 2, "triggered close should consume the next ordinary order id");
        assertEq(router.nextExecuteId(), 1, "triggered close must not jump the foreign head");
        assertEq(router.globalTailOrderId(), linkedOrderId, "triggered close should join the FIFO tail");
        assertEq(_orderRecord(1).nextGlobalOrderId, linkedOrderId, "foreign head should link to close");
        assertEq(_orderRecord(linkedOrderId).prevGlobalOrderId, 1, "close should link back to foreign head");
        assertEq(
            clearinghouse.balanceAssets(TRIGGER_KEEPER) - triggerKeeperBefore,
            router.positionProtectionTriggerBountyAssets(),
            "trigger keeper should be paid exactly once"
        );

        CfdTypes.Order memory closeOrder = _orderRecord(linkedOrderId).core;
        assertEq(closeOrder.account, ALICE, "linked close owner");
        assertEq(closeOrder.sizeDelta, POSITION_SIZE, "linked close should cover the full position");
        assertEq(closeOrder.marginDelta, 0, "linked close margin delta");
        assertEq(
            closeOrder.targetPrice,
            engine.CAP_PRICE(),
            "linked close should use the canonical unbounded LONG-close sentinel"
        );
        assertEq(uint8(closeOrder.side), uint8(CfdTypes.Side.LONG), "linked close side");
        assertTrue(closeOrder.isClose, "linked order should be reduce-only");
        assertEq(router.pendingCloseSize(ALICE), POSITION_SIZE, "linked close aggregate");
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            0,
            "trigger must transfer, not duplicate, the close bounty"
        );

        bytes[] memory nonHeadExecutionData = _mockPythUpdateData(MARK_PRICE);
        vm.prank(EXECUTION_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__OrderNotQueueHead.selector);
        router.executeOrder(linkedOrderId, nonHeadExecutionData);

        bytes[] memory bobExecutionData = _mockPythUpdateData(MARK_PRICE);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(1, bobExecutionData);

        uint256 executionKeeperBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
        bytes[] memory closeExecutionData = _mockPythUpdateData(LONG_TAKE_PROFIT);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(linkedOrderId, closeExecutionData);

        PositionProtectionTypes.PositionProtectionView memory terminal =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(terminal.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Executed),
            "successful linked close should terminalize protection"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "terminal protection should release trade lock");
        assertEq(router.pendingOrderCounts(ALICE), 0, "terminal close should leave no account order");
        assertEq(router.pendingCloseSize(ALICE), 0, "terminal close should clear pending size");
        assertEq(
            clearinghouse.balanceAssets(EXECUTION_KEEPER) - executionKeeperBefore,
            0,
            "close executor should receive the remaining bounty once"
        );
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, 0, "linked close should fully exit the protected position");
    }

    function test_TriggeredClose_ExecutesInDegradedModeBelowSettlementBufferWhileRawSolvent() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);

        uint256 maxLiabilityAssets = _maxLiability();
        uint256 settlementBufferAssets = _settlementBufferTargetAssets(maxLiabilityAssets);
        _drainPoolTo(maxLiabilityAssets);

        assertEq(pool.totalAssets(), maxLiabilityAssets, "setup should retain raw solvency equality");
        assertGt(settlementBufferAssets, 0, "live protection should require a nonzero settlement buffer");
        assertLt(
            pool.totalAssets(),
            maxLiabilityAssets + settlementBufferAssets,
            "setup should leave the live position below the open-admission buffer target"
        );

        stdstore.target(address(engine)).sig("degradedMode()").checked_write(true);
        assertTrue(engine.degradedMode(), "setup should latch risk-off mode");

        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        bytes[] memory executionData = _mockPythUpdateData(LONG_TAKE_PROFIT);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(linkedOrderId, executionData);

        PositionProtectionTypes.PositionProtectionView memory terminal =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(terminal.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Executed),
            "buffer headroom and degraded mode must not block a protective close"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "successful TP should release the trade lock");
        assertEq(router.pendingOrderCounts(ALICE), 0, "successful TP should leave no queued close");
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, 0, "profitable TP should fully close the protected position");
        assertTrue(engine.degradedMode(), "a safety close must not silently clear the risk-off latch");
    }

    function test_ExpiredProtectionAttempt_RelatchesWithZeroBountyAndPaysNoCleaner() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        uint256 executionBountyAssets = 0;
        uint256 actionReserveBefore = clearinghouse.actionReserveAssets(ALICE);
        uint256 cleanerBalanceBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);

        OrderV3Types.ExecutionResult memory result = _expireProtectionAttempt(linkedOrderId, EXECUTION_KEEPER);

        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Failed), "expiry lifecycle status");
        assertEq(uint8(result.terminalReason), uint8(OrderV3Types.TerminalReason.Expired), "expiry reason");
        assertEq(
            clearinghouse.balanceAssets(EXECUTION_KEEPER),
            cleanerBalanceBefore,
            "zero-bounty protection attempt must not credit the cleaner"
        );

        PositionProtectionTypes.PositionProtectionView memory latched =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(latched.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Latched),
            "expired close attempt should relatch"
        );
        assertEq(latched.linkedOrderId, linkedOrderId, "latched protection retains latest attempt history");
        assertEq(protectionViews.activePositionProtectionId(ALICE), protectionId, "latch keeps the trade lock active");
        assertEq(router.pendingOrderCounts(ALICE), 0, "expired attempt should leave no live account order");
        assertEq(router.pendingCloseSize(ALICE), 0, "expired attempt should clear pending close size");
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            executionBountyAssets,
            "relatched protection must have no execution bounty reserve"
        );
        assertEq(
            clearinghouse.actionReserveAssets(ALICE),
            actionReserveBefore,
            "expiry should not change the underlying action reserve"
        );

        OrderV3Types.CompactOutcome memory outcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), linkedOrderId);
        assertEq(uint8(outcome.reason), uint8(OrderV3Types.TerminalReason.Expired), "receipt expiry reason");
        assertEq(
            uint8(outcome.bountyDisposition),
            uint8(OrderV3Types.BountyDisposition.None),
            "receipt should authenticate zero-bounty expiry"
        );
        assertEq(outcome.bountyAssets, executionBountyAssets, "receipt should preserve the bounty amount");
        assertEq(outcome.bountyRecipient, address(0), "zero bounty has no recipient");
        assertFalse(router.lifecycleBook().isProtectionAttempt(linkedOrderId), "terminal receipt should clear marker");
    }

    function test_RetryPositionProtectionClose_IsPermissionlessFreshAndAppendsFifoTail() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 firstOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        CfdTypes.Order memory firstOrder = _orderRecord(firstOrderId).core;
        uint64 firstValidUntil = router.lifecycleBook().orderTiming(firstOrderId).executionDeadline;
        PositionProtectionTypes.PositionProtectionView memory triggered =
            protectionViews.getPositionProtection(protectionId);

        _expireProtectionAttempt(firstOrderId, EXECUTION_KEEPER);

        vm.prank(BOB);
        uint64 foreignOrderId = router.commitOrder(CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0, false);
        assertEq(router.nextExecuteId(), foreignOrderId, "foreign order should become the FIFO head");

        vm.deal(CAROL, 1);
        vm.prank(CAROL);
        (bool payableRetrySucceeded,) = address(protectionActions).call{value: 1}(
            abi.encodeCall(IPositionProtectionActions.retryPositionProtectionClose, (protectionId))
        );
        assertFalse(payableRetrySucceeded, "retry must remain nonpayable");
        assertEq(address(protectionBook).balance, 0, "rejected ETH must never enter the Book");

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);

        assertGt(retryOrderId, firstOrderId, "retry should receive a fresh order id");
        assertEq(router.nextExecuteId(), foreignOrderId, "retry must not jump the existing FIFO head");
        assertEq(router.globalTailOrderId(), retryOrderId, "retry should append at the global tail");
        assertEq(_orderRecord(foreignOrderId).nextGlobalOrderId, retryOrderId, "foreign head should point to retry");
        assertEq(_orderRecord(retryOrderId).prevGlobalOrderId, foreignOrderId, "retry should point to prior tail");

        CfdTypes.Order memory retryOrder = _orderRecord(retryOrderId).core;
        OrderV3Types.ExecutionBounds memory retryBounds = router.lifecycleBook().pendingPolicy(retryOrderId);
        assertGt(retryOrder.commitTime, firstOrder.commitTime, "retry should use a fresh commit clock");
        assertEq(retryOrder.commitTime, block.timestamp, "retry commit time");
        assertEq(retryOrder.commitBlock, block.number, "retry commit block");
        assertGt(
            router.lifecycleBook().orderTiming(retryOrderId).executionDeadline,
            firstValidUntil,
            "retry should receive a fresh validity window"
        );
        assertEq(
            router.lifecycleBook().orderTiming(retryOrderId).executionDeadline,
            retryOrder.commitTime + uint64(router.maxExecutionWindowSeconds()),
            "retry deadline should derive from its own commit time"
        );
        assertTrue(
            router.lifecycleBook().isProtectionAttempt(retryOrderId), "retry should carry protected-attempt marker"
        );

        PositionProtectionTypes.PositionProtectionView memory retried =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(retried.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "retry should install one live child"
        );
        assertEq(retried.linkedOrderId, retryOrderId, "retry should become the latest linked order");
        assertEq(_orderRecord(retryOrderId).executionBountyAssets, 0, "retry close remains zero bounty");
        assertEq(uint8(retried.triggeredLeg), uint8(triggered.triggeredLeg), "retry must preserve trigger leg");
        assertEq(retried.triggerMarkPrice, triggered.triggerMarkPrice, "retry must preserve trigger mark");
        assertEq(retried.triggerPublishTime, triggered.triggerPublishTime, "retry must preserve trigger publish time");

        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionNotLatched.selector);
        protectionActions.retryPositionProtectionClose(protectionId);
        assertEq(router.pendingOrderCounts(ALICE), 1, "double retry must not create another child");
    }

    function test_ProtectionCloseLimits_PropagateToTriggeredCloseAndPermissionlessRetry() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, 0);
        params.closeLimits = PositionProtectionTypes.CloseFinancialLimits({
            maxExecutionNotionalAssets: 12_345e6,
            maxGrossAccountDebitAssets: 9876e6,
            maxActionChargeAssets: 4321e6,
            maxExplicitFeesAssets: 1234e6
        });

        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(params);
        _assertStoredCloseLimits(protectionId, params.closeLimits);

        uint64 firstOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        _assertPendingCloseLimits(firstOrderId, params.closeLimits);
        _expireProtectionAttempt(firstOrderId, EXECUTION_KEEPER);

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        _assertStoredCloseLimits(protectionId, params.closeLimits);
        _assertPendingCloseLimits(retryOrderId, params.closeLimits);
    }

    function test_SelfTriggerExcludesExecutionCarryFromCloseBounds() public {
        _startRecordingLogs();
        // Self-triggering defers carry to the linked close; execution-time carry is excluded from debit bounds so
        // accrued holding carry cannot brick or toggle a take-profit/stop-loss close, while still collected and
        // reported on the linked close receipt.
        uint64 orderId = _selfTriggerWithAccruedCarry(0);
        bytes[] memory updateData = _mockPythUpdateData(LONG_TAKE_PROFIT);
        uint256 carry = _expectedIndexedCarryAssets(ALICE);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(orderId, updateData);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed));
        OrderV3Types.OrderReceipt memory receipt =
            _verifiedReceipt(IOrderLifecycleBook(address(router.lifecycleBook())), orderId);
        assertEq(receipt.economics.carryAssets, int256(carry));
        assertGe(receipt.economics.grossAccountDebitAssets, carry);
        (uint256 size,,,,,,) = engine.positions(ALICE);
        assertEq(size, 0);
    }

    function test_SelfTriggerReportsCarryInLinkedCloseReceipt() public {
        _startRecordingLogs();
        uint64 orderId = _selfTriggerWithAccruedCarry(type(uint256).max);
        bytes[] memory updateData = _mockPythUpdateData(LONG_TAKE_PROFIT);
        uint256 carry = _expectedIndexedCarryAssets(ALICE);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(orderId, updateData);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed));
        OrderV3Types.OrderReceipt memory receipt =
            _verifiedReceipt(IOrderLifecycleBook(address(router.lifecycleBook())), orderId);
        assertEq(receipt.economics.carryAssets, int256(carry));
        assertGe(receipt.economics.grossAccountDebitAssets, carry);
        (uint256 size,,,,,,) = engine.positions(ALICE);
        assertEq(size, 0);
    }

    function _selfTriggerWithAccruedCarry(
        uint256 maxGrossDebit
    ) private returns (uint64 orderId) {
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, 0);
        params.closeLimits.maxGrossAccountDebitAssets = maxGrossDebit;
        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(params);
        uint256 bounty = protectionViews.getPositionProtection(protectionId).triggerBountyAssets;
        assertGt(bounty, 0);

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _mockPythUpdateData(LONG_TAKE_PROFIT);
        bytes[] memory updateData = _livePriceData(LONG_TAKE_PROFIT);
        uint256 carry = _expectedIndexedCarryAssets(ALICE);
        assertGt(carry, 0);
        uint256 balance = _settlementBalance(ALICE);
        uint256 free = _freeSettlementAssets(ALICE);
        uint256 pledge = clearinghouse.pnlPledgeAssets(ALICE);
        vm.prank(ALICE);
        orderId = protectionActions.triggerPositionProtection(protectionId, updateData);
        assertEq(_settlementBalance(ALICE), balance);
        assertEq(_freeSettlementAssets(ALICE), free + bounty);
        assertEq(clearinghouse.pnlPledgeAssets(ALICE), pledge);
        assertEq(_expectedIndexedCarryAssets(ALICE), carry);
    }

    function test_ProtectionCloseLimits_ExcessExecutionNotionalFailsWithoutSettlingPosition() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, 0);
        uint256 expectedNotionalAssets = (POSITION_SIZE * LONG_TAKE_PROFIT) / 1e20;
        params.closeLimits.maxExecutionNotionalAssets = expectedNotionalAssets - 1;

        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(params);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        _assertPendingCloseLimits(linkedOrderId, params.closeLimits);

        uint256 balanceBefore = clearinghouse.balanceAssets(ALICE);
        uint256 actionReserveBefore = clearinghouse.actionReserveAssets(ALICE);
        bytes[] memory executionData = _mockPythUpdateData(LONG_TAKE_PROFIT);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(linkedOrderId, executionData);

        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Failed), "bounded close must fail");
        assertEq(
            uint8(result.terminalReason),
            uint8(OrderV3Types.TerminalReason.ConstraintViolation),
            "financial bound must cause typed failure"
        );
        OrderV3Types.CompactOutcome memory outcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), linkedOrderId);
        assertEq(
            uint8(outcome.failedConstraint),
            uint8(OrderV3Types.ConstraintKind.ExecutionNotional),
            "receipt must identify the exceeded ceiling"
        );
        assertEq(
            outcome.failureSelector,
            ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
            "receipt must preserve the typed policy error"
        );
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, POSITION_SIZE, "rejected close must leave the position open");
        assertEq(clearinghouse.balanceAssets(ALICE), balanceBefore, "rejected close must not debit settlement");
        assertEq(
            clearinghouse.actionReserveAssets(ALICE),
            actionReserveBefore,
            "rejected close must not consume action reserve"
        );
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Latched),
            "failed protected close must relatch for a trader-authorized retry"
        );
    }

    function test_ProtectionCloseLimits_OnlyOwnerCanAmendLatchedLimitsForNextRetry() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, 0);
        params.closeLimits.maxExecutionNotionalAssets = 1e6;

        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(params);
        PositionProtectionTypes.CloseFinancialLimits memory amendedLimits = PositionProtectionTypes.CloseFinancialLimits({
            maxExecutionNotionalAssets: 25_000e6,
            maxGrossAccountDebitAssets: 25_000e6,
            maxActionChargeAssets: 25_000e6,
            maxExplicitFeesAssets: 25_000e6
        });

        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionNotLatched.selector);
        protectionActions.amendLatchedPositionProtectionCloseLimits(protectionId, amendedLimits);

        uint64 firstOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        _expireProtectionAttempt(firstOrderId, EXECUTION_KEEPER);
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Latched),
            "first attempt must relatch before amendment"
        );

        vm.prank(TRIGGER_KEEPER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        protectionActions.amendLatchedPositionProtectionCloseLimits(protectionId, amendedLimits);
        _assertStoredCloseLimits(protectionId, params.closeLimits);

        vm.prank(ALICE);
        protectionActions.amendLatchedPositionProtectionCloseLimits(protectionId, amendedLimits);
        _assertStoredCloseLimits(protectionId, amendedLimits);

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        _assertPendingCloseLimits(retryOrderId, amendedLimits);

        bytes[] memory executionData = _mockPythUpdateData(LONG_TAKE_PROFIT);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(retryOrderId, executionData);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed), "amended retry must execute");
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, 0, "amended retry must close the protected position");
    }

    function test_ProtectionCloseLimits_PendingCloseKeepsOriginalLimitsAndRetryUsesAmendment() public {
        _startRecordingLogs();
        _open(ALICE, CfdTypes.Side.LONG, POSITION_SIZE, POSITION_MARGIN_ASSETS, MARK_PRICE);
        PositionProtectionTypes.PositionProtectionParams memory params = _params(LONG_TAKE_PROFIT, 0);
        params.closeLimits.maxExecutionNotionalAssets = 1e6;
        vm.prank(ALICE);
        uint64 protectionId = protectionActions.createPositionProtection(params);
        uint64 pendingOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);

        PositionProtectionTypes.CloseFinancialLimits memory amendedLimits = PositionProtectionTypes.CloseFinancialLimits({
            maxExecutionNotionalAssets: 25_000e6,
            maxGrossAccountDebitAssets: 20_000e6,
            maxActionChargeAssets: 15_000e6,
            maxExplicitFeesAssets: 10_000e6
        });
        vm.prank(CAROL);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__Unauthorized.selector);
        protectionActions.amendLatchedPositionProtectionCloseLimits(protectionId, amendedLimits);

        vm.prank(ALICE);
        protectionActions.amendLatchedPositionProtectionCloseLimits(protectionId, amendedLimits);
        _assertStoredCloseLimits(protectionId, amendedLimits);
        _assertPendingCloseLimits(pendingOrderId, params.closeLimits);

        _expireProtectionAttempt(pendingOrderId, EXECUTION_KEEPER);
        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        _assertPendingCloseLimits(retryOrderId, amendedLimits);

        bytes[] memory executionData = _mockPythUpdateData(LONG_TAKE_PROFIT);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(retryOrderId, executionData);
        assertEq(
            uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed), "retry with amended limits executes"
        );
    }

    function test_ProtectionCloseLimits_TriggeredAmendmentRequiresOnlyTheLinkedOrder() public {
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        PositionProtectionTypes.CloseFinancialLimits memory original =
            protectionViews.closeFinancialLimits(protectionId);
        PositionProtectionTypes.CloseFinancialLimits memory proposed = _params(LONG_TAKE_PROFIT, 0).closeLimits;
        proposed.maxExplicitFeesAssets = 1e6;

        vm.mockCall(
            address(router),
            abi.encodeWithSignature("accountHeadOrderId(address)", ALICE),
            abi.encode(linkedOrderId + 1)
        );
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__PendingOrdersExist.selector);
        protectionActions.amendLatchedPositionProtectionCloseLimits(protectionId, proposed);
        vm.clearMockedCalls();

        vm.mockCall(
            address(router), abi.encodeWithSignature("pendingOrderCounts(address)", ALICE), abi.encode(uint256(2))
        );
        vm.prank(ALICE);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__PendingOrdersExist.selector);
        protectionActions.amendLatchedPositionProtectionCloseLimits(protectionId, proposed);
        vm.clearMockedCalls();

        _assertStoredCloseLimits(protectionId, original);
        _assertPendingCloseLimits(linkedOrderId, original);
    }

    function test_RetryPositionProtectionClose_StaleOldAttemptCallbacksCannotMutateReplacement() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 oldOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        uint256 executionBountyAssets = 0;
        _expireProtectionAttempt(oldOrderId, EXECUTION_KEEPER);

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);

        vm.startPrank(address(router));
        protectionBook.afterOrderTerminal(oldOrderId, ALICE, IOrderRouterAccounting.OrderStatus.Executed);
        bool retained =
            protectionBook.handleFailedProtectionAttempt(oldOrderId, ALICE, OrderV3Types.TerminalReason.Expired);
        vm.stopPrank();

        assertFalse(retained, "obsolete failed-attempt callback must be ignored");
        PositionProtectionTypes.PositionProtectionView memory replacement =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(replacement.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "obsolete terminal callback must not resolve the replacement attempt"
        );
        assertEq(replacement.linkedOrderId, retryOrderId, "obsolete callbacks must not restore the old attempt");
        assertEq(
            protectionViews.activePositionProtectionId(ALICE), protectionId, "replacement must keep the trade lock"
        );
        assertFalse(router.lifecycleBook().isProtectionAttempt(oldOrderId), "old attempt marker must stay cleared");
        assertTrue(
            router.lifecycleBook().isProtectionAttempt(retryOrderId), "replacement attempt marker must stay live"
        );
        assertEq(router.pendingOrderCounts(ALICE), 1, "obsolete callbacks must not unlink the replacement");
        assertEq(
            _orderRecord(retryOrderId).executionBountyAssets, executionBountyAssets, "replacement stays zero bounty"
        );
    }

    function test_RetryPositionProtectionClose_OracleWindowStartsStrictlyAfterFreshCommit() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 oldOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        CfdTypes.Order memory oldOrder = _orderRecord(oldOrderId).core;
        _expireProtectionAttempt(oldOrderId, EXECUTION_KEEPER);

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        CfdTypes.Order memory retryOrder = _orderRecord(retryOrderId).core;
        assertGt(retryOrder.commitTime, oldOrder.commitTime + 1, "retry must start after the old oracle window tick");

        vm.warp(uint256(retryOrder.commitTime) + 1);
        vm.roll(block.number + 1);

        bytes[] memory oldWindowData =
            _mockUniquePythUpdateDataAt(MARK_PRICE, oldOrder.commitTime + 1, oldOrder.commitTime);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(retryOrderId, oldWindowData);
        assertEq(result.orderId, retryOrderId);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Pending));
        assertEq(uint8(result.pendingReason), uint8(OrderV3Types.PendingReason.HistoricalPriceUnavailable));

        bytes[] memory commitBoundaryData =
            _mockUniquePythUpdateDataAt(MARK_PRICE, retryOrder.commitTime, retryOrder.commitTime - 1);
        vm.prank(EXECUTION_KEEPER);
        result = router.executeOrder(retryOrderId, commitBoundaryData);
        assertEq(result.orderId, retryOrderId);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Pending));
        assertEq(uint8(result.pendingReason), uint8(OrderV3Types.PendingReason.HistoricalPriceUnavailable));

        assertEq(router.nextExecuteId(), retryOrderId, "ticks at or before the retry commit must leave it pending");
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "rejected old-window ticks must preserve the live retry"
        );

        bytes[] memory firstValidTickData =
            _mockUniquePythUpdateDataAt(MARK_PRICE, retryOrder.commitTime + 1, retryOrder.commitTime);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(retryOrderId, firstValidTickData);

        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Executed),
            "first strictly post-retry tick must execute"
        );
    }

    function test_RetryPositionProtectionClose_OracleWindowIncludesFreshDeadlineButNotLaterTicks() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 oldOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        _expireProtectionAttempt(oldOrderId, EXECUTION_KEEPER);

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        CfdTypes.Order memory retryOrder = _orderRecord(retryOrderId).core;
        uint64 settlementDeadline =
            uint64(uint256(retryOrder.commitTime) + router.pletherOracle().orderSettlementWindow());

        vm.warp(uint256(settlementDeadline) + 1);
        vm.roll(block.number + 1);

        bytes[] memory afterDeadlineData =
            _mockUniquePythUpdateDataAt(MARK_PRICE, settlementDeadline + 1, retryOrder.commitTime);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(retryOrderId, afterDeadlineData);
        assertEq(result.orderId, retryOrderId);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Pending));
        assertEq(uint8(result.pendingReason), uint8(OrderV3Types.PendingReason.HistoricalPriceUnavailable));

        assertEq(router.nextExecuteId(), retryOrderId, "post-deadline tick must leave the retry pending");
        assertTrue(
            router.lifecycleBook().isProtectionAttempt(retryOrderId), "rejected tick must keep retry attribution"
        );

        bytes[] memory deadlineData = _mockUniquePythUpdateDataAt(MARK_PRICE, settlementDeadline, retryOrder.commitTime);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(retryOrderId, deadlineData);

        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Executed),
            "tick exactly at the retry settlement deadline must execute"
        );
    }

    function test_RetryPositionProtectionClose_PriceRecoveryDoesNotCancelLatchedIntent() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 firstOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        _expireProtectionAttempt(firstOrderId, EXECUTION_KEEPER);

        _refreshMark(MARK_PRICE);
        assertGt(MARK_PRICE, LONG_TAKE_PROFIT, "fixture should move back across the original TP threshold");

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        assertEq(
            protectionViews.getPositionProtection(protectionId).triggerMarkPrice,
            LONG_TAKE_PROFIT,
            "price recovery must not rewrite the latched trigger"
        );

        uint256 executionBountyAssets = 0;
        uint256 executorBalanceBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
        bytes[] memory executionData = _mockPythUpdateData(MARK_PRICE);
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(retryOrderId, executionData);

        PositionProtectionTypes.PositionProtectionView memory executed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(executed.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Executed),
            "fresh attempt should eventually execute despite price recovery"
        );
        assertEq(executed.triggerMarkPrice, LONG_TAKE_PROFIT, "terminal protection keeps original trigger evidence");
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "successful retry should release trade lock");
        assertEq(
            clearinghouse.balanceAssets(EXECUTION_KEEPER) - executorBalanceBefore,
            executionBountyAssets,
            "successful retry should pay the original bounty exactly once"
        );
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "success should clear bounty reserve");
        assertEq(clearinghouse.actionReserveAssets(ALICE), 0, "success should consume the action reserve");
        OrderV3Types.CompactOutcome memory outcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), retryOrderId);
        assertEq(uint8(outcome.reason), uint8(OrderV3Types.TerminalReason.Executed), "successful retry receipt");
        assertEq(uint8(outcome.bountyDisposition), uint8(OrderV3Types.BountyDisposition.None), "paid disposition");
        assertEq(outcome.bountyRecipient, address(0), "receipt bounty recipient");
        assertEq(outcome.bountyAssets, executionBountyAssets, "receipt bounty amount");
        assertFalse(router.lifecycleBook().isProtectionAttempt(retryOrderId), "success should clear attempt marker");
        (uint256 remainingSize,,,,,,) = engine.positions(ALICE);
        assertEq(remainingSize, 0, "successful retry should fully close the position");
    }

    function test_MismatchedProtectionExpiry_RelatchesAndRetries() public {
        _assertMismatchedProtectionExpiry(0, 0, CfdTypes.Side.LONG);
    }

    function testFuzz_MismatchedProtectionExpiry_AllCleanupRoutes(
        uint8 anomalySeed,
        uint8 routeSeed,
        bool shortSide
    ) public {
        _assertMismatchedProtectionExpiry(
            uint8(bound(anomalySeed, 0, 5)),
            uint8(bound(routeSeed, 0, 2)),
            shortSide ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG
        );
    }

    function _assertMismatchedProtectionExpiry(
        uint8 anomaly,
        uint8 route,
        CfdTypes.Side side
    ) internal {
        _startRecordingLogs();
        uint256 triggerPrice = side == CfdTypes.Side.LONG ? LONG_TAKE_PROFIT : SHORT_TAKE_PROFIT;
        uint64 protectionId = _createSingleLegProtection(side, triggerPrice, 0);
        uint64 attemptId = _triggerAt(protectionId, triggerPrice);
        _damageProtectionAttemptReservation(attemptId, anomaly);
        bytes32 bucketsBefore = keccak256(abi.encode(clearinghouse.getAccountAssetBuckets(ALICE)));
        uint256 keeperBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
        uint256 triggerKeeperBefore = clearinghouse.balanceAssets(TRIGGER_KEEPER);
        bytes32 limitsBefore = keccak256(abi.encode(protectionViews.closeFinancialLimits(protectionId)));
        vm.warp(uint256(router.lifecycleBook().orderTiming(attemptId).executionDeadline) + 1);
        vm.prank(EXECUTION_KEEPER);
        if (route == 0) {
            router.expireOrder(attemptId);
        } else if (route == 1) {
            router.executeOrder(attemptId, new bytes[](0));
        } else {
            OrderV3Types.BatchResult memory batch = router.executeOrderBatch(attemptId, new bytes[](0));
            assertEq(batch.terminalCount, 1, "batch removes the expired head");
        }
        OrderV3Types.CompactOutcome memory outcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), attemptId);
        assertEq(uint8(outcome.reason), uint8(OrderV3Types.TerminalReason.ExpiredReservationMismatch));
        assertEq(uint8(outcome.status), uint8(OrderV3Types.LifecycleStatus.Failed));
        assertEq(outcome.bountyAssets, 0, "recovery cannot fabricate a refund");
        assertEq(uint8(outcome.bountyDisposition), uint8(OrderV3Types.BountyDisposition.None));
        assertEq(keccak256(abi.encode(clearinghouse.getAccountAssetBuckets(ALICE))), bucketsBefore);
        assertEq(clearinghouse.balanceAssets(EXECUTION_KEEPER), keeperBefore, "no cleaner payout");
        assertEq(clearinghouse.balanceAssets(TRIGGER_KEEPER), triggerKeeperBefore, "trigger paid only once");
        assertFalse(router.lifecycleBook().isProtectionAttempt(attemptId), "terminal lifecycle marker cleared");
        assertEq(router.pendingOrderCounts(ALICE), 0);
        assertEq(router.pendingCloseSize(ALICE), 0);
        assertEq(router.accountHeadOrderId(ALICE), 0);
        PositionProtectionTypes.PositionProtectionView memory latched =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(latched.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Latched),
            "surviving position retains retry"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), protectionId);
        assertEq(latched.triggerMarkPrice, triggerPrice, "trigger mandate retained");
        assertEq(keccak256(abi.encode(protectionViews.closeFinancialLimits(protectionId))), limitsBefore);
        IMarginClearinghouse.BountyReservation memory oldRecord =
            clearinghouse.getBountyReservation(IMarginClearinghouse.BountyKind.Order, attemptId);
        if (anomaly >= 3) {
            assertEq(uint8(oldRecord.state), uint8(IMarginClearinghouse.BountyReservationState.Quarantined));
        }
        if (anomaly == 2) {
            assertEq(oldRecord.account, address(0xBAD), "foreign ownership remains intact");
        }
        bytes32 oldRecordHash = keccak256(abi.encode(oldRecord));
        vm.expectRevert(IOrderRouterErrors.OrderRouter__OrderNotPending.selector);
        router.expireOrder(attemptId);

        _assertProtectionRetryCloses(protectionId, attemptId, triggerPrice, oldRecordHash);
    }

    function _assertProtectionRetryCloses(
        uint64 protectionId,
        uint64 attemptId,
        uint256 triggerPrice,
        bytes32 oldRecordHash
    ) internal {
        vm.prank(CAROL);
        uint64 retryId = protectionActions.retryPositionProtectionClose(protectionId);
        assertGt(retryId, attemptId, "fresh child identity");
        assertEq(
            keccak256(abi.encode(clearinghouse.getBountyReservation(IMarginClearinghouse.BountyKind.Order, attemptId))),
            oldRecordHash,
            "retry does not rewrite disputed old record"
        );
        assertEq(clearinghouse.getBountyReservation(IMarginClearinghouse.BountyKind.Order, retryId).amountAssets, 0);
        vm.prank(address(router));
        protectionBook.afterOrderTerminal(attemptId, ALICE, IOrderRouterAccounting.OrderStatus.Failed);
        assertEq(
            protectionViews.getPositionProtection(protectionId).linkedOrderId,
            retryId,
            "stale callback cannot remove retry"
        );
        bytes[] memory retryData = _mockPythUpdateData(triggerPrice);
        vm.prank(EXECUTION_KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(retryId, retryData);
        assertEq(
            uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed), "retry can close unchanged position"
        );
        (uint256 remaining,,,,,,) = engine.positions(ALICE);
        assertEq(remaining, 0);
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Executed)
        );
    }

    function testFuzz_MismatchedProtectionExpiry_ChangedPositionStillFails(
        uint8 changeSeed
    ) public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 attemptId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        uint256 change = bound(changeSeed, 0, 2);
        // Model an out-of-band size/side change through the trusted Engine test helper.
        _close(ALICE, CfdTypes.Side.LONG, change == 0 ? POSITION_SIZE / 2 : POSITION_SIZE, LONG_TAKE_PROFIT);
        if (change == 2) {
            _open(ALICE, CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, LONG_TAKE_PROFIT);
        }
        _damageProtectionAttemptReservation(attemptId, 0);
        vm.warp(uint256(router.lifecycleBook().orderTiming(attemptId).executionDeadline) + 1);
        router.expireOrder(attemptId);
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Failed)
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0);
        assertEq(router.pendingOrderCounts(ALICE), 0);
        assertEq(router.pendingCloseSize(ALICE), 0);
        assertEq(
            uint8(_verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), attemptId).reason),
            uint8(OrderV3Types.TerminalReason.ExpiredReservationMismatch)
        );
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ProtectionNotFound.selector);
        protectionActions.retryPositionProtectionClose(protectionId);
    }

    function test_MismatchedProtectionExpiry_ReceiptFailureRollsBackRelatchAndCleanup() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 attemptId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        _damageProtectionAttemptReservation(attemptId, 3);
        vm.warp(uint256(router.lifecycleBook().orderTiming(attemptId).executionDeadline) + 1);
        bytes32 beforeState = _protectionRecoveryStateHash(protectionId, attemptId);
        vm.mockCallRevert(
            address(router.lifecycleBook()),
            abi.encodeWithSelector(IOrderLifecycleBook.finalize.selector),
            bytes("forced receipt failure")
        );
        vm.expectRevert(bytes("forced receipt failure"));
        router.expireOrder(attemptId);
        vm.clearMockedCalls();
        assertEq(
            _protectionRecoveryStateHash(protectionId, attemptId),
            beforeState,
            "receipt failure restores all lifecycle and accounting state"
        );
        assertTrue(router.lifecycleBook().isProtectionAttempt(attemptId));
        router.expireOrder(attemptId);
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Latched)
        );
        _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), attemptId);
    }

    // Synthetic corruption tests recovery behavior; these fixtures do not imply public callers can corrupt the ledger.
    function _damageProtectionAttemptReservation(
        uint64 attemptId,
        uint8 anomaly
    ) internal {
        vm.record();
        clearinghouse.getBountyReservation(IMarginClearinghouse.BountyKind.Order, attemptId);
        (bytes32[] memory slots,) = vm.accesses(address(clearinghouse));
        if (anomaly == 0) {
            vm.prank(address(router));
            clearinghouse.takeBountyReservation(ALICE, IMarginClearinghouse.BountyKind.Order, attemptId);
        } else if (anomaly == 1) {
            vm.store(address(clearinghouse), slots[0], bytes32(0));
            vm.store(address(clearinghouse), bytes32(uint256(slots[0]) + 1), bytes32(0));
        } else if (anomaly == 2) {
            uint256 word = uint256(vm.load(address(clearinghouse), slots[0]));
            vm.store(
                address(clearinghouse),
                slots[0],
                bytes32((word & ~uint256(type(uint160).max)) | uint160(address(0xBAD)))
            );
        } else if (anomaly == 3) {
            bytes32 fundingSlot = bytes32(uint256(slots[0]) + 1);
            vm.store(
                address(clearinghouse),
                fundingSlot,
                bytes32(uint256(vm.load(address(clearinghouse), fundingSlot)) + (uint256(1) << 8))
            );
        } else if (anomaly == 4) {
            vm.record();
            router.lifecycleBook().pendingIntent(attemptId);
            (bytes32[] memory intentSlots,) = vm.accesses(address(router.lifecycleBook()));
            vm.store(address(router.lifecycleBook()), bytes32(uint256(intentSlots[0]) + 3), bytes32(uint256(1)));
        } else {
            vm.store(
                address(clearinghouse),
                slots[0],
                bytes32(uint256(vm.load(address(clearinghouse), slots[0])) + (uint256(1) << 160))
            );
        }
    }

    function test_FailedProtectionAttempt_PositionMismatchFailsAndPaysCleanerExactlyOnce() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        uint256 executionBountyAssets = 0;

        CfdTypes.Order memory outOfBandPartialClose = CfdTypes.Order({
            account: ALICE,
            sizeDelta: 100e18,
            marginDelta: 0,
            targetPrice: engine.CAP_PRICE(),
            commitTime: uint64(block.timestamp - 1),
            commitBlock: uint64(block.number - 1),
            orderId: type(uint64).max,
            side: CfdTypes.Side.LONG,
            isClose: true
        });
        uint256 poolDepthAssets = pool.totalAssets();
        vm.prank(address(router));
        engine.processOrderTyped(outOfBandPartialClose, MARK_PRICE, poolDepthAssets, uint64(block.timestamp));
        (uint256 mismatchedSize,,,,,,) = engine.positions(ALICE);
        assertEq(mismatchedSize, POSITION_SIZE - 100e18, "fixture should change the protected position size");

        uint256 cleanerBalanceBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
        _expireProtectionAttempt(linkedOrderId, EXECUTION_KEEPER);

        PositionProtectionTypes.PositionProtectionView memory failed =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(failed.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Failed),
            "mismatched position should terminally fail protection"
        );
        assertEq(protectionViews.activePositionProtectionId(ALICE), 0, "terminal mismatch should clear active id");
        assertEq(
            clearinghouse.balanceAssets(EXECUTION_KEEPER) - cleanerBalanceBefore,
            executionBountyAssets,
            "mismatch cleaner should receive the child bounty exactly once"
        );
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "mismatch should clear reserve view");
        assertEq(clearinghouse.actionReserveAssets(ALICE), 0, "mismatch payout should consume the action reserve");

        OrderV3Types.CompactOutcome memory outcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), linkedOrderId);
        assertEq(uint8(outcome.reason), uint8(OrderV3Types.TerminalReason.Expired), "mismatch receipt reason");
        assertEq(uint8(outcome.bountyDisposition), uint8(OrderV3Types.BountyDisposition.None), "paid receipt");
        assertEq(outcome.bountyRecipient, address(0), "cleaner receipt recipient");
        assertEq(outcome.bountyAssets, executionBountyAssets, "cleaner receipt bounty");
        assertFalse(router.lifecycleBook().isProtectionAttempt(linkedOrderId), "mismatch should clear attempt marker");
    }

    function test_RetryPositionProtectionClose_StaysZeroBountyAfterTriggerConfigChangeWithoutFreshFunds() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        _withdrawAllFreeSettlement(ALICE);
        uint64 firstOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        uint256 originalBountyAssets = 0;
        _expireProtectionAttempt(firstOrderId, EXECUTION_KEEPER);

        uint256 actionReserveBefore = clearinghouse.actionReserveAssets(ALICE);
        assertEq(actionReserveBefore, originalBountyAssets, "expired close must retain no bounty reserve");
        assertEq(_freeSettlementAssets(ALICE), 0, "fixture should leave no fresh retry funding");

        IOrderRouterAdminHost.RouterConfig memory config = _routerConfig();
        config.positionProtectionTriggerBountyAssets += 100_000;
        _setRouterConfig(config);

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);

        assertEq(
            _orderRecord(retryOrderId).executionBountyAssets,
            originalBountyAssets,
            "retry child must remain zero bounty"
        );
        assertEq(
            router.lifecycleBook().pendingIntent(retryOrderId).executionBountyAssets,
            originalBountyAssets,
            "lifecycle intent should authenticate zero bounty"
        );
        assertEq(
            router.getAccountReservations(ALICE).executionBountyAssets,
            originalBountyAssets,
            "trigger config change must not create an execution reserve"
        );
        assertEq(clearinghouse.actionReserveAssets(ALICE), actionReserveBefore, "retry should not alter reserve amount");
        assertEq(_freeSettlementAssets(ALICE), 0, "retry should not debit unavailable free settlement");
    }

    function test_Batch_ExpiredProtectionHeadRelatchesAndLaterOrderExecutes() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 linkedOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        uint64 linkedValidUntil = router.lifecycleBook().orderTiming(linkedOrderId).executionDeadline;

        vm.warp(block.timestamp + 30);
        vm.prank(BOB);
        uint64 bobOrderId = router.commitOrder(CfdTypes.Side.SHORT, POSITION_SIZE, POSITION_MARGIN_ASSETS, 0, false);
        CfdTypes.Order memory bobOrder = _orderRecord(bobOrderId).core;
        assertEq(router.nextExecuteId(), linkedOrderId, "protection attempt should be the global head");

        vm.warp(uint256(linkedValidUntil) + 1);
        vm.roll(block.number + 1);
        uint256 bobPublishTime = uint256(bobOrder.commitTime) + 1;
        baseMockPyth.setAllUniquePrices(
            _basePythFeedIds(), int64(uint64(MARK_PRICE)), 0, int32(-8), bobPublishTime, bobPublishTime - 1
        );
        bytes[] memory executionData = new bytes[](1);
        executionData[0] = abi.encode(MARK_PRICE);

        vm.prank(EXECUTION_KEEPER);
        router.executeOrderBatch(bobOrderId, executionData);

        PositionProtectionTypes.PositionProtectionView memory latched =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint8(latched.status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Latched),
            "batch cleanup should relatch expired protection head"
        );
        assertEq(latched.linkedOrderId, linkedOrderId, "batch cleanup should retain last attempt identity");
        OrderV3Types.CompactOutcome memory protectionOutcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), linkedOrderId);
        assertEq(
            uint8(protectionOutcome.bountyDisposition),
            uint8(OrderV3Types.BountyDisposition.None),
            "batch head receipt should retain bounty"
        );
        assertEq(
            uint8(_verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), bobOrderId).status),
            uint8(OrderV3Types.LifecycleStatus.Executed),
            "later target should execute in the same batch"
        );
        assertEq(router.nextExecuteId(), 0, "batch should advance beyond both orders");
        (uint256 bobSize,,,,,,) = engine.positions(BOB);
        assertEq(bobSize, POSITION_SIZE, "later account order should reach the Engine");
    }

    function test_RepeatedProtectionAttemptExpiryRetry_ConservesSingleBounty() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 attemptOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        uint256 executionBountyAssets = 0;
        uint256 freeSettlementBefore = _freeSettlementAssets(ALICE);
        uint256 actionReserveBefore = clearinghouse.actionReserveAssets(ALICE);

        for (uint256 i; i < 2; ++i) {
            uint256 cleanerBalanceBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
            _expireProtectionAttempt(attemptOrderId, EXECUTION_KEEPER);

            PositionProtectionTypes.PositionProtectionView memory latched =
                protectionViews.getPositionProtection(protectionId);
            assertEq(
                uint8(latched.status),
                uint8(PositionProtectionTypes.PositionProtectionStatus.Latched),
                "each expiry should return to the durable latch"
            );
            assertEq(
                clearinghouse.balanceAssets(EXECUTION_KEEPER),
                cleanerBalanceBefore,
                "expiry cleaner should remain unpaid on every cycle"
            );
            assertEq(_freeSettlementAssets(ALICE), freeSettlementBefore, "cycles must not change free settlement");
            assertEq(
                clearinghouse.actionReserveAssets(ALICE),
                actionReserveBefore,
                "cycles must not duplicate or consume reserved settlement"
            );
            assertEq(
                router.getAccountReservations(ALICE).executionBountyAssets,
                executionBountyAssets,
                "exactly one execution bounty should remain reserved"
            );

            uint64 previousOrderId = attemptOrderId;
            vm.prank(CAROL);
            attemptOrderId = protectionActions.retryPositionProtectionClose(protectionId);
            assertGt(attemptOrderId, previousOrderId, "each attempt should receive a new id");
            assertEq(
                _orderRecord(attemptOrderId).executionBountyAssets,
                executionBountyAssets,
                "new child should own the same single bounty"
            );
            assertEq(
                protectionViews.getPositionProtection(protectionId).linkedOrderId,
                attemptOrderId,
                "Book must track only the newest live attempt"
            );
        }
    }

    function test_RetryPositionProtectionClose_RemainsAvailableAcrossSafetyModes() public {
        _startRecordingLogs();
        uint64 protectionId = _createSingleLegProtection(CfdTypes.Side.LONG, LONG_TAKE_PROFIT, 0);
        uint64 firstOrderId = _triggerAt(protectionId, LONG_TAKE_PROFIT);
        _expireProtectionAttempt(firstOrderId, EXECUTION_KEEPER);

        vm.warp(FRIDAY_FAD_START - 1);
        _refreshMark(MARK_PRICE);
        stdstore.target(address(engine)).sig("degradedMode()").checked_write(true);
        routerAdmin.pause();
        vm.warp(FRIDAY_FAD_START + 3 hours);

        assertTrue(routerAdmin.paused(), "fixture should pause new risk");
        assertTrue(engine.degradedMode(), "fixture should enable degraded mode");
        assertTrue(engine.isOracleFrozen(), "fixture should enter frozen-oracle policy");

        vm.prank(CAROL);
        uint64 retryOrderId = protectionActions.retryPositionProtectionClose(protectionId);
        assertEq(router.accountHeadOrderId(ALICE), retryOrderId, "safety modes must not suppress durable retry");
        assertEq(
            uint8(protectionViews.getPositionProtection(protectionId).status),
            uint8(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "retry should restore one live close attempt"
        );

        uint256 executionBountyAssets = 0;
        uint256 executorBalanceBefore = clearinghouse.balanceAssets(EXECUTION_KEEPER);
        baseMockPyth.setAllPrices(_basePythFeedIds(), int64(uint64(MARK_PRICE)), 0, int32(-8), uint64(block.timestamp));
        vm.prank(EXECUTION_KEEPER);
        router.executeOrder(retryOrderId, _priceData(MARK_PRICE));

        OrderV3Types.CompactOutcome memory outcome =
            _verifiedOutcome(IOrderLifecycleBook(address(router.lifecycleBook())), retryOrderId);
        assertEq(uint8(outcome.executionMode), uint8(OrderV3Types.ExecutionMode.Frozen), "frozen execution mode");
        assertEq(uint8(outcome.bountyDisposition), uint8(OrderV3Types.BountyDisposition.None), "frozen payout");
        assertEq(outcome.bountyRecipient, address(0), "frozen executor should receive bounty");
        assertEq(
            clearinghouse.balanceAssets(EXECUTION_KEEPER) - executorBalanceBefore,
            executionBountyAssets,
            "frozen retry should pay exactly once"
        );
        assertEq(router.getAccountReservations(ALICE).executionBountyAssets, 0, "frozen success clears reserve");
        assertFalse(router.lifecycleBook().isProtectionAttempt(retryOrderId), "frozen success clears marker");
    }

}
