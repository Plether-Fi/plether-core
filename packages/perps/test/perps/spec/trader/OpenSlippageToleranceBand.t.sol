// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {SourceBoundBountyFixture} from "../../shared/SourceBoundBountyFixture.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CfdEngineAdmin} from "@plether/perps/CfdEngineAdmin.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEngineAdminHost} from "@plether/perps/interfaces/ICfdEngineAdminHost.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";

/// @notice Open/increase commits honor `minOpenSlippageToleranceBps` across targetPrice, V3 bounds, and planner margin.
contract OpenSlippageToleranceBandTest is SourceBoundBountyFixture {

    uint256 private constant TOLERANCE_BPS = 25;
    uint256 private constant FUNDING = 10_000e6;

    function setUp() public override {
        super.setUp();
        _fundTrader(BOUNTY_TRADER, FUNDING);
    }

    function _setToleranceBps(
        uint256 toleranceBps,
        bool refreshMark
    ) private {
        ICfdEngineAdminHost.EngineRiskConfig memory config = _engineRiskConfig();
        config.minOpenSlippageToleranceBps = toleranceBps;
        engineAdmin.proposeRiskConfig(config);
        vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
        engineAdmin.finalizeRiskConfig();
        if (refreshMark) {
            router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));
        }
    }

    function _setToleranceBps(
        uint256 toleranceBps
    ) private {
        _setToleranceBps(toleranceBps, true);
    }

    function _openRequest(
        CfdTypes.Side side,
        uint256 sizeDelta,
        uint256 marginDelta,
        uint256 targetPrice
    ) private view returns (OrderV3Types.OrderRequest memory r) {
        r = _bountyRequest(side, false, sizeDelta, marginDelta);
        r.targetPrice = targetPrice;
    }

    function _bandEdges(
        uint256 commitPrice,
        uint256 toleranceBps
    ) private view returns (uint256 lowPrice, uint256 highPrice) {
        lowPrice = Math.mulDiv(commitPrice, 10_000 - toleranceBps, 10_000, Math.Rounding.Floor);
        if (lowPrice == 0) {
            lowPrice = 1;
        }
        highPrice = Math.mulDiv(commitPrice, 10_000 + toleranceBps, 10_000, Math.Rounding.Ceil);
        uint256 capPrice = engine.CAP_PRICE();
        if (highPrice > capPrice) {
            highPrice = capPrice;
        }
    }

    function _exactMinMarginForPrice(
        uint256 sizeDelta,
        uint256 price,
        int256 vpiAssets
    ) private view returns (uint256) {
        CfdTypes.RiskParams memory risk = _engineRiskConfig().riskParams;
        uint256 notional = (sizeDelta / CfdTypes.SIZE_QUANTUM) * price;
        uint256 fee = (notional * engine.executionFeeBps()) / 10_000;
        uint256 cost = fee + (vpiAssets > 0 ? uint256(vpiAssets) : 0);
        uint256 reserve = Math.max((notional * risk.bountyBps) / 10_000, risk.minBountyAssets);
        uint256 initReq = Math.max((notional * risk.initMarginBps) / 10_000, risk.minBountyAssets);
        // `OpenOrderFundingLib.validate` requires `equityAssets > initialRequirementAssets`.
        return cost + reserve + initReq + 1;
    }

    function test_GovernanceConfigValidatesBoundsAndAdvancesVersion() public {
        assertEq(engine.minOpenSlippageToleranceBps(), 0);

        ICfdEngineAdminHost.EngineRiskConfig memory bad = _engineRiskConfig();
        bad.minOpenSlippageToleranceBps = engineAdmin.MAX_MIN_OPEN_SLIPPAGE_TOLERANCE_BPS() + 1;
        vm.expectRevert(CfdEngineAdmin.CfdEngineAdmin__InvalidRiskParams.selector);
        engineAdmin.proposeRiskConfig(bad);

        uint64 versionBefore = engineAdmin.activeConfigVersion();
        _setToleranceBps(engineAdmin.MAX_MIN_OPEN_SLIPPAGE_TOLERANCE_BPS(), false);
        assertEq(engine.minOpenSlippageToleranceBps(), 500);
        assertEq(engineAdmin.activeConfigVersion(), versionBefore + 1);

        _setToleranceBps(0, false);
        assertEq(engine.minOpenSlippageToleranceBps(), 0);
    }

    function test_DirectionalTargetPriceEnforcedForLongAndShort() public {
        _setToleranceBps(TOLERANCE_BPS);
        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);

        // Open LONG requires targetPrice <= lowPrice.
        OrderV3Types.OrderRequest memory tightLong = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__SlippageToleranceTooTight.selector,
                lowPrice + 1,
                lowPrice
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightLong);

        OrderV3Types.OrderRequest memory validLong = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 longId = router.commitOrder(validLong);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(BOUNTY_KEEPER);
        OrderV3Types.ExecutionResult memory longRes = router.executeOrder(longId, _mockPythUpdateData(lowPrice));
        assertEq(uint8(longRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));

        // Reset mark back to BOUNTY_PRICE and test SHORT on a separate account.
        address shortTrader = address(0x54087);
        _fundTrader(shortTrader, FUNDING);
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

        OrderV3Types.OrderRequest memory tightShort =
            _openRequest(CfdTypes.Side.SHORT, BOUNTY_SIZE, 250e6, highPrice - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__SlippageToleranceTooTight.selector,
                highPrice - 1,
                highPrice
            )
        );
        vm.prank(shortTrader);
        router.commitOrder(tightShort);

        OrderV3Types.OrderRequest memory validShort = _openRequest(CfdTypes.Side.SHORT, BOUNTY_SIZE, 250e6, highPrice);
        vm.prank(shortTrader);
        uint64 shortId = router.commitOrder(validShort);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(BOUNTY_KEEPER);
        OrderV3Types.ExecutionResult memory shortRes = router.executeOrder(shortId, _mockPythUpdateData(highPrice));
        assertEq(uint8(shortRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));
    }

    function test_BandRejectsEveryTightV3BoundAndPlannerMarginHeadroom() public {
        _setToleranceBps(TOLERANCE_BPS);
        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);

        _assertNotionalAndFeeBounds(lowPrice, highPrice);
        _assertChargeDebitAndSettlementBalanceBounds(lowPrice, highPrice);
        _assertEquityLeverageAndModeBounds(lowPrice);
        _assertPlannerMarginHeadroom(lowPrice, highPrice);
    }

    function _assertNotionalAndFeeBounds(
        uint256 lowPrice,
        uint256 highPrice
    ) private {
        uint256 lots = BOUNTY_SIZE / CfdTypes.SIZE_QUANTUM;
        uint256 commitNotional = lots * BOUNTY_PRICE;
        uint256 highNotional = lots * highPrice;
        uint256 commitFee = (commitNotional * engine.executionFeeBps()) / 10_000;
        uint256 highFee = (highNotional * engine.executionFeeBps()) / 10_000;
        assertGt(highNotional, commitNotional);
        assertGt(highFee, commitFee);

        // 1. Tight maxExecutionNotionalAssets passes at commitPrice, fails at highPrice.
        OrderV3Types.OrderRequest memory r = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        r.bounds.maxExecutionNotionalAssets = commitNotional;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.ExecutionNotional,
                highNotional,
                commitNotional
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(r);

        // 2. Tight maxExplicitFeesAssets passes at commitPrice, fails at highPrice.
        OrderV3Types.OrderRequest memory rFee = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        rFee.bounds.maxExplicitFeesAssets = commitFee;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.ExplicitFees,
                highFee,
                commitFee
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(rFee);
    }

    function _assertChargeDebitAndSettlementBalanceBounds(
        uint256 lowPrice,
        uint256 highPrice
    ) private {
        uint256 commitActionCharge = _actionChargeAt(BOUNTY_PRICE);
        uint256 highActionCharge = _actionChargeAt(highPrice);
        assertGt(highActionCharge, commitActionCharge);

        // 3. Tight maxActionChargeAssets passes at commitPrice, fails at highPrice.
        OrderV3Types.OrderRequest memory r = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        r.bounds.maxActionChargeAssets = commitActionCharge;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.ActionCharge,
                highActionCharge,
                commitActionCharge
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(r);

        // 4. Tight maxGrossAccountDebitAssets passes at commitPrice, fails at highPrice.
        uint256 bounty = _expectedOpenBounty(BOUNTY_SIZE, BOUNTY_PRICE);
        OrderV3Types.OrderRequest memory rDebit = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        rDebit.bounds.maxGrossAccountDebitAssets = commitActionCharge + bounty;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.GrossAccountDebit,
                highActionCharge + bounty,
                commitActionCharge + bounty
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(rDebit);

        // 5. Tight minPostSettlementBalanceAssets passes at commitPrice, fails at highPrice.
        uint256 commitPostBal = FUNDING - commitActionCharge - bounty;
        uint256 highPostBal = FUNDING - highActionCharge - bounty;
        assertLt(highPostBal, commitPostBal);

        OrderV3Types.OrderRequest memory rBal = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        rBal.bounds.minPostSettlementBalanceAssets = commitPostBal;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.PostSettlementBalance,
                highPostBal,
                commitPostBal
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(rBal);
    }

    function _assertEquityLeverageAndModeBounds(
        uint256 lowPrice
    ) private {
        CfdTypes.RiskParams memory risk = _engineRiskConfig().riskParams;
        uint256 commitNotional = (BOUNTY_SIZE / CfdTypes.SIZE_QUANTUM) * BOUNTY_PRICE;
        uint256 commitCost = _actionChargeAt(BOUNTY_PRICE);
        uint256 commitReserve = Math.max((commitNotional * risk.bountyBps) / 10_000, risk.minBountyAssets);
        uint256 commitEquity = 250e6 - commitCost - commitReserve;
        uint256 commitLev = Math.mulDiv(commitNotional, 10_000, commitEquity, Math.Rounding.Ceil);

        // 6. Tight minPostPositionEquityAssets and maxPostLeverageBps pass at commitPrice, fail at highPrice.
        OrderV3Types.OrderRequest memory rEq = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        rEq.bounds.minPostPositionEquityAssets = commitEquity;
        vm.expectRevert();
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(rEq);

        OrderV3Types.OrderRequest memory rLev = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        rLev.bounds.maxPostLeverageBps = uint32(commitLev);
        vm.expectRevert();
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(rLev);

        // 7. Disallowing Live mode on open fails at commit.
        OrderV3Types.OrderRequest memory rMode = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, lowPrice);
        rMode.bounds.allowedExecutionModes = 2; // FAD only, no Live bit
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ImpossibleExecutionRequest.selector);
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(rMode);
    }

    function _assertPlannerMarginHeadroom(
        uint256 lowPrice,
        uint256 highPrice
    ) private {
        // 8. Planner margin headroom: 1-wei margin above commitPrice minimum fails at highPrice.
        ICfdEngineTypes.OpenPreview memory commitPreview =
            engineLens.previewOpen(BOUNTY_TRADER, CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, BOUNTY_PRICE);
        uint256 tightMargin = _exactMinMarginForPrice(BOUNTY_SIZE, BOUNTY_PRICE, commitPreview.vpiAssets);

        OrderV3Types.OrderRequest memory rThin = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, tightMargin, lowPrice);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdEngineTypes.CfdEngine__TypedOrderFailure.selector,
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.UserInvalid,
                uint8(CfdEnginePlanTypes.OpenRevertCode.INSUFFICIENT_INITIAL_MARGIN),
                false
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(rThin);

        // Funding for highPrice passes and executes at highPrice.
        ICfdEngineTypes.OpenPreview memory highPreview =
            engineLens.previewOpen(BOUNTY_TRADER, CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, highPrice);
        uint256 bandMargin = _exactMinMarginForPrice(BOUNTY_SIZE, highPrice, highPreview.vpiAssets);
        assertGt(bandMargin, tightMargin);

        OrderV3Types.OrderRequest memory rBand = _openRequest(CfdTypes.Side.LONG, BOUNTY_SIZE, bandMargin, lowPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 id = router.commitOrder(rBand);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(BOUNTY_KEEPER);
        OrderV3Types.ExecutionResult memory res = router.executeOrder(id, _mockPythUpdateData(highPrice));
        assertEq(uint8(res.status), uint8(OrderV3Types.LifecycleStatus.Executed));
    }

    function _actionChargeAt(
        uint256 price
    ) private view returns (uint256) {
        uint256 notional = (BOUNTY_SIZE / CfdTypes.SIZE_QUANTUM) * price;
        uint256 fee = (notional * engine.executionFeeBps()) / 10_000;
        ICfdEngineTypes.OpenPreview memory preview =
            engineLens.previewOpen(BOUNTY_TRADER, CfdTypes.Side.LONG, BOUNTY_SIZE, 250e6, price);
        int256 tradeCost = int256(fee) + preview.vpiAssets;
        return tradeCost > 0 ? uint256(tradeCost) : 0;
    }

    function _expectedOpenBounty(
        uint256 sizeDelta,
        uint256 commitPrice
    ) private view returns (uint256 bounty) {
        uint256 notional = (sizeDelta / CfdTypes.SIZE_QUANTUM) * commitPrice;
        bounty = (notional * router.openOrderExecutionBountyBps()) / 10_000;
        uint256 minBounty = router.minOpenOrderExecutionBountyAssets();
        if (bounty < minBounty) {
            bounty = minBounty;
        }
        uint256 maxBounty = router.maxOpenOrderExecutionBountyAssets();
        if (bounty > maxBounty) {
            bounty = maxBounty;
        }
    }

    function test_ShortIncreaseChecksLowPriceAdversePnlAndStaleMarkDoesNotBypass() public {
        // Open a SHORT position while tolerance is disabled so entry is at BOUNTY_PRICE.
        _open(BOUNTY_TRADER, CfdTypes.Side.SHORT, BOUNTY_SIZE, 250e6, BOUNTY_PRICE);
        _setToleranceBps(TOLERANCE_BPS);
        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);

        // At commitPrice, post-position equity of the combined SHORT is higher than at lowPrice (where SHORT loses).
        OrderV3Types.OrderRequest memory inc = _openRequest(CfdTypes.Side.SHORT, BOUNTY_SIZE, 250e6, highPrice);
        CfdTypes.Order memory simOrder = CfdTypes.Order({
            account: BOUNTY_TRADER,
            sizeDelta: BOUNTY_SIZE,
            marginDelta: 250e6,
            targetPrice: highPrice,
            commitTime: uint64(vm.getBlockTimestamp()),
            commitBlock: uint64(vm.getBlockNumber()),
            orderId: 0,
            side: CfdTypes.Side.SHORT,
            isClose: false
        });
        uint256 poolDepth = pool.totalAssets();
        OrderV3Types.ExecutionAssessment memory atCommit = policyEvaluator.assessOrder(
            address(engine), simOrder, address(0), BOUNTY_PRICE, poolDepth, inc.bounds, 200_000
        );
        OrderV3Types.ExecutionAssessment memory atLow = policyEvaluator.assessOrder(
            address(engine), simOrder, address(0), lowPrice, poolDepth, inc.bounds, 200_000
        );
        assertGt(atLow.postLeverageBps, atCommit.postLeverageBps);

        // Pinning maxPostLeverageBps to commit-price leverage passes standalone funding and commitPrice,
        // but reverts due to lowPrice adverse PnL on the existing SHORT position.
        inc.bounds.maxPostLeverageBps = uint32(atCommit.postLeverageBps);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.PostLeverage,
                atLow.postLeverageBps,
                atCommit.postLeverageBps
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(inc);

        // Letting cached mark go stale does NOT bypass the tolerance band.
        vm.warp(vm.getBlockTimestamp() + engine.engineMarkStalenessLimit() + 30);
        OrderV3Types.OrderRequest memory staleTight =
            _openRequest(CfdTypes.Side.SHORT, BOUNTY_SIZE, 250e6, highPrice - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__SlippageToleranceTooTight.selector,
                highPrice - 1,
                highPrice
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(staleTight);

        // Closes are unaffected by minOpenSlippageToleranceBps.
        OrderV3Types.OrderRequest memory closeReq = _bountyRequest(CfdTypes.Side.SHORT, true, BOUNTY_SIZE, 0);
        closeReq.targetPrice = BOUNTY_PRICE;
        vm.prank(BOUNTY_TRADER);
        uint64 closeId = router.commitOrder(closeReq);
        assertGt(closeId, 0);
    }

    function test_QueuedFlipRejectedEvenWithTightCloseOrWideBounds() public {
        for (uint256 dir; dir < 2; ++dir) {
            uint256 checkpoint = vm.snapshotState();
            CfdTypes.Side liveSide = CfdTypes.Side(dir);
            CfdTypes.Side opposingSide = liveSide == CfdTypes.Side.LONG ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG;
            _open(BOUNTY_TRADER, liveSide, BOUNTY_SIZE, 250e6, BOUNTY_PRICE);

            // Queue a full close (even with tight targetPrice = commitPrice, which is unconstrained on closes).
            OrderV3Types.OrderRequest memory closeReq = _bountyRequest(liveSide, true, BOUNTY_SIZE, 0);
            closeReq.targetPrice = BOUNTY_PRICE;
            vm.prank(BOUNTY_TRADER);
            uint64 closeId = router.commitOrder(closeReq);

            // Even with minOpenSlippageToleranceBps == 0, queueing an opposing open behind a pending close reverts.
            OrderV3Types.OrderRequest memory flip0 = _openRequest(
                opposingSide, BOUNTY_SIZE, 250e6, opposingSide == CfdTypes.Side.LONG ? 1 : engine.CAP_PRICE()
            );
            vm.expectRevert(
                abi.encodeWithSelector(
                    IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                    uint8(CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING)
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(flip0);

            // With minOpenSlippageToleranceBps > 0, queueing an opposing open with wide bounds also reverts.
            _setToleranceBps(TOLERANCE_BPS);
            (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);
            // Re-queue a fresh close since the 72h timelock warp expired the previous one.
            vm.prank(BOUNTY_KEEPER);
            router.expireOrder(closeId);
            OrderV3Types.OrderRequest memory freshClose = _bountyRequest(liveSide, true, BOUNTY_SIZE, 0);
            freshClose.targetPrice = BOUNTY_PRICE;
            vm.prank(BOUNTY_TRADER);
            uint64 freshCloseId = router.commitOrder(freshClose);

            OrderV3Types.OrderRequest memory validFlip = _openRequest(
                opposingSide, BOUNTY_SIZE, 250e6, opposingSide == CfdTypes.Side.LONG ? lowPrice : highPrice
            );
            vm.expectRevert(
                abi.encodeWithSelector(
                    IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                    uint8(CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING)
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(validFlip);

            // After the close executes, the opposing open commits and executes cleanly.
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.prank(BOUNTY_KEEPER);
            OrderV3Types.ExecutionResult memory closeRes =
                router.executeOrder(freshCloseId, _mockPythUpdateData(BOUNTY_PRICE));
            assertEq(uint8(closeRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));

            OrderV3Types.OrderRequest memory afterCloseOpen = _openRequest(
                opposingSide, BOUNTY_SIZE, 250e6, opposingSide == CfdTypes.Side.LONG ? lowPrice : highPrice
            );
            vm.prank(BOUNTY_TRADER);
            uint64 openId = router.commitOrder(afterCloseOpen);
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.prank(BOUNTY_KEEPER);
            OrderV3Types.ExecutionResult memory openRes = router.executeOrder(openId, _mockPythUpdateData(BOUNTY_PRICE));
            assertEq(uint8(openRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));
            assertTrue(vm.revertToStateAndDelete(checkpoint));
        }
    }

    function test_BandIncludesCommitmentCarryForLongAndShortIncreases() public {
        ICfdEngineAdminHost.EngineRiskConfig memory cfg = _engineRiskConfig();
        cfg.riskParams.baseCarryBps = 500;
        cfg.riskParams.vpiFactor = 0.01e18;
        cfg.minOpenSlippageToleranceBps = TOLERANCE_BPS;
        engineAdmin.proposeRiskConfig(cfg);
        vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
        engineAdmin.finalizeRiskConfig();
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);

        for (uint256 dir; dir < 2; ++dir) {
            uint256 dirCheckpoint = vm.snapshotState();
            CfdTypes.Side side = CfdTypes.Side(dir);
            uint256 targetPrice = side == CfdTypes.Side.LONG ? lowPrice : highPrice;

            // Open a live position, then advance 6h so real indexed carry accrues before the increase commit.
            OrderV3Types.OrderRequest memory initialReq = _openRequest(side, 50_000e18, 1000e6, targetPrice);
            vm.prank(BOUNTY_TRADER);
            uint64 initId = router.commitOrder(initialReq);
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.prank(BOUNTY_KEEPER);
            OrderV3Types.ExecutionResult memory initRes = router.executeOrder(initId, _mockPythUpdateData(BOUNTY_PRICE));
            assertEq(uint8(initRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));

            vm.warp(vm.getBlockTimestamp() + 6 hours);
            router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

            // Probe exact commitment carry and committed assessments at commitPrice and highPrice, then rewind.
            uint256 preCommitCheckpoint = vm.snapshotState();
            OrderV3Types.OrderRequest memory probeReq = _openRequest(side, BOUNTY_SIZE, 250e6, targetPrice);
            vm.prank(BOUNTY_TRADER);
            uint64 probeId = router.commitOrder(probeReq);
            OrderV3Types.PendingIntent memory probePending = router.lifecycleBook().pendingIntent(probeId);
            uint256 carry = probePending.commitment.carryCollectedAssets;
            uint256 bounty = probePending.executionBountyAssets;
            OrderV3Types.ExecutionAssessment memory commitAssess =
                policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), BOUNTY_PRICE);
            OrderV3Types.ExecutionAssessment memory highAssess =
                policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), highPrice);
            assertTrue(vm.revertToStateAndDelete(preCommitCheckpoint));

            uint256 commitTradeCost = commitAssess.actionChargeAssessedAssets - carry;
            uint256 highTradeCost = highAssess.actionChargeAssessedAssets - carry;
            assertGt(carry, 0, "existing position accrues commitment carry");
            assertGt(highTradeCost, commitTradeCost, "trade cost rises across the upper tolerance edge");
            // Prove the former bypass window: carry + commitTradeCost exceeded execution-only highTradeCost.
            assertLt(highTradeCost, carry + commitTradeCost);

            uint256 balanceBefore = clearinghouse.balanceAssets(BOUNTY_TRADER);
            uint256 poolBefore = pool.totalAssets();
            uint64 nextIdBefore = router.nextCommitId();

            // 1. Tight maxActionChargeAssets set to carry + commitTradeCost (and 1 atom below carry + highTradeCost)
            // must revert in the tolerance band and roll back carry collection and custody locks.
            OrderV3Types.OrderRequest memory tightAction = _openRequest(side, BOUNTY_SIZE, 250e6, targetPrice);
            tightAction.bounds.maxActionChargeAssets = carry + commitTradeCost;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.ActionCharge,
                    carry + highTradeCost,
                    carry + commitTradeCost
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightAction);
            assertEq(clearinghouse.balanceAssets(BOUNTY_TRADER), balanceBefore, "carry rollback preserves balance");
            assertEq(pool.totalAssets(), poolBefore, "carry rollback preserves pool assets");
            assertEq(router.nextCommitId(), nextIdBefore);
            assertEq(router.lifecycleBook().clientIntent(BOUNTY_TRADER, tightAction.clientOrderId).orderId, 0);

            tightAction.bounds.maxActionChargeAssets = carry + highTradeCost - 1;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.ActionCharge,
                    carry + highTradeCost,
                    carry + highTradeCost - 1
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightAction);

            // 2. Tight maxGrossAccountDebitAssets set to carry + commitTradeCost + bounty (and 1 atom below
            // carry + highTradeCost + bounty) must revert and roll back carry collection.
            OrderV3Types.OrderRequest memory tightGross = _openRequest(side, BOUNTY_SIZE, 250e6, targetPrice);
            tightGross.bounds.maxGrossAccountDebitAssets = carry + commitTradeCost + bounty;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.GrossAccountDebit,
                    carry + highTradeCost + bounty,
                    carry + commitTradeCost + bounty
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightGross);
            assertEq(clearinghouse.balanceAssets(BOUNTY_TRADER), balanceBefore);
            assertEq(pool.totalAssets(), poolBefore);
            assertEq(router.nextCommitId(), nextIdBefore);

            tightGross.bounds.maxGrossAccountDebitAssets = carry + highTradeCost + bounty - 1;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.GrossAccountDebit,
                    carry + highTradeCost + bounty,
                    carry + highTradeCost + bounty - 1
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightGross);

            // 3. Exact inclusive bounds (carry + highTradeCost and carry + highTradeCost + bounty) commit and execute
            // cleanly at highPrice.
            OrderV3Types.OrderRequest memory validInc = _openRequest(side, BOUNTY_SIZE, 250e6, targetPrice);
            validInc.bounds.maxActionChargeAssets = carry + highTradeCost;
            validInc.bounds.maxGrossAccountDebitAssets = carry + highTradeCost + bounty;
            vm.prank(BOUNTY_TRADER);
            uint64 incId = router.commitOrder(validInc);
            assertEq(router.lifecycleBook().pendingIntent(incId).commitment.carryCollectedAssets, carry);
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.prank(BOUNTY_KEEPER);
            OrderV3Types.ExecutionResult memory incRes = router.executeOrder(incId, _mockPythUpdateData(highPrice));
            assertEq(uint8(incRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));

            assertTrue(vm.revertToStateAndDelete(dirCheckpoint));
        }
    }

    function test_BandRejectsConcaveNegativeVpiInteriorPeakAcrossBounds() public {
        uint256[2] memory tolerances = [uint256(TOLERANCE_BPS), uint256(500)];
        for (uint256 t; t < tolerances.length; ++t) {
            uint256 checkpoint = vm.snapshotState();
            uint256 tolBps = tolerances[t];
            uint256 netDepth = pool.totalAssets();
            uint256 lots = (netDepth / 4) / BOUNTY_PRICE;
            uint256 size = lots * CfdTypes.SIZE_QUANTUM;
            uint256 notional = lots * BOUNTY_PRICE;
            uint256 feeBps = engine.executionFeeBps();
            assertGt(feeBps, 0);

            // Calibrate vpiFactor so -vpi(BOUNTY_PRICE) == fee(BOUNTY_PRICE) / 2, placing the concave
            // `fee(p) + vpi(p) = a*p - b*p^2` peak directly inside `(lowPrice, highPrice)` near BOUNTY_PRICE.
            ICfdEngineAdminHost.EngineRiskConfig memory cfg = _engineRiskConfig();
            cfg.riskParams.vpiFactor = Math.mulDiv(netDepth * feeBps, 1e18, 10_000 * notional);
            cfg.minOpenSlippageToleranceBps = tolBps;
            engineAdmin.proposeRiskConfig(cfg);
            vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
            engineAdmin.finalizeRiskConfig();
            router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

            (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, tolBps);

            // Seed opposing LONG skew from BOUNTY_OTHER so BOUNTY_TRADER's SHORT is skew-reducing (`vpi < 0`).
            uint256 traderMargin = notional / 2;
            uint256 traderFunding = notional;
            _fundTrader(BOUNTY_OTHER, traderFunding);
            _fundTrader(BOUNTY_TRADER, traderFunding);
            OrderV3Types.OrderRequest memory seedLong = _openRequest(CfdTypes.Side.LONG, size, traderMargin, lowPrice);
            vm.prank(BOUNTY_OTHER);
            uint64 seedId = router.commitOrder(seedLong);
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.prank(BOUNTY_KEEPER);
            OrderV3Types.ExecutionResult memory seedRes = router.executeOrder(seedId, _mockPythUpdateData(BOUNTY_PRICE));
            assertEq(uint8(seedRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));

            // Probe assessments at lowPrice, highPrice, and the analytical peakPrice.
            uint256 preProbe = vm.snapshotState();
            OrderV3Types.OrderRequest memory probeReq = _openRequest(CfdTypes.Side.SHORT, size, traderMargin, highPrice);
            vm.prank(BOUNTY_TRADER);
            uint64 probeId = router.commitOrder(probeReq);
            uint256 bounty = router.lifecycleBook().pendingIntent(probeId).executionBountyAssets;
            OrderV3Types.ExecutionAssessment memory lowAssess =
                policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), lowPrice);
            OrderV3Types.ExecutionAssessment memory highAssess =
                policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), highPrice);
            assertLt(highAssess.vpiAssets, 0, "counter-skew open has negative VPI");
            uint256 peakPrice =
                Math.mulDiv(highPrice, highAssess.executionFeeAssets, 2 * uint256(-highAssess.vpiAssets));
            assertGt(peakPrice, lowPrice, "peak lies strictly above lowPrice");
            assertLt(peakPrice, highPrice, "peak lies strictly below highPrice");
            OrderV3Types.ExecutionAssessment memory peakAssess =
                policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), peakPrice);
            assertTrue(vm.revertToStateAndDelete(preProbe));

            uint256 endpointMaxAction =
                Math.max(lowAssess.actionChargeAssessedAssets, highAssess.actionChargeAssessedAssets);
            uint256 peakAction = peakAssess.actionChargeAssessedAssets;
            assertGt(peakAction, endpointMaxAction, "concave fee+VPI peaks strictly above both endpoints");

            uint256 endpointMinPostBal =
                Math.min(lowAssess.postSettlementBalanceAssets, highAssess.postSettlementBalanceAssets);
            uint256 peakPostBal = peakAssess.postSettlementBalanceAssets;
            assertLt(peakPostBal, endpointMinPostBal, "convex post-settlement balance dips below both endpoints");

            // 1. Endpoint maxActionChargeAssets (previously accepted!) now reverts at the interior peak.
            OrderV3Types.OrderRequest memory tightAction =
                _openRequest(CfdTypes.Side.SHORT, size, traderMargin, highPrice);
            tightAction.bounds.maxActionChargeAssets = endpointMaxAction;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.ActionCharge,
                    peakAction,
                    endpointMaxAction
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightAction);

            // Even raw peakAction + 2 (1 atom short of the 3-atom rounding slack) reverts.
            tightAction.bounds.maxActionChargeAssets = peakAction + 2;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.ActionCharge,
                    peakAction + 3,
                    peakAction + 2
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightAction);

            // 2. Endpoint maxGrossAccountDebitAssets and peak + bounty + 2 revert.
            OrderV3Types.OrderRequest memory tightGross =
                _openRequest(CfdTypes.Side.SHORT, size, traderMargin, highPrice);
            tightGross.bounds.maxGrossAccountDebitAssets = endpointMaxAction + bounty;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.GrossAccountDebit,
                    peakAction + bounty,
                    endpointMaxAction + bounty
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightGross);

            tightGross.bounds.maxGrossAccountDebitAssets = peakAction + bounty + 2;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.GrossAccountDebit,
                    peakAction + bounty + 3,
                    peakAction + bounty + 2
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightGross);

            // 3. Endpoint minPostSettlementBalanceAssets and peakPostBal - 2 revert.
            OrderV3Types.OrderRequest memory tightBal = _openRequest(CfdTypes.Side.SHORT, size, traderMargin, highPrice);
            tightBal.bounds.maxActionChargeAssets = peakAction + 3;
            tightBal.bounds.maxGrossAccountDebitAssets = peakAction + bounty + 3;
            tightBal.bounds.minPostSettlementBalanceAssets = endpointMinPostBal;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.PostSettlementBalance,
                    peakPostBal,
                    endpointMinPostBal
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightBal);

            tightBal.bounds.minPostSettlementBalanceAssets = peakPostBal - 2;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.PostSettlementBalance,
                    peakPostBal - 3,
                    peakPostBal - 2
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightBal);

            // 4. Slack-inclusive peak bounds pass commit and execute cleanly at lowPrice, peakPrice, and highPrice.
            uint256[3] memory execPrices = [lowPrice, peakPrice, highPrice];
            for (uint256 p; p < execPrices.length; ++p) {
                uint256 execCheckpoint = vm.snapshotState();
                OrderV3Types.OrderRequest memory validReq =
                    _openRequest(CfdTypes.Side.SHORT, size, traderMargin, highPrice);
                validReq.bounds.maxActionChargeAssets = peakAction + 3;
                validReq.bounds.maxGrossAccountDebitAssets = peakAction + bounty + 3;
                validReq.bounds.minPostSettlementBalanceAssets = peakPostBal - 3;
                vm.prank(BOUNTY_TRADER);
                uint64 openId = router.commitOrder(validReq);
                vm.warp(vm.getBlockTimestamp() + 2);
                vm.prank(BOUNTY_KEEPER);
                OrderV3Types.ExecutionResult memory execRes =
                    router.executeOrder(openId, _mockPythUpdateData(execPrices[p]));
                assertEq(uint8(execRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));
                assertTrue(vm.revertToStateAndDelete(execCheckpoint));
            }

            assertTrue(vm.revertToStateAndDelete(checkpoint));
        }
    }

    function test_BandAllowsZeroActionChargeOnDeepNetRebateWhileEnforcingPostBalanceSlack() public {
        uint256 netDepth = pool.totalAssets();
        uint256 lots = (netDepth / 4) / BOUNTY_PRICE;
        uint256 size = lots * CfdTypes.SIZE_QUANTUM;
        uint256 notional = lots * BOUNTY_PRICE;
        uint256 feeBps = engine.executionFeeBps();

        // Set vpiFactor = 4x the peak-matching factor so |vpi| ≈ 2 * fee (deep net rebate across the entire band).
        ICfdEngineAdminHost.EngineRiskConfig memory cfg = _engineRiskConfig();
        cfg.riskParams.vpiFactor = Math.mulDiv(netDepth * feeBps * 4, 1e18, 10_000 * notional);
        cfg.minOpenSlippageToleranceBps = 500;
        engineAdmin.proposeRiskConfig(cfg);
        vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
        engineAdmin.finalizeRiskConfig();
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, 500);
        uint256 traderMargin = notional / 2;
        uint256 traderFunding = notional;
        _fundTrader(BOUNTY_OTHER, traderFunding);
        _fundTrader(BOUNTY_TRADER, traderFunding);

        OrderV3Types.OrderRequest memory seedLong = _openRequest(CfdTypes.Side.LONG, size, traderMargin, lowPrice);
        vm.prank(BOUNTY_OTHER);
        uint64 seedId = router.commitOrder(seedLong);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(BOUNTY_KEEPER);
        OrderV3Types.ExecutionResult memory seedRes = router.executeOrder(seedId, _mockPythUpdateData(BOUNTY_PRICE));
        assertEq(uint8(seedRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));

        uint256 preProbe = vm.snapshotState();
        OrderV3Types.OrderRequest memory probeReq = _openRequest(CfdTypes.Side.SHORT, size, traderMargin, highPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 probeId = router.commitOrder(probeReq);
        uint256 bounty = router.lifecycleBook().pendingIntent(probeId).executionBountyAssets;
        OrderV3Types.ExecutionAssessment memory lowAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), lowPrice);
        OrderV3Types.ExecutionAssessment memory highAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), highPrice);
        assertTrue(vm.revertToStateAndDelete(preProbe));

        assertLt(int256(lowAssess.executionFeeAssets) + lowAssess.vpiAssets + 3, 0, "deep net rebate across band");
        assertLt(int256(highAssess.executionFeeAssets) + highAssess.vpiAssets + 3, 0);

        // Even under deep net rebate, minPostSettlementBalanceAssets enforces the 3-atom rounding slack at lowPrice.
        OrderV3Types.OrderRequest memory tightFloor = _openRequest(CfdTypes.Side.SHORT, size, traderMargin, highPrice);
        tightFloor.bounds.maxActionChargeAssets = 0;
        tightFloor.bounds.maxGrossAccountDebitAssets = bounty;
        tightFloor.bounds.minPostSettlementBalanceAssets = lowAssess.postSettlementBalanceAssets;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.PostSettlementBalance,
                lowAssess.postSettlementBalanceAssets - 3,
                lowAssess.postSettlementBalanceAssets
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightFloor);

        // Zero maxActionChargeAssets and bounty-only maxGrossAccountDebitAssets remain valid and execute across band.
        uint256[3] memory execPrices = [lowPrice, BOUNTY_PRICE, highPrice];
        for (uint256 p; p < execPrices.length; ++p) {
            uint256 execCheckpoint = vm.snapshotState();
            OrderV3Types.OrderRequest memory rebateReq =
                _openRequest(CfdTypes.Side.SHORT, size, traderMargin, highPrice);
            rebateReq.bounds.maxActionChargeAssets = 0;
            rebateReq.bounds.maxGrossAccountDebitAssets = bounty;
            rebateReq.bounds.minPostSettlementBalanceAssets = clearinghouse.balanceAssets(BOUNTY_TRADER) - bounty;
            vm.prank(BOUNTY_TRADER);
            uint64 openId = router.commitOrder(rebateReq);
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.prank(BOUNTY_KEEPER);
            OrderV3Types.ExecutionResult memory execRes =
                router.executeOrder(openId, _mockPythUpdateData(execPrices[p]));
            assertEq(uint8(execRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));
            assertTrue(vm.revertToStateAndDelete(execCheckpoint));
        }
    }

}
