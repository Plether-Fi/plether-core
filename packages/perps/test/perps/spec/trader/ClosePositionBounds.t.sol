// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../../BasePerpTest.sol";
import {CfdClosePreview} from "@plether/perps/CfdClosePreview.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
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

}
