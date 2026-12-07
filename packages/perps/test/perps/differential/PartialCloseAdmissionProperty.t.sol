// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../BasePerpTest.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";

/// @notice Real-state admission classifications derived from explicit price equity, never preview.valid.
/// VPI is disabled; the mandatory 4-bps fee is included. Carry and real deferred claims have separate fixtures.
contract PartialCloseAdmissionPropertyTest is BasePerpTest {

    address private constant ACCOUNT = address(0xAD21);

    function _riskParams() internal pure override returns (CfdTypes.RiskParams memory params) {
        params = super._riskParams();
        params.baseCarryBps = 0;
    }

    /// @dev A 2-cent adverse move loses $2 per 100-token lot. Keep enough total pledge to absorb that entire
    /// loss and leave the remaining lots exactly at maintenance (reject), or one settlement token atom above (accept).
    function testFuzz_PartialCloseResidualMaintenanceAtomBoundary(
        bool isShort,
        bool aboveBoundary,
        uint256 lotSeed,
        uint256 closeSeed
    ) public {
        uint256 lots = bound(lotSeed, 40, 251);
        uint256 closedLots = bound(closeSeed, 1, lots - 1);
        uint256 entry = isShort ? 120_000_000 : 80_000_000;
        uint256 mark = isShort ? 118_000_000 : 82_000_000;
        uint256 residualRequirement = (lots - closedLots) * (isShort ? 1_180_000 : 820_000);
        uint256 totalPriceLoss = lots * 2e6;
        uint256 margin = totalPriceLoss + residualRequirement + lots * (isShort ? 168_000 : 112_000);
        if (aboveBoundary) {
            // Partial closes fund their execution fee strictly from released position margin, so headroom must cover
            // the 4 bps fee while leaving the residual exactly one atom above maintenance.
            margin += (closedLots * mark * 4) / 10_000 + 1;
        }
        CfdTypes.Side side = isShort ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG;
        _fundTrader(ACCOUNT, margin + 1000e6);
        _open(ACCOUNT, side, lots * CfdTypes.SIZE_QUANTUM, margin, entry);
        bytes32 beforeState = _state();
        uint256 depth = pool.totalAssets();
        if (!aboveBoundary) {
            _expectUnhealthy();
        }
        _close(ACCOUNT, side, closedLots * CfdTypes.SIZE_QUANTUM, mark, depth);
        if (!aboveBoundary) {
            assertEq(_state(), beforeState, "Rejected residual health preserves all account and pool state");
        } else {
            (uint256 size, uint256 pledge,,,,,) = engine.positions(ACCOUNT);
            assertEq(size, (lots - closedLots) * CfdTypes.SIZE_QUANTUM);
            assertEq(engine.positionEntryCostAssetAtoms(ACCOUNT), (lots - closedLots) * entry);
            assertEq(pledge, (lots - closedLots) * 2e6 + residualRequirement + 1);
            assertEq(pledge - (lots - closedLots) * 2e6, residualRequirement + 1);
            assertEq(engine.traderClaimBalanceAssets(ACCOUNT), 0);
            assertEq(engine.unsettledCarryAssets(ACCOUNT), 0);
        }
    }

    function test_RealClaimBacksOtherwiseUnhealthyPartialClose() public {
        _createClaim();
        // After the $3.20 fee, all supplied margin becomes reserve. With zero PnL pledge, a partial close cannot fund
        // its $1.60 execution fee from free settlement and rejects with PARTIAL_ACTION_CHARGE_UNCOLLECTIBLE.
        _open(ACCOUNT, CfdTypes.Side.LONG, 100 * CfdTypes.SIZE_QUANTUM, 11_200_000, 80_000_000);
        assertEq(clearinghouse.pnlPledgeAssets(ACCOUNT), 0);
        assertEq(engine.traderClaimBalanceAssets(ACCOUNT), 995_600_000);
        uint256 depth = pool.totalAssets();
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdEngineTypes.CfdEngine__TypedOrderFailure.selector,
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.UserInvalid,
                uint8(CfdEnginePlanTypes.CloseRevertCode.PARTIAL_ACTION_CHARGE_UNCOLLECTIBLE),
                true
            )
        );
        _close(ACCOUNT, CfdTypes.Side.LONG, 50 * CfdTypes.SIZE_QUANTUM, 80_000_000, depth);

        // Adding $3.20 of ordinary pledge lets the 50% partial close unlock $1.60 for its fee while leaving only
        // $1.60 of pledge (far below the $40 residual requirement), so the $995.60 claim still backs the remainder.
        vm.prank(ACCOUNT);
        engine.addMargin(ACCOUNT, 3_200_000);
        _close(ACCOUNT, CfdTypes.Side.LONG, 50 * CfdTypes.SIZE_QUANTUM, 80_000_000);
        (uint256 size, uint256 pledge,,,,,) = engine.positions(ACCOUNT);
        assertEq(size, 50 * CfdTypes.SIZE_QUANTUM);
        assertEq(pledge, 1_600_000);
        assertEq(engine.positionEntryCostAssetAtoms(ACCOUNT), 4000e6);
        assertEq(engine.traderClaimBalanceAssets(ACCOUNT), 995_600_000);
        assertGt(
            engine.traderClaimBalanceAssets(ACCOUNT),
            40e6,
            "Same-account claim exceeds the independently known residual requirement"
        );
    }

    function test_RealClaimCannotAdmitUnderwaterPartialRemainder() public {
        _createClaim();
        _open(ACCOUNT, CfdTypes.Side.LONG, 100 * CfdTypes.SIZE_QUANTUM, 11_200_000, 80_000_000);
        // A $0.15 adverse move loses $1500: the existing $995.60 claim cannot support even zero equity.
        bytes32 beforeState = _state();
        uint256 depth = pool.totalAssets();
        _expectUnhealthy();
        _close(ACCOUNT, CfdTypes.Side.LONG, 50 * CfdTypes.SIZE_QUANTUM, 95_000_000, depth);
        assertEq(_state(), beforeState, "Rejected close cannot consume the existing claim");
        assertEq(engine.traderClaimBalanceAssets(ACCOUNT), 995_600_000);
    }

    function test_FundedCarryStillAdmitsHealthyPartialClose() public {
        _enableCarry();
        _fundTrader(ACCOUNT, 1_003_200_000);
        _open(ACCOUNT, CfdTypes.Side.LONG, 100 * CfdTypes.SIZE_QUANTUM, 1_003_200_000, 80_000_000);
        assertEq(pool.totalAssets(), 1_002_000e6);
        vm.warp(block.timestamp + 1 days);
        // Golden vector: $8000 maximum profit at 5% annually owes $1.095890 over one day.
        // The one-day index is 136986301369863 regardless of pledge and pool depth.
        uint256 cashBefore = settlementToken.balanceOf(address(pool));
        _close(ACCOUNT, CfdTypes.Side.LONG, 50 * CfdTypes.SIZE_QUANTUM, 80_000_000);
        assertEq(clearinghouse.balanceAssets(ACCOUNT), 1000e6 - 1_095_890 - 1_600_000);
        assertEq(settlementToken.balanceOf(address(pool)), cashBefore + 1_095_890);
        assertEq(engine.carryIndex(), 136_986_301_369_863);
        assertEq(engine.unsettledCarryAssets(ACCOUNT), 0);
        (uint256 size, uint256 pledge,,,,,) = engine.positions(ACCOUNT);
        assertEq(size, 50 * CfdTypes.SIZE_QUANTUM);
        assertEq(pledge, 495_452_055, "Carry is collected once before proportional release, retaining the odd atom");
    }

    function test_UnfundedCarryRejectsPublicPartialCommitAndRollsBack() public {
        _checkUnfundedCarryCommit();
    }

    function _checkUnfundedCarryCommit() private {
        _enableCarry();
        _fundTrader(ACCOUNT, 131_200_001);
        _open(ACCOUNT, CfdTypes.Side.LONG, 100 * CfdTypes.SIZE_QUANTUM, 131_200_001, 80_000_000);
        assertEq(clearinghouse.pnlPledgeAssets(ACCOUNT), 120_000_001, "Open equity exceeds initial margin by one atom");
        assertEq(clearinghouse.liquidationReserveAssets(ACCOUNT), 8e6);
        // $8000 maximum profit at 5% annually over 100 years produces $40,000 carry. Only $120.000001
        // pledge is collectible; the separate $8 liquidation reserve stays protected, leaving $39,879.999999 arrears.
        vm.warp(block.timestamp + 100 * 365 days);
        vm.prank(address(router));
        engine.updateMarkPrice(80_000_000, uint64(block.timestamp));
        bytes32 beforeState = _state();
        uint64 nextId = router.nextCommitId();
        vm.expectRevert(
            abi.encodeWithSelector(ICfdEngineTypes.CfdEngine__PartialCloseCarryUnfunded.selector, 39_879_999_999)
        );
        vm.prank(ACCOUNT);
        router.commitOrder(CfdTypes.Side.LONG, 50 * CfdTypes.SIZE_QUANTUM, 0, 80_000_000, true);
        assertEq(_state(), beforeState, "Commit rejection rolls back assessed carry and bounty reservation");
        assertEq(router.nextCommitId(), nextId, "Rejected commitment does not allocate an order");
    }

    function _createClaim() private {
        _fundTrader(ACCOUNT, 20_000e6);
        _open(ACCOUNT, CfdTypes.Side.LONG, 100 * CfdTypes.SIZE_QUANTUM, 1000e6, 120_000_000);
        uint256 drainedCash = settlementToken.balanceOf(address(pool));
        // Explicit external liquidity shock; the claim itself is created only by ordinary close execution.
        vm.prank(address(pool));
        settlementToken.transfer(address(0xDEAD), drainedCash);
        _close(ACCOUNT, CfdTypes.Side.LONG, 100 * CfdTypes.SIZE_QUANTUM, 110_000_000);
        assertEq(engine.traderClaimBalanceAssets(ACCOUNT), 995_600_000);
        settlementToken.mint(address(pool), drainedCash);
        if (engine.degradedMode()) {
            engine.clearDegradedMode();
        }
    }

    function _enableCarry() private {
        CfdTypes.RiskParams memory params = _riskParams();
        params.baseCarryBps = 500;
        _setRiskParams(params);
    }

    function _expectUnhealthy() private {
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdEngineTypes.CfdEngine__TypedOrderFailure.selector,
                CfdEnginePlanTypes.ExecutionFailurePolicyCategory.UserInvalid,
                uint8(CfdEnginePlanTypes.CloseRevertCode.PARTIAL_CLOSE_UNHEALTHY),
                true
            )
        );
    }

    function _carryState() private view returns (bytes32) {
        (uint256 maxProfitAssets, uint256 lastIndex, uint64 lastTimestamp) = engine.positionCarryState(ACCOUNT);
        return
            keccak256(
                abi.encode(maxProfitAssets, lastIndex, lastTimestamp, engine.carryIndex(), engine.carryTimestamp())
            );
    }

    function _state() private view returns (bytes32) {
        (bool ok, bytes memory position) =
            address(engine).staticcall(abi.encodeWithSignature("positions(address)", ACCOUNT));
        assertTrue(ok);
        return keccak256(
            abi.encode(
                position,
                _carryState(),
                engine.positionEntryCostAssetAtoms(ACCOUNT),
                engineProtocolLens.getProtocolAccountingSnapshot(),
                _custodyState(),
                engine.traderClaimBalanceAssets(ACCOUNT),
                engine.unsettledCarryAssets(ACCOUNT),
                terminalNavBook.curveHashOf(ACCOUNT)
            )
        );
    }

    function _custodyState() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                clearinghouse.balanceAssets(ACCOUNT),
                clearinghouse.lockedMarginAssets(ACCOUNT),
                clearinghouse.liquidationReserveAssets(ACCOUNT),
                clearinghouse.vpiRebateReserveAssets(ACCOUNT),
                settlementToken.balanceOf(address(pool)),
                settlementToken.balanceOf(address(clearinghouse)),
                clearinghouse.balanceAssets(PROTOCOL_TREASURY_ACCOUNT)
            )
        );
    }

}
