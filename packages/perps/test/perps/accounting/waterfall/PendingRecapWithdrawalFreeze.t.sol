// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {HousePoolEngineViewTypes} from "@plether/perps/interfaces/HousePoolEngineViewTypes.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {SolvencyAccountingLib} from "@plether/perps/libraries/SolvencyAccountingLib.sol";

import {HousePoolTestBase} from "../../shared/HousePoolTestBase.sol";

/// @notice Regression suite for Immunefi #97760: deferred pending claimant residuals must not be double-reserved
///         on top of the same trader claims, positive VPI, or adverse-mark liabilities that deferred them.
contract PendingRecapWithdrawalFreezeTest is HousePoolTestBase {

    uint256 private constant INITIAL_SENIOR_SEED = 5000e6;
    uint256 private constant INITIAL_JUNIOR_SEED = 15_000e6;

    function _initialSeniorSeedDeposit() internal pure override returns (uint256) {
        return INITIAL_SENIOR_SEED;
    }

    function _initialJuniorSeedDeposit() internal pure override returns (uint256) {
        return INITIAL_JUNIOR_SEED;
    }

    function _reconcile() private {
        vm.prank(address(juniorVault));
        pool.reconcile();
    }

    function _recapitalize(
        uint256 amount
    ) private {
        settlementToken.mint(address(this), amount);
        settlementToken.approve(address(engine), amount);
        engine.recapitalizePool(amount);
    }

    function _wipePool() private {
        settlementToken.burn(address(pool), pool.rawAssets());
        _reconcile();
        assertEq(pool.seniorPrincipal(), 0);
        assertEq(pool.juniorPrincipal(), 0);
    }

    /// @dev Reproduces Immunefi #97760 end-to-end: an unpaid real trader claim defers part of a recapitalization,
    ///      which must not double-reserve LP free cash or brick `settleLpEpoch()` for restored Senior LPs.
    function test_RealTraderClaimDeferredRecapDoesNotFreezeSeniorEpochRedemption() public {
        // 1. Add a real Senior LP (alice) and enough Junior backing to satisfy the Senior share cap.
        _depositAsync(juniorVault, bob, 40_000e6);
        (, uint256 aliceSeniorShares) = _depositAsync(seniorVault, alice, 5000e6);
        _finishAsyncCooldown(seniorVault, alice);

        // 2. Real trader opens a large LONG and closes profitably against an emptied pool, creating a real claim > HWM.
        address trader = address(0x97760);
        _fundTrader(trader, 50_000e6);
        _open(trader, CfdTypes.Side.LONG, 50_000e18, 25_000e6, 1e8);
        settlementToken.burn(address(pool), pool.rawAssets());
        vm.warp(block.timestamp + 1);
        _close(trader, CfdTypes.Side.LONG, 50_000e18, 40_000_000);

        uint256 traderClaim = engine.traderClaimBalanceAssets(trader);
        assertGt(traderClaim, pool.seniorHighWaterMark(), "setup must have unpaid claim exceeding Senior HWM");

        // 3. Reconcile the wipe and recapitalize claims + full Senior HWM + extra owner surplus.
        _reconcile();
        assertEq(pool.seniorPrincipal(), 0, "pool should be wiped before recap");
        uint256 hwm = pool.seniorHighWaterMark();
        uint256 preRecapCash = pool.totalAssets();
        uint256 extraSurplus = 20_000e6;
        uint256 recapAmount = traderClaim + hwm + extraSurplus - preRecapCash;
        _recapitalize(recapAmount);
        if (engine.degradedMode()) {
            engine.clearDegradedMode();
        }

        // Preview and live post-reconcile withdrawal caps must expose Senior's full restored principal.
        (uint256 previewSenior,, uint256 previewSeniorWithdraw,) = pool.getPendingTrancheState();
        assertEq(previewSenior, hwm, "preview should restore Senior to HWM");
        assertEq(previewSeniorWithdraw, hwm, "preview must not double-reserve claim-deferred recapitalization");

        _reconcile();
        assertEq(pool.seniorPrincipal(), hwm, "Senior principal should be fully restored");
        assertEq(pool.unassignedAssets(), extraSurplus, "surplus above HWM should stay unassigned");
        assertEq(
            pool.pendingRecapitalizationAssets(), traderClaim - preRecapCash, "claim-backed recap remains deferred"
        );
        assertEq(pool.getFreeAssets(), hwm, "free cash must equal physical cash minus claims and unassigned");
        assertLe(
            pool.getSettlementFreeAssets(),
            pool.getFreeAssets(),
            "settlement fee-top-up cash stays conservative while deferred recap exists"
        );
        assertEq(pool.getMaxSeniorWithdraw(), hwm, "Senior withdraw cap must not be zeroed by deferred recap");

        // 4. Senior LP requests redemption and settles via LP epoch settlement while trader claim remains unclaimed.
        uint256 redeemRequestId = _requestAsyncRedeem(seniorVault, alice, aliceSeniorShares);
        IHousePool.LpEpochSettlementResult memory result = _settleAsyncRequest(redeemRequestId, false);
        assertEq(result.seniorProcessedEpochs, 1, "Senior redemption epoch must advance despite unpaid trader claim");
        assertGt(result.seniorFundedAssets, 0, "Senior redemption must be funded from unencumbered free cash");
        assertFalse(pool.canSettleDepositEntries(), "new LP deposits remain blocked while pending recap exists");

        (, uint256 redeemedAssets) = _claimAsyncRedeem(seniorVault, redeemRequestId, alice);
        assertEq(redeemedAssets, result.seniorFundedAssets, "Senior LP must receive funded redemption cash");

        // Pool still holds 100% of the physical cash needed for the trader claim + unassigned + remaining Senior seed.
        assertGe(
            pool.totalAssets(),
            traderClaim + pool.unassignedAssets() + pool.seniorPrincipal(),
            "pool cash must still fully cover trader claim, unassigned assets, and remaining Senior principal"
        );

        // 5. Trader later claims in full and the next reconcile cleanly retires the deferred recap residual.
        uint256 traderBefore = clearinghouse.balanceAssets(trader);
        vm.prank(trader);
        engine.settleTraderClaim(trader);
        assertEq(clearinghouse.balanceAssets(trader) - traderBefore, traderClaim, "trader claim must settle in full");

        _reconcile();
        assertEq(pool.pendingRecapitalizationAssets(), 0, "reconcile after claim payout must clear deferred recap");
        assertEq(pool.unassignedAssets(), extraSurplus, "owner unassigned reserve must remain intact");
        assertEq(pool.getFreeAssets(), pool.seniorPrincipal(), "remaining Senior seed remains withdrawable");
    }

    /// @dev An adverse-mark-deferred residual must not double-reserve free cash on top of `maxLiabilityAssets`,
    ///      and must immediately re-reserve if the adverse mark clears before the next reconcile.
    function test_AdverseMarkDeferredRecapDoesNotDoubleReserveAndReReservesWhenMarkRecovers() public {
        _wipePool();
        uint256 hwm = pool.seniorHighWaterMark();
        uint256 adverseMark = 20_000e6;
        uint256 maxLiability = 20_000e6;
        uint256 buffer = SolvencyAccountingLib.settlementBufferTargetAssets(maxLiability, engine.settlementBufferBps());
        uint256 recapAmount = adverseMark + hwm + buffer;

        _recapitalize(recapAmount);

        address poolLens = address(pool.ENGINE_PROTOCOL_LENS());
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory snap =
            pool.ENGINE_PROTOCOL_LENS().getHousePoolInputSnapshot(pool.markStalenessLimit());
        snap.physicalAssets = recapAmount;
        snap.netPhysicalAssets = recapAmount;
        snap.maxLiabilityAssets = maxLiability;
        snap.supplementalReservedAssets = buffer;
        snap.terminalLpPriceDeltaAssets = -int256(adverseMark);
        snap.hasOpenPositions = true;
        snap.markFreshnessRequired = true;
        snap.maxMarkStaleness = 60;
        vm.mockCall(
            poolLens,
            abi.encodeWithSignature("getHousePoolInputSnapshot(uint256)", pool.markStalenessLimit()),
            abi.encode(snap)
        );
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory status =
            pool.ENGINE_PROTOCOL_LENS().getHousePoolStatusSnapshot();
        status.lastMarkTime = uint64(block.timestamp);
        vm.mockCall(poolLens, abi.encodeWithSignature("getHousePoolStatusSnapshot()"), abi.encode(status));

        (uint256 previewSenior,, uint256 previewSeniorWithdraw,) = pool.getPendingTrancheState();
        assertEq(previewSenior, hwm, "preview restores Senior to HWM");

        _reconcile();
        assertEq(pool.seniorPrincipal(), hwm);
        assertEq(pool.unassignedAssets(), buffer);
        assertEq(pool.pendingRecapitalizationAssets(), adverseMark);
        // Physical = adverseMark + hwm + buffer; baseReserved = maxLiability + buffer; unassigned = buffer.
        // Without double-reservation, free = physical - maxLiability - buffer - unassigned = hwm - buffer.
        uint256 expectedFree = recapAmount - maxLiability - buffer - pool.unassignedAssets();
        assertGt(expectedFree, 0, "setup must leave positive Senior free cash above buffer");
        assertEq(pool.getFreeAssets(), expectedFree, "free cash excludes only base reserve and unassigned");
        assertEq(pool.getMaxSeniorWithdraw(), expectedFree, "live Senior withdraw matches preview");
        assertEq(previewSeniorWithdraw, expectedFree, "preview and post-reconcile Senior withdraw must match");

        // Now mark recovers to flat (adverseMark = 0) while the position is still open (maxLiability unchanged)
        // BEFORE the next reconcile runs: the 20k residual is no longer covered by adverseMark and MUST re-reserve.
        snap.terminalLpPriceDeltaAssets = 0;
        vm.mockCall(
            poolLens,
            abi.encodeWithSignature("getHousePoolInputSnapshot(uint256)", pool.markStalenessLimit()),
            abi.encode(snap)
        );
        assertEq(
            pool.getFreeAssets(),
            0,
            "once adverse mark clears before reconcile, pending residual must re-reserve to protect unassigned owner surplus"
        );

        // After reconcile runs on the recovered mark, the 20k residual moves into unassignedAssets and freeAssets stays 0.
        _reconcile();
        assertEq(pool.pendingRecapitalizationAssets(), 0);
        assertEq(pool.unassignedAssets(), buffer + adverseMark);
        assertEq(pool.getFreeAssets(), 0, "post-reconcile free cash matches pre-reconcile re-reserved cash");
    }

    /// @dev A positive-VPI-deferred residual must not double-reserve LP withdrawal free cash,
    ///      and must immediately re-reserve if positive VPI clears before the next reconcile.
    function test_PositiveVpiDeferredRecapDoesNotDoubleReserveAndReReservesWhenVpiClears() public {
        _wipePool();
        uint256 hwm = pool.seniorHighWaterMark();
        uint256 positiveVpi = 15_000e6;
        uint256 recapAmount = positiveVpi + hwm;
        _recapitalize(recapAmount);

        address poolLens = address(pool.ENGINE_PROTOCOL_LENS());
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory snap =
            pool.ENGINE_PROTOCOL_LENS().getHousePoolInputSnapshot(pool.markStalenessLimit());
        snap.physicalAssets = recapAmount;
        snap.netPhysicalAssets = recapAmount;
        snap.totalPositiveVpiAccruedAssets = positiveVpi;
        vm.mockCall(
            poolLens,
            abi.encodeWithSignature("getHousePoolInputSnapshot(uint256)", pool.markStalenessLimit()),
            abi.encode(snap)
        );

        (uint256 previewSenior,, uint256 previewSeniorWithdraw,) = pool.getPendingTrancheState();
        assertEq(previewSenior, hwm);
        assertEq(previewSeniorWithdraw, hwm, "positive-VPI-deferred residual must not double-reserve Senior cash");

        _reconcile();
        assertEq(pool.seniorPrincipal(), hwm);
        assertEq(pool.pendingRecapitalizationAssets(), positiveVpi);
        assertEq(pool.getFreeAssets(), hwm, "free cash must equal physical cash minus positive VPI");
        assertEq(pool.getMaxSeniorWithdraw(), hwm);

        // Positive VPI drops to 0 before reconcile: residual must immediately re-reserve (leaving only HWM free,
        // NOT the full 20k cash), matching post-reconcile free cash exactly.
        snap.totalPositiveVpiAccruedAssets = 0;
        vm.mockCall(
            poolLens,
            abi.encodeWithSignature("getHousePoolInputSnapshot(uint256)", pool.markStalenessLimit()),
            abi.encode(snap)
        );
        assertEq(
            pool.getFreeAssets(),
            hwm,
            "residual must re-reserve once positive VPI clears before reconcile, protecting owner surplus"
        );

        _reconcile();
        assertEq(pool.pendingRecapitalizationAssets(), 0);
        assertEq(pool.unassignedAssets(), positiveVpi);
        assertEq(pool.getFreeAssets(), hwm, "post-reconcile free cash matches pre-reconcile re-reserved cash");
    }

    /// @dev Negative control: a FRESH unreconciled recapitalization MUST remain 100% reserved on top of existing
    ///      trader claims / open liability until reconciled, and a new fresh recap stacked onto an existing deferred
    ///      residual reserves only the fresh portion.
    function test_FreshRecapRemainsFullyReservedEvenWithExistingClaimsOrDeferredResidual() public {
        _wipePool();
        uint256 hwm = pool.seniorHighWaterMark();
        uint256 claim = 30_000e6;
        _setTotalTraderClaim(claim);

        // First recap settles HWM and leaves `claim` deferred.
        _recapitalize(claim + hwm);
        _reconcile();
        assertEq(pool.seniorPrincipal(), hwm);
        assertEq(pool.pendingRecapitalizationAssets(), claim);
        assertEq(pool.getFreeAssets(), hwm);

        // Owner injects a second FRESH recap of 10k before reconciling: all 10k fresh cash must stay reserved,
        // while Senior's already-restored HWM stays free.
        uint256 secondRecap = 10_000e6;
        _recapitalize(secondRecap);
        assertEq(pool.pendingRecapitalizationAssets(), claim + secondRecap);
        assertEq(pool.getFreeAssets(), hwm, "fresh recap must be fully reserved while restored Senior stays free");

        // Reconcile routes the 10k fresh recap to unassigned; freeAssets remains hwm with exact continuity.
        _reconcile();
        assertEq(pool.unassignedAssets(), secondRecap);
        assertEq(pool.pendingRecapitalizationAssets(), claim);
        assertEq(pool.getFreeAssets(), hwm, "free cash stays continuous across reconcile");
    }

    /// @dev Close preview (`CfdEnginePlanLib`) and close execution (`HousePool.getSettlementFreeAssets`) stay
    ///      conservatively aligned while a claim-deferred recapitalization residual exists.
    function test_CloseFeeTopUpParityWithClaimDeferredRecapResidual() public {
        address trader = address(0xBEEF1);
        _fundTrader(trader, 5000e6);
        uint256 size = 10_000e18;
        uint256 closePrice = 99_920_000; // yields 8e6 price gain that offsets execution fee

        _open(trader, CfdTypes.Side.LONG, size, 1000e6, 1e8);

        // Wipe and leave a claim-deferred recapitalization residual while the position is still open.
        _wipePool();
        uint256 claim = 30_000e6;
        _setTotalTraderClaim(claim);
        uint256 hwm = pool.seniorHighWaterMark();
        _recapitalize(claim + hwm);
        _reconcile();
        assertEq(pool.pendingRecapitalizationAssets(), claim);
        assertEq(pool.getSettlementFreeAssets(), 0, "settlement fee-top-up cash stays conservative with pending recap");

        ICfdEngineTypes.ClosePreview memory preview = engineLens.previewClose(trader, size, closePrice);
        assertTrue(preview.valid, "close must remain valid");
        assertEq(preview.realizedPnlAssets, int256(8e6), "setup creates 8e6 fee-offset gain");
        uint256 expectedDirectFee = preview.executionFeeAssets > 8e6 ? preview.executionFeeAssets - 8e6 : 0;
        uint256 expectedTraderPayout = 8e6 > preview.executionFeeAssets ? 8e6 - preview.executionFeeAssets : 0;
        uint256 treasuryBefore = clearinghouse.balanceAssets(engine.protocolTreasury());
        uint256 poolBefore = pool.totalAssets();
        _close(trader, CfdTypes.Side.LONG, size, closePrice);
        uint256 treasuryDelta = clearinghouse.balanceAssets(engine.protocolTreasury()) - treasuryBefore;
        assertEq(
            treasuryDelta,
            expectedDirectFee,
            "conservative settlement reserve forgoes pool-funded fee top-up consistently with preview"
        );
        assertEq(
            poolBefore - pool.totalAssets(),
            expectedTraderPayout,
            "pool pays only the net trader profit when fee top-up is conservatively forgone"
        );
        assertEq(
            pool.getFreeAssets(),
            hwm - expectedTraderPayout,
            "post-close LP withdrawal free cash exposes remaining restored Senior principal"
        );
        assertEq(
            pool.getSettlementFreeAssets(),
            0,
            "post-close settlement fee-top-up cash remains conservative while pending recap exists"
        );
    }

    struct FuzzReserveCase {
        uint256 cash;
        uint256 claim;
        uint256 posVpi;
        uint256 maxLiability;
        uint256 adverseMark;
        uint256 freshRecap;
        uint256 deferredRecap;
    }

    /// @dev Fuzzes non-overlapping reserve safety across claims, positive VPI, adverse mark, unassigned, fresh, and
    ///      deferred pending buckets.
    function testFuzz_DeferredResidualNeverDoubleReservesOrExposesProtectedCash(
        uint256 cash,
        uint256 claim,
        uint256 posVpi,
        uint256 maxLiability,
        uint256 adverseMark,
        uint256 freshRecap,
        uint256 deferredRecap
    ) public {
        uint256 boundedMaxLiability = bound(maxLiability, 0, 50_000e6);
        _assertFuzzReserveCase(
            FuzzReserveCase({
                cash: bound(cash, 0, 300_000e6),
                claim: bound(claim, 0, 50_000e6),
                posVpi: bound(posVpi, 0, 50_000e6),
                maxLiability: boundedMaxLiability,
                adverseMark: bound(adverseMark, 0, boundedMaxLiability),
                freshRecap: bound(freshRecap, 0, 50_000e6),
                deferredRecap: bound(deferredRecap, 0, 50_000e6)
            })
        );
    }

    function _assertFuzzReserveCase(
        FuzzReserveCase memory c
    ) private {
        // Establish a real deferred residual via wipe + recap + reconcile behind synthetic claim.
        _wipePool();
        uint256 hwm = pool.seniorHighWaterMark();
        if (c.deferredRecap > 0) {
            _setTotalTraderClaim(c.deferredRecap);
            _recapitalize(c.deferredRecap + hwm);
            _reconcile();
            assertEq(pool.pendingRecapitalizationAssets(), c.deferredRecap);
            assertEq(pool.unassignedAssets(), 0);
        }
        if (c.freshRecap > 0) {
            _recapitalize(c.freshRecap);
        }

        // Mock an arbitrary snapshot with independent liabilities and physical cash.
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory snap;
        snap.physicalAssets = c.cash;
        snap.netPhysicalAssets = c.cash;
        snap.maxLiabilityAssets = c.maxLiability;
        snap.traderClaimBalanceAssets = c.claim;
        snap.totalPositiveVpiAccruedAssets = c.posVpi;
        snap.terminalLpPriceDeltaAssets = -int256(c.adverseMark);
        vm.mockCall(
            address(pool.ENGINE_PROTOCOL_LENS()),
            abi.encodeWithSignature("getHousePoolInputSnapshot(uint256)", pool.markStalenessLimit()),
            abi.encode(snap)
        );

        uint256 baseReserved = c.maxLiability + c.claim + c.posVpi;
        uint256 overlap = c.claim + c.posVpi + c.adverseMark;
        uint256 nonOverlappingDeferred = c.deferredRecap > overlap ? c.deferredRecap - overlap : 0;
        uint256 expectedReserved = baseReserved + c.freshRecap + nonOverlappingDeferred;
        uint256 expectedFree = c.cash > expectedReserved ? c.cash - expectedReserved : 0;

        uint256 actualFree = pool.getFreeAssets();
        assertEq(actualFree, expectedFree, "free assets must reserve base + fresh + non-overlapping deferred only");

        // Safety: free cash can never exceed cash above baseReserved + freshRecap.
        uint256 maxSafeCash = c.cash > baseReserved + c.freshRecap ? c.cash - (baseReserved + c.freshRecap) : 0;
        assertLe(actualFree, maxSafeCash, "free assets must never spend base liabilities or fresh recap");
    }

}
