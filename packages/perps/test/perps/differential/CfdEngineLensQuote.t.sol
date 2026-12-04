// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdEngineOpenQuoter} from "@plether/perps/CfdEngineOpenQuoter.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {ICfdEngineLens} from "@plether/perps/interfaces/ICfdEngineLens.sol";
import {ICfdEnginePlanner} from "@plether/perps/interfaces/ICfdEnginePlanner.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {MarginClearinghouseAccountingLib} from "@plether/perps/libraries/MarginClearinghouseAccountingLib.sol";

import {CfdEngineLensQuoteTestFixture} from "../shared/CfdEngineLensQuoteFixture.sol";

contract CfdEngineLensQuoteTest is CfdEngineLensQuoteTestFixture {

    function testFuzz_QuoteRejectsOutOfDomainMarginBeforeSearch(
        uint256 margin,
        bool shortSide
    ) public view {
        margin = bound(margin, uint256(type(int256).max) + 1, type(uint256).max);
        ICfdEngineLens.MaxOpenQuote memory quote =
            _quote(address(0xBEEF), shortSide ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG, margin, 0.8e8);
        assertEq(quote.maxSizeDelta, 0);
        assertEq(uint8(quote.limitingReason), uint8(CfdEnginePlanTypes.OpenRevertCode.NUMERIC_DOMAIN_EXCEEDED));
        assertEq(quote.preview.maintenanceMarginAssets, 0);
    }

    function test_QuoteMarginNumericBoundaryPreservesPlannerPrecedence() public {
        address account = address(0xBEEF);
        _fundTrader(account, 20_000e6);
        _open(account, CfdTypes.Side.LONG, 10_000e18, 1000e6, 0.8e8);
        // An opposing position must not mask the earlier numeric-domain rejection.
        ICfdEngineLens.MaxOpenQuote memory quote =
            _quote(account, CfdTypes.Side.SHORT, uint256(type(int256).max) + 1, 1.2e8);
        assertEq(uint8(quote.limitingReason), uint8(CfdEnginePlanTypes.OpenRevertCode.NUMERIC_DOMAIN_EXCEEDED));
        quote = _quote(account, CfdTypes.Side.SHORT, uint256(type(int256).max), 1.2e8);
        assertEq(uint8(quote.limitingReason), uint8(CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING));
        quote = _quote(account, CfdTypes.Side.LONG, uint256(type(int256).max), 0.8e8);
        assertEq(uint8(quote.limitingReason), uint8(CfdEnginePlanTypes.OpenRevertCode.MARGIN_DRAINED_BY_FEES));
        quote = _quote(address(0xCAFE), CfdTypes.Side.LONG, uint256(type(int256).max), 0.8e8);
        assertEq(uint8(quote.limitingReason), uint8(CfdEnginePlanTypes.OpenRevertCode.MARGIN_DRAINED_BY_FEES));
    }

    function test_QuoteMaxOpen_ReturnsLargestPlannerValidQuantum() public {
        address account = address(0xA11CE);
        _fundTrader(account, 10_000e6);
        uint256 beforeGas = gasleft();
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, CfdTypes.Side.LONG, 10_000e6, 1e8);
        emit log_named_uint("quote and parity checks gas", beforeGas - gasleft());
        assertGt(quote.maxSizeDelta, 0);
        _open(account, CfdTypes.Side.LONG, quote.maxSizeDelta, 10_000e6, 1e8);
    }

    function test_QuoteMaxOpen_IsAvailableThroughInterface() public view {
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(address(this), CfdTypes.Side.SHORT, 0, 1e8);
        assertEq(quote.maxSizeDelta, 0);
    }

    function test_QuoteMaxOpen_ReturnsZeroForOpposingPosition() public {
        address account = address(0xB0B);
        _fundTrader(account, 20_000e6);
        _open(account, CfdTypes.Side.LONG, 100_000e18, 5000e6, 1e8);
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, CfdTypes.Side.SHORT, 5000e6, 1e8);
        assertEq(quote.maxSizeDelta, 0);
        assertEq(uint256(quote.limitingReason), uint256(CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING));
    }

    function test_QuoteMaxOpen_QuotesSameSideIncrease() public {
        address account = address(0xBEEF);
        _fundTrader(account, 20_000e6);
        _open(account, CfdTypes.Side.LONG, 100_000e18, 5000e6, 1e8);
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, CfdTypes.Side.LONG, 5000e6, 1e8);
        assertGt(quote.maxSizeDelta, 0);
        _open(account, CfdTypes.Side.LONG, quote.maxSizeDelta, 5000e6, 1e8);
    }

    function test_OpenPreviewAndQuote_ReportEquityEligibleForOrderBounds() public {
        address account = address(0xBEEF);
        uint256 margin = 5000e6;
        uint256 topUp = 1000e6;
        _fundTrader(account, 25_000e6);
        _open(account, CfdTypes.Side.LONG, 100_000e18, margin, 1e8);

        vm.startPrank(account);
        uint64 orderId = router.commitOrder(CfdTypes.Side.LONG, 10_000e18, margin, 1e8, false);
        engine.addMargin(account, topUp);
        vm.stopPrank();
        (uint256 protectedPledge,) = clearinghouse.protectedTopUps(account);
        assertEq(protectedPledge, topUp);

        (ICfdEngineTypes.OpenPreview memory preview, int256 eligibleEquity) =
            engineLens.previewOpenWithEligibleEquity(account, CfdTypes.Side.LONG, 10_000e18, margin, 1e8);
        assertTrue(preview.valid);
        assertEq(preview.postEquityAssets, int256(preview.postMarginAssets));
        assertEq(eligibleEquity, preview.postEquityAssets - int256(topUp));
        assertEq(
            eligibleEquity,
            policyEvaluator.assessCommittedOrder(address(engine), orderId, account, 1e8).postPositionEquityAssets
        );

        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, CfdTypes.Side.LONG, margin, 1e8);
        assertGt(quote.maxSizeDelta, 0);
        assertEq(quote.postEligibleEquityAssets, quote.preview.postEquityAssets - int256(topUp));
    }

    function test_QuoteMaxOpen_LegacyReturnShapeRemainsDecodable() public {
        address account = address(0xBEEF);
        uint256 margin = 5000e6;
        _fundTrader(account, margin);
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, CfdTypes.Side.LONG, margin, 1e8);
        assertGt(quote.maxSizeDelta, 0);
        assertEq(quote.postEligibleEquityAssets, quote.preview.postEquityAssets);

        (bool success, bytes memory data) = address(engineLens)
            .staticcall(abi.encodeCall(ICfdEngineLens.quoteMaxOpen, (account, CfdTypes.Side.LONG, margin, 1e8)));
        assertTrue(success);
        (
            uint256 maxSizeDelta,
            ICfdEngineTypes.OpenPreview memory preview,
            CfdEnginePlanTypes.OpenRevertCode limitingReason
        ) = abi.decode(data, (uint256, ICfdEngineTypes.OpenPreview, CfdEnginePlanTypes.OpenRevertCode));
        assertEq(maxSizeDelta, quote.maxSizeDelta);
        assertEq(keccak256(abi.encode(preview)), keccak256(abi.encode(quote.preview)));
        assertEq(uint8(limitingReason), uint8(quote.limitingReason));
    }

    function test_QuoteMaxOpen_IncreaseReclassifiesExcessLiquidationReserve() public {
        address account = address(0xBEEF);
        CfdTypes.Side side = CfdTypes.Side.SHORT;
        _fundTrader(account, 20_000e6);
        _open(account, side, 100_000e18, 11_490e6, 1e8);
        assertEq(clearinghouse.liquidationReserveAssets(account), 100e6);
        assertEq(clearinghouse.pnlPledgeAssets(account), 11_350e6);
        uint256 balanceBefore = clearinghouse.balanceAssets(account);
        uint256 lockedBefore = clearinghouse.lockedMarginAssets(account);

        // At $0.90, the released reserve is needed to meet initial margin without adding collateral.
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, side, 0, 0.9e8);
        assertEq(quote.maxSizeDelta, 600e18);
        assertEq(quote.preview.postMarginAssets, 11_359_460_000);
        assertEq(clearinghouse.liquidationReserveAssets(account), 100e6);

        _open(account, side, quote.maxSizeDelta, 0, 0.9e8);
        assertEq(clearinghouse.liquidationReserveAssets(account), 90_540_000);
        assertEq(clearinghouse.pnlPledgeAssets(account), quote.preview.postMarginAssets);
        assertEq(clearinghouse.lockedMarginAssets(account), lockedBefore);
        assertEq(
            clearinghouse.balanceAssets(account), balanceBefore - _engineExecutionFeeAssets(quote.maxSizeDelta, 0.9e8)
        );
    }

    function test_QuoteMaxOpen_ReturnsZeroForZeroPrice() public {
        address account = address(0xCAFE);
        _fundTrader(account, 10_000e6);
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, CfdTypes.Side.LONG, 10_000e6, 0);
        assertEq(quote.maxSizeDelta, 0);
        assertEq(uint256(quote.limitingReason), uint256(CfdEnginePlanTypes.OpenRevertCode.POSITION_TOO_SMALL));
    }

    function test_QuoteMaxOpen_SearchesPastInvalidVpiSolvencyRegion() public {
        address maker = address(0x1234);
        address taker = address(0x5678);
        _fundTrader(maker, 30_000e6);
        _open(maker, CfdTypes.Side.LONG, 400_000e18, 20_000e6, 1e8);
        CfdTypes.RiskParams memory params = _riskParams();
        params.vpiFactor = 10e18;
        _setRiskParams(params);
        _fundTrader(taker, 13_000e6);
        ICfdEngineTypes.OpenPreview memory middle =
            engineLens.previewOpen(taker, CfdTypes.Side.SHORT, 400_000e18, 13_000e6, 1e8);
        assertEq(uint256(middle.invalidReason), uint256(CfdEnginePlanTypes.OpenRevertCode.SOLVENCY_EXCEEDED));
        assertTrue(engineLens.previewOpen(taker, CfdTypes.Side.SHORT, 790_000e18, 13_000e6, 1e8).valid);
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(taker, CfdTypes.Side.SHORT, 13_000e6, 1e8);
        assertGe(quote.maxSizeDelta, 790_000e18, "must include the later valid range");
        _open(taker, CfdTypes.Side.SHORT, quote.maxSizeDelta, 13_000e6, 1e8);
    }

    function test_QuoteMaxOpen_InvalidMinimumDoesNotImplyZeroCapacity() public {
        address maker = address(0x1234);
        address taker = address(0x5678);
        _fundTrader(maker, 30_000e6);
        _open(maker, CfdTypes.Side.LONG, 400_000e18, 20_000e6, 1e8);
        CfdTypes.RiskParams memory params = _riskParams();
        params.vpiFactor = 0.1e18;
        _setRiskParams(params);
        _fundTrader(taker, 10_000e6);
        // Larger healing rebates make the hypothetical pledge affordable; the smallest admissible order cannot.
        assertFalse(engineLens.previewOpen(taker, CfdTypes.Side.SHORT, 1000e18, 11_000e6, 1e8).valid);
        assertTrue(engineLens.previewOpen(taker, CfdTypes.Side.SHORT, 100_000e18, 11_000e6, 1e8).valid);
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(taker, CfdTypes.Side.SHORT, 11_000e6, 1e8);
        assertGe(quote.maxSizeDelta, 100_000e18);
        _open(taker, CfdTypes.Side.SHORT, quote.maxSizeDelta, 11_000e6, 1e8);
    }

    function test_QuoteMaxOpen_SkewBoundIncludesCollectedCarry() public {
        address account = address(0xABC);
        _fundTrader(account, 100_000e6);
        _open(account, CfdTypes.Side.LONG, 400_000e18, 30_000e6, 1e8);
        vm.warp(block.timestamp + 28 days);
        uint256 beforeDepth = pool.totalAssets();
        uint256 beforeMargin = clearinghouse.pnlPledgeAssets(account);
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, CfdTypes.Side.LONG, 20_000e6, 1e8);
        // $400,000 maximum profit at 5% annually over 28 days owes $1534.246575.
        // Adding that cash to $1,002,000 depth raises the 40% skew cap from $400,800
        // to $401,413.698630, leaving 1400 tokens of additional whole-lot capacity.
        assertEq(beforeDepth, 1_002_000e6);
        assertEq(quote.preview.pendingCarryAssets, 1_534_246_575);
        assertEq(quote.maxSizeDelta, 1400e18, "post-carry skew capacity rounds down to whole lots");
        assertEq(pool.totalAssets(), beforeDepth, "view must not collect carry");
        assertEq(clearinghouse.pnlPledgeAssets(account), beforeMargin);
        _open(account, CfdTypes.Side.LONG, quote.maxSizeDelta, 20_000e6, 1e8);
        assertEq(clearinghouse.pnlPledgeAssets(account), quote.preview.postMarginAssets);
    }

    function test_QuoteMaxOpen_ClampsPrice() public {
        address account = address(0xCAFE);
        _fundTrader(account, 10_000e6);
        ICfdEngineLens.MaxOpenQuote memory capped = _quote(account, CfdTypes.Side.SHORT, 10_000e6, CAP_PRICE);
        ICfdEngineLens.MaxOpenQuote memory above = _quote(account, CfdTypes.Side.SHORT, 10_000e6, CAP_PRICE + 1e8);
        assertEq(keccak256(abi.encode(capped)), keccak256(abi.encode(above)));
    }

    function test_QuoteMaxOpen_NetsRebateAgainstFeeAtSettlementBuffer() public {
        uint256 price = 1e6;
        CfdEnginePlanTypes.RawSnapshot memory snap;
        snap.account = address(0x123);
        snap.capPrice = price;
        snap.longSide.openInterest = 100 * CfdTypes.SIZE_QUANTUM;
        snap.longSide.maxProfitAssets = 100e6;
        snap.poolCashAssets = 100_250_000;
        snap.poolAssets = snap.poolCashAssets;
        snap.settlementBufferBps = 25;
        snap.executionFeeBps = 4;
        snap.riskParams = _riskParams();
        snap.riskParams.initMarginBps = 1000;
        snap.riskParams.minBountyAssets = 1000;
        snap.riskParams.vpiFactor = 0.0002e18;
        snap.accountBuckets = MarginClearinghouseAccountingLib.buildIsolatedAccountAssetBuckets(10e6, 0, 0, 0, 0);
        CfdTypes.Order memory order;
        order.account = snap.account;
        order.side = CfdTypes.Side.SHORT;
        order.marginDelta = 2e6;
        // At the cap a short adds no payout liability. The strict 10% initial-margin ceiling bounds it to 19 lots.
        uint256 expectedSize = 19 * CfdTypes.SIZE_QUANTUM;
        order.sizeDelta = expectedSize;
        ICfdEnginePlanner planner = engine.planner();
        CfdEnginePlanTypes.OpenDelta memory expected = planner.planOpen(snap, order, price);
        assertTrue(expected.valid);
        assertEq(expected.requiredEffectiveAssetsAfterAssets, snap.poolCashAssets);
        assertLt(expected.posVpiAccruedDelta, 0);
        assertGt(expected.tradeCostAssets, 0, "fee absorbs the opening rebate before any cash leaves the pool");

        CfdEngineOpenQuoter quoter = new CfdEngineOpenQuoter();
        (uint256 actualSize, CfdEnginePlanTypes.OpenDelta memory actual,) = quoter.quote(planner, snap, order, price);
        assertEq(actualSize, expectedSize, "quote must retain the valid size at the settlement buffer");
        assertEq(keccak256(abi.encode(actual)), keccak256(abi.encode(expected)));
    }

    function test_QuoteMaxOpen_ExistingRebateReserveCanBeReleased() public {
        address maker = address(0xAB01);
        address taker = address(0xAB02);
        _fundTrader(maker, 30_000e6);
        _open(maker, CfdTypes.Side.LONG, 200_000e18, 20_000e6, 1e8);
        CfdTypes.RiskParams memory params = _riskParams();
        params.vpiFactor = 0.001e18;
        _setRiskParams(params);
        _fundTrader(taker, 30_000e6);
        _open(taker, CfdTypes.Side.SHORT, 100_000e18, 10_000e6, 1e8);
        uint256 reserveBefore = clearinghouse.vpiRebateReserveAssets(taker);
        assertGt(reserveBefore, 0);
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(taker, CfdTypes.Side.SHORT, 5000e6, 1e8);
        assertGt(quote.maxSizeDelta, 0);
        assertEq(clearinghouse.vpiRebateReserveAssets(taker), reserveBefore, "quote must not release backing");
        _open(taker, CfdTypes.Side.SHORT, quote.maxSizeDelta, 5000e6, 1e8);
        assertLt(clearinghouse.vpiRebateReserveAssets(taker), reserveBefore);
        assertEq(clearinghouse.pnlPledgeAssets(taker), quote.preview.postMarginAssets);
    }

    function test_QuoteMaxOpen_UncollectibleCarryRejectsEverySize() public {
        address account = address(0xAB03);
        _fundTrader(account, 5000e6);
        _open(account, CfdTypes.Side.LONG, 100_000e18, 5000e6, 1e8);
        vm.warp(block.timestamp + 36_500 days);
        assertGt(_expectedIndexedCarryAssets(account), clearinghouse.balanceAssets(account));
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, CfdTypes.Side.LONG, 5000e6, 1e8);
        assertEq(quote.maxSizeDelta, 0);
        assertEq(uint256(quote.limitingReason), uint256(CfdEnginePlanTypes.OpenRevertCode.MARGIN_DRAINED_BY_FEES));
    }

    function test_QuoteMaxOpen_SearchExhaustionIsExplicit() public {
        address account = address(0xA11CE);
        _fundTrader(account, 10_000e6);
        CfdEnginePlanTypes.OpenDelta memory rejected;
        rejected.revertCode = CfdEnginePlanTypes.OpenRevertCode.INSUFFICIENT_INITIAL_MARGIN;
        // A rejecting dependency prevents a witness even in ranges whose optimistic accounting bounds pass.
        vm.mockCall(
            address(engine.planner()), abi.encodeWithSelector(ICfdEnginePlanner.planOpen.selector), abi.encode(rejected)
        );
        vm.expectRevert(ICfdEngineLens.CfdEngineLens__QuoteSearchLimitExceeded.selector);
        engineLens.quoteMaxOpen(account, CfdTypes.Side.LONG, 10_000e6, 1e8);
    }

    function test_QuoteMaxOpen_PrunesHighVpiHealingReserveUnfundedBand() public {
        // Regression from audit fuzz seed 0xb00a2dd51: steep negative-VPI rebates must not decouple
        // settlement credit from VPI rebate reserve and exhaust MAX_SEARCH_NODES.
        testFuzz_QuoteMaxOpen_DominatesEveryValidCandidate(
            true, 30_394, 7_024_917_888_710_795_477, 43_218, 5756, 241_944_379, 71
        );
    }

    function testFuzz_QuoteMaxOpen_DominatesEveryValidCandidate(
        bool isLong,
        uint16 opposingLots,
        uint64 factor,
        uint32 elapsed,
        uint32 oraclePrice,
        uint64 margin,
        uint16 candidateLots
    ) public {
        address account = address(0xF001);
        address maker = address(0xF002);
        CfdTypes.Side side = isLong ? CfdTypes.Side.LONG : CfdTypes.Side.SHORT;
        _fundTrader(account, 100_000e6);
        _open(account, side, 100_000e18, 20_000e6, 1e8);
        uint256 makerSize = bound(opposingLots, 10, 4000) * CfdTypes.SIZE_QUANTUM;
        _fundTrader(maker, 30_000e6);
        _open(maker, isLong ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG, makerSize, 20_000e6, 1e8);
        CfdTypes.RiskParams memory params = _riskParams();
        params.vpiFactor = bound(factor, 0, 12e18);
        _setRiskParams(params);
        vm.warp(block.timestamp + bound(elapsed, 0, 30 days));
        uint256 price = bound(oraclePrice, 80_000_001, 120_000_003);
        uint256 marginDelta = bound(margin, 0, 40_000e6);
        uint256 candidate = bound(candidateLots, 1, 8000) * CfdTypes.SIZE_QUANTUM;
        ICfdEngineLens.MaxOpenQuote memory quote = _quote(account, side, marginDelta, price);
        if (engineLens.previewOpen(account, side, candidate, marginDelta, price).valid) {
            assertGe(quote.maxSizeDelta, candidate, "no planner-valid witness may exceed the quote");
        }
        if (quote.maxSizeDelta > 0) {
            _open(account, side, quote.maxSizeDelta, marginDelta, price);
            assertEq(clearinghouse.pnlPledgeAssets(account), quote.preview.postMarginAssets);
        }
    }

    function testFuzz_QuoteMaxOpen_EqualsExhaustiveSmallDomain(
        bool isLong,
        bool fad,
        uint8 longLots,
        uint8 shortLots,
        uint64 factor,
        uint32 cash,
        uint32 margin,
        uint32 claim
    ) public {
        CfdEngineOpenQuoter quoter = new CfdEngineOpenQuoter();
        CfdEnginePlanTypes.RawSnapshot memory snap;
        uint256 price = 1_000_003;
        snap.account = address(0x123);
        snap.capPrice = price * 2;
        snap.poolAssets = 100e6;
        snap.poolCashAssets = snap.poolAssets;
        snap.traderClaimBalanceForAccount = bound(claim, 0, 5e6);
        snap.totalTraderClaimBalanceAssets = snap.traderClaimBalanceForAccount;
        snap.riskParams = _riskParams();
        snap.riskParams.minBountyAssets = 1000;
        snap.riskParams.initMarginBps = 1000;
        snap.riskParams.fadMarginBps = 2000;
        snap.riskParams.vpiFactor = bound(factor, 0, 18e18);
        snap.executionFeeBps = 7;
        snap.settlementBufferBps = 25;
        snap.isFadWindow = fad;
        snap.longSide.openInterest = bound(longLots, 0, 40) * CfdTypes.SIZE_QUANTUM;
        snap.shortSide.openInterest = bound(shortLots, 0, 40) * CfdTypes.SIZE_QUANTUM;
        snap.longSide.maxProfitAssets = snap.longSide.openInterest / CfdTypes.SIZE_QUANTUM * price;
        snap.shortSide.maxProfitAssets = snap.shortSide.openInterest / CfdTypes.SIZE_QUANTUM * price;
        snap.accountBuckets =
            MarginClearinghouseAccountingLib.buildIsolatedAccountAssetBuckets(bound(cash, 0, 12e6), 0, 0, 0, 0);
        CfdTypes.Order memory order;
        order.account = snap.account;
        order.side = isLong ? CfdTypes.Side.LONG : CfdTypes.Side.SHORT;
        order.marginDelta = bound(margin, 0, 12e6);
        (uint256 maximum,,) = quoter.quote(engine.planner(), snap, order, price);
        uint256 exhaustiveMaximum;
        // Opposing OI <= 40 lots and the skew allowance is strictly below 40 lots; no size above 80 can pass.
        for (uint256 lots = 1; lots <= 80; ++lots) {
            order.sizeDelta = lots * CfdTypes.SIZE_QUANTUM;
            if (engine.planner().planOpen(snap, order, price).valid) {
                exhaustiveMaximum = order.sizeDelta;
            }
        }
        assertEq(maximum, exhaustiveMaximum, "global maximum must match exhaustive enumeration");
    }

}
