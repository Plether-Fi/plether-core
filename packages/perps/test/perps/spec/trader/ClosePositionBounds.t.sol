// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../../BasePerpTest.sol";
import {CfdClosePreview} from "@plether/perps/CfdClosePreview.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";

/// @notice Regression suite verifying that close orders cannot pin post-position equity or leverage bounds
///         so post-commit margin top-ups cannot turn queued partial closes into free options.
contract ClosePositionBoundsTest is BasePerpTest {

    address internal constant TRADER = address(0xC10A);
    uint256 internal constant SIZE = 20_000e18;
    uint256 internal constant CLOSE_SIZE = 10_000e18;
    uint256 internal constant MARGIN = 500e6;
    uint256 internal constant TOP_UP = 1000e6;
    uint256 internal constant PRICE = 1e8;

    function _closeRequest(
        bytes32 clientOrderId,
        CfdTypes.Side side,
        uint256 sizeDelta,
        uint256 minEquity,
        uint32 maxLeverage
    ) internal view returns (OrderV3Types.OrderRequest memory request) {
        request.clientOrderId = clientOrderId;
        request.side = side;
        request.sizeDelta = sizeDelta;
        request.targetPrice = side == CfdTypes.Side.LONG ? engine.CAP_PRICE() : 1;
        request.isClose = true;
        request.bounds = OrderV3Types.ExecutionBounds({
            submitBy: uint64(vm.getBlockTimestamp() + router.maxExecutionWindowSeconds()),
            executionWindowSeconds: uint32(router.maxExecutionWindowSeconds()),
            allowedExecutionModes: 7,
            expectedConfigHash: router.lifecycleBook().currentExecutionConfigHash(),
            maxExecutionBountyAssets: 0,
            maxExecutionNotionalAssets: type(uint256).max,
            maxGrossAccountDebitAssets: type(uint256).max,
            maxActionChargeAssets: type(uint256).max,
            maxExplicitFeesAssets: type(uint256).max,
            maxPostPositionSize: type(uint256).max,
            minPostSettlementBalanceAssets: 0,
            minPostPositionEquityAssets: minEquity,
            maxPostLeverageBps: maxLeverage
        });
    }

    function _setUpPosition(
        CfdTypes.Side side
    ) internal {
        _fundTrader(TRADER, 5000e6);
        _open(TRADER, side, SIZE, MARGIN, PRICE);
    }

    function test_PartialAndFullClosesRejectEquityAndLeverageBoundsAtCommit() public {
        for (uint8 s; s < 2; ++s) {
            uint256 snap = vm.snapshotState();
            CfdTypes.Side side = CfdTypes.Side(s);
            _setUpPosition(side);

            uint256[2] memory sizes = [CLOSE_SIZE, SIZE];
            for (uint256 i; i < sizes.length; ++i) {
                uint64 nextCommitBefore = router.nextCommitId();

                OrderV3Types.OrderRequest memory reqEqMin =
                    _closeRequest(keccak256(abi.encode("eq-min", s, i)), side, sizes[i], 1, type(uint32).max);
                vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
                vm.prank(TRADER);
                router.commitOrder(reqEqMin);

                OrderV3Types.OrderRequest memory reqEqHigh = _closeRequest(
                    keccak256(abi.encode("eq-high", s, i)), side, sizes[i], MARGIN + TOP_UP, type(uint32).max
                );
                vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
                vm.prank(TRADER);
                router.commitOrder(reqEqHigh);

                OrderV3Types.OrderRequest memory reqLevLow =
                    _closeRequest(keccak256(abi.encode("lev-low", s, i)), side, sizes[i], 0, 1);
                vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
                vm.prank(TRADER);
                router.commitOrder(reqLevLow);

                OrderV3Types.OrderRequest memory reqLevMaxMinusOne =
                    _closeRequest(keccak256(abi.encode("lev-edge", s, i)), side, sizes[i], 0, type(uint32).max - 1);
                vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
                vm.prank(TRADER);
                router.commitOrder(reqLevMaxMinusOne);

                assertEq(router.nextCommitId(), nextCommitBefore, "rejected close must not advance commit id");
                assertEq(router.pendingOrderCounts(TRADER), 0, "rejected close must leave queue empty");
            }
            vm.revertToStateAndDelete(snap);
        }
    }

    function test_CloseErrorPrecedencePreservesZeroLeverageAndSettlementFloor() public {
        _setUpPosition(CfdTypes.Side.LONG);
        CfdClosePreview preview = new CfdClosePreview();

        // Zero maxPostLeverageBps still reverts with OrderRouter__ZeroPostLeverageBound on both paths,
        // even when minPostPositionEquityAssets is also nonzero.
        OrderV3Types.OrderRequest memory zeroLev =
            _closeRequest(keccak256("zero-lev"), CfdTypes.Side.LONG, CLOSE_SIZE, 100e6, 0);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ZeroPostLeverageBound.selector);
        vm.prank(TRADER);
        router.commitOrder(zeroLev);

        vm.expectRevert(IOrderRouterErrors.OrderRouter__ZeroPostLeverageBound.selector);
        preview.previewClose(address(engine), TRADER, zeroLev, address(this), PRICE);

        // Positive settlement floor still reverts with OrderRouter__SettlementFloorUnsupported ahead of position bounds.
        OrderV3Types.OrderRequest memory floorAndEquity =
            _closeRequest(keccak256("floor-and-eq"), CfdTypes.Side.LONG, CLOSE_SIZE, 100e6, 50_000);
        floorAndEquity.bounds.minPostSettlementBalanceAssets = 1;
        vm.expectRevert(IOrderRouterErrors.OrderRouter__SettlementFloorUnsupported.selector);
        vm.prank(TRADER);
        router.commitOrder(floorAndEquity);

        vm.expectRevert(IOrderRouterErrors.OrderRouter__SettlementFloorUnsupported.selector);
        preview.previewClose(address(engine), TRADER, floorAndEquity, address(this), PRICE);
    }

    function test_ClosePreviewRejectsEquityAndLeverageBounds() public {
        _setUpPosition(CfdTypes.Side.LONG);
        CfdClosePreview preview = new CfdClosePreview();

        OrderV3Types.OrderRequest memory reqEq =
            _closeRequest(keccak256("preview-eq"), CfdTypes.Side.LONG, CLOSE_SIZE, 1, type(uint32).max);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
        preview.previewClose(address(engine), TRADER, reqEq, address(this), PRICE);

        OrderV3Types.OrderRequest memory reqLev =
            _closeRequest(keccak256("preview-lev"), CfdTypes.Side.LONG, CLOSE_SIZE, 0, type(uint32).max - 1);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
        preview.previewClose(address(engine), TRADER, reqLev, address(this), PRICE);

        // Unbounded close preview remains supported.
        OrderV3Types.OrderRequest memory reqOk =
            _closeRequest(keccak256("preview-ok"), CfdTypes.Side.LONG, CLOSE_SIZE, 0, type(uint32).max);
        CfdClosePreview.ClosePreview memory out =
            preview.previewClose(address(engine), TRADER, reqOk, address(this), PRICE);
        assertEq(out.assessment.postPositionSize, SIZE - CLOSE_SIZE);
    }

    function test_UnboundedPartialCloseExecutesWithAndWithoutPostCommitTopUp() public {
        _setUpPosition(CfdTypes.Side.LONG);
        OrderV3Types.OrderRequest memory request =
            _closeRequest(keccak256("unbounded-partial"), CfdTypes.Side.LONG, CLOSE_SIZE, 0, type(uint32).max);

        vm.prank(TRADER);
        uint64 id = router.commitOrder(request);

        uint256 snap = vm.snapshotState();
        OrderV3Types.ExecutionResult memory plain = router.executeOrder(id, _mockPythUpdateData(PRICE));
        assertEq(uint8(plain.status), uint8(OrderV3Types.LifecycleStatus.Executed), "plain partial close executes");
        (uint256 plainSize,,,,,,) = engine.positions(TRADER);
        assertEq(plainSize, SIZE - CLOSE_SIZE);
        vm.revertToStateAndDelete(snap);

        vm.prank(TRADER);
        engine.addMargin(TRADER, TOP_UP);
        OrderV3Types.ExecutionResult memory toppedUp = router.executeOrder(id, _mockPythUpdateData(PRICE));
        assertEq(
            uint8(toppedUp.status), uint8(OrderV3Types.LifecycleStatus.Executed), "topped-up partial close executes"
        );
        (uint256 toppedUpSize,,,,,,) = engine.positions(TRADER);
        assertEq(toppedUpSize, SIZE - CLOSE_SIZE);
    }

    function test_OpenAndIncreaseStillAcceptAndEnforceEquityAndLeverageBounds() public {
        _setUpPosition(CfdTypes.Side.LONG);

        // An increase with a failing equity bound still reverts with CfdOrderPolicyEvaluator__ConstraintViolation.
        OrderV3Types.OrderRequest memory failingIncrease =
            _closeRequest(keccak256("inc-fail"), CfdTypes.Side.LONG, CLOSE_SIZE, 5000e6, type(uint32).max);
        failingIncrease.isClose = false;
        failingIncrease.marginDelta = 200e6;
        failingIncrease.targetPrice = 1;
        failingIncrease.bounds.maxExecutionBountyAssets = type(uint256).max;
        vm.expectPartialRevert(ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector);
        vm.prank(TRADER);
        router.commitOrder(failingIncrease);

        // An increase with realistic equity and leverage bounds still commits and executes.
        OrderV3Types.OrderRequest memory passingIncrease =
            _closeRequest(keccak256("inc-pass"), CfdTypes.Side.LONG, CLOSE_SIZE, 100e6, 2_000_000);
        passingIncrease.isClose = false;
        passingIncrease.marginDelta = 200e6;
        passingIncrease.targetPrice = 1;
        passingIncrease.bounds.maxExecutionBountyAssets = type(uint256).max;
        vm.prank(TRADER);
        uint64 id = router.commitOrder(passingIncrease);
        OrderV3Types.ExecutionResult memory res = router.executeOrder(id, _mockPythUpdateData(PRICE));
        assertEq(uint8(res.status), uint8(OrderV3Types.LifecycleStatus.Executed), "bounded increase executes");
    }

    function _openRequest(
        bytes32 clientOrderId,
        CfdTypes.Side side,
        uint256 sizeDelta,
        uint256 marginDelta
    ) internal view returns (OrderV3Types.OrderRequest memory request) {
        request = _closeRequest(clientOrderId, side, sizeDelta, 0, type(uint32).max);
        request.isClose = false;
        request.marginDelta = marginDelta;
        request.targetPrice = side == CfdTypes.Side.LONG ? 1 : engine.CAP_PRICE();
        request.bounds.maxExecutionBountyAssets = type(uint256).max;
    }

    function test_SameSideIncreaseRejectedBehindPendingPartialClose() public {
        _assertSameSidePartialCloseRules(CfdTypes.Side.LONG);
        _assertSameSidePartialCloseRules(CfdTypes.Side.SHORT);
    }

    function _commitAsTrader(
        OrderV3Types.OrderRequest memory request
    ) internal returns (uint64) {
        vm.prank(TRADER);
        return router.commitOrder(request);
    }

    function _expectCommitRevertAsTrader(
        OrderV3Types.OrderRequest memory request,
        bytes4 selector
    ) internal {
        vm.expectRevert(selector);
        vm.prank(TRADER);
        router.commitOrder(request);
    }

    function _assertSameSidePartialCloseRules(
        CfdTypes.Side side
    ) internal {
        uint256 snap = vm.snapshotState();
        CfdTypes.Side opposite = side == CfdTypes.Side.LONG ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG;
        _setUpPosition(side);

        // 1 & 2. Direct [partial close, same-side increase] and split-close bypass both revert at commit;
        //        opposing flip after full queued reduction remains allowed.
        {
            uint256 s1 = vm.snapshotState();
            _commitAsTrader(
                _closeRequest(keccak256(abi.encode("pc-direct", side)), side, CLOSE_SIZE, 0, type(uint32).max)
            );
            _expectCommitRevertAsTrader(
                _openRequest(keccak256(abi.encode("inc-direct", side)), side, CLOSE_SIZE, 500e6),
                IOrderRouterErrors.OrderRouter__SameSideOpenWithPendingPartialClose.selector
            );

            _commitAsTrader(
                _closeRequest(keccak256(abi.encode("pc-rest", side)), side, SIZE - CLOSE_SIZE, 0, type(uint32).max)
            );
            _expectCommitRevertAsTrader(
                _openRequest(keccak256(abi.encode("reopen-after-split", side)), side, CLOSE_SIZE, 500e6),
                IOrderRouterErrors.OrderRouter__SameSideOpenWithPendingPartialClose.selector
            );

            _commitAsTrader(_openRequest(keccak256(abi.encode("flip-after-split", side)), opposite, CLOSE_SIZE, 500e6));
            vm.revertToStateAndDelete(s1);
        }

        // 3. Full close followed by same-side reopen (no partial close) remains allowed.
        {
            uint256 s2 = vm.snapshotState();
            uint64 fullCloseId = _commitAsTrader(
                _closeRequest(keccak256(abi.encode("full-close", side)), side, SIZE, 0, type(uint32).max)
            );
            uint64 reopenId = _commitAsTrader(
                _openRequest(keccak256(abi.encode("reopen-after-full", side)), side, CLOSE_SIZE, 500e6)
            );
            assertEq(
                uint8(router.executeOrder(fullCloseId, _mockPythUpdateData(PRICE)).status),
                uint8(OrderV3Types.LifecycleStatus.Executed),
                "full close executes"
            );
            assertEq(
                uint8(router.executeOrder(reopenId, _mockPythUpdateData(PRICE)).status),
                uint8(OrderV3Types.LifecycleStatus.Executed),
                "same-side reopen after full close executes"
            );
            vm.revertToStateAndDelete(s2);
        }

        // 4. Reverse order [increase, partial close] remains allowed.
        {
            uint256 s3 = vm.snapshotState();
            uint64 incId =
                _commitAsTrader(_openRequest(keccak256(abi.encode("inc-first", side)), side, CLOSE_SIZE, 500e6));
            uint64 pcId = _commitAsTrader(
                _closeRequest(keccak256(abi.encode("pc-second", side)), side, CLOSE_SIZE, 0, type(uint32).max)
            );
            assertEq(
                uint8(router.executeOrder(incId, _mockPythUpdateData(PRICE)).status),
                uint8(OrderV3Types.LifecycleStatus.Executed),
                "increase executes first"
            );
            assertEq(
                uint8(router.executeOrder(pcId, _mockPythUpdateData(PRICE)).status),
                uint8(OrderV3Types.LifecycleStatus.Executed),
                "partial close executes second"
            );
            vm.revertToStateAndDelete(s3);
        }

        // 5. Expired partial close does not block a fresh same-side increase.
        {
            uint256 s4 = vm.snapshotState();
            uint64 expiredId = _commitAsTrader(
                _closeRequest(keccak256(abi.encode("pc-expired", side)), side, CLOSE_SIZE, 0, type(uint32).max)
            );
            vm.warp(vm.getBlockTimestamp() + router.maxExecutionWindowSeconds() + 1);
            uint64 freshIncId =
                _commitAsTrader(_openRequest(keccak256(abi.encode("inc-after-exp", side)), side, CLOSE_SIZE, 500e6));
            assertEq(
                uint8(router.executeOrder(expiredId, _mockPythUpdateData(PRICE)).status),
                uint8(OrderV3Types.LifecycleStatus.Failed),
                "expired partial close fails"
            );
            assertEq(
                uint8(router.executeOrder(freshIncId, _mockPythUpdateData(PRICE)).status),
                uint8(OrderV3Types.LifecycleStatus.Executed),
                "increase executes after expired partial close"
            );
            vm.revertToStateAndDelete(s4);
        }

        vm.revertToStateAndDelete(snap);
    }

    function test_CarryDrainedIncreaseFillsIdenticallyWithOrWithoutPostCommitDepositFor() public {
        uint256 favourablePrice = 0.9e8;
        uint64 incId = _prepareCarryDrainedIncrease(favourablePrice);

        // Advance time so fresh carry accrues between commit and execution.
        vm.warp(vm.getBlockTimestamp() + 10);
        uint256 snap = vm.snapshotState();

        // Branch A: no depositFor after commit — carry is funded from the order's own margin and the increase fills.
        OrderV3Types.ExecutionResult memory plain = router.executeOrder(incId, _mockPythUpdateData(favourablePrice));
        assertEq(
            uint8(plain.status),
            uint8(OrderV3Types.LifecycleStatus.Executed),
            "carry-drained increase must fill without post-commit deposit"
        );
        (uint256 plainSize,,,,,,) = engine.positions(TRADER);
        uint256 plainPoolAssets = pool.totalAssets();
        assertEq(plainSize, CLOSE_SIZE + SIZE);
        vm.revertToStateAndDelete(snap);

        // Branch B: stranger calls depositFor(TRADER, 1e6) after commit — increase fills with identical LP assets.
        address stranger = address(0x5157);
        settlementToken.mint(stranger, 1e6);
        vm.startPrank(stranger);
        settlementToken.approve(address(clearinghouse), 1e6);
        clearinghouse.depositFor(TRADER, 1e6);
        vm.stopPrank();
        OrderV3Types.ExecutionResult memory funded = router.executeOrder(incId, _mockPythUpdateData(favourablePrice));
        assertEq(uint8(funded.status), uint8(OrderV3Types.LifecycleStatus.Executed), "funded branch also fills");
        (uint256 fundedSize,,,,,,) = engine.positions(TRADER);
        assertEq(fundedSize, plainSize, "position size matches across both branches");
        assertEq(pool.totalAssets(), plainPoolAssets, "LP pool totalAssets must not diverge on depositFor");
    }

    function _prepareCarryDrainedIncrease(
        uint256 favourablePrice
    ) internal returns (uint64 incId) {
        // Open a small anchor position and warp until accrued carry exhausts its ordinary pledge.
        _fundTrader(TRADER, 350e6);
        _open(TRADER, CfdTypes.Side.LONG, CLOSE_SIZE, 300e6, PRICE);
        vm.warp(vm.getBlockTimestamp() + 400 days);
        router.updateMarkPrice(_mockPythUpdateData(favourablePrice));

        IMarginClearinghouse.PnlIsolationBuckets memory before = clearinghouse.getPnlIsolationBuckets(TRADER);
        (uint256 maxProfit, uint256 startIndex,) = engine.positionCarryState(TRADER);
        uint256 pendingCarry = maxProfit * (engine.currentCarryIndex() - startIndex) / 1e18;
        assertGt(pendingCarry, before.pnlPledgeAssets, "carry must exceed ordinary pledge");
        uint256 needed =
            1000e6 + router.maxOpenOrderExecutionBountyAssets() + (pendingCarry - before.pnlPledgeAssets) + 1e6;
        if (needed > before.freeSettlementAssets) {
            _fundTrader(TRADER, needed - before.freeSettlementAssets);
        }

        incId = _commitAsTrader(_openRequest(keccak256("carry-inc"), CfdTypes.Side.LONG, SIZE, 1000e6));
        uint256 remainingFree = clearinghouse.getPnlIsolationBuckets(TRADER).freeSettlementAssets;
        vm.prank(TRADER);
        engine.addMargin(TRADER, remainingFree);

        IMarginClearinghouse.PnlIsolationBuckets memory afterCommit = clearinghouse.getPnlIsolationBuckets(TRADER);
        assertEq(afterCommit.pnlPledgeAssets, afterCommit.protectedPledgeAssets, "ordinary pledge is zero");
        assertEq(afterCommit.freeSettlementAssets, 0, "free cash outside order margin is zero");
    }

}
