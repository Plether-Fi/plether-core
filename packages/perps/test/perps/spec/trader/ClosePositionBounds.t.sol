// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../../BasePerpTest.sol";
import {CfdClosePreview} from "@plether/perps/CfdClosePreview.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEngineAdminHost} from "@plether/perps/interfaces/ICfdEngineAdminHost.sol";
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

    function test_PartialCloseBeforeSameSideIncreaseIsInvariantToPostCommitTopUp() public {
        _configureReleaseLikeRisk();
        uint256[5] memory closeSizes = [uint256(1000e18), 5000e18, 7000e18, 30_000e18, 50_000e18];
        for (uint8 s; s < 2; ++s) {
            CfdTypes.Side side = CfdTypes.Side(s);
            uint256 adversePrice = side == CfdTypes.Side.LONG ? 100_200_000 : 99_800_000;
            for (uint256 i; i < closeSizes.length; ++i) {
                _assertPartialCloseIncreaseParity(side, closeSizes[i], 492e6, PRICE);
                _assertPartialCloseIncreaseParity(side, closeSizes[i], 492e6, adversePrice);
                _assertPartialCloseIncreaseParity(side, closeSizes[i], 992e6, adversePrice);
            }
        }
    }

    function _configureReleaseLikeRisk() internal {
        ICfdEngineAdminHost.EngineRiskConfig memory config = _engineRiskConfig();
        config.riskParams.vpiFactor = 0.01e18;
        config.riskParams.maxSkewRatio = 0.4e18;
        config.riskParams.maintMarginBps = 10;
        config.riskParams.initMarginBps = 30;
        config.riskParams.fadMarginBps = 100;
        config.riskParams.baseCarryBps = 500;
        config.executionFeeBps = 4;
        config.frozenCloseSpreadBps = 50;
        config.minOpenSlippageToleranceBps = 25;
        engineAdmin.proposeRiskConfig(config);
        vm.warp(block.timestamp + 72 hours + 1);
        engineAdmin.finalizeRiskConfig();
        router.updateMarkPrice(_mockPythUpdateData(PRICE));
    }

    function _assertPartialCloseIncreaseParity(
        CfdTypes.Side side,
        uint256 closeSize,
        uint256 baseMargin,
        uint256 execPrice
    ) internal {
        uint256 outerSnap = vm.snapshotState();
        _fundTrader(TRADER, 30_000e6);
        _open(TRADER, side, 100_000e18, baseMargin, PRICE);

        uint64 pcId = _commitAsTrader(
            _closeRequest(
                keccak256(abi.encode("t2-pc", side, closeSize, baseMargin, execPrice)),
                side,
                closeSize,
                0,
                type(uint32).max
            )
        );
        uint64 incId = _commitAsTrader(
            _openRequest(
                keccak256(abi.encode("t2-inc", side, closeSize, baseMargin, execPrice)), side, 200_000e18, 1550e6
            )
        );
        uint256 branchSnap = vm.snapshotState();

        uint256 plainEligibleAfterClose;
        uint256 plainFinalSize;
        uint256 plainPoolAssets;
        {
            // Branch A: no post-commit top-up; accrue live carry between commit and execution.
            vm.warp(vm.getBlockTimestamp() + 10);
            OrderV3Types.ExecutionResult memory pcPlain = router.executeOrder(pcId, _mockPythUpdateData(execPrice));
            assertEq(
                uint8(pcPlain.status), uint8(OrderV3Types.LifecycleStatus.Executed), "plain partial close executes"
            );
            plainEligibleAfterClose = clearinghouse.eligiblePositionMarginAssets(TRADER);
            OrderV3Types.ExecutionResult memory incPlain = router.executeOrder(incId, _mockPythUpdateData(execPrice));
            assertEq(uint8(incPlain.status), uint8(OrderV3Types.LifecycleStatus.Executed), "plain increase executes");
            (plainFinalSize,,,,,,) = engine.positions(TRADER);
            plainPoolAssets = pool.totalAssets();
        }
        vm.revertToState(branchSnap);

        {
            // Branch B: 10,000 USDG post-commit top-up before carry accrues — bit-for-bit exact parity (0 residual).
            vm.prank(TRADER);
            engine.addMargin(TRADER, 10_000e6);
            vm.warp(vm.getBlockTimestamp() + 10);
            OrderV3Types.ExecutionResult memory pcTopped = router.executeOrder(pcId, _mockPythUpdateData(execPrice));
            assertEq(
                uint8(pcTopped.status), uint8(OrderV3Types.LifecycleStatus.Executed), "topped-up partial close executes"
            );
            assertEq(
                clearinghouse.eligiblePositionMarginAssets(TRADER),
                plainEligibleAfterClose,
                "partial close leaves exact ordinary eligible pledge invariant to post-commit top-up"
            );
            (uint256 pledgedProt, uint256 releasedProt) = clearinghouse.protectedTopUps(TRADER);
            assertEq(pledgedProt, 10_000e6, "protected top-up remains intact on surviving position");
            assertEq(releasedProt, 0, "partial close must not release protected top-up");

            OrderV3Types.ExecutionResult memory incTopped = router.executeOrder(incId, _mockPythUpdateData(execPrice));
            assertEq(
                uint8(incTopped.status),
                uint8(OrderV3Types.LifecycleStatus.Executed),
                "topped-up increase also executes"
            );
            (uint256 toppedFinalSize,,,,,,) = engine.positions(TRADER);
            assertEq(toppedFinalSize, plainFinalSize, "resulting size must match identically");
            assertEq(pool.totalAssets(), plainPoolAssets, "LP pool assets must match identically");
        }
        vm.revertToStateAndDelete(branchSnap);

        {
            // Branch C: 10,000 USDG top-up after live carry accrues (split carry checkpoint rounds at most 1 atom).
            vm.warp(vm.getBlockTimestamp() + 10);
            vm.prank(TRADER);
            engine.addMargin(TRADER, 10_000e6);
            OrderV3Types.ExecutionResult memory pcLate = router.executeOrder(pcId, _mockPythUpdateData(execPrice));
            assertEq(uint8(pcLate.status), uint8(OrderV3Types.LifecycleStatus.Executed), "late-top-up close executes");
            assertApproxEqAbs(
                clearinghouse.eligiblePositionMarginAssets(TRADER),
                plainEligibleAfterClose,
                1,
                "split carry checkpoint differs by at most 1 rounding atom"
            );
            OrderV3Types.ExecutionResult memory incLate = router.executeOrder(incId, _mockPythUpdateData(execPrice));
            assertEq(
                uint8(incLate.status), uint8(OrderV3Types.LifecycleStatus.Executed), "late-top-up increase executes"
            );
            (uint256 lateFinalSize,,,,,,) = engine.positions(TRADER);
            assertEq(lateFinalSize, plainFinalSize, "late-top-up resulting size must match identically");
        }

        vm.revertToStateAndDelete(outerSnap);
    }

    function test_PartialCloseActionChargeIsInvariantToPostCommitDepositAndTopUp() public {
        // Trigger 4a: depositFor cannot rescue a partial close whose released position margin cannot cover its fee.
        {
            uint256 s1 = vm.snapshotState();
            _fundTrader(TRADER, 500e6);
            // Open 20,000 LONG @ 1.00 ($20k notional, 150 bps init margin = $300). With $350 margin ($322 pledge
            // after $8 fee + $20 reserve), a 110 bps adverse move ($220 loss) leaves $102 equity vs $101.10 residual
            // maint on 10k, so headroom is $0.90 < $4.044 close fee -> PARTIAL_ACTION_CHARGE_UNCOLLECTIBLE.
            _open(TRADER, CfdTypes.Side.LONG, SIZE, 350e6, PRICE);
            uint256 free = clearinghouse.getAccountAssetBuckets(TRADER).freeSettlementAssets;
            vm.prank(TRADER);
            clearinghouse.withdraw(TRADER, free);

            uint64 pcId = _commitAsTrader(
                _closeRequest(keccak256("t4a-pc"), CfdTypes.Side.LONG, CLOSE_SIZE, 0, type(uint32).max)
            );
            uint256 adversePrice = 101_100_000;
            uint256 branchSnap = vm.snapshotState();

            (OrderV3Types.ExecutionResult memory plain, OrderV3Types.CompactOutcome memory plainOut) =
                _executeWithOutcome(pcId, adversePrice);
            assertEq(uint8(plain.status), uint8(OrderV3Types.LifecycleStatus.Failed), "underfunded partial close fails");
            assertEq(
                plainOut.failureCode, uint8(CfdEnginePlanTypes.CloseRevertCode.PARTIAL_ACTION_CHARGE_UNCOLLECTIBLE)
            );
            vm.revertToStateAndDelete(branchSnap);

            _depositForAsStranger(TRADER, 5000e6);
            (OrderV3Types.ExecutionResult memory funded, OrderV3Types.CompactOutcome memory fundedOut) =
                _executeWithOutcome(pcId, adversePrice);
            assertEq(
                uint8(funded.status),
                uint8(OrderV3Types.LifecycleStatus.Failed),
                "post-commit depositFor must not rescue underfunded partial close"
            );
            assertEq(
                fundedOut.failureCode, uint8(CfdEnginePlanTypes.CloseRevertCode.PARTIAL_ACTION_CHARGE_UNCOLLECTIBLE)
            );
            vm.revertToStateAndDelete(s1);
        }

        // Trigger 4b: post-commit addMargin cannot cancel a self-funded partial close.
        {
            uint256 s2 = vm.snapshotState();
            _setUpPosition(CfdTypes.Side.LONG);
            uint64 pcId = _commitAsTrader(
                _closeRequest(keccak256("t4b-pc"), CfdTypes.Side.LONG, CLOSE_SIZE, 0, type(uint32).max)
            );
            uint256 branchSnap = vm.snapshotState();

            OrderV3Types.ExecutionResult memory plain = router.executeOrder(pcId, _mockPythUpdateData(PRICE));
            assertEq(uint8(plain.status), uint8(OrderV3Types.LifecycleStatus.Executed));
            uint256 plainPoolAssets = pool.totalAssets();
            vm.revertToStateAndDelete(branchSnap);

            vm.prank(TRADER);
            engine.addMargin(TRADER, 4000e6);
            OrderV3Types.ExecutionResult memory topped = router.executeOrder(pcId, _mockPythUpdateData(PRICE));
            assertEq(uint8(topped.status), uint8(OrderV3Types.LifecycleStatus.Executed));
            assertEq(pool.totalAssets(), plainPoolAssets);
            vm.revertToStateAndDelete(s2);
        }
    }

    function test_FullCloseWaiverPreservesQueuedOpenMarginAndBlocksUnhealthyExitShielding() public {
        // Trigger 5a/5b: a full close waiving excess action charge never consumes queued open committed margin,
        // so post-commit depositFor cannot toggle a queued same-side reopen (opposing queued flips are rejected at commit).
        _assertFullCloseWaiverPreservesFollower();

        // Anti-shielding guard: an unhealthy/underwater live position cannot park free settlement in a queued open
        // behind a full close to shield cash from terminal close action charges.
        {
            uint256 sGuard = vm.snapshotState();
            _fundTrader(TRADER, 5000e6);
            _open(TRADER, CfdTypes.Side.LONG, SIZE, 350e6, PRICE);
            vm.warp(vm.getBlockTimestamp() + 1);
            router.updateMarkPrice(_mockPythUpdateData(102_000_000));

            _commitAsTrader(
                _closeRequest(keccak256("t5-unhealthy-close"), CfdTypes.Side.LONG, SIZE, 0, type(uint32).max)
            );
            OrderV3Types.OrderRequest memory shieldOpen =
                _openRequest(keccak256("t5-shield-open"), CfdTypes.Side.LONG, CLOSE_SIZE, 500e6);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                    uint8(CfdEnginePlanTypes.OpenRevertCode.INSUFFICIENT_INITIAL_MARGIN)
                )
            );
            vm.prank(TRADER);
            router.commitOrder(shieldOpen);

            OrderV3Types.OrderRequest memory opposingFlip =
                _openRequest(keccak256("t5-opposing-flip"), CfdTypes.Side.SHORT, CLOSE_SIZE, 500e6);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                    uint8(CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING)
                )
            );
            vm.prank(TRADER);
            router.commitOrder(opposingFlip);
            vm.revertToStateAndDelete(sGuard);
        }
    }

    function test_QueuedSecondOpenBehindFullCloseBlockedWhenLivePositionBecomesUnhealthy() public {
        _assertSecondOpenBehindFullCloseBlockedOnUnhealthyLive();

        // Control: when the live position stays healthy, queuing [FullClose, Open1, Open2] on the same side remains allowed.
        uint256 sHealthy = vm.snapshotState();
        _fundTrader(TRADER, 5000e6);
        _open(TRADER, CfdTypes.Side.LONG, SIZE, 350e6, PRICE);
        _commitAsTrader(_closeRequest(keccak256("t5-healthy-close"), CfdTypes.Side.LONG, SIZE, 0, type(uint32).max));
        _commitAsTrader(_openRequest(keccak256("t5-healthy-open1"), CfdTypes.Side.LONG, CLOSE_SIZE, 500e6));
        uint64 open2Id =
            _commitAsTrader(_openRequest(keccak256("t5-healthy-open2"), CfdTypes.Side.LONG, CLOSE_SIZE, 500e6));
        assertGt(open2Id, 0, "healthy live position can still queue a second open behind its full close");
        vm.revertToStateAndDelete(sHealthy);
    }

    function _assertSecondOpenBehindFullCloseBlockedOnUnhealthyLive() internal {
        uint256 s = vm.snapshotState();
        _fundTrader(TRADER, 5000e6);
        _open(TRADER, CfdTypes.Side.LONG, SIZE, 350e6, PRICE);

        // Commit [FullClose, Open1] while the live position is healthy.
        _commitAsTrader(_closeRequest(keccak256("t5-2nd-close"), CfdTypes.Side.LONG, SIZE, 0, type(uint32).max));
        _commitAsTrader(_openRequest(keccak256("t5-2nd-open1"), CfdTypes.Side.LONG, CLOSE_SIZE, 500e6));

        // Live LONG becomes unhealthy before FullClose executes; a second open cannot bypass the exit-health guard.
        vm.warp(vm.getBlockTimestamp() + 1);
        router.updateMarkPrice(_mockPythUpdateData(102_000_000));
        OrderV3Types.OrderRequest memory open2 =
            _openRequest(keccak256("t5-2nd-open2"), CfdTypes.Side.LONG, CLOSE_SIZE, 500e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                uint8(CfdEnginePlanTypes.OpenRevertCode.INSUFFICIENT_INITIAL_MARGIN)
            )
        );
        vm.prank(TRADER);
        router.commitOrder(open2);
        vm.revertToStateAndDelete(s);
    }

    function _assertFullCloseWaiverPreservesFollower() internal {
        uint256 s = vm.snapshotState();
        CfdTypes.RiskParams memory params = _riskParams();
        params.vpiFactor = 0.1e18;
        _setRiskParams(params);
        router.updateMarkPrice(_mockPythUpdateData(PRICE));

        _fundTrader(TRADER, 1200e6);
        _open(TRADER, CfdTypes.Side.LONG, SIZE, 350e6, PRICE);
        {
            uint256 needed = 500e6 + router.maxOpenOrderExecutionBountyAssets();
            uint256 free = clearinghouse.getAccountAssetBuckets(TRADER).freeSettlementAssets;
            vm.prank(TRADER);
            clearinghouse.withdraw(TRADER, free - needed);
        }

        uint64 closeId =
            _commitAsTrader(_closeRequest(keccak256("t5-close"), CfdTypes.Side.LONG, SIZE, 0, type(uint32).max));
        uint64 followerId = _commitAsTrader(_openRequest(keccak256("t5-follow"), CfdTypes.Side.LONG, CLOSE_SIZE, 500e6));
        assertEq(clearinghouse.getAccountAssetBuckets(TRADER).freeSettlementAssets, 0);

        // External short skew creates positive close VPI well above the $20 liquidation reserve while adverse
        // price wipes out ordinary pledge, forcing a full-close action-charge waiver.
        address skewTrader = address(0x5CE1);
        _fundTrader(skewTrader, 50_000e6);
        _open(skewTrader, CfdTypes.Side.SHORT, 200_000e18, 20_000e6, PRICE);

        uint256 adversePrice = 102_500_000;
        uint256 branchSnap = vm.snapshotState();

        uint256 sizeA;
        {
            // Branch A: no depositFor after commit.
            OrderV3Types.ExecutionResult memory cA = router.executeOrder(closeId, _mockPythUpdateData(adversePrice));
            assertEq(uint8(cA.status), uint8(OrderV3Types.LifecycleStatus.Executed), "full close executes");
            assertEq(
                clearinghouse.getOrderReservation(followerId).remainingAmountAssets,
                500e6,
                "follower committed margin stays intact"
            );
            OrderV3Types.ExecutionResult memory fA = router.executeOrder(followerId, _mockPythUpdateData(adversePrice));
            assertEq(uint8(fA.status), uint8(OrderV3Types.LifecycleStatus.Executed), "follower executes");
            (sizeA,,,,,,) = engine.positions(TRADER);
        }
        vm.revertToStateAndDelete(branchSnap);

        {
            // Branch B: post-commit depositFor pays the waived VPI charge without changing follower outcome.
            _depositForAsStranger(TRADER, 500e6);
            OrderV3Types.ExecutionResult memory cB = router.executeOrder(closeId, _mockPythUpdateData(adversePrice));
            assertEq(uint8(cB.status), uint8(OrderV3Types.LifecycleStatus.Executed));
            assertEq(clearinghouse.getOrderReservation(followerId).remainingAmountAssets, 500e6);
            OrderV3Types.ExecutionResult memory fB = router.executeOrder(followerId, _mockPythUpdateData(adversePrice));
            assertEq(uint8(fB.status), uint8(OrderV3Types.LifecycleStatus.Executed));
            (uint256 sizeB,,,,,,) = engine.positions(TRADER);
            assertEq(sizeB, sizeA, "follower outcome is invariant to post-commit depositFor");
        }
        vm.revertToStateAndDelete(s);
    }

    function test_UnderwaterCloseGrossDebitBoundIsInvariantToPostCommitTopUpAndDeposit() public {
        _fundTrader(TRADER, 10_000e6);
        _open(TRADER, CfdTypes.Side.LONG, SIZE, 350e6, PRICE);
        uint256 free = clearinghouse.getAccountAssetBuckets(TRADER).freeSettlementAssets;
        vm.prank(TRADER);
        clearinghouse.withdraw(TRADER, free);

        uint256 baseSnap = vm.snapshotState();
        uint256 underwaterPrice = 103_000_000;

        // Move price to 1.03 (priceLoss = $600 > $322 pledge, so $278 written off; 4 bps fee = $8.24).
        // Set maxGrossAccountDebitAssets = $450: actual collected debit without top-up is ~$330 (< $450),
        // while assessed loss + action charge is ~$608 (> $450). Both branches must reject identically.
        {
            OrderV3Types.OrderRequest memory failingReq =
                _closeRequest(keccak256("t6-fail"), CfdTypes.Side.LONG, SIZE, 0, type(uint32).max);
            failingReq.bounds.maxGrossAccountDebitAssets = 450e6;
            uint64 failId = _commitAsTrader(failingReq);
            uint256 snap = vm.snapshotState();

            OrderV3Types.ExecutionResult memory plainFail =
                router.executeOrder(failId, _mockPythUpdateData(underwaterPrice));
            assertEq(
                uint8(plainFail.status),
                uint8(OrderV3Types.LifecycleStatus.Failed),
                "plain underwater close fails bound"
            );
            assertEq(
                uint8(router.lifecycleBook().terminalOutcome(failId).reason),
                uint8(OrderV3Types.TerminalReason.ConstraintViolation)
            );
            vm.revertToStateAndDelete(snap);

            _depositForAsStranger(TRADER, 5000e6);
            vm.prank(TRADER);
            engine.addMargin(TRADER, 2500e6);
            OrderV3Types.ExecutionResult memory fundedFail =
                router.executeOrder(failId, _mockPythUpdateData(underwaterPrice));
            assertEq(
                uint8(fundedFail.status), uint8(OrderV3Types.LifecycleStatus.Failed), "funded branch also fails bound"
            );
            assertEq(
                uint8(router.lifecycleBook().terminalOutcome(failId).reason),
                uint8(OrderV3Types.TerminalReason.ConstraintViolation)
            );
        }

        // Conversely, a bound above assessed loss + action charge ($700) executes identically with or without funding.
        vm.revertToStateAndDelete(baseSnap);
        {
            OrderV3Types.OrderRequest memory passingReq =
                _closeRequest(keccak256("t6-pass"), CfdTypes.Side.LONG, SIZE, 0, type(uint32).max);
            passingReq.bounds.maxGrossAccountDebitAssets = 700e6;
            uint64 passId = _commitAsTrader(passingReq);
            uint256 passSnap = vm.snapshotState();

            OrderV3Types.ExecutionResult memory plainPass =
                router.executeOrder(passId, _mockPythUpdateData(underwaterPrice));
            assertEq(
                uint8(plainPass.status),
                uint8(OrderV3Types.LifecycleStatus.Executed),
                "plain above-assessed bound fills"
            );
            vm.revertToStateAndDelete(passSnap);

            _depositForAsStranger(TRADER, 5000e6);
            vm.prank(TRADER);
            engine.addMargin(TRADER, 2500e6);
            OrderV3Types.ExecutionResult memory fundedPass =
                router.executeOrder(passId, _mockPythUpdateData(underwaterPrice));
            assertEq(
                uint8(fundedPass.status),
                uint8(OrderV3Types.LifecycleStatus.Executed),
                "funded above-assessed bound fills"
            );
        }
    }

    function test_PartialCloseHealthCheckExcludesProtectedTopUpWhileProtectingLiquidation() public {
        _fundTrader(TRADER, 15_000e6);
        _open(TRADER, CfdTypes.Side.LONG, SIZE, 350e6, PRICE);
        uint64 pcId =
            _commitAsTrader(_closeRequest(keccak256("t7-pc"), CfdTypes.Side.LONG, CLOSE_SIZE, 0, type(uint32).max));

        // At 1.015, loss is $300 vs $322 ordinary pledge -> residual equity $22 < $101.50 maintenance.
        uint256 adversePrice = 101_500_000;
        uint256 snap = vm.snapshotState();

        // Branch A: without top-up, position is liquidatable and partial close fails PARTIAL_CLOSE_UNHEALTHY.
        assertTrue(engineLens.previewLiquidation(TRADER, adversePrice).liquidatable, "plain position is liquidatable");
        (OrderV3Types.ExecutionResult memory plain, OrderV3Types.CompactOutcome memory plainOut) =
            _executeWithOutcome(pcId, adversePrice);
        assertEq(uint8(plain.status), uint8(OrderV3Types.LifecycleStatus.Failed));
        assertEq(plainOut.failureCode, uint8(CfdEnginePlanTypes.CloseRevertCode.PARTIAL_CLOSE_UNHEALTHY));
        vm.revertToStateAndDelete(snap);

        // Branch B: post-commit top-up protects live position from liquidation but cannot rescue the partial close.
        vm.prank(TRADER);
        engine.addMargin(TRADER, 10_000e6);
        assertFalse(
            engineLens.previewLiquidation(TRADER, adversePrice).liquidatable,
            "protected top-up still protects live position from liquidation"
        );
        (OrderV3Types.ExecutionResult memory topped, OrderV3Types.CompactOutcome memory toppedOut) =
            _executeWithOutcome(pcId, adversePrice);
        assertEq(uint8(topped.status), uint8(OrderV3Types.LifecycleStatus.Failed));
        assertEq(toppedOut.failureCode, uint8(CfdEnginePlanTypes.CloseRevertCode.PARTIAL_CLOSE_UNHEALTHY));
    }

    function _executeWithOutcome(
        uint64 orderId,
        uint256 price
    ) internal returns (OrderV3Types.ExecutionResult memory result, OrderV3Types.CompactOutcome memory outcome) {
        _startRecordingLogs();
        result = router.executeOrder(orderId, _mockPythUpdateData(price));
        outcome = _verifiedOutcome(router.lifecycleBook(), orderId);
    }

    function _commitAsTrader(
        OrderV3Types.OrderRequest memory request
    ) internal returns (uint64) {
        vm.prank(TRADER);
        return router.commitOrder(request);
    }

    function _depositForAsStranger(
        address beneficiary,
        uint256 amount
    ) internal {
        address stranger = address(0x5157);
        settlementToken.mint(stranger, amount);
        vm.startPrank(stranger);
        settlementToken.approve(address(clearinghouse), amount);
        clearinghouse.depositFor(beneficiary, amount);
        vm.stopPrank();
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
