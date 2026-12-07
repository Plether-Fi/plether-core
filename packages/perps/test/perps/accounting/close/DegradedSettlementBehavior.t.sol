// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

// Category: accounting. All cases assert current documented behavior and are expected to pass.
// Source of truth: packages/perps/ACCOUNTING_SPEC.md#degraded-mode

import {BasePerpTest} from "../../BasePerpTest.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {TrancheVault} from "@plether/perps/TrancheVault.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";

contract CloseContainmentTransitionsTest is BasePerpTest {

    address longTrader = address(0xB011);
    address shortTrader = address(0xBEA2);

    function _riskParams() internal pure override returns (CfdTypes.RiskParams memory) {
        return CfdTypes.RiskParams({
            vpiFactor: 0,
            maxSkewRatio: 1e18,
            maintMarginBps: 100,
            initMarginBps: ((100) * 15) / 10,
            fadMarginBps: 300,
            baseCarryBps: 500,
            minBountyAssets: 5e6,
            bountyBps: 10,
            keeperShareBps: 5000,
            protocolShareBps: 0
        });
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#degraded-mode.
    function test_ProfitableCloseLatchesDegradedModeWhenBackingFallsBelowLiability() public {
        address longAccount = longTrader;
        address shortAccount = shortTrader;

        _fundTrader(longTrader, 100_000e6);
        _fundTrader(shortTrader, 100_000e6);

        _open(shortAccount, CfdTypes.Side.SHORT, 999_000e18, 50_000e6, 1e8);
        _open(longAccount, CfdTypes.Side.LONG, 500_000e18, 50_000e6, 1e8);

        _close(longAccount, CfdTypes.Side.LONG, 500_000e18, 20_000_000);

        assertTrue(engine.degradedMode(), "Profitable close should latch degraded mode when it reveals insolvency");
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#degraded-mode.
    function test_DegradedModeBlocksNewOpensUntilRecapitalized() public {
        address longAccount = longTrader;
        address shortAccount = shortTrader;
        address newTrader = address(0xCAFE);
        address newTraderAccount = newTrader;

        _fundTrader(longTrader, 100_000e6);
        _fundTrader(shortTrader, 100_000e6);
        _fundTrader(newTrader, 100_000e6);

        _open(shortAccount, CfdTypes.Side.SHORT, 999_000e18, 50_000e6, 1e8);
        _open(longAccount, CfdTypes.Side.LONG, 500_000e18, 50_000e6, 1e8);
        _close(longAccount, CfdTypes.Side.LONG, 500_000e18, 20_000_000);

        assertTrue(engine.degradedMode(), "Setup must enter degraded mode");
        CfdTypes.Order memory blockedOpen = CfdTypes.Order({
            account: newTraderAccount,
            sizeDelta: 10_000e18,
            marginDelta: 1000e6,
            targetPrice: 1e8,
            commitTime: uint64(block.timestamp),
            commitBlock: uint64(block.number),
            orderId: 0,
            side: CfdTypes.Side.LONG,
            isClose: false
        });

        uint256 depthBefore = pool.totalAssets();
        uint256 balanceBefore = clearinghouse.balanceAssets(newTraderAccount);
        (uint256 sizeBefore, uint256 marginBefore,,,,,) = engine.positions(newTraderAccount);
        assertEq(sizeBefore, 0, "the rejected order must attempt a new position");
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdEngineTypes.CfdEngine__TypedOrderFailure.selector,
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.ProtocolStateInvalidated,
                uint8(CfdEnginePlanTypes.OpenRevertCode.DEGRADED_MODE),
                false
            )
        );
        vm.prank(address(router));
        engine.processOrderTyped(blockedOpen, 1e8, depthBefore, uint64(block.timestamp));

        (uint256 sizeAfter, uint256 marginAfter,,,,,) = engine.positions(newTraderAccount);
        assertEq(sizeAfter, sizeBefore, "degraded admission must preserve the position size");
        assertEq(marginAfter, marginBefore, "degraded admission must preserve the position margin");
        assertEq(clearinghouse.balanceAssets(newTraderAccount), balanceBefore);
        assertEq(pool.totalAssets(), depthBefore);
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#degraded-mode.
    function test_OwnerCanClearDegradedModeAfterRecapitalization() public {
        address longAccount = longTrader;
        address shortAccount = shortTrader;
        address newTrader = address(0xCAFE);
        address newTraderAccount = newTrader;

        _fundTrader(longTrader, 100_000e6);
        _fundTrader(shortTrader, 100_000e6);
        _fundTrader(newTrader, 100_000e6);

        _open(shortAccount, CfdTypes.Side.SHORT, 999_000e18, 50_000e6, 1e8);
        _open(longAccount, CfdTypes.Side.LONG, 500_000e18, 50_000e6, 1e8);
        _close(longAccount, CfdTypes.Side.LONG, 500_000e18, 20_000_000);

        vm.expectRevert(ICfdEngineTypes.CfdEngine__StillInsolvent.selector);
        engine.clearDegradedMode();

        settlementToken.mint(address(this), 500_000e6);
        settlementToken.approve(address(engine), 500_000e6);
        engine.recapitalizePool(500_000e6);
        assertTrue(engine.degradedMode(), "Funding must not automatically clear degraded mode");
        vm.prank(address(juniorVault));
        pool.reconcile();
        engine.clearDegradedMode();

        assertFalse(engine.degradedMode(), "Owner should clear degraded mode after recapitalization restores solvency");
        _open(newTraderAccount, CfdTypes.Side.LONG, 10_000e18, 1000e6, 1e8);
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#degraded-mode.
    function test_TraderClaimDoesNotRequireDegradedModeWithoutOpenLiability() public {
        address longAccount = longTrader;

        _fundTrader(longTrader, 11_000e6);
        _open(longAccount, CfdTypes.Side.LONG, 100_000e18, 9000e6, 1e8);

        uint256 poolAssets = pool.totalAssets();
        vm.prank(address(pool));
        settlementToken.transfer(address(0xDEAD), poolAssets - 9000e6);

        _close(longAccount, CfdTypes.Side.LONG, 100_000e18, 80_000_000);

        assertGt(engine.traderClaimBalanceAssets(longAccount), 0, "Setup should create a trader claim liability");
        assertFalse(
            engine.degradedMode(),
            "A standalone trader claim should not force degraded mode once bounded open liability is gone"
        );
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#degraded-mode.
    function test_PendingLpDepositsCanCancelDuringDegradedModeWithoutPoolPause() public {
        address juniorLp = address(0x1111);
        address juniorStaleLp = address(0x4444);
        address seniorLp = address(0x2222);
        address finalizedLp = address(0x3333);
        uint256 juniorDeposit = 50_000e6;
        uint256 juniorStaleDeposit = 15_000e6;
        uint256 seniorDeposit = 25_000e6;
        uint256 finalizedDeposit = 10_000e6;

        // Activate one junior deposit before degraded mode to ensure finalized epochs stay non-cancellable.
        settlementToken.mint(finalizedLp, finalizedDeposit);
        vm.startPrank(finalizedLp);
        settlementToken.approve(address(juniorVault), finalizedDeposit);
        uint256 finalizedId = juniorVault.requestDeposit(finalizedDeposit, finalizedLp, finalizedLp);
        vm.stopPrank();
        vm.warp(juniorVault.depositEpochStart(finalizedId));
        router.settleLpEpoch(_mockPythUpdateData(1e8));
        assertEq(juniorVault.claimableDepositRequest(finalizedId, finalizedLp), finalizedDeposit);

        _fundTrader(longTrader, 100_000e6);
        _fundTrader(shortTrader, 100_000e6);
        _open(shortTrader, CfdTypes.Side.SHORT, 999_000e18, 50_000e6, 1e8);
        _open(longTrader, CfdTypes.Side.LONG, 500_000e18, 50_000e6, 1e8);

        settlementToken.mint(juniorLp, juniorDeposit);
        vm.startPrank(juniorLp);
        settlementToken.approve(address(juniorVault), juniorDeposit);
        uint256 juniorId = juniorVault.requestDeposit(juniorDeposit, juniorLp, juniorLp);
        vm.stopPrank();

        settlementToken.mint(juniorStaleLp, juniorStaleDeposit);
        vm.startPrank(juniorStaleLp);
        settlementToken.approve(address(juniorVault), juniorStaleDeposit);
        uint256 juniorStaleId = juniorVault.requestDeposit(juniorStaleDeposit, juniorStaleLp, juniorStaleLp);
        vm.stopPrank();

        settlementToken.mint(seniorLp, seniorDeposit);
        vm.startPrank(seniorLp);
        settlementToken.approve(address(seniorVault), seniorDeposit);
        uint256 seniorId = seniorVault.requestDeposit(seniorDeposit, seniorLp, seniorLp);
        vm.stopPrank();

        // Warp to maturity so the junior deposits would normally revert with DepositEpochAlreadyActive.
        vm.warp(juniorVault.depositEpochStart(juniorId));
        _close(longTrader, CfdTypes.Side.LONG, 500_000e18, 20_000_000);
        assertTrue(engine.degradedMode(), "Setup must latch degraded mode");

        // Confirm degraded mode alone (not pause, settlement hold, wipe, or senior impairment) unlocks cancellation.
        assertFalse(pool.paused(), "Pool must remain unpaused");
        assertFalse(pool.lpEpochSettlementPaused(), "Settlement hold must remain inactive");
        assertFalse(pool.isSeniorImpairedAfterPendingDepositReconcile(), "Senior must remain unimpaired");
        assertGt(juniorVault.totalAssets(), 0, "Junior must not be wiped");
        assertGt(seniorVault.totalAssets(), 0, "Senior must not be wiped");

        bytes[] memory settleUpdate = _mockPythUpdateData(20_000_000);
        vm.expectRevert(IHousePool.HousePool__DegradedMode.selector);
        router.settleLpEpoch(settleUpdate);

        vm.prank(juniorLp);
        assertEq(juniorVault.cancelPendingDeposit(juniorId), juniorDeposit);
        assertEq(settlementToken.balanceOf(juniorLp), juniorDeposit);
        assertEq(juniorVault.pendingDepositEscrowAssets(), juniorStaleDeposit);

        // Cancellation must continue working even after the cached mark goes stale during degraded mode.
        vm.warp(vm.getBlockTimestamp() + engine.engineMarkStalenessLimit() + pool.markStalenessLimit() + 1);

        vm.prank(juniorStaleLp);
        assertEq(juniorVault.cancelPendingDeposit(juniorStaleId), juniorStaleDeposit);
        assertEq(settlementToken.balanceOf(juniorStaleLp), juniorStaleDeposit);
        assertEq(juniorVault.pendingDepositEscrowAssets(), 0);

        vm.prank(seniorLp);
        assertEq(seniorVault.cancelPendingDeposit(seniorId), seniorDeposit);
        assertEq(settlementToken.balanceOf(seniorLp), seniorDeposit);
        assertEq(seniorVault.pendingDepositEscrowAssets(), 0);
        assertEq(pool.reservedSeniorDepositAssets(), 0);

        vm.expectRevert(TrancheVault.TrancheVault__DepositEpochFinalized.selector);
        vm.prank(finalizedLp);
        juniorVault.cancelPendingDeposit(finalizedId);
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#degraded-mode.
    function test_HealthyOpenTraderCanWithdrawFreeCashDuringDegradedMode() public {
        address healthyTrader = address(0xCAFE);
        address unhealthyTrader = address(0xBAD1);

        _fundTrader(healthyTrader, 10_000e6);
        _fundTrader(unhealthyTrader, 10_000e6);
        _fundTrader(longTrader, 100_000e6);
        _fundTrader(shortTrader, 100_000e6);

        _open(healthyTrader, CfdTypes.Side.LONG, 10_000e18, 2000e6, 1e8);
        _open(unhealthyTrader, CfdTypes.Side.SHORT, 10_000e18, 2000e6, 1e8);
        _open(shortTrader, CfdTypes.Side.SHORT, 970_000e18, 50_000e6, 1e8);
        _open(longTrader, CfdTypes.Side.LONG, 500_000e18, 50_000e6, 1e8);

        vm.warp(vm.getBlockTimestamp() + 1);
        _close(longTrader, CfdTypes.Side.LONG, 500_000e18, 20_000_000);
        assertTrue(engine.degradedMode(), "Setup must latch degraded mode");
        assertEq(engine.lastMarkPrice(), 20_000_000, "Close must advance cached mark to 20_000_000");

        uint256 withdrawable = engineAccountLens.getWithdrawableAssets(healthyTrader);
        assertGt(withdrawable, 1000e6, "Healthy open trader must retain withdrawable free cash");

        uint256 pledgeBefore = clearinghouse.pnlPledgeAssets(healthyTrader);
        uint256 expectedCarry = _expectedIndexedCarryAssets(healthyTrader);
        vm.prank(healthyTrader);
        clearinghouse.withdrawMargin(1000e6);
        assertEq(settlementToken.balanceOf(healthyTrader), 1000e6);
        assertEq(
            clearinghouse.pnlPledgeAssets(healthyTrader),
            pledgeBefore - expectedCarry,
            "Free-cash withdrawal must collect only accrued carry and leave remaining pledge intact"
        );

        assertEq(engineAccountLens.getWithdrawableAssets(unhealthyTrader), 0, "Underwater position cannot withdraw");
        vm.expectRevert(ICfdEngineTypes.CfdEngine__WithdrawBlockedByOpenPosition.selector);
        vm.prank(unhealthyTrader);
        clearinghouse.withdrawMargin(1e6);

        // Stale mark still blocks open-position withdrawal during degraded mode.
        vm.warp(vm.getBlockTimestamp() + engine.engineMarkStalenessLimit() + 1);
        assertEq(engineAccountLens.getWithdrawableAssets(healthyTrader), 0, "Stale mark must block withdrawal");
        vm.expectRevert(ICfdEngineTypes.CfdEngine__MarkPriceStale.selector);
        vm.prank(healthyTrader);
        clearinghouse.withdrawMargin(1e6);
    }

}

contract LiquidationContainmentTest is BasePerpTest {

    address winner = address(0xAAA1);
    address loser = address(0xBBB1);

    function _riskParams() internal pure override returns (CfdTypes.RiskParams memory) {
        return CfdTypes.RiskParams({
            vpiFactor: 0,
            maxSkewRatio: 1e18,
            maintMarginBps: 10,
            initMarginBps: ((10) * 15) / 10,
            fadMarginBps: 300,
            baseCarryBps: 500,
            minBountyAssets: 5e6,
            bountyBps: 10,
            keeperShareBps: 5000,
            protocolShareBps: 0
        });
    }

    function _initialJuniorDeposit() internal pure override returns (uint256) {
        return 150_500e6;
    }

    /// @dev accounting; source: ACCOUNTING_SPEC.md#degraded-mode.
    function test_LiquidationThatCreatesInsolvencyMustLatchDegradedMode() public {
        address winnerAccount = winner;
        address loserAccount = loser;

        _fundTrader(winner, 100_000e6);
        _fundTrader(loser, 2000e6);

        _open(winnerAccount, CfdTypes.Side.LONG, 100_000e18, 100_000e6, 1.5e8);
        _open(loserAccount, CfdTypes.Side.SHORT, 100_000e18, 2000e6, 0.5e8);

        vm.prank(address(pool));
        settlementToken.transfer(address(0xDEAD), 20_000e6);

        uint256 depth = pool.totalAssets();
        vm.prank(address(router));
        engine.liquidatePosition(loserAccount, 0.1e8, depth, uint64(block.timestamp), address(this));

        assertTrue(
            engine.degradedMode(),
            "Liquidations that push effective assets below max liability must latch degraded mode"
        );
    }

}
