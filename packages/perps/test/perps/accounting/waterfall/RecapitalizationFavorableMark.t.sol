// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../../BasePerpTest.sol";
import {HousePoolTestBase} from "../../shared/HousePoolTestBase.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {HousePoolRedemptionMathSidecar} from "@plether/perps/HousePoolRedemptionMathSidecar.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {TrancheVault} from "@plether/perps/TrancheVault.sol";
import {HousePoolEngineViewTypes} from "@plether/perps/interfaces/HousePoolEngineViewTypes.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {HousePoolAccountingLib} from "@plether/perps/libraries/HousePoolAccountingLib.sol";
import {HousePoolPendingPreviewLib} from "@plether/perps/libraries/HousePoolPendingPreviewLib.sol";
import {HousePoolWaterfallAccountingLib} from "@plether/perps/libraries/HousePoolWaterfallAccountingLib.sol";

/// @notice Regression tests for Immunefi #99501: a favorable unrealized mark at the first post-recapitalization LP
///         settlement must not strand owner recapitalization in `unassignedAssets` and leave Senior impaired once the
///         mark reverses.
contract RecapitalizationFavorableMarkTest is BasePerpTest {

    address private constant SENIOR_LP = address(0x5E1102);
    address private constant JUNIOR_LP = address(0x41102);
    address private constant WINNER = address(0x711E);
    address private constant OPEN_LONG = address(0x10116);

    function _initialJuniorDeposit() internal pure override returns (uint256) {
        return 0;
    }

    function _initialSeniorDeposit() internal pure override returns (uint256) {
        return 0;
    }

    function _initialSeniorSeedDeposit() internal pure override returns (uint256) {
        return 1000e6;
    }

    function _initialJuniorSeedDeposit() internal pure override returns (uint256) {
        return 1000e6;
    }

    function _riskParams() internal pure override returns (CfdTypes.RiskParams memory) {
        return CfdTypes.RiskParams({
            vpiFactor: 0,
            maxSkewRatio: 1e18,
            maintMarginBps: 100,
            initMarginBps: 200,
            fadMarginBps: 300,
            baseCarryBps: 0,
            minBountyAssets: 1e6,
            bountyBps: 10,
            keeperShareBps: 5000,
            protocolShareBps: 0
        });
    }

    function _configureZeroCouponPool() private {
        IHousePool.PoolConfig memory config = _currentPoolConfig();
        config.seniorRateBps = 0;
        config.maxSeniorExposureAssets = 2_000_000e6;
        config.maxSeniorShareBps = 8500;
        pool.proposePoolConfig(config);
        vm.warp(pool.poolConfigActivationTime());
        vm.prank(address(router));
        engine.updateMarkPrice(1e8, uint64(vm.getBlockTimestamp()));
        pool.finalizePoolConfig();
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#seniorjunior-waterfall-and-coupon.
    function test_FavorableMarkAtFirstPostRecapSettlementDoesNotStrandRecapOrImpairSenior() public {
        _configureZeroCouponPool();

        _fundPublicTranche(juniorVault, JUNIOR_LP, 249_000e6);
        _fundPublicTranche(seniorVault, SENIOR_LP, 999_000e6);

        uint256 seniorHwm = pool.seniorHighWaterMark();
        assertEq(seniorHwm, 1_000_000e6);
        assertEq(pool.seniorPrincipal(), 1_000_000e6);
        assertEq(pool.juniorPrincipal(), 250_000e6);
        assertEq(pool.accountedAssets(), 1_250_000e6);

        // Queue a small Senior redemption so the first post-recap settleLpEpoch makes progress.
        uint256 firstSeniorShares = seniorVault.balanceOf(SENIOR_LP) / 1000;
        uint256 firstEpoch = _requestRedeem(seniorVault, SENIOR_LP, firstSeniorShares);

        // Two LONGs open while pool holds 1.25M cash (total max profit 1.15M < 1.25M).
        _fundTrader(WINNER, 150_000e6);
        _fundTrader(OPEN_LONG, 150_000e6);

        _trade(OPEN_LONG, CfdTypes.Side.LONG, 550_000e18, 100_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 600_000e18, 100_000e6, 1e8, false);

        // Price drops to $0.50 -> WINNER closes for +300k profit, wiping Junior (250k) and impairing Senior by 50k.
        _trade(WINNER, CfdTypes.Side.LONG, 600_000e18, 0, 50_000_000, true);

        // Realized cash is now 950k (< 1M Senior HWM), while stored principals remain unreconciled.
        uint256 cashBeforeRecap = pool.accountedAssets();
        assertEq(cashBeforeRecap, 950_000e6, "drawdown leaves 950k realized cash");
        uint256 realizedSeniorShortfall = seniorHwm - cashBeforeRecap;
        assertEq(realizedSeniorShortfall, 50_000e6);

        // Owner recapitalizes the exact 50k realized Senior shortfall.
        _recapitalize(realizedSeniorShortfall);
        assertEq(pool.accountedAssets(), seniorHwm, "cash after recap equals Senior HWM");
        assertEq(pool.pendingRecapitalizationAssets(), realizedSeniorShortfall);

        // First post-recap LP settlement runs at a favorable mark ($1.10 -> OPEN_LONG shows +55k unrealized LP gain).
        vm.warp(pool.lpEpochStart(firstEpoch));
        router.settleLpEpoch(_mockPythUpdateData(110_000_000));

        uint256 firstEpochAssets = seniorVault.claimableRedeemAssets(firstEpoch, SENIOR_LP);
        assertGt(firstEpochAssets, 0, "first Senior redemption must be funded");
        assertEq(pool.pendingRecapitalizationAssets(), 0, "recapitalization must finish settling");
        assertEq(pool.unassignedAssets(), 0, "favorable unrealized mark must not strand recap in unassignedAssets");
        assertEq(pool.seniorPrincipal(), pool.seniorHighWaterMark(), "Senior must be restored to its HWM");
        assertEq(pool.juniorPrincipal(), 55_000e6, "unrealized favorable mark accrues to Junior after Senior recap");

        // Now the favorable mark reverses back to $1.00 and OPEN_LONG closes flat.
        _trade(OPEN_LONG, CfdTypes.Side.LONG, 550_000e18, 0, 1e8, true);

        // Senior LP redeems all remaining shares; Senior must remain unimpaired and exit whole.
        uint256 remainingSeniorShares = seniorVault.balanceOf(SENIOR_LP);
        uint256 exitEpoch = _requestRedeem(seniorVault, SENIOR_LP, remainingSeniorShares);
        vm.warp(pool.lpEpochStart(exitEpoch));
        router.settleLpEpoch(_mockPythUpdateData(1e8));

        assertEq(pool.unassignedAssets(), 0, "no recapitalization may remain stranded after mark reversal");
        assertEq(
            pool.seniorPrincipal(),
            pool.seniorHighWaterMark(),
            "Senior must remain unimpaired after the favorable mark reverses"
        );
        uint256 secondExitAssets = seniorVault.claimableRedeemAssets(exitEpoch, SENIOR_LP);
        assertApproxEqAbs(
            firstEpochAssets + secondExitAssets, 999_000e6, 2, "Senior LP must exit whole without recap stranding"
        );
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#seniorjunior-waterfall-and-coupon.
    function test_PartialFavorableMarkDoesNotStrandPartialRecap() public {
        _configureZeroCouponPool();

        _fundPublicTranche(juniorVault, JUNIOR_LP, 249_000e6);
        _fundPublicTranche(seniorVault, SENIOR_LP, 999_000e6);

        uint256 firstEpoch = _requestRedeem(seniorVault, SENIOR_LP, seniorVault.balanceOf(SENIOR_LP) / 1000);

        _fundTrader(WINNER, 150_000e6);
        _fundTrader(OPEN_LONG, 150_000e6);
        _trade(OPEN_LONG, CfdTypes.Side.LONG, 550_000e18, 100_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 600_000e18, 100_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 600_000e18, 0, 50_000_000, true);

        // 50k realized Senior shortfall; recapitalize 50k, then settle at a mark that only covers ~half (+27.5k).
        _recapitalize(50_000e6);
        vm.warp(pool.lpEpochStart(firstEpoch));
        router.settleLpEpoch(_mockPythUpdateData(105_000_000));

        assertEq(pool.pendingRecapitalizationAssets(), 0);
        assertEq(pool.unassignedAssets(), 0, "partial favorable mark must not strand half of the recap");
        assertEq(pool.seniorPrincipal(), pool.seniorHighWaterMark());
        assertEq(pool.juniorPrincipal(), 27_500e6);

        // Reversing the partial favorable mark leaves Senior unimpaired.
        _trade(OPEN_LONG, CfdTypes.Side.LONG, 550_000e18, 0, 1e8, true);
        uint256 exitEpoch = _requestRedeem(seniorVault, SENIOR_LP, seniorVault.balanceOf(SENIOR_LP));
        vm.warp(pool.lpEpochStart(exitEpoch));
        router.settleLpEpoch(_mockPythUpdateData(1e8));

        assertEq(pool.unassignedAssets(), 0);
        assertEq(pool.seniorPrincipal(), pool.seniorHighWaterMark());
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#seniorjunior-waterfall-and-coupon.
    function test_FavorableMarkWithZeroStoredJuniorPrincipalDoesNotStrandRecap() public {
        _configureZeroCouponPool();

        _fundPublicTranche(juniorVault, JUNIOR_LP, 249_000e6);
        _fundPublicTranche(seniorVault, SENIOR_LP, 999_000e6);

        // First wipe Junior (250k) and reconcile so stored juniorPrincipal == 0 while Senior == 1M.
        _fundTrader(WINNER, 200_000e6);
        _fundTrader(OPEN_LONG, 150_000e6);
        _trade(WINNER, CfdTypes.Side.LONG, 500_000e18, 100_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 500_000e18, 0, 50_000_000, true);
        vm.prank(address(juniorVault));
        pool.reconcile();
        assertEq(pool.juniorPrincipal(), 0, "Junior starts wiped");
        assertEq(pool.seniorPrincipal(), 1_000_000e6, "Senior starts unimpaired");

        uint256 firstEpoch = _requestRedeem(seniorVault, SENIOR_LP, seniorVault.balanceOf(SENIOR_LP) / 1000);

        // Now open OPEN_LONG and take an additional unreconciled 40k realized loss directly into Senior.
        _trade(OPEN_LONG, CfdTypes.Side.LONG, 500_000e18, 100_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 200_000e18, 50_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 200_000e18, 0, 80_000_000, true);
        assertEq(pool.accountedAssets(), 960_000e6);

        _recapitalize(40_000e6);

        // Preview and live must agree at a favorable mark ($1.10 -> +50k unrealized LP gain).
        vm.warp(pool.lpEpochStart(firstEpoch));
        vm.prank(address(router));
        engine.updateMarkPrice(110_000_000, uint64(vm.getBlockTimestamp()));
        (uint256 previewSenior, uint256 previewJunior,,) = pool.getPendingTrancheState();
        assertEq(previewSenior, 1_000_000e6, "preview restores Senior to HWM");
        assertEq(previewJunior, 50_000e6, "preview routes favorable mark to Junior");
        assertTrue(pool.canSettleDepositEntries(), "no projected unassignedAssets may block deposits");

        router.settleLpEpoch(_mockPythUpdateData(110_000_000));
        assertEq(pool.unassignedAssets(), 0, "recap must not strand when juniorPrincipal started at zero");
        assertEq(pool.seniorPrincipal(), pool.seniorHighWaterMark());
        assertEq(pool.juniorPrincipal(), 50_000e6);

        // Mark reversal leaves Senior unimpaired.
        _trade(OPEN_LONG, CfdTypes.Side.LONG, 500_000e18, 0, 1e8, true);
        vm.prank(address(juniorVault));
        pool.reconcile();
        assertEq(pool.unassignedAssets(), 0);
        assertEq(pool.seniorPrincipal(), pool.seniorHighWaterMark());
        assertEq(pool.juniorPrincipal(), 0);
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#seniorjunior-waterfall-and-coupon.
    function test_AlreadyReconciledSeniorImpairmentWithFavorableMarkDoesNotStrandRecap() public {
        _configureZeroCouponPool();

        _fundPublicTranche(juniorVault, JUNIOR_LP, 249_000e6);
        _fundPublicTranche(seniorVault, SENIOR_LP, 999_000e6);

        uint256 firstEpoch = _requestRedeem(seniorVault, SENIOR_LP, seniorVault.balanceOf(SENIOR_LP) / 1000);

        _fundTrader(WINNER, 150_000e6);
        _fundTrader(OPEN_LONG, 150_000e6);
        _trade(WINNER, CfdTypes.Side.LONG, 600_000e18, 100_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 600_000e18, 0, 50_000_000, true);

        // Reconcile the loss BEFORE recapitalization so stored seniorPrincipal == 950k < 1M HWM.
        vm.prank(address(juniorVault));
        pool.reconcile();
        assertEq(pool.seniorPrincipal(), 950_000e6);
        assertEq(pool.juniorPrincipal(), 0);

        _trade(OPEN_LONG, CfdTypes.Side.LONG, 550_000e18, 100_000e6, 1e8, false);
        _recapitalize(50_000e6);

        vm.warp(pool.lpEpochStart(firstEpoch));
        router.settleLpEpoch(_mockPythUpdateData(110_000_000));

        assertEq(pool.unassignedAssets(), 0, "recap must restore already-impaired Senior before favorable mark");
        assertEq(pool.seniorPrincipal(), pool.seniorHighWaterMark());
        assertEq(pool.juniorPrincipal(), 55_000e6);
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#seniorjunior-waterfall-and-coupon.
    function test_FavorableMarkWithUnimpairedRealizedCashStillKeepsExcessRecapUnassigned() public {
        _configureZeroCouponPool();

        _fundPublicTranche(juniorVault, JUNIOR_LP, 249_000e6);
        _fundPublicTranche(seniorVault, SENIOR_LP, 999_000e6);

        // Drawdown only reduces Junior by 50k (realized cash = 1.2M > 1M Senior HWM: Senior is NOT impaired).
        _fundTrader(WINNER, 150_000e6);
        _fundTrader(OPEN_LONG, 150_000e6);
        _trade(OPEN_LONG, CfdTypes.Side.LONG, 550_000e18, 100_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 250_000e18, 100_000e6, 1e8, false);
        _trade(WINNER, CfdTypes.Side.LONG, 250_000e18, 0, 80_000_000, true);

        assertEq(pool.accountedAssets(), 1_200_000e6, "Senior is unimpaired on a realized basis");

        // Owner sends an unneeded 25k recapitalization.
        uint256 excessRecap = 25_000e6;
        _recapitalize(excessRecap);

        uint256 firstEpoch = _requestRedeem(juniorVault, JUNIOR_LP, juniorVault.balanceOf(JUNIOR_LP) / 100);
        vm.warp(pool.lpEpochStart(firstEpoch));
        router.settleLpEpoch(_mockPythUpdateData(110_000_000));

        assertEq(
            pool.unassignedAssets(),
            excessRecap,
            "unneeded recap must stay unassigned when Senior is unimpaired in realized cash"
        );
        assertEq(pool.seniorPrincipal(), pool.seniorHighWaterMark());
    }

    /// @dev Fuzzes sidecar reconciliation invariants: exact conservation, idempotency at a favorable mark, and
    ///      path-independence (settling recap at a favorable mark + reversing to flat matches settling directly at flat).
    function testFuzz_FavorableMarkThenReversalMatchesFlatMarkRecapOutcome(
        uint256 seniorSeed,
        uint256 gapSeed,
        uint256 juniorSeed,
        uint256 unassignedSeed,
        uint256 realizedBeforeRecapSeed,
        uint256 recapSeed,
        uint256 favorableMarkSeed,
        uint256 couponElapsedSeed
    ) public view {
        uint256 seniorPrincipal = bound(seniorSeed, 0, 1_000_000e6);
        uint256 gap = bound(gapSeed, 0, 500_000e6);
        uint256 seniorHwm = seniorPrincipal + gap;
        // Valid waterfall invariant: Junior is wiped to zero before Senior can be impaired.
        uint256 juniorPrincipal = gap == 0 ? bound(juniorSeed, 0, 1_000_000e6) : 0;
        uint256 unassignedBefore = bound(unassignedSeed, 0, 500_000e6);
        // Existing unassigned reserve is covered so `recap` is fully settleable on both flat and favorable-mark paths
        // (matching `HousePool._resolvePendingClaimantBuckets`, which caps settleable buckets at `distributable - U`).
        uint256 realizedBeforeRecap = unassignedBefore + bound(realizedBeforeRecapSeed, 0, 2_500_000e6);
        uint256 recap = bound(recapSeed, 0, 500_000e6);
        uint256 favorableMark = bound(favorableMarkSeed, 0, 1_000_000e6);
        uint256 couponElapsed = bound(couponElapsedSeed, 0, 30 days);
        uint256 realizedAfterRecap = realizedBeforeRecap + recap;

        HousePoolPendingPreviewLib.PendingAccountingState memory initialState =
            HousePoolPendingPreviewLib.PendingAccountingState({
                waterfall: HousePoolWaterfallAccountingLib.WaterfallState({
                    seniorPrincipal: seniorPrincipal, juniorPrincipal: juniorPrincipal, seniorHighWaterMark: seniorHwm
                }),
                unassignedAssets: unassignedBefore,
                seniorSupply: 1_000_000e9,
                juniorSupply: 1_000_000e9
            });
        HousePoolPendingPreviewLib.ClaimantPendingBuckets memory recapBuckets =
            HousePoolPendingPreviewLib.ClaimantPendingBuckets({recapitalizationAssets: recap, revenueAssets: 0});
        HousePoolPendingPreviewLib.ClaimantPendingBuckets memory zeroBuckets =
            HousePoolPendingPreviewLib.ClaimantPendingBuckets({recapitalizationAssets: 0, revenueAssets: 0});

        // Path 1: settle directly at flat mark (terminalLpPriceDeltaAssets = 0).
        HousePoolPendingPreviewLib.PendingAccountingState memory flatState =
            housePoolRedemptionMathSidecar.previewPendingAccountingState(
                initialState,
                HousePoolAccountingLib.ReconcileSnapshot({distributable: realizedAfterRecap, deficit: 0}),
                recapBuckets,
                recap,
                0,
                800,
                couponElapsed,
                true
            );

        // Path 2: settle at favorable unrealized mark (+favorableMark), then reverse back to flat (0).
        uint256 favorableDistributable = realizedAfterRecap + favorableMark;
        HousePoolPendingPreviewLib.PendingAccountingState memory markedState =
            housePoolRedemptionMathSidecar.previewPendingAccountingState(
                initialState,
                HousePoolAccountingLib.ReconcileSnapshot({distributable: favorableDistributable, deficit: 0}),
                recapBuckets,
                recap,
                int256(favorableMark),
                800,
                couponElapsed,
                true
            );

        // Conservation at favorable mark.
        {
            uint256 expectedMarkedTotal =
                favorableDistributable > unassignedBefore ? favorableDistributable : unassignedBefore;
            assertEq(
                markedState.waterfall.seniorPrincipal + markedState.waterfall.juniorPrincipal
                    + markedState.unassignedAssets,
                expectedMarkedTotal,
                "conservation at favorable mark"
            );
        }

        // Idempotency at favorable mark.
        {
            HousePoolPendingPreviewLib.PendingAccountingState memory markedRepeat =
                housePoolRedemptionMathSidecar.previewPendingAccountingState(
                    markedState,
                    HousePoolAccountingLib.ReconcileSnapshot({distributable: favorableDistributable, deficit: 0}),
                    zeroBuckets,
                    0,
                    int256(favorableMark),
                    800,
                    0,
                    true
                );
            assertEq(markedRepeat.waterfall.seniorPrincipal, markedState.waterfall.seniorPrincipal, "idempotent senior");
            assertEq(markedRepeat.waterfall.juniorPrincipal, markedState.waterfall.juniorPrincipal, "idempotent junior");
            assertEq(
                markedRepeat.waterfall.seniorHighWaterMark, markedState.waterfall.seniorHighWaterMark, "idempotent hwm"
            );
            assertEq(markedRepeat.unassignedAssets, markedState.unassignedAssets, "idempotent unassigned");
        }

        // Reversal back to flat mark must match settling at flat mark from the start.
        HousePoolPendingPreviewLib.PendingAccountingState memory reversedState =
            housePoolRedemptionMathSidecar.previewPendingAccountingState(
                markedState,
                HousePoolAccountingLib.ReconcileSnapshot({distributable: realizedAfterRecap, deficit: 0}),
                zeroBuckets,
                0,
                0,
                800,
                0,
                true
            );
        assertEq(
            reversedState.waterfall.seniorPrincipal,
            flatState.waterfall.seniorPrincipal,
            "reversed senior must match flat-mark settlement"
        );
        assertEq(
            reversedState.waterfall.juniorPrincipal,
            flatState.waterfall.juniorPrincipal,
            "reversed junior must match flat-mark settlement"
        );
        assertEq(
            reversedState.waterfall.seniorHighWaterMark,
            flatState.waterfall.seniorHighWaterMark,
            "reversed HWM must match flat-mark settlement"
        );
        assertEq(
            reversedState.unassignedAssets,
            flatState.unassignedAssets,
            "reversed unassignedAssets must match flat-mark settlement"
        );
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#seniorjunior-waterfall-and-coupon.
    function test_ResidualRecapSettledOnFavorableMarkDoesNotDivertOwnerSurplusToJunior() public view {
        // After Pass 1, Senior is already restored to HWM (20k == 20k) backed by 20k realized net cash, and 30k
        // of excess recap remains deferred (freshClaimantAssets == 0) behind unpaid trader claims.
        // On Pass 2, a +30k favorable mark unlocks the 30k residual. It must not impair Senior or divert owner
        // surplus to Junior.
        HousePoolPendingPreviewLib.PendingAccountingState memory pass1State =
            HousePoolPendingPreviewLib.PendingAccountingState({
                waterfall: HousePoolWaterfallAccountingLib.WaterfallState({
                    seniorPrincipal: 20_000e6, juniorPrincipal: 0, seniorHighWaterMark: 20_000e6
                }),
                unassignedAssets: 0,
                seniorSupply: 1_000_000e9,
                juniorSupply: 1_000_000e9
            });
        HousePoolPendingPreviewLib.PendingAccountingState memory pass2 =
            housePoolRedemptionMathSidecar.previewPendingAccountingState(
                pass1State,
                HousePoolAccountingLib.ReconcileSnapshot({distributable: 50_000e6, deficit: 0}),
                HousePoolPendingPreviewLib.ClaimantPendingBuckets({recapitalizationAssets: 30_000e6, revenueAssets: 0}),
                0,
                int256(30_000e6),
                0,
                0,
                true
            );
        assertEq(pass2.waterfall.seniorPrincipal, 20_000e6, "Senior backed by realized cash stays intact");
        assertEq(pass2.waterfall.juniorPrincipal, 0, "residual owner surplus must not leak to Junior");
        assertEq(pass2.unassignedAssets, 30_000e6, "all 30k residual recap above Senior HWM stays unassigned");
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#seniorjunior-waterfall-and-coupon.
    function test_MixedResidualAndFreshRecapOnFavorableMarkPreservesOwnerSurplus() public view {
        // Senior is already unimpaired (50k == 50k) backed by 50k realized cash. A 10k deferred residual plus 20k
        // fresh recap (bringing realized cash to 70k) settle together at a +30k favorable mark (distributable = 100k).
        // Only the 20k fresh inflow is subtracted from realized equity (70k - 20k = 50k == Senior), so all 30k recap
        // remains unassigned and Junior receives only the 20k remaining mark surplus (not 30k).
        HousePoolPendingPreviewLib.PendingAccountingState memory currentState =
            HousePoolPendingPreviewLib.PendingAccountingState({
                waterfall: HousePoolWaterfallAccountingLib.WaterfallState({
                    seniorPrincipal: 50_000e6, juniorPrincipal: 0, seniorHighWaterMark: 50_000e6
                }),
                unassignedAssets: 0,
                seniorSupply: 1_000_000e9,
                juniorSupply: 1_000_000e9
            });
        HousePoolPendingPreviewLib.PendingAccountingState memory nextState =
            housePoolRedemptionMathSidecar.previewPendingAccountingState(
                currentState,
                HousePoolAccountingLib.ReconcileSnapshot({distributable: 100_000e6, deficit: 0}),
                HousePoolPendingPreviewLib.ClaimantPendingBuckets({recapitalizationAssets: 30_000e6, revenueAssets: 0}),
                20_000e6,
                int256(30_000e6),
                0,
                0,
                true
            );
        assertEq(nextState.waterfall.seniorPrincipal, 50_000e6, "Senior remains unimpaired");
        assertEq(nextState.waterfall.juniorPrincipal, 20_000e6, "Junior receives only the excess favorable mark");
        assertEq(nextState.unassignedAssets, 30_000e6, "full 30k owner recap surplus stays unassigned");
    }

    function _recapitalize(
        uint256 amount
    ) private {
        settlementToken.mint(address(this), amount);
        settlementToken.approve(address(engine), amount);
        engine.recapitalizePool(amount);
        if (engine.degradedMode()) {
            engine.clearDegradedMode();
        }
    }

    function _fundPublicTranche(
        TrancheVault vault,
        address lp,
        uint256 assets
    ) private {
        settlementToken.mint(lp, assets);
        vm.startPrank(lp);
        settlementToken.approve(address(vault), assets);
        uint256 requestId = vault.requestDeposit(assets, lp, lp);
        vm.stopPrank();
        vm.warp(pool.lpEpochStart(requestId));
        router.settleLpEpoch(_mockPythUpdateData(1e8));
        assertEq(vault.claimableDepositRequest(requestId, lp), assets);
        vm.prank(lp);
        assertGt(vault.claimDeposit(requestId, assets, lp, lp), 0);
    }

    function _requestRedeem(
        TrancheVault vault,
        address lp,
        uint256 shares
    ) private returns (uint256 requestId) {
        uint256 redeemAfter = vault.lastDepositTime(lp) + vault.DEPOSIT_COOLDOWN();
        if (vm.getBlockTimestamp() < redeemAfter) {
            vm.warp(redeemAfter);
        }
        vm.prank(lp);
        requestId = vault.requestRedeem(shares, lp, lp);
    }

    function _trade(
        address trader,
        CfdTypes.Side side,
        uint256 size,
        uint256 margin,
        uint256 price,
        bool isClose
    ) private {
        vm.prank(trader);
        uint64 orderId = router.commitOrder(side, size, margin, 0, isClose);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(orderId, _mockPythUpdateData(price));
        assertEq(result.orderId, orderId);
        assertEq(uint256(result.status), uint256(OrderV3Types.LifecycleStatus.Executed));
    }

}

/// @notice End-to-end HousePool preview/live verification for deferred residual recapitalization settled at a
///         favorable mark.
contract ResidualRecapFavorableMarkPoolTest is HousePoolTestBase {

    /// @dev accounting; source: ACCOUNTING_SPEC.md#seniorjunior-waterfall-and-coupon.
    function test_HousePoolResidualRecapOnFavorableMarkKeepsSurplusUnassigned() public {
        // Wipe both tranches (Senior HWM = 1000e6 survives).
        settlementToken.burn(address(pool), pool.rawAssets());
        vm.prank(address(juniorVault));
        pool.reconcile();
        assertEq(pool.seniorPrincipal(), 0);
        assertEq(pool.juniorPrincipal(), 0);
        assertEq(pool.seniorHighWaterMark(), 1000e6);

        // Pass 1: owner sends 4000e6 recap against 3000e6 trader claims -> 1000e6 restores Senior to full HWM and
        // 3000e6 excess recap remains deferred (`freshlyQueuedClaimantAssets == 0`).
        settlementToken.mint(address(pool), 4000e6);
        vm.prank(address(engine));
        pool.recordClaimantInflow(
            4000e6, IHousePool.ClaimantInflowKind.Recapitalization, IHousePool.ClaimantInflowCashMode.CashArrived
        );
        _setTotalTraderClaim(3000e6);
        vm.prank(address(juniorVault));
        pool.reconcile();
        assertEq(pool.seniorPrincipal(), 1000e6);
        assertEq(pool.juniorPrincipal(), 0);
        assertEq(pool.pendingRecapitalizationAssets(), 3000e6);

        // Pass 2: a +3000e6 favorable mark unlocks the deferred 3000e6 residual while 3000e6 claims remain open.
        // Preview and live must keep Senior at 1000e6, Junior at 0, and route all 3000e6 surplus to unassignedAssets.
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory snapshot =
            pool.ENGINE_PROTOCOL_LENS().getHousePoolInputSnapshot(pool.markStalenessLimit());
        snapshot.terminalLpPriceDeltaAssets = int256(3000e6);
        vm.mockCall(
            address(pool.ENGINE_PROTOCOL_LENS()),
            abi.encodeWithSignature("getHousePoolInputSnapshot(uint256)", pool.markStalenessLimit()),
            abi.encode(snapshot)
        );
        (uint256 previewSenior, uint256 previewJunior,,) = pool.getPendingTrancheState();
        assertEq(previewSenior, 1000e6, "preview keeps Senior backed by realized net cash");
        assertEq(previewJunior, 0, "preview must not divert deferred recap surplus to Junior");

        vm.prank(address(juniorVault));
        pool.reconcile();
        assertEq(pool.seniorPrincipal(), 1000e6, "live keeps Senior backed by realized net cash");
        assertEq(pool.juniorPrincipal(), 0, "live must not divert deferred recap surplus to Junior");
        assertEq(pool.unassignedAssets(), 3000e6, "all 3000e6 deferred recap surplus stays unassigned");
        assertEq(pool.pendingRecapitalizationAssets(), 0);
    }

}
