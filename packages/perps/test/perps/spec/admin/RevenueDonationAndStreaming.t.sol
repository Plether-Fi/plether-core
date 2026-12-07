// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {MockSettlementToken} from "../../../utils/MockSettlementToken.sol";
import {BasePerpTest} from "../../BasePerpTest.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {HousePool} from "@plether/perps/HousePool.sol";
import {HousePoolRedemptionMathSidecar} from "@plether/perps/HousePoolRedemptionMathSidecar.sol";
import {RevenueStreamer} from "@plether/perps/RevenueStreamer.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";

contract RevenueDonationAndStreamingTest is BasePerpTest {

    address internal distributor = makeAddr("revenueDistributor");
    address internal keeper = makeAddr("streamerKeeper");
    address internal treasury = makeAddr("treasury");
    address internal stranger = makeAddr("stranger");

    RevenueStreamer internal streamer;

    function setUp() public override {
        super.setUp();
        streamer = new RevenueStreamer(address(pool), address(this));
        streamer.setKeeper(keeper);
    }

    function _initialJuniorDeposit() internal pure override returns (uint256) {
        return 0;
    }

    function _initialJuniorSeedDeposit() internal pure override returns (uint256) {
        return 100_000e6;
    }

    function _initialSeniorSeedDeposit() internal pure override returns (uint256) {
        return 100_000e6;
    }

    function _fundAndApprovePool(
        address donor,
        uint256 amount
    ) internal {
        settlementToken.mint(donor, amount);
        vm.prank(donor);
        settlementToken.approve(address(pool), amount);
    }

    function _fundAndApproveStreamer(
        uint256 amount
    ) internal {
        settlementToken.mint(address(this), amount);
        settlementToken.approve(address(streamer), amount);
    }

    // ==========================================
    // HOUSE POOL: donateRevenue & revenueDistributor
    // ==========================================

    function test_DonateRevenue_Routes100PercentToJuniorWhenSeniorUnimpaired() public {
        pool.setRevenueDistributor(distributor);
        assertEq(pool.revenueDistributor(), distributor);

        uint256 seniorBefore = pool.seniorPrincipal();
        uint256 juniorBefore = pool.juniorPrincipal();
        uint256 juniorSupply = juniorVault.totalSupply();
        uint256 seniorSupply = seniorVault.totalSupply();
        uint256 accountedBefore = pool.accountedAssets();
        uint256 donation = 25_000e6;

        _fundAndApprovePool(distributor, donation);
        vm.expectEmit(true, false, false, true, address(pool));
        emit IHousePool.RevenueDonated(distributor, donation, accountedBefore + donation);
        vm.prank(distributor);
        pool.donateRevenue(donation);

        assertEq(pool.accountedAssets(), accountedBefore + donation);
        assertEq(pool.excessAssets(), 0);
        assertEq(pool.pendingTradingRevenueAssets(), 0);
        assertEq(pool.unassignedAssets(), 0);

        vm.prank(address(juniorVault));
        pool.reconcile();

        assertEq(pool.seniorPrincipal(), seniorBefore, "Unimpaired senior must not take surplus revenue");
        assertEq(pool.juniorPrincipal(), juniorBefore + donation, "Junior must capture 100% of donated revenue");
        assertEq(seniorVault.totalSupply(), seniorSupply, "Donation must not mint senior shares");
        assertEq(juniorVault.totalSupply(), juniorSupply, "Donation must not mint junior shares");
    }

    function test_DonateRevenue_RestoresSeniorImpairmentBeforeJunior() public {
        settlementToken.burn(address(pool), 140_000e6);
        vm.prank(address(juniorVault));
        pool.reconcile();
        assertEq(pool.seniorPrincipal(), 60_000e6);
        assertEq(pool.juniorPrincipal(), 0);

        uint256 seniorSupply = seniorVault.totalSupply();
        uint256 juniorSupply = juniorVault.totalSupply();
        uint256 donation = 55_000e6;
        _fundAndApprovePool(address(this), donation);
        pool.donateRevenue(donation);

        vm.prank(address(juniorVault));
        pool.reconcile();

        assertEq(pool.seniorPrincipal(), 100_000e6, "Senior must be restored to HWM first");
        assertEq(pool.juniorPrincipal(), 15_000e6, "Overflow above Senior HWM must accrue to Junior");
        assertEq(pool.unassignedAssets(), 0, "Seeded revenue donation must never become unassigned");
        assertEq(seniorVault.totalSupply(), seniorSupply);
        assertEq(juniorVault.totalSupply(), juniorSupply);
    }

    function test_DonateRevenue_PostWipeoutQueuesPendingRevenueAndRecoversCleanly() public {
        settlementToken.burn(address(pool), 200_000e6);
        vm.prank(address(juniorVault));
        pool.reconcile();
        assertEq(pool.seniorPrincipal(), 0);
        assertEq(pool.juniorPrincipal(), 0);

        uint256 donation = 120_000e6;
        _fundAndApprovePool(address(this), donation);
        pool.donateRevenue(donation);

        assertEq(pool.pendingTradingRevenueAssets(), donation, "Zero-principal donation must queue pending revenue");

        vm.prank(address(juniorVault));
        pool.reconcile();

        assertEq(pool.seniorPrincipal(), 100_000e6, "Senior HWM must recover first after wipeout");
        assertEq(pool.juniorPrincipal(), 20_000e6, "Residual revenue after wipeout must credit existing Junior");
        assertEq(pool.pendingTradingRevenueAssets(), 0);
        assertEq(pool.unassignedAssets(), 0);
    }

    function test_DonateRevenue_RejectsUnauthorizedAndRevokedDistributor() public {
        _fundAndApprovePool(stranger, 10_000e6);
        vm.prank(stranger);
        vm.expectRevert(IHousePool.HousePool__Unauthorized.selector);
        pool.donateRevenue(10_000e6);

        _fundAndApprovePool(address(router), 10_000e6);
        vm.prank(address(router));
        vm.expectRevert(IHousePool.HousePool__Unauthorized.selector);
        pool.donateRevenue(10_000e6);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        pool.setRevenueDistributor(stranger);

        pool.setRevenueDistributor(distributor);
        pool.setRevenueDistributor(address(0));
        _fundAndApprovePool(distributor, 10_000e6);
        vm.prank(distributor);
        vm.expectRevert(IHousePool.HousePool__Unauthorized.selector);
        pool.donateRevenue(10_000e6);
    }

    function test_DonateRevenue_RejectsZeroAmountAndPreSeedLifecycle() public {
        vm.expectRevert(IHousePool.HousePool__ZeroAmount.selector);
        pool.donateRevenue(0);

        HousePoolRedemptionMathSidecar sidecar = new HousePoolRedemptionMathSidecar();
        HousePool freshPool = new HousePool(address(settlementToken), address(engine), address(sidecar));
        settlementToken.mint(address(this), 1000e6);
        settlementToken.approve(address(freshPool), 1000e6);
        vm.expectRevert(IHousePool.HousePool__TradingActivationNotReady.selector);
        freshPool.donateRevenue(1000e6);
    }

    function test_DonateRevenue_RejectsShortTransferDespiteExistingExcess() public {
        uint256 amount = 5000e6;
        _fundAndApprovePool(address(this), amount);
        settlementToken.mint(address(pool), amount);
        uint256 accountedBefore = pool.accountedAssets();

        vm.mockCall(
            address(settlementToken),
            abi.encodeCall(IERC20.transferFrom, (address(this), address(pool), amount)),
            abi.encode(true)
        );
        vm.expectRevert(IHousePool.HousePool__UnexpectedTransferAmount.selector);
        pool.donateRevenue(amount);

        assertEq(pool.accountedAssets(), accountedBefore);
        assertEq(pool.excessAssets(), amount);
    }

    function test_DonateRevenue_PreservesExcessAndLeavesCarryPassive() public {
        address trader = makeAddr("trader");
        _fundTrader(trader, 10_000e6);
        _open(trader, CfdTypes.Side.LONG, 50_000e18, 5000e6, 1e8);

        uint256 unsolicited = 7777e6;
        settlementToken.mint(address(pool), unsolicited);

        vm.warp(block.timestamp + 1 hours);
        uint256 carryIndexBefore = engine.carryIndex();
        uint256 carryTimestampBefore = engine.carryTimestamp();
        uint256 accountedBefore = pool.accountedAssets();

        uint256 donation = 12_000e6;
        _fundAndApprovePool(address(this), donation);
        pool.donateRevenue(donation);

        assertEq(pool.accountedAssets(), accountedBefore + donation);
        assertEq(pool.excessAssets(), unsolicited, "Donation must leave unsolicited excess intact");
        assertEq(engine.carryIndex(), carryIndexBefore, "Donation must not checkpoint engine carry");
        assertEq(engine.carryTimestamp(), carryTimestampBefore, "Donation must not advance carry timestamp");
    }

    function test_DonateRevenue_AvailableDuringPauseFrozenAndSettlementHold() public {
        pool.pause();
        pool.pauseLpEpochSettlement();
        vm.warp(1_710_021_600);
        assertTrue(engine.isOracleFrozen());

        uint256 accountedBefore = pool.accountedAssets();
        _fundAndApprovePool(address(this), 2500e6);
        pool.donateRevenue(2500e6);

        assertEq(pool.accountedAssets(), accountedBefore + 2500e6);
        assertTrue(pool.paused());
        assertTrue(pool.lpEpochSettlementPaused());
    }

    // ==========================================
    // REVENUE STREAMER
    // ==========================================

    function test_RevenueStreamer_ConstructorValidationAndOwnershipGuards() public {
        vm.expectRevert(RevenueStreamer.RevenueStreamer__ZeroAddress.selector);
        new RevenueStreamer(address(0), address(this));

        vm.expectRevert(abi.encodeWithSelector(RevenueStreamer.RevenueStreamer__TargetHasNoCode.selector, stranger));
        new RevenueStreamer(stranger, address(this));

        assertEq(address(streamer.HOUSE_POOL()), address(pool));
        assertEq(address(streamer.SETTLEMENT_TOKEN()), address(settlementToken));

        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        streamer.renounceOwnership();
    }

    function test_RevenueStreamer_LinearDripExactConservationToJunior() public {
        pool.setRevenueDistributor(address(streamer));
        uint256 juniorBefore = pool.juniorPrincipal();
        uint256 accountedBefore = pool.accountedAssets();

        uint256 total = 30_000e6;
        _fundAndApproveStreamer(total);
        streamer.fundStream(total, 30 days);

        assertEq(streamer.dripableAssets(), 0);
        assertEq(streamer.unvestedAssets(), total);
        assertEq(streamer.remainingStreamAssets(), total);

        // Day 10: 1/3 vested -> 10,000 USDG
        vm.warp(block.timestamp + 10 days);
        assertEq(streamer.dripableAssets(), 10_000e6);
        vm.prank(keeper);
        uint256 d1 = streamer.drip();
        assertEq(d1, 10_000e6);
        assertEq(streamer.remainingStreamAssets(), 20_000e6);
        assertEq(settlementToken.allowance(address(streamer), address(pool)), 0);

        // Day 25: another 15,000 USDG
        vm.warp(block.timestamp + 15 days);
        vm.prank(keeper);
        uint256 d2 = streamer.drip();
        assertEq(d2, 15_000e6);
        assertEq(streamer.remainingStreamAssets(), 5000e6);

        // Day 30+: final 5,000 USDG, zero dust, stream cleared
        vm.warp(block.timestamp + 5 days + 123);
        vm.prank(keeper);
        uint256 d3 = streamer.drip();
        assertEq(d3, 5000e6);
        assertEq(d1 + d2 + d3, total);
        assertEq(streamer.streamTotalAssets(), 0);
        assertEq(streamer.streamDrippedAssets(), 0);
        assertEq(streamer.streamStartTime(), 0);
        assertEq(streamer.streamEndTime(), 0);
        assertEq(settlementToken.balanceOf(address(streamer)), 0);
        assertEq(pool.accountedAssets(), accountedBefore + total);

        // Next drip reverts
        vm.prank(keeper);
        vm.expectRevert(RevenueStreamer.RevenueStreamer__NothingToDrip.selector);
        streamer.drip();

        // Reconcile routes full 30,000 USDG to Junior (after senior coupon)
        vm.prank(address(router));
        engine.updateMarkPrice(1e8, uint64(block.timestamp));
        uint256 seniorBefore = pool.seniorPrincipal();
        vm.prank(address(juniorVault));
        pool.reconcile();
        uint256 couponPaid = pool.seniorPrincipal() - seniorBefore;
        assertEq(pool.juniorPrincipal(), juniorBefore + total - couponPaid);
    }

    function test_RevenueStreamer_RolloverFlushesVestedBeforeResettingWindow() public {
        pool.setRevenueDistributor(address(streamer));
        uint256 accountedBefore = pool.accountedAssets();

        _fundAndApproveStreamer(30_000e6);
        streamer.fundStream(30_000e6, 30 days);

        // Advance 20 days without dripping: 20,000 vested, 10,000 unvested
        vm.warp(block.timestamp + 20 days);
        assertEq(streamer.dripableAssets(), 20_000e6);
        assertEq(streamer.unvestedAssets(), 10_000e6);

        // Fund another 20,000 over 30 days: flushes 20,000 vested immediately, rolls 10,000 + 20,000 = 30,000
        _fundAndApproveStreamer(20_000e6);
        streamer.fundStream(20_000e6, 30 days);

        assertEq(pool.accountedAssets(), accountedBefore + 20_000e6, "Rollover must flush vested yield immediately");
        assertEq(streamer.streamTotalAssets(), 30_000e6, "Unvested remainder must roll into new stream");
        assertEq(streamer.streamDrippedAssets(), 0);
        assertEq(streamer.dripableAssets(), 0);

        vm.warp(block.timestamp + 30 days);
        vm.prank(keeper);
        uint256 finalDrip = streamer.drip();
        assertEq(finalDrip, 30_000e6);
        assertEq(pool.accountedAssets(), accountedBefore + 50_000e6);
        assertEq(settlementToken.balanceOf(address(streamer)), 0);
    }

    function test_RevenueStreamer_CancelStreamProtectsVestedAndReturnsOnlyUnvested() public {
        pool.setRevenueDistributor(address(streamer));
        uint256 accountedBefore = pool.accountedAssets();

        _fundAndApproveStreamer(30_000e6);
        streamer.fundStream(30_000e6, 30 days);

        // Day 10: 10,000 vested, 20,000 unvested
        vm.warp(block.timestamp + 10 days);
        uint256 returned = streamer.cancelStream(treasury);
        assertEq(returned, 20_000e6);
        assertEq(settlementToken.balanceOf(treasury), 20_000e6);
        assertEq(streamer.unvestedAssets(), 0);
        assertEq(streamer.dripableAssets(), 10_000e6, "Vested portion must remain earmarked for HousePool");

        // Second cancel reverts (no unvested left)
        vm.expectRevert(RevenueStreamer.RevenueStreamer__NoUnvestedAssets.selector);
        streamer.cancelStream(treasury);

        // Keeper can still drip the protected vested remainder
        vm.prank(keeper);
        uint256 dripped = streamer.drip();
        assertEq(dripped, 10_000e6);
        assertEq(pool.accountedAssets(), accountedBefore + 10_000e6);
        assertEq(settlementToken.balanceOf(address(streamer)), 0);

        // Immediate cancel at startTime returns 100% and clears stream
        _fundAndApproveStreamer(12_000e6);
        streamer.fundStream(12_000e6, 7 days);
        uint256 immediateReturned = streamer.cancelStream(treasury);
        assertEq(immediateReturned, 12_000e6);
        assertEq(streamer.streamTotalAssets(), 0);
        assertEq(streamer.remainingStreamAssets(), 0);
    }

    function test_RevenueStreamer_AccessControlValidationAndSweepRescue() public {
        pool.setRevenueDistributor(address(streamer));

        // Duration and amount bounds
        vm.expectRevert(RevenueStreamer.RevenueStreamer__ZeroAmount.selector);
        streamer.fundStream(0, 1 days);

        vm.expectRevert(abi.encodeWithSelector(RevenueStreamer.RevenueStreamer__InvalidDuration.selector, 59 minutes));
        streamer.fundStream(1000e6, 59 minutes);

        vm.expectRevert(
            abi.encodeWithSelector(RevenueStreamer.RevenueStreamer__InvalidDuration.selector, uint64(365 days + 1))
        );
        streamer.fundStream(1000e6, uint64(365 days + 1));

        // Fund valid stream
        _fundAndApproveStreamer(10_000e6);
        streamer.fundStream(10_000e6, 10 days);
        vm.warp(block.timestamp + 1 days);

        // Stranger cannot drip or admin
        vm.prank(stranger);
        vm.expectRevert(RevenueStreamer.RevenueStreamer__Unauthorized.selector);
        streamer.drip();

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        streamer.setKeeper(stranger);

        // Disabling keeper restricts drip to owner
        streamer.setKeeper(address(0));
        vm.prank(keeper);
        vm.expectRevert(RevenueStreamer.RevenueStreamer__Unauthorized.selector);
        streamer.drip();

        // Owner can still drip
        assertEq(streamer.drip(), 1000e6);

        // Unsolicited USDG excess can be swept without touching remaining 9,000 committed
        vm.expectRevert(RevenueStreamer.RevenueStreamer__NoExcessAssets.selector);
        streamer.sweepExcess(treasury);

        settlementToken.mint(address(streamer), 3333e6);
        assertEq(streamer.excessAssets(), 3333e6);
        assertEq(streamer.sweepExcess(treasury), 3333e6);
        assertEq(settlementToken.balanceOf(treasury), 3333e6);
        assertEq(settlementToken.balanceOf(address(streamer)), 9000e6);

        // Rescue non-settlement token works; settlement token is rejected
        MockSettlementToken foreignToken = new MockSettlementToken();
        foreignToken.mint(address(streamer), 500e6);

        vm.expectRevert(RevenueStreamer.RevenueStreamer__CannotRescueSettlementToken.selector);
        streamer.rescueToken(address(settlementToken), treasury, 1e6);

        streamer.rescueToken(address(foreignToken), treasury, 500e6);
        assertEq(foreignToken.balanceOf(treasury), 500e6);
    }

    function testFuzz_RevenueStreamer_MultiDripExactConservation(
        uint96 rawAmount,
        uint64 rawDuration,
        uint32 step1,
        uint32 step2,
        uint32 step3
    ) public {
        pool.setRevenueDistributor(address(streamer));

        uint256 total = bound(uint256(rawAmount), 1, 100_000_000e6);
        uint64 duration =
            uint64(bound(uint256(rawDuration), streamer.MIN_STREAM_DURATION(), streamer.MAX_STREAM_DURATION()));
        uint256 accountedBefore = pool.accountedAssets();

        _fundAndApproveStreamer(total);
        streamer.fundStream(total, duration);

        uint64 endTime = streamer.streamEndTime();
        uint256 totalDripped;
        uint256[3] memory steps = [
            bound(uint256(step1), 0, duration), bound(uint256(step2), 0, duration), bound(uint256(step3), 0, duration)
        ];

        for (uint256 i; i < 3; ++i) {
            uint256 nextTime = block.timestamp + steps[i];
            if (nextTime > endTime) {
                nextTime = endTime;
            }
            vm.warp(nextTime);
            uint256 expected = streamer.dripableAssets();
            if (expected > 0) {
                vm.prank(keeper);
                uint256 got = streamer.drip();
                assertEq(got, expected);
                totalDripped += got;
            }
            assertEq(streamer.remainingStreamAssets(), total - totalDripped);
            assertEq(settlementToken.balanceOf(address(streamer)), total - totalDripped);
        }

        // Advance to endTime and flush any remaining vested amount
        vm.warp(endTime);
        uint256 finalPending = streamer.dripableAssets();
        if (finalPending > 0) {
            vm.prank(keeper);
            totalDripped += streamer.drip();
        }

        assertEq(totalDripped, total, "Exact integer conservation across arbitrary drip cadence");
        assertEq(pool.accountedAssets(), accountedBefore + total);
        assertEq(settlementToken.balanceOf(address(streamer)), 0);
        assertEq(streamer.remainingStreamAssets(), 0);
        assertEq(streamer.streamTotalAssets(), 0);
    }

}
