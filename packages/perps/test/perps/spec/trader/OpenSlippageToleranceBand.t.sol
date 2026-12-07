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
import {IOrderRouterAdminHost} from "@plether/perps/interfaces/IOrderRouterAdminHost.sol";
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
            _assertQueuedFlipRejectedForDirection(CfdTypes.Side(dir));
            assertTrue(vm.revertToStateAndDelete(checkpoint));
        }
    }

    function _assertQueuedFlipRejectedForDirection(
        CfdTypes.Side liveSide
    ) private {
        CfdTypes.Side opposingSide = liveSide == CfdTypes.Side.LONG ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG;
        _open(BOUNTY_TRADER, liveSide, BOUNTY_SIZE, 250e6, BOUNTY_PRICE);

        // Queue a full close (even with tight targetPrice = commitPrice, which is unconstrained on closes).
        OrderV3Types.OrderRequest memory closeReq = _bountyRequest(liveSide, true, BOUNTY_SIZE, 0);
        closeReq.targetPrice = BOUNTY_PRICE;
        vm.prank(BOUNTY_TRADER);
        uint64 closeId = router.commitOrder(closeReq);

        // Even with minOpenSlippageToleranceBps == 0, queueing an opposing open behind a pending close reverts.
        OrderV3Types.OrderRequest memory flipReq =
            _openRequest(opposingSide, BOUNTY_SIZE, 250e6, opposingSide == CfdTypes.Side.LONG ? 1 : engine.CAP_PRICE());
        vm.expectRevert(
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                uint8(CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING)
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(flipReq);

        // With minOpenSlippageToleranceBps > 0, queueing an opposing open with wide bounds also reverts.
        _setToleranceBps(TOLERANCE_BPS);
        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);
        uint256 opposingTarget = opposingSide == CfdTypes.Side.LONG ? lowPrice : highPrice;

        // Re-queue a fresh close since the 72h timelock warp expired the previous one.
        vm.prank(BOUNTY_KEEPER);
        router.expireOrder(closeId);
        closeReq = _bountyRequest(liveSide, true, BOUNTY_SIZE, 0);
        closeReq.targetPrice = BOUNTY_PRICE;
        vm.prank(BOUNTY_TRADER);
        closeId = router.commitOrder(closeReq);

        flipReq = _openRequest(opposingSide, BOUNTY_SIZE, 250e6, opposingTarget);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                uint8(CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING)
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(flipReq);

        // After the close executes, the opposing open commits and executes cleanly.
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(BOUNTY_KEEPER);
        OrderV3Types.ExecutionResult memory res = router.executeOrder(closeId, _mockPythUpdateData(BOUNTY_PRICE));
        assertEq(uint8(res.status), uint8(OrderV3Types.LifecycleStatus.Executed));

        flipReq = _openRequest(opposingSide, BOUNTY_SIZE, 250e6, opposingTarget);
        vm.prank(BOUNTY_TRADER);
        uint64 openId = router.commitOrder(flipReq);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(BOUNTY_KEEPER);
        res = router.executeOrder(openId, _mockPythUpdateData(BOUNTY_PRICE));
        assertEq(uint8(res.status), uint8(OrderV3Types.LifecycleStatus.Executed));
    }

    struct CarryProbe {
        uint256 carry;
        uint256 bounty;
        uint256 commitTradeCost;
        uint256 highTradeCost;
    }

    struct ConcaveScenario {
        uint256 size;
        uint256 margin;
        uint256 lowPrice;
        uint256 highPrice;
        uint256 peakPrice;
        uint256 bounty;
        uint256 endpointMaxAction;
        uint256 peakAction;
        uint256 endpointMinPostBal;
        uint256 peakPostBal;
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
            _assertCommitmentCarryForDirection(CfdTypes.Side(dir), lowPrice, highPrice);
            assertTrue(vm.revertToStateAndDelete(dirCheckpoint));
        }
    }

    function _assertCommitmentCarryForDirection(
        CfdTypes.Side side,
        uint256 lowPrice,
        uint256 highPrice
    ) private {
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

        CarryProbe memory p = _probeCarryIncrease(side, targetPrice, highPrice);
        _assertTightCarryBoundsRevert(side, targetPrice, p);

        // Exact inclusive bounds (carry + highTradeCost and carry + highTradeCost + bounty) commit and execute
        // cleanly at highPrice.
        OrderV3Types.OrderRequest memory validInc = _openRequest(side, BOUNTY_SIZE, 250e6, targetPrice);
        validInc.bounds.maxActionChargeAssets = p.carry + p.highTradeCost;
        validInc.bounds.maxGrossAccountDebitAssets = p.carry + p.highTradeCost + p.bounty;
        vm.prank(BOUNTY_TRADER);
        uint64 incId = router.commitOrder(validInc);
        assertEq(router.lifecycleBook().pendingIntent(incId).commitment.carryCollectedAssets, p.carry);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(BOUNTY_KEEPER);
        OrderV3Types.ExecutionResult memory incRes = router.executeOrder(incId, _mockPythUpdateData(highPrice));
        assertEq(uint8(incRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));
    }

    function _assertTightCarryBoundsRevert(
        CfdTypes.Side side,
        uint256 targetPrice,
        CarryProbe memory p
    ) private {
        uint256 balanceBefore = clearinghouse.balanceAssets(BOUNTY_TRADER);
        uint256 poolBefore = pool.totalAssets();
        uint64 nextIdBefore = router.nextCommitId();

        // 1. Tight maxActionChargeAssets set to carry + commitTradeCost (and 1 atom below carry + highTradeCost)
        // must revert in the tolerance band and roll back carry collection and custody locks.
        OrderV3Types.OrderRequest memory tightAction = _openRequest(side, BOUNTY_SIZE, 250e6, targetPrice);
        tightAction.bounds.maxActionChargeAssets = p.carry + p.commitTradeCost;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.ActionCharge,
                p.carry + p.highTradeCost,
                p.carry + p.commitTradeCost
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightAction);
        assertEq(clearinghouse.balanceAssets(BOUNTY_TRADER), balanceBefore, "carry rollback preserves balance");
        assertEq(pool.totalAssets(), poolBefore, "carry rollback preserves pool assets");
        assertEq(router.nextCommitId(), nextIdBefore);
        assertEq(router.lifecycleBook().clientIntent(BOUNTY_TRADER, tightAction.clientOrderId).orderId, 0);

        tightAction.bounds.maxActionChargeAssets = p.carry + p.highTradeCost - 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.ActionCharge,
                p.carry + p.highTradeCost,
                p.carry + p.highTradeCost - 1
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightAction);

        // 2. Tight maxGrossAccountDebitAssets set to carry + commitTradeCost + bounty (and 1 atom below
        // carry + highTradeCost + bounty) must revert and roll back carry collection.
        OrderV3Types.OrderRequest memory tightGross = _openRequest(side, BOUNTY_SIZE, 250e6, targetPrice);
        tightGross.bounds.maxGrossAccountDebitAssets = p.carry + p.commitTradeCost + p.bounty;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.GrossAccountDebit,
                p.carry + p.highTradeCost + p.bounty,
                p.carry + p.commitTradeCost + p.bounty
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightGross);
        assertEq(clearinghouse.balanceAssets(BOUNTY_TRADER), balanceBefore);
        assertEq(pool.totalAssets(), poolBefore);
        assertEq(router.nextCommitId(), nextIdBefore);

        tightGross.bounds.maxGrossAccountDebitAssets = p.carry + p.highTradeCost + p.bounty - 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.GrossAccountDebit,
                p.carry + p.highTradeCost + p.bounty,
                p.carry + p.highTradeCost + p.bounty - 1
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightGross);
    }

    function _probeCarryIncrease(
        CfdTypes.Side side,
        uint256 targetPrice,
        uint256 highPrice
    ) private returns (CarryProbe memory p) {
        uint256 preCommitCheckpoint = vm.snapshotState();
        OrderV3Types.OrderRequest memory probeReq = _openRequest(side, BOUNTY_SIZE, 250e6, targetPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 probeId = router.commitOrder(probeReq);
        OrderV3Types.PendingIntent memory probePending = router.lifecycleBook().pendingIntent(probeId);
        p.carry = probePending.commitment.carryCollectedAssets;
        p.bounty = probePending.executionBountyAssets;
        OrderV3Types.ExecutionAssessment memory commitAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), BOUNTY_PRICE);
        OrderV3Types.ExecutionAssessment memory highAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), highPrice);
        assertTrue(vm.revertToStateAndDelete(preCommitCheckpoint));

        p.commitTradeCost = commitAssess.actionChargeAssessedAssets - p.carry;
        p.highTradeCost = highAssess.actionChargeAssessedAssets - p.carry;
        assertGt(p.carry, 0, "existing position accrues commitment carry");
        assertGt(p.highTradeCost, p.commitTradeCost, "trade cost rises across the upper tolerance edge");
        // Prove the former bypass window: carry + commitTradeCost exceeded execution-only highTradeCost.
        assertLt(p.highTradeCost, p.carry + p.commitTradeCost);
    }

    function test_BandRejectsConcaveNegativeVpiInteriorPeakAcrossBounds() public {
        uint256[2] memory tolerances = [uint256(TOLERANCE_BPS), uint256(500)];
        for (uint256 t; t < tolerances.length; ++t) {
            uint256 checkpoint = vm.snapshotState();
            ConcaveScenario memory s = _setupAndProbeConcavePeak(tolerances[t]);
            _assertConcavePeakBoundsRejected(s);
            _assertConcavePeakExecutesAcrossBand(s);
            assertTrue(vm.revertToStateAndDelete(checkpoint));
        }
    }

    function _setupCounterSkewScenario(
        uint256 tolBps,
        uint256 vpiFactorMultiplier
    ) private returns (uint256 size, uint256 margin, uint256 lowPrice, uint256 highPrice) {
        uint256 netDepth = pool.totalAssets();
        uint256 lots = (netDepth / 4) / BOUNTY_PRICE;
        size = lots * CfdTypes.SIZE_QUANTUM;
        uint256 notional = lots * BOUNTY_PRICE;
        uint256 feeBps = engine.executionFeeBps();
        assertGt(feeBps, 0);

        // Multiplier 1 places `-vpi(BOUNTY_PRICE) == fee(BOUNTY_PRICE) / 2` (concave peak near BOUNTY_PRICE);
        // multiplier 4 places `|vpi| ≈ 2 * fee` (deep net rebate across the entire band).
        ICfdEngineAdminHost.EngineRiskConfig memory cfg = _engineRiskConfig();
        cfg.riskParams.vpiFactor = Math.mulDiv(netDepth * feeBps * vpiFactorMultiplier, 1e18, 10_000 * notional);
        cfg.minOpenSlippageToleranceBps = tolBps;
        engineAdmin.proposeRiskConfig(cfg);
        vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
        engineAdmin.finalizeRiskConfig();
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

        (lowPrice, highPrice) = _bandEdges(BOUNTY_PRICE, tolBps);
        margin = notional / 2;
        _fundTrader(BOUNTY_OTHER, notional);
        _fundTrader(BOUNTY_TRADER, notional);

        OrderV3Types.OrderRequest memory seedLong = _openRequest(CfdTypes.Side.LONG, size, margin, lowPrice);
        vm.prank(BOUNTY_OTHER);
        uint64 seedId = router.commitOrder(seedLong);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.prank(BOUNTY_KEEPER);
        OrderV3Types.ExecutionResult memory seedRes = router.executeOrder(seedId, _mockPythUpdateData(BOUNTY_PRICE));
        assertEq(uint8(seedRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));
    }

    function _setupAndProbeConcavePeak(
        uint256 tolBps
    ) private returns (ConcaveScenario memory s) {
        (s.size, s.margin, s.lowPrice, s.highPrice) = _setupCounterSkewScenario(tolBps, 1);

        uint256 preProbe = vm.snapshotState();
        OrderV3Types.OrderRequest memory probeReq = _openRequest(CfdTypes.Side.SHORT, s.size, s.margin, s.highPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 probeId = router.commitOrder(probeReq);
        s.bounty = router.lifecycleBook().pendingIntent(probeId).executionBountyAssets;
        OrderV3Types.ExecutionAssessment memory lowAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), s.lowPrice);
        OrderV3Types.ExecutionAssessment memory highAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), s.highPrice);
        assertLt(highAssess.vpiAssets, 0, "counter-skew open has negative VPI");
        s.peakPrice = Math.mulDiv(s.highPrice, highAssess.executionFeeAssets, 2 * uint256(-highAssess.vpiAssets));
        assertGt(s.peakPrice, s.lowPrice, "peak lies strictly above lowPrice");
        assertLt(s.peakPrice, s.highPrice, "peak lies strictly below highPrice");
        OrderV3Types.ExecutionAssessment memory peakAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), s.peakPrice);
        assertTrue(vm.revertToStateAndDelete(preProbe));

        s.endpointMaxAction = Math.max(lowAssess.actionChargeAssessedAssets, highAssess.actionChargeAssessedAssets);
        s.peakAction = peakAssess.actionChargeAssessedAssets;
        assertGt(s.peakAction, s.endpointMaxAction, "concave fee+VPI peaks strictly above both endpoints");

        s.endpointMinPostBal = Math.min(lowAssess.postSettlementBalanceAssets, highAssess.postSettlementBalanceAssets);
        s.peakPostBal = peakAssess.postSettlementBalanceAssets;
        assertLt(s.peakPostBal, s.endpointMinPostBal, "convex post-settlement balance dips below both endpoints");
    }

    function _assertConcavePeakBoundsRejected(
        ConcaveScenario memory s
    ) private {
        // 1. Endpoint maxActionChargeAssets (previously accepted!) and peakAction + 2 revert.
        OrderV3Types.OrderRequest memory tightAction = _openRequest(CfdTypes.Side.SHORT, s.size, s.margin, s.highPrice);
        tightAction.bounds.maxActionChargeAssets = s.endpointMaxAction;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.ActionCharge,
                s.peakAction,
                s.endpointMaxAction
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightAction);

        tightAction.bounds.maxActionChargeAssets = s.peakAction + 2;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.ActionCharge,
                s.peakAction + 3,
                s.peakAction + 2
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightAction);

        // 2. Endpoint maxGrossAccountDebitAssets and peak + bounty + 2 revert.
        OrderV3Types.OrderRequest memory tightGross = _openRequest(CfdTypes.Side.SHORT, s.size, s.margin, s.highPrice);
        tightGross.bounds.maxGrossAccountDebitAssets = s.endpointMaxAction + s.bounty;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.GrossAccountDebit,
                s.peakAction + s.bounty,
                s.endpointMaxAction + s.bounty
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightGross);

        tightGross.bounds.maxGrossAccountDebitAssets = s.peakAction + s.bounty + 2;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.GrossAccountDebit,
                s.peakAction + s.bounty + 3,
                s.peakAction + s.bounty + 2
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightGross);

        // 3. Endpoint minPostSettlementBalanceAssets and peakPostBal - 2 revert.
        OrderV3Types.OrderRequest memory tightBal = _openRequest(CfdTypes.Side.SHORT, s.size, s.margin, s.highPrice);
        tightBal.bounds.maxActionChargeAssets = s.peakAction + 3;
        tightBal.bounds.maxGrossAccountDebitAssets = s.peakAction + s.bounty + 3;
        tightBal.bounds.minPostSettlementBalanceAssets = s.endpointMinPostBal;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.PostSettlementBalance,
                s.peakPostBal,
                s.endpointMinPostBal
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightBal);

        tightBal.bounds.minPostSettlementBalanceAssets = s.peakPostBal - 2;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.PostSettlementBalance,
                s.peakPostBal - 3,
                s.peakPostBal - 2
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightBal);
    }

    function _assertConcavePeakExecutesAcrossBand(
        ConcaveScenario memory s
    ) private {
        // Slack-inclusive peak bounds pass commit and execute cleanly at lowPrice, peakPrice, and highPrice.
        uint256[3] memory execPrices = [s.lowPrice, s.peakPrice, s.highPrice];
        for (uint256 p; p < execPrices.length; ++p) {
            uint256 execCheckpoint = vm.snapshotState();
            OrderV3Types.OrderRequest memory validReq = _openRequest(CfdTypes.Side.SHORT, s.size, s.margin, s.highPrice);
            validReq.bounds.maxActionChargeAssets = s.peakAction + 3;
            validReq.bounds.maxGrossAccountDebitAssets = s.peakAction + s.bounty + 3;
            validReq.bounds.minPostSettlementBalanceAssets = s.peakPostBal - 3;
            vm.prank(BOUNTY_TRADER);
            uint64 openId = router.commitOrder(validReq);
            vm.warp(vm.getBlockTimestamp() + 2);
            vm.prank(BOUNTY_KEEPER);
            OrderV3Types.ExecutionResult memory execRes =
                router.executeOrder(openId, _mockPythUpdateData(execPrices[p]));
            assertEq(uint8(execRes.status), uint8(OrderV3Types.LifecycleStatus.Executed));
            assertTrue(vm.revertToStateAndDelete(execCheckpoint));
        }
    }

    function test_BandAllowsZeroActionChargeOnDeepNetRebateWhileEnforcingPostBalanceSlack() public {
        ConcaveScenario memory s;
        (s.size, s.margin, s.lowPrice, s.highPrice) = _setupCounterSkewScenario(500, 4);

        uint256 preProbe = vm.snapshotState();
        OrderV3Types.OrderRequest memory probeReq = _openRequest(CfdTypes.Side.SHORT, s.size, s.margin, s.highPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 probeId = router.commitOrder(probeReq);
        s.bounty = router.lifecycleBook().pendingIntent(probeId).executionBountyAssets;
        OrderV3Types.ExecutionAssessment memory lowAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), s.lowPrice);
        OrderV3Types.ExecutionAssessment memory highAssess =
            policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), s.highPrice);
        assertTrue(vm.revertToStateAndDelete(preProbe));

        assertLt(int256(lowAssess.executionFeeAssets) + lowAssess.vpiAssets + 3, 0, "deep net rebate across band");
        assertLt(int256(highAssess.executionFeeAssets) + highAssess.vpiAssets + 3, 0);
        s.peakPostBal = lowAssess.postSettlementBalanceAssets;

        // Even under deep net rebate, minPostSettlementBalanceAssets enforces the 3-atom rounding slack at lowPrice.
        OrderV3Types.OrderRequest memory tightFloor = _openRequest(CfdTypes.Side.SHORT, s.size, s.margin, s.highPrice);
        tightFloor.bounds.maxActionChargeAssets = 0;
        tightFloor.bounds.maxGrossAccountDebitAssets = s.bounty;
        tightFloor.bounds.minPostSettlementBalanceAssets = s.peakPostBal;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.PostSettlementBalance,
                s.peakPostBal - 3,
                s.peakPostBal
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightFloor);

        _assertDeepRebateExecutesAcrossBand(s);
    }

    function _assertDeepRebateExecutesAcrossBand(
        ConcaveScenario memory s
    ) private {
        // Zero maxActionChargeAssets and bounty-only maxGrossAccountDebitAssets remain valid and execute across band.
        uint256[3] memory execPrices = [s.lowPrice, BOUNTY_PRICE, s.highPrice];
        for (uint256 p; p < execPrices.length; ++p) {
            uint256 execCheckpoint = vm.snapshotState();
            OrderV3Types.OrderRequest memory rebateReq =
                _openRequest(CfdTypes.Side.SHORT, s.size, s.margin, s.highPrice);
            rebateReq.bounds.maxActionChargeAssets = 0;
            rebateReq.bounds.maxGrossAccountDebitAssets = s.bounty;
            rebateReq.bounds.minPostSettlementBalanceAssets = clearinghouse.balanceAssets(BOUNTY_TRADER) - s.bounty;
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

    function _setSkewAndTolerance(
        uint256 maxSkewRatio,
        uint256 toleranceBps
    ) private {
        ICfdEngineAdminHost.EngineRiskConfig memory cfg = _engineRiskConfig();
        cfg.riskParams.maxSkewRatio = maxSkewRatio;
        cfg.minOpenSlippageToleranceBps = toleranceBps;
        engineAdmin.proposeRiskConfig(cfg);
        vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
        engineAdmin.finalizeRiskConfig();
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));
    }

    function test_PendingSameSideOpenAndOpposingCloseSkewRejectedAtCommitAndBand() public {
        _fundTrader(BOUNTY_TRADER, 50_000e6);
        _fundTrader(BOUNTY_OTHER, 50_000e6);
        uint256 baseCp = vm.snapshotState();

        _setSkewAndTolerance(0.4e18, 0);
        uint256 maxSkewAssets = Math.mulDiv(pool.totalAssets(), 0.4e18, 1e18);
        uint256 capLots = maxSkewAssets / BOUNTY_PRICE;
        uint256 capSize = capLots * CfdTypes.SIZE_QUANTUM;
        uint256 smallSize = 2000e18;

        _assertPendingOpenSkewBlockedAtCommitPrice(capSize, smallSize);
        _assertPendingOpposingCloseSkewBlockedAtCommitPrice(capSize);

        assertTrue(vm.revertToStateAndDelete(baseCp));
        _setSkewAndTolerance(0.4e18, TOLERANCE_BPS);
        _assertPendingOpenSkewBlockedAtHighPrice(capLots, smallSize);
    }

    function _assertPendingOpenSkewBlockedAtCommitPrice(
        uint256 capSize,
        uint256 smallSize
    ) private {
        uint256 cp = vm.snapshotState();
        // Queue a tiny LONG on BOUNTY_TRADER, then attempt a cap-sized LONG on both same and second account.
        OrderV3Types.OrderRequest memory smallReq = _openRequest(CfdTypes.Side.LONG, smallSize, 100e6, 1);
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(smallReq);

        OrderV3Types.OrderRequest memory sameAccBig = _openRequest(CfdTypes.Side.LONG, capSize, 15_000e6, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH)
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(sameAccBig);

        OrderV3Types.OrderRequest memory otherAccBig = _openRequest(CfdTypes.Side.LONG, capSize, 15_000e6, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH)
            )
        );
        vm.prank(BOUNTY_OTHER);
        router.commitOrder(otherAccBig);
        assertTrue(vm.revertToStateAndDelete(cp));
    }

    function _assertPendingOpposingCloseSkewBlockedAtCommitPrice(
        uint256 capSize
    ) private {
        uint256 cp = vm.snapshotState();
        // BOUNTY_OTHER holds 10k SHORT and queues its full close; BOUNTY_TRADER cannot lean on that SHORT to
        // commit capSize + 5k LONG.
        _open(BOUNTY_OTHER, CfdTypes.Side.SHORT, 10_000e18, 500e6, BOUNTY_PRICE);
        OrderV3Types.OrderRequest memory closeShort = _bountyRequest(CfdTypes.Side.SHORT, true, 10_000e18, 0);
        vm.prank(BOUNTY_OTHER);
        router.commitOrder(closeShort);

        OrderV3Types.OrderRequest memory bigLong = _openRequest(CfdTypes.Side.LONG, capSize + 5000e18, 15_000e6, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH)
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(bigLong);
        assertTrue(vm.revertToStateAndDelete(cp));
    }

    function _assertPendingOpenSkewBlockedAtHighPrice(
        uint256 capLots,
        uint256 smallSize
    ) private {
        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);
        uint256 smallLots = smallSize / CfdTypes.SIZE_QUANTUM;
        uint64 id1;
        {
            // Queue smallSize LONG on BOUNTY_OTHER, then commit a LONG on BOUNTY_TRADER that fits cumulatively at
            // commitPrice (`capLots`) but exceeds maxSkewAssets at highPrice.
            OrderV3Types.OrderRequest memory smallReq = _openRequest(CfdTypes.Side.LONG, smallSize, 100e6, lowPrice);
            vm.prank(BOUNTY_OTHER);
            id1 = router.commitOrder(smallReq);
        }
        {
            OrderV3Types.OrderRequest memory tightSecond =
                _openRequest(CfdTypes.Side.LONG, (capLots - smallLots) * CfdTypes.SIZE_QUANTUM, 15_000e6, lowPrice);
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdEngineTypes.CfdEngine__TypedOrderFailure.selector,
                    CfdEnginePlanTypes.ExecutionFailurePolicyCategory.ProtocolStateInvalidated,
                    uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH),
                    false
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightSecond);
        }
        uint64 id2;
        {
            // Sizing so `(smallLots + secondLots) * highPrice <= maxSkewAssets` passes commit and executes at highPrice.
            uint256 bandCapLots = Math.mulDiv(pool.totalAssets(), 0.4e18, 1e18) / highPrice;
            OrderV3Types.OrderRequest memory safeSecond =
                _openRequest(CfdTypes.Side.LONG, (bandCapLots - smallLots) * CfdTypes.SIZE_QUANTUM, 15_000e6, lowPrice);
            vm.prank(BOUNTY_TRADER);
            id2 = router.commitOrder(safeSecond);
        }
        vm.warp(vm.getBlockTimestamp() + 2);
        bytes[] memory update = _mockPythUpdateData(highPrice);
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(id1, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(id2, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
    }

    function test_PostCommitLpDepositCannotLoosenExecutionSkewCap() public {
        _fundTrader(BOUNTY_TRADER, 50_000e6);
        _fundTrader(BOUNTY_OTHER, 50_000e6);

        {
            uint256 cp = vm.snapshotState();
            // Queue a Junior LP deposit BEFORE the 72h config warp so it is matured when the open commits.
            uint256 lpDepositAssets = 500_000e6;
            settlementToken.mint(BOUNTY_OTHER, lpDepositAssets);
            vm.startPrank(BOUNTY_OTHER);
            settlementToken.approve(address(juniorVault), lpDepositAssets);
            juniorVault.requestDeposit(lpDepositAssets, BOUNTY_OTHER, BOUNTY_OTHER);
            vm.stopPrank();

            _setSkewAndTolerance(0.4e18, TOLERANCE_BPS);
            _assertLpDepositDoesNotLoosenSkewCap(lpDepositAssets);
            assertTrue(vm.revertToStateAndDelete(cp));
        }

        _assertDepthDropStillTightensSkewCap();
    }

    function _assertLpDepositDoesNotLoosenSkewCap(
        uint256 lpDepositAssets
    ) private {
        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);
        uint256 commitDepth = pool.totalAssets();
        uint256 bandCapSize = (Math.mulDiv(commitDepth, 0.4e18, 1e18) / highPrice) * CfdTypes.SIZE_QUANTUM;

        // Branch 1: settleLpEpoch raises live depth by +500k, yet executing above highPrice still fails SKEW_TOO_HIGH.
        {
            uint256 cp = vm.snapshotState();
            OrderV3Types.OrderRequest memory req = _openRequest(CfdTypes.Side.LONG, bandCapSize, 15_000e6, lowPrice);
            vm.prank(BOUNTY_TRADER);
            uint64 orderId = router.commitOrder(req);
            assertEq(router.lifecycleBook().openCommitMaxSkewAssets(orderId), Math.mulDiv(commitDepth, 0.4e18, 1e18));

            router.settleLpEpoch(_mockPythUpdateData(BOUNTY_PRICE));
            assertEq(pool.totalAssets(), commitDepth + lpDepositAssets);

            vm.warp(vm.getBlockTimestamp() + 2);
            OrderV3Types.OrderReceipt memory receipt =
                _bountyExecute(orderId, highPrice + 500_000, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Failed);
            assertEq(uint8(receipt.reason), uint8(OrderV3Types.TerminalReason.PlannerRejected));
            assertEq(receipt.failure.code, uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH));
            assertEq(router.lifecycleBook().openCommitMaxSkewAssets(orderId), 0);
            assertTrue(vm.revertToStateAndDelete(cp));
        }

        // Branch 2: executing within commit-time skew capacity still succeeds after the LP deposit settles.
        {
            uint256 cp = vm.snapshotState();
            OrderV3Types.OrderRequest memory safeReq = _openRequest(CfdTypes.Side.LONG, bandCapSize, 15_000e6, lowPrice);
            vm.prank(BOUNTY_TRADER);
            uint64 safeId = router.commitOrder(safeReq);
            router.settleLpEpoch(_mockPythUpdateData(BOUNTY_PRICE));
            vm.warp(vm.getBlockTimestamp() + 2);
            _bountyExecute(safeId, highPrice, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
            assertTrue(vm.revertToStateAndDelete(cp));
        }
    }

    function _assertDepthDropStillTightensSkewCap() private {
        uint256 cp = vm.snapshotState();
        _setSkewAndTolerance(0.4e18, TOLERANCE_BPS);
        (, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);

        // BOUNTY_OTHER opens 10k LONG at 1.80 and queues a close at 1.00 (~8k reserved payout).
        _open(BOUNTY_OTHER, CfdTypes.Side.LONG, 10_000e18, 20_000e6, 180_000_000);
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

        uint64 closeId;
        {
            OrderV3Types.OrderRequest memory closeReq = _bountyRequest(CfdTypes.Side.LONG, true, 10_000e18, 0);
            vm.prank(BOUNTY_OTHER);
            closeId = router.commitOrder(closeReq);
        }

        uint256 reservedPayout = router.lifecycleBook().unexpiredClosePayoutAssets();
        uint256 expectedPostCloseDepth = pool.totalAssets() - reservedPayout;
        uint64 openId;
        {
            uint256 bandCapSize =
                (Math.mulDiv(expectedPostCloseDepth, 0.4e18, 1e18) / highPrice) * CfdTypes.SIZE_QUANTUM;
            OrderV3Types.OrderRequest memory shortReq =
                _openRequest(CfdTypes.Side.SHORT, bandCapSize, 15_000e6, highPrice);
            vm.prank(BOUNTY_TRADER);
            openId = router.commitOrder(shortReq);
        }

        // Price drops to 0.50 when closeId settles, paying ~13k out of HousePool (5k beyond commit reserve).
        vm.warp(vm.getBlockTimestamp() + 2);
        _bountyExecute(closeId, 50_000_000, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        assertLt(pool.totalAssets(), expectedPostCloseDepth);

        OrderV3Types.OrderReceipt memory receipt =
            _bountyExecute(openId, highPrice, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Failed);
        assertEq(uint8(receipt.reason), uint8(OrderV3Types.TerminalReason.PlannerRejected));
        assertEq(receipt.failure.code, uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH));
        assertTrue(vm.revertToStateAndDelete(cp));
    }

    function test_CreditedCloseCannotBypassPostPositionSizeBound() public {
        _fundTrader(BOUNTY_TRADER, 50_000e6);

        for (uint256 mode; mode < 2; ++mode) {
            uint256 cp = vm.snapshotState();
            uint256 tolBps = mode == 0 ? 0 : TOLERANCE_BPS;
            // Propose both configs together in one 72h timelock warp so the test stays inside weekday market hours.
            IOrderRouterAdminHost.RouterConfig memory rCfg = _routerConfig();
            rCfg.maxPendingOrders = 5;
            routerAdmin.proposeRouterConfig(rCfg);
            if (tolBps != 0) {
                ICfdEngineAdminHost.EngineRiskConfig memory cfg = _engineRiskConfig();
                cfg.minOpenSlippageToleranceBps = tolBps;
                engineAdmin.proposeRiskConfig(cfg);
            }
            vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
            routerAdmin.finalizeRouterConfig();
            if (tolBps != 0) {
                engineAdmin.finalizeRiskConfig();
            }
            router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));
            _assertCreditedCloseNoPostSizeCredit(tolBps);
            assertTrue(vm.revertToStateAndDelete(cp));
        }
    }

    function _assertCreditedCloseNoPostSizeCredit(
        uint256 tolBps
    ) private {
        uint256 liveSize = 10_000e18;
        uint256 smallSize = 1100e18;
        uint256 bigSize = 50_000e18;
        (uint256 lowPrice,) = _bandEdges(BOUNTY_PRICE, tolBps);
        uint256 target = tolBps == 0 ? 1 : lowPrice;

        _open(BOUNTY_TRADER, CfdTypes.Side.LONG, liveSize, 500e6, BOUNTY_PRICE);

        // Queue C (full close of live LONG) and A (small LONG open).
        OrderV3Types.OrderRequest memory closeReq = _bountyRequest(CfdTypes.Side.LONG, true, liveSize, 0);
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(closeReq);

        OrderV3Types.OrderRequest memory openA = _openRequest(CfdTypes.Side.LONG, smallSize, 200e6, target);
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(openA);

        // B with maxPostPositionSize = liveSize + bigSize must revert because C may fail while A fills.
        OrderV3Types.OrderRequest memory openB = _openRequest(CfdTypes.Side.LONG, bigSize, 5000e6, target);
        openB.bounds.maxPostPositionSize = liveSize + bigSize;
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ImpossibleExecutionRequest.selector);
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(openB);

        // Raising maxPostPositionSize to cover liveSize + smallSize + bigSize commits cleanly.
        openB.bounds.maxPostPositionSize = liveSize + smallSize + bigSize;
        vm.prank(BOUNTY_TRADER);
        uint64 bId = router.commitOrder(openB);
        assertGt(bId, 0);
    }

    function test_PendingQueueVpiShiftEnforcedInOpenToleranceBand() public {
        _fundTrader(BOUNTY_TRADER, 100_000e6);
        _fundTrader(BOUNTY_OTHER, 100_000e6);

        ICfdEngineAdminHost.EngineRiskConfig memory cfg = _engineRiskConfig();
        cfg.riskParams.vpiFactor = 0.01e18;
        cfg.riskParams.maxSkewRatio = 0.4e18;
        cfg.minOpenSlippageToleranceBps = TOLERANCE_BPS;
        engineAdmin.proposeRiskConfig(cfg);
        vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
        engineAdmin.finalizeRiskConfig();
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

        _assertPendingSameSideOpenVpiShiftBlocked();
        _assertPendingOpposingCloseVpiShiftBlocked();
    }

    struct VpiShiftProbe {
        uint256 lowPrice;
        uint256 highPrice;
        uint256 liveHighCharge;
        uint256 shiftedHighCharge;
        uint256 bounty;
        uint256 minMarginLive;
        uint256 minMarginShifted;
    }

    function _assertPendingSameSideOpenVpiShiftBlocked() private {
        uint256 cp = vm.snapshotState();
        uint256 zSize = 150_000e18;
        uint256 xSize = 200_000e18;
        uint256 xMargin = 10_000e6;
        VpiShiftProbe memory p = _probePendingOpenVpiShift(zSize, xSize, xMargin);
        assertGt(p.shiftedHighCharge, p.liveHighCharge);

        // Queue Z on BOUNTY_OTHER (separate account, works even with maxPendingOrders == 1).
        OrderV3Types.OrderRequest memory zReq = _openRequest(CfdTypes.Side.LONG, zSize, 10_000e6, p.lowPrice);
        vm.prank(BOUNTY_OTHER);
        uint64 zId = router.commitOrder(zReq);

        // 1. Tight maxActionChargeAssets passes live OI (`liveHighCharge`) but reverts at shifted OI (`shiftedHighCharge`).
        OrderV3Types.OrderRequest memory tightAction = _openRequest(CfdTypes.Side.LONG, xSize, xMargin, p.lowPrice);
        tightAction.bounds.maxActionChargeAssets = p.shiftedHighCharge - 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.ActionCharge,
                p.shiftedHighCharge,
                p.shiftedHighCharge - 1
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightAction);

        // 2. Tight maxGrossAccountDebitAssets likewise reverts at shifted OI.
        OrderV3Types.OrderRequest memory tightGross = _openRequest(CfdTypes.Side.LONG, xSize, xMargin, p.lowPrice);
        tightGross.bounds.maxGrossAccountDebitAssets = p.shiftedHighCharge + p.bounty - 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                OrderV3Types.ConstraintKind.GrossAccountDebit,
                p.shiftedHighCharge + p.bounty,
                p.shiftedHighCharge + p.bounty - 1
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightGross);

        // 3. Even with no custom bounds, bare marginDelta passing live OI but below shifted OI reverts INSUFFICIENT_INITIAL_MARGIN.
        assertGt(p.minMarginShifted, p.minMarginLive);
        OrderV3Types.OrderRequest memory thinMargin =
            _openRequest(CfdTypes.Side.LONG, xSize, p.minMarginShifted - 1, p.lowPrice);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdEngineTypes.CfdEngine__TypedOrderFailure.selector,
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.UserInvalid,
                uint8(CfdEnginePlanTypes.OpenRevertCode.INSUFFICIENT_INITIAL_MARGIN),
                false
            )
        );
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(thinMargin);

        // 4. Inclusive shifted bounds commit and execute cleanly after Z fills at highPrice.
        OrderV3Types.OrderRequest memory validX =
            _openRequest(CfdTypes.Side.LONG, xSize, p.minMarginShifted, p.lowPrice);
        validX.bounds.maxActionChargeAssets = p.shiftedHighCharge;
        validX.bounds.maxGrossAccountDebitAssets = p.shiftedHighCharge + p.bounty;
        vm.prank(BOUNTY_TRADER);
        uint64 xId = router.commitOrder(validX);

        vm.warp(vm.getBlockTimestamp() + 2);
        bytes[] memory update = _mockPythUpdateData(p.highPrice);
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(zId, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(xId, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        assertTrue(vm.revertToStateAndDelete(cp));
    }

    function _probePendingOpenVpiShift(
        uint256 zSize,
        uint256 xSize,
        uint256 xMargin
    ) private returns (VpiShiftProbe memory p) {
        (p.lowPrice, p.highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);
        uint256 snap = vm.snapshotState();
        OrderV3Types.OrderRequest memory xReq = _openRequest(CfdTypes.Side.LONG, xSize, xMargin, p.lowPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 xId = router.commitOrder(xReq);
        p.bounty = router.lifecycleBook().pendingIntent(xId).executionBountyAssets;
        OrderV3Types.ExecutionAssessment memory liveA =
            policyEvaluator.assessCommittedOrder(address(engine), xId, address(0), p.highPrice);
        OrderV3Types.ExecutionAssessment memory shiftA =
            policyEvaluator.assessCommittedOpenWithPendingShift(address(engine), xId, p.highPrice, zSize, 0, 0);
        p.liveHighCharge = liveA.actionChargeAssessedAssets;
        p.shiftedHighCharge = shiftA.actionChargeAssessedAssets;
        CfdTypes.RiskParams memory rp = _engineRiskConfig().riskParams;
        uint256 reserve = Math.max((liveA.executionNotionalAssets * rp.bountyBps) / 10_000, rp.minBountyAssets);
        uint256 initReq = Math.max((liveA.executionNotionalAssets * rp.initMarginBps) / 10_000, rp.minBountyAssets);
        p.minMarginLive = p.liveHighCharge + reserve + initReq + 1;
        p.minMarginShifted = p.shiftedHighCharge + reserve + initReq + 1;
        assertTrue(vm.revertToStateAndDelete(snap));
    }

    function _assertPendingOpposingCloseVpiShiftBlocked() private {
        uint256 cp = vm.snapshotState();
        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);

        // BOUNTY_OTHER holds a live SHORT and queues its full close; LONG open X must price VPI without that SHORT.
        _open(BOUNTY_OTHER, CfdTypes.Side.SHORT, 150_000e18, 10_000e6, BOUNTY_PRICE);

        uint64 closeId;
        {
            OrderV3Types.OrderRequest memory closeOpp = _bountyRequest(CfdTypes.Side.SHORT, true, 150_000e18, 0);
            vm.prank(BOUNTY_OTHER);
            closeId = router.commitOrder(closeOpp);
        }

        uint256 shiftedHighCharge;
        {
            uint256 snap = vm.snapshotState();
            uint256 closePayout = router.lifecycleBook().unexpiredClosePayoutAssets();
            OrderV3Types.OrderRequest memory xReq = _openRequest(CfdTypes.Side.LONG, 200_000e18, 10_000e6, lowPrice);
            vm.prank(BOUNTY_TRADER);
            uint64 probeId = router.commitOrder(xReq);
            uint256 liveHighCharge =
                policyEvaluator.assessCommittedOrder(address(engine), probeId, address(0), highPrice)
            .actionChargeAssessedAssets;
            shiftedHighCharge =
            policyEvaluator.assessCommittedOpenWithPendingShift(
                address(engine), probeId, highPrice, 0, 150_000e18, closePayout
            )
            .actionChargeAssessedAssets;
            assertGt(shiftedHighCharge, liveHighCharge);
            assertTrue(vm.revertToStateAndDelete(snap));
        }

        {
            OrderV3Types.OrderRequest memory tightX = _openRequest(CfdTypes.Side.LONG, 200_000e18, 10_000e6, lowPrice);
            tightX.bounds.maxActionChargeAssets = shiftedHighCharge - 1;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.ActionCharge,
                    shiftedHighCharge,
                    shiftedHighCharge - 1
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightX);
        }

        uint64 xId;
        {
            OrderV3Types.OrderRequest memory validX = _openRequest(CfdTypes.Side.LONG, 200_000e18, 10_000e6, lowPrice);
            validX.bounds.maxActionChargeAssets = shiftedHighCharge;
            vm.prank(BOUNTY_TRADER);
            xId = router.commitOrder(validX);
        }

        vm.warp(vm.getBlockTimestamp() + 2);
        bytes[] memory update = _mockPythUpdateData(highPrice);
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(closeId, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(xId, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        assertTrue(vm.revertToStateAndDelete(cp));
    }

    function test_StackedSameAccountOpenRejectsTightPostPositionBoundsUnderBand() public {
        _fundTrader(BOUNTY_TRADER, 50_000e6);
        _setToleranceBps(TOLERANCE_BPS);
        (uint256 lowPrice,) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);

        // Queue open A on BOUNTY_TRADER.
        OrderV3Types.OrderRequest memory openA = _openRequest(CfdTypes.Side.LONG, 20_000e18, 1000e6, lowPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 aId = router.commitOrder(openA);

        // Stacking open B behind live pending A with tight maxPostLeverageBps or minPostPositionEquityAssets reverts.
        OrderV3Types.OrderRequest memory tightLev = _openRequest(CfdTypes.Side.LONG, 50_000e18, 5000e6, lowPrice);
        tightLev.bounds.maxPostLeverageBps = 200_000;
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ImpossibleExecutionRequest.selector);
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightLev);

        OrderV3Types.OrderRequest memory tightEq = _openRequest(CfdTypes.Side.LONG, 50_000e18, 5000e6, lowPrice);
        tightEq.bounds.minPostPositionEquityAssets = 100e6;
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ImpossibleExecutionRequest.selector);
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(tightEq);

        // Neutral post-position bounds commit cleanly behind A.
        uint256 cp = vm.snapshotState();
        OrderV3Types.OrderRequest memory neutralB = _openRequest(CfdTypes.Side.LONG, 50_000e18, 5000e6, lowPrice);
        vm.prank(BOUNTY_TRADER);
        uint64 bId = router.commitOrder(neutralB);
        vm.warp(vm.getBlockTimestamp() + 2);
        bytes[] memory update = _mockPythUpdateData(BOUNTY_PRICE);
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(aId, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(bId, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        assertTrue(vm.revertToStateAndDelete(cp));

        // Once A expires (no longer live pending), tight post-position bounds are accepted again.
        vm.warp(router.lifecycleBook().orderTiming(aId).executionDeadline + 1);
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));
        OrderV3Types.OrderRequest memory afterExpiry = _openRequest(CfdTypes.Side.LONG, 50_000e18, 5000e6, lowPrice);
        afterExpiry.bounds.maxPostLeverageBps = 200_000;
        afterExpiry.bounds.minPostPositionEquityAssets = 100e6;
        vm.prank(BOUNTY_TRADER);
        uint64 cId = router.commitOrder(afterExpiry);
        assertGt(cId, aId);
    }

    function test_PendingWinningClosePayoutAndNonMidpointSolvencyEnforced() public {
        _fundTrader(BOUNTY_TRADER, 200_000e6);
        _fundTrader(BOUNTY_OTHER, 200_000e6);

        _assertWinningClosePayoutBlocksPreCloseSkewCap();
        _assertWinningClosePayoutEnforcedInOpenVpiBand();
        _assertNonMidpointPendingShortMaxProfitEnforcesSolvency();
    }

    function _assertWinningClosePayoutBlocksPreCloseSkewCap() private {
        uint256 cp = vm.snapshotState();
        _setSkewAndTolerance(0.4e18, TOLERANCE_BPS);
        (, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);

        // BOUNTY_OTHER opens 10k LONG at 1.80, then mark falls to 1.00 (~8k unrealized profit).
        _open(BOUNTY_OTHER, CfdTypes.Side.LONG, 10_000e18, 20_000e6, 180_000_000);
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

        uint64 closeId;
        {
            OrderV3Types.OrderRequest memory closeReq = _bountyRequest(CfdTypes.Side.LONG, true, 10_000e18, 0);
            vm.prank(BOUNTY_OTHER);
            closeId = router.commitOrder(closeReq);
        }
        uint256 reservedPayout = router.lifecycleBook().unexpiredClosePayoutAssets();
        assertGt(reservedPayout, 8000e6);

        // Sizing to the pre-close skew cap must revert SKEW_TOO_HIGH at commit.
        {
            uint256 preCloseCapSize =
                (Math.mulDiv(pool.totalAssets(), 0.4e18, 1e18) / highPrice) * CfdTypes.SIZE_QUANTUM;
            OrderV3Types.OrderRequest memory overCap =
                _openRequest(CfdTypes.Side.SHORT, preCloseCapSize, 15_000e6, highPrice);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector,
                    uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH)
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(overCap);
        }

        // Sizing within post-payout depth commits and executes cleanly after closeId, clearing the payout reserve.
        uint64 openId;
        {
            uint256 postPayoutCapSize =
                (Math.mulDiv(pool.totalAssets() - reservedPayout, 0.4e18, 1e18) / highPrice) * CfdTypes.SIZE_QUANTUM;
            OrderV3Types.OrderRequest memory safeShort =
                _openRequest(CfdTypes.Side.SHORT, postPayoutCapSize, 15_000e6, highPrice);
            vm.prank(BOUNTY_TRADER);
            openId = router.commitOrder(safeShort);
        }

        vm.warp(vm.getBlockTimestamp() + 2);
        _bountyExecute(closeId, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        assertEq(router.lifecycleBook().unexpiredClosePayoutAssets(), 0);
        _bountyExecute(openId, highPrice, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        assertTrue(vm.revertToStateAndDelete(cp));
    }

    function _assertWinningClosePayoutEnforcedInOpenVpiBand() private {
        uint256 cp = vm.snapshotState();
        {
            ICfdEngineAdminHost.EngineRiskConfig memory cfg = _engineRiskConfig();
            cfg.riskParams.vpiFactor = 0.01e18;
            cfg.riskParams.maxSkewRatio = 0.4e18;
            cfg.minOpenSlippageToleranceBps = TOLERANCE_BPS;
            engineAdmin.proposeRiskConfig(cfg);
            vm.warp(vm.getBlockTimestamp() + 72 hours + 1);
            engineAdmin.finalizeRiskConfig();
            router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));
        }

        // BOUNTY_OTHER opens 150k SHORT at 0.50; when mark rises to 1.00 it sits on ~75k profit (~7.5% of pool).
        _open(BOUNTY_OTHER, CfdTypes.Side.SHORT, 150_000e18, 20_000e6, 50_000_000);
        router.updateMarkPrice(_mockPythUpdateData(BOUNTY_PRICE));

        uint64 closeId;
        {
            OrderV3Types.OrderRequest memory closeReq = _bountyRequest(CfdTypes.Side.SHORT, true, 150_000e18, 0);
            vm.prank(BOUNTY_OTHER);
            closeId = router.commitOrder(closeReq);
        }
        uint256 reservedPayout = router.lifecycleBook().unexpiredClosePayoutAssets();
        assertGt(reservedPayout, 75_000e6);

        (uint256 lowPrice, uint256 highPrice) = _bandEdges(BOUNTY_PRICE, TOLERANCE_BPS);
        uint256 oiOnlyCharge;
        uint256 payoutAdjustedCharge;
        {
            uint256 snap = vm.snapshotState();
            OrderV3Types.OrderRequest memory probeReq = _openRequest(CfdTypes.Side.LONG, 200_000e18, 10_000e6, lowPrice);
            vm.prank(BOUNTY_TRADER);
            uint64 probeId = router.commitOrder(probeReq);
            oiOnlyCharge =
            policyEvaluator.assessCommittedOpenWithPendingShift(address(engine), probeId, highPrice, 0, 150_000e18, 0)
            .actionChargeAssessedAssets;
            payoutAdjustedCharge =
            policyEvaluator.assessCommittedOpenWithPendingShift(
                address(engine), probeId, highPrice, 0, 150_000e18, reservedPayout
            )
            .actionChargeAssessedAssets;
            assertTrue(vm.revertToStateAndDelete(snap));
        }
        assertGt(payoutAdjustedCharge, oiOnlyCharge);

        // An open whose maxActionChargeAssets passes OI-only shift (`oiOnlyCharge`) or falls 1 atom below
        // `payoutAdjustedCharge` must revert under the payout-adjusted band check.
        {
            OrderV3Types.OrderRequest memory tightX = _openRequest(CfdTypes.Side.LONG, 200_000e18, 10_000e6, lowPrice);
            tightX.bounds.maxActionChargeAssets = oiOnlyCharge;
            vm.expectRevert();
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightX);

            tightX.bounds.maxActionChargeAssets = payoutAdjustedCharge - 1;
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind.ActionCharge,
                    payoutAdjustedCharge,
                    payoutAdjustedCharge - 1
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(tightX);
        }

        // Accepting the payout-adjusted bound commits and executes cleanly after closeId drains pool depth.
        uint64 xId;
        {
            OrderV3Types.OrderRequest memory validX = _openRequest(CfdTypes.Side.LONG, 200_000e18, 10_000e6, lowPrice);
            validX.bounds.maxActionChargeAssets = payoutAdjustedCharge;
            vm.prank(BOUNTY_TRADER);
            xId = router.commitOrder(validX);
        }
        vm.warp(vm.getBlockTimestamp() + 2);
        bytes[] memory update = _mockPythUpdateData(BOUNTY_PRICE);
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(closeId, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        vm.prank(BOUNTY_KEEPER);
        assertEq(uint8(router.executeOrder(xId, update).status), uint8(OrderV3Types.LifecycleStatus.Executed));
        assertTrue(vm.revertToStateAndDelete(cp));
    }

    function _assertNonMidpointPendingShortMaxProfitEnforcesSolvency() private {
        uint256 cp = vm.snapshotState();
        _setSkewAndTolerance(1e18, TOLERANCE_BPS);

        // At mark = 0.40 (CAP_PRICE = 2.00), SHORT maxProfit = 1.60 * size whereas LONG maxProfit = 0.40 * size.
        uint256 lowMark = 40_000_000;
        router.updateMarkPrice(_mockPythUpdateData(lowMark));
        (, uint256 highPrice) = _bandEdges(lowMark, TOLERANCE_BPS);

        // Queue 350k SHORT (~560k maxProfit) on BOUNTY_OTHER; a second 350k SHORT (~560k maxProfit, total ~1.12M > 1M
        // pool) must revert SOLVENCY_EXCEEDED even though 0.40 * 700k = 280k would be well under 1M.
        {
            OrderV3Types.OrderRequest memory firstShort =
                _openRequest(CfdTypes.Side.SHORT, 350_000e18, 50_000e6, highPrice);
            vm.prank(BOUNTY_OTHER);
            router.commitOrder(firstShort);
        }
        {
            OrderV3Types.OrderRequest memory secondShort =
                _openRequest(CfdTypes.Side.SHORT, 350_000e18, 50_000e6, highPrice);
            vm.expectRevert(
                abi.encodeWithSelector(
                    ICfdEngineTypes.CfdEngine__TypedOrderFailure.selector,
                    CfdEnginePlanTypes.ExecutionFailurePolicyCategory.ProtocolStateInvalidated,
                    uint8(CfdEnginePlanTypes.OpenRevertCode.SOLVENCY_EXCEEDED),
                    false
                )
            );
            vm.prank(BOUNTY_TRADER);
            router.commitOrder(secondShort);
        }
        assertTrue(vm.revertToStateAndDelete(cp));
    }

}
