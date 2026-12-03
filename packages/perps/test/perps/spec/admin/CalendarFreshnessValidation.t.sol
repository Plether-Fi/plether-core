// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../../BasePerpTest.sol";
import {CfdEngineAdmin} from "@plether/perps/CfdEngineAdmin.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEngineAdminHost} from "@plether/perps/interfaces/ICfdEngineAdminHost.sol";

/// @notice Verifies decoupled frozen-window (<= 4 days) and `fadMaxStaleness` (>= 5 days) bounds in `CfdEngineAdmin`.
contract CalendarFreshnessValidationTest is BasePerpTest {

    // Summer DST week (2024-10-14 Mon .. 2024-10-21 Mon): 17:00 EDT == 21:00 UTC.
    uint256 internal constant DST_MON_1 = 1_728_864_000;
    uint256 internal constant DST_TUE_1 = DST_MON_1 + 1 days;
    uint256 internal constant DST_WED_1 = DST_MON_1 + 2 days;
    uint256 internal constant DST_FRI_1 = DST_MON_1 + 4 days;
    uint256 internal constant DST_FRI_CLOSE = DST_FRI_1 + 21 hours;
    uint256 internal constant DST_SUN_REOPEN = DST_FRI_1 + 2 days + 21 hours;
    uint256 internal constant DST_MON_2 = DST_MON_1 + 7 days;

    // Winter EST week (2026-01-12 Mon .. 2026-01-19 Mon): 17:00 EST == 22:00 UTC.
    uint256 internal constant EST_FRI_1 = 1_768_521_600;
    uint256 internal constant EST_FRI_CLOSE = EST_FRI_1 + 22 hours;
    uint256 internal constant EST_SUN_REOPEN = EST_FRI_1 + 2 days + 22 hours;
    uint256 internal constant EST_MON_2 = EST_FRI_1 + 3 days;

    function test_FreshnessFloor_EnforcesFiveDayMinimum() public {
        assertEq(engine.fadMaxStaleness(), 5 days);

        ICfdEngineAdminHost.EngineFreshnessConfig memory cfg = _engineFreshnessConfig();
        cfg.fadMaxStaleness = 5 days - 1;
        vm.expectRevert(
            abi.encodeWithSelector(CfdEngineAdmin.CfdEngineAdmin__FrozenStalenessTooShort.selector, 5 days - 1, 5 days)
        );
        engineAdmin.proposeFreshnessConfig(cfg);

        cfg.fadMaxStaleness = 5 days;
        _setFreshnessConfig(cfg);
        assertEq(engine.fadMaxStaleness(), 5 days);
    }

    function test_ScheduledClosures_AllowsFourDayGoodFridayThroughEasterMondayAndRejectsExcess() public {
        // Two separate closures bridged by a recurring weekend: Good Friday [Fri 00:00, Fri 21:00) +
        // Easter Monday [Sun 21:00, Tue 00:00) == 96h == MAX_FROZEN_WINDOW (4 days) -> allowed.
        ICfdEngineAdminHost.EngineCalendarConfig memory cfg = _engineCalendarConfig();
        cfg.marketClosures = new ICfdEngineAdminHost.MarketClosure[](2);
        cfg.marketClosures[0] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_FRI_1), endTime: uint64(DST_FRI_CLOSE)});
        cfg.marketClosures[1] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_SUN_REOPEN), endTime: uint64(DST_MON_2 + 1 days)});
        _setCalendarConfig(cfg);
        assertEq(engine.marketClosureCount(), 2);

        // Extending Easter Monday by 1 second exceeds 4 days -> rejected.
        cfg.marketClosures[1].endTime = uint64(DST_MON_2 + 1 days + 1);
        vm.expectRevert(
            abi.encodeWithSelector(CfdEngineAdmin.CfdEngineAdmin__FrozenWindowTooLong.selector, 4 days + 1, 4 days)
        );
        engineAdmin.proposeCalendarConfig(cfg);

        // Winter EST Good Friday + Easter Monday: [Fri 00:00, Fri 22:00) + [Sun 22:00, Tue 00:00) == 4 days -> allowed.
        cfg.marketClosures[0] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(EST_FRI_1), endTime: uint64(EST_FRI_CLOSE)});
        cfg.marketClosures[1] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(EST_SUN_REOPEN), endTime: uint64(EST_MON_2 + 1 days)});
        _setCalendarConfig(cfg);

        // Single weekend-adjacent closure exceeding 4 days: [Sun 21:00, Wed 00:00) -> Fri 21:00..Wed 00:00 == 99h -> rejected.
        cfg.marketClosures = new ICfdEngineAdminHost.MarketClosure[](1);
        cfg.marketClosures[0] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_SUN_REOPEN), endTime: uint64(DST_MON_2 + 2 days)});
        vm.expectRevert(
            abi.encodeWithSelector(CfdEngineAdmin.CfdEngineAdmin__FrozenWindowTooLong.selector, 99 hours, 4 days)
        );
        engineAdmin.proposeCalendarConfig(cfg);
    }

    function test_TouchingWeekdayClosures_RejectsCombinedRunOverFourDays() public {
        ICfdEngineAdminHost.EngineCalendarConfig memory cfg = _engineCalendarConfig();
        cfg.marketClosures = new ICfdEngineAdminHost.MarketClosure[](2);
        // [Tue 00:00, Thu 00:00) + [Thu 00:00, Fri 22:00) touches Friday weekend -> Tue 00:00..Sun 22:00 == 142h -> rejected.
        cfg.marketClosures[0] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_TUE_1), endTime: uint64(DST_TUE_1 + 2 days)});
        cfg.marketClosures[1] = ICfdEngineAdminHost.MarketClosure({
            startTime: uint64(DST_TUE_1 + 2 days), endTime: uint64(DST_FRI_1 + 22 hours)
        });
        vm.expectRevert(
            abi.encodeWithSelector(CfdEngineAdmin.CfdEngineAdmin__FrozenWindowTooLong.selector, 142 hours, 4 days)
        );
        engineAdmin.proposeCalendarConfig(cfg);

        // Standalone 4-day closure [Mon 00:00, Fri 00:00) == 4 days -> allowed.
        cfg.marketClosures = new ICfdEngineAdminHost.MarketClosure[](1);
        cfg.marketClosures[0] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_MON_1), endTime: uint64(DST_FRI_1)});
        _setCalendarConfig(cfg);

        // Two touching closures totaling 4 days + 1 second -> rejected.
        cfg.marketClosures = new ICfdEngineAdminHost.MarketClosure[](2);
        cfg.marketClosures[0] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_MON_1), endTime: uint64(DST_WED_1)});
        cfg.marketClosures[1] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_WED_1), endTime: uint64(DST_FRI_1 + 1)});
        vm.expectRevert(
            abi.encodeWithSelector(CfdEngineAdmin.CfdEngineAdmin__FrozenWindowTooLong.selector, 4 days + 1, 4 days)
        );
        engineAdmin.proposeCalendarConfig(cfg);
    }

    function test_FourDayHolidayClosure_KeepsFrozenExitsAndLpSettlementLiveWithDefaultStaleness() public {
        address trader = address(0x5E1F);
        address lp = address(0x1B0B);

        // Monday 2024-10-07 12:00 UTC (live): seed LP and schedule Good Friday + Easter Monday under default 5d staleness.
        vm.warp(DST_WED_1 + 12 hours - 9 days);
        router.updateMarkPrice(_mockPythUpdateData());
        _fundJunior(lp, 100_000e6);
        uint256 redeemShares = juniorVault.balanceOf(lp) / 2;

        ICfdEngineAdminHost.EngineCalendarConfig memory cfg = _engineCalendarConfig();
        cfg.marketClosures = new ICfdEngineAdminHost.MarketClosure[](2);
        cfg.marketClosures[0] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_FRI_1), endTime: uint64(DST_FRI_CLOSE)});
        cfg.marketClosures[1] =
            ICfdEngineAdminHost.MarketClosure({startTime: uint64(DST_SUN_REOPEN), endTime: uint64(DST_MON_2 + 1 days)});
        _setCalendarConfig(cfg);

        vm.warp(DST_WED_1 + 12 hours);
        router.updateMarkPrice(_mockPythUpdateData());
        _fundTrader(trader, 10_000e6);
        vm.prank(trader);
        uint64 openId = router.commitOrder(CfdTypes.Side.LONG, 100_000e18, 5000e6, 0, false);
        router.executeOrder(openId, _mockPythUpdateData());

        // Queue a Junior LP redemption before Good Friday.
        vm.warp(DST_FRI_1 - 2 hours);
        vm.prank(lp);
        uint256 redeemId = juniorVault.requestRedeem(redeemShares, lp, lp);

        // Final live mark 10 minutes before Good Friday begins.
        vm.warp(DST_FRI_1 - 10 minutes);
        router.updateMarkPrice(_mockPythUpdateData());

        // Continuous 96h freeze: verify final second (Monday 23:59:59 UTC) is still frozen AND still fresh!
        vm.warp(DST_MON_2 + 1 days - 1);
        assertTrue(engine.isOracleFrozen());

        vm.prank(trader);
        clearinghouse.withdraw(trader, 1e6);

        pool.settleLpEpoch(0, 0);
        assertEq(juniorVault.claimableRedeemRequest(redeemId, lp), redeemShares);

        vm.prank(trader);
        uint64 closeId = router.commitOrder(CfdTypes.Side.LONG, 50_000e18, 0, 0, true);
        bytes[] memory frozenData = new bytes[](1);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(closeId, frozenData);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed));
    }

}
