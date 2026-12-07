// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {SourceBoundBountyFixture} from "../../shared/SourceBoundBountyFixture.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEngineAdminHost} from "@plether/perps/interfaces/ICfdEngineAdminHost.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";

contract OrderRouterAdmissionRegressionTest is SourceBoundBountyFixture {

    function test_PublicOpenRequiresALiveExecutionMode() public {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        for (uint8 modes = 2; modes <= 6; modes += 2) {
            request.bounds.allowedExecutionModes = modes;
            _rejectImpossible(request);
        }
        request.bounds.allowedExecutionModes = 1;
        vm.prank(BOUNTY_TRADER);
        uint64 id = router.commitOrder(request);
        _bountyExecute(id, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
    }

    function test_PendingIncreaseMustBeFeasibleAsFreshAfterItsPredecessorExpires() public {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        // Use a stale reference mark so the undersized follower can queue behind its predecessor.
        vm.warp(vm.getBlockTimestamp() + pletherOracle.getOrderExecutionPolicy(false).maxStaleness + 1);
        OrderV3Types.OrderRequest memory predecessor = _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6);
        vm.prank(BOUNTY_TRADER);
        uint64 predecessorId = router.commitOrder(predecessor);
        // Advance one second so the follower remains unexpired when its predecessor expires.
        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 size = CfdTypes.SIZE_QUANTUM;
        uint64 increase = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.SHORT, false, size, 1000e6);
        vm.warp(router.lifecycleBook().orderTiming(predecessorId).executionDeadline + 1);

        // Once the predecessor expires, the undersized follower cannot open fresh and supplies no queued exposure.
        uint64 opposingId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        assertEq(opposingId, increase + 1);
        assertEq(uint8(router.lifecycleBook().lifecycleStatus(increase)), uint8(OrderV3Types.LifecycleStatus.Pending));
    }

    function test_FeasiblePendingOpenStillSuppliesExposureAfterItsPredecessorExpires() public {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        OrderV3Types.OrderRequest memory predecessor = _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6);
        vm.prank(BOUNTY_TRADER);
        uint64 predecessorId = router.commitOrder(predecessor);
        vm.warp(vm.getBlockTimestamp() + 1);
        _mark(BOUNTY_PRICE);
        uint64 followerId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6);
        vm.warp(router.lifecycleBook().orderTiming(predecessorId).executionDeadline + 1);
        _mark(BOUNTY_PRICE);

        // The surviving feasible SHORT open still supplies queued SHORT exposure and blocks an opposing LONG open.
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
        assertEq(router.pendingOrderCounts(BOUNTY_TRADER), 2);
        assertEq(router.accountHeadOrderId(BOUNTY_TRADER), followerId - 1);
    }

    function test_RecordedCarryLeavesInsufficientCloseActionChargeHeadroom() public {
        (OrderV3Types.OrderRequest memory request, uint256 carry, uint256 fee) = _closeWithCarry();
        request.bounds.maxActionChargeAssets = carry + fee - 1;
        vm.prank(BOUNTY_TRADER);
        uint64 closeId = router.commitOrder(request);
        assertEq(router.lifecycleBook().pendingIntent(closeId).commitment.carryCollectedAssets, carry);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
        assertEq(router.accountHeadOrderId(BOUNTY_TRADER), closeId);
    }

    function test_RecordedCarryWithSufficientCloseHeadroomStillRejectsQueuedFlipUntilCloseExecutes() public {
        (OrderV3Types.OrderRequest memory request, uint256 carry, uint256 fee) = _closeWithCarry();
        // Leave headroom for the small carry accrued while obtaining a later execution publication.
        request.bounds.maxActionChargeAssets = carry + fee + 1e6;
        vm.prank(BOUNTY_TRADER);
        uint64 closeId = router.commitOrder(request);
        assertEq(router.lifecycleBook().pendingIntent(closeId).commitment.carryCollectedAssets, carry);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
        _bountyExecute(closeId, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        uint64 openId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        _bountyExecute(openId, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        (uint256 size,,,, CfdTypes.Side side,,) = engine.positions(BOUNTY_TRADER);
        assertEq(size, BOUNTY_SIZE);
        assertEq(uint8(side), uint8(CfdTypes.Side.LONG));
    }

    function test_ExpiredFullCloseCannotAdmitOpposingOpen() public {
        _position(CfdTypes.Side.SHORT);
        uint64 closeId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.SHORT, true, BOUNTY_SIZE, 0);
        vm.warp(router.lifecycleBook().orderTiming(closeId).executionDeadline + 1);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
        assertEq(router.pendingCloseSize(BOUNTY_TRADER), BOUNTY_SIZE);
        _bountyExpire(closeId, BOUNTY_KEEPER);
        assertEq(router.pendingCloseSize(BOUNTY_TRADER), 0);
    }

    function test_ConfigInvalidFullCloseCannotAdmitOpposingOpen() public {
        _position(CfdTypes.Side.LONG);
        engineAdmin.proposeCalendarConfig(_engineCalendarConfig());
        uint256 activation = engineAdmin.calendarConfigActivationTime();
        vm.warp(activation - 1);
        _mark(BOUNTY_PRICE);
        uint64 closeId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);
        vm.warp(activation);
        engineAdmin.finalizeCalendarConfig();
        _mark(BOUNTY_PRICE);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
        assertEq(router.accountHeadOrderId(BOUNTY_TRADER), closeId);
    }

    function test_ExpiredOpenDoesNotBlockOpposingOpenOrReleaseItsLocks() public {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        uint64 oldId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        vm.warp(router.lifecycleBook().orderTiming(oldId).executionDeadline + 1);
        _mark(BOUNTY_PRICE);
        uint256 oldBounty = _bountyReservation(oldId).amountAssets;
        uint256 lockedBefore = clearinghouse.getLockedMarginBuckets(BOUNTY_TRADER).totalLockedMarginAssets;
        uint64 id = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6);
        assertEq(_bountyReservation(oldId).amountAssets, oldBounty);
        assertEq(
            clearinghouse.getLockedMarginBuckets(BOUNTY_TRADER).totalLockedMarginAssets,
            lockedBefore + 1000e6 + _bountyReservation(id).amountAssets
        );
        assertEq(router.pendingOrderCounts(BOUNTY_TRADER), 2);
        _bountyExpire(oldId, BOUNTY_KEEPER);
        _bountyExecute(id, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
    }

    function test_ImpossibleCloseNotionalRejectedBeforeItCanSupportAFlip() public {
        _position(CfdTypes.Side.LONG);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);
        request.bounds.maxExecutionNotionalAssets = 0;
        _rejectImpossible(request);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
    }

    function test_ImpossibleShortCloseTargetRejectedBeforeItCanSupportAFlip() public {
        _position(CfdTypes.Side.SHORT);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.SHORT, true, BOUNTY_SIZE, 0);
        request.targetPrice = CAP_PRICE + 1;
        _rejectImpossible(request);
    }

    function test_ImpossiblePartialCloseCannotSupportAnOpposingOpen() public {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        _open(BOUNTY_TRADER, CfdTypes.Side.LONG, 3 * BOUNTY_SIZE, 1000e6, BOUNTY_PRICE);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);
        // Closing 1x leaves 2x, which exceeds maxPostPositionSize = 1x, so this partial close must fail at execution.
        request.bounds.maxPostPositionSize = BOUNTY_SIZE;
        vm.prank(BOUNTY_TRADER);
        uint64 first = router.commitOrder(request);
        uint64 second = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, 2 * BOUNTY_SIZE, 0);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
        _bountyExecute(first, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Failed);
        _bountyExecute(second, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        (uint256 size,,,,,,) = engine.positions(BOUNTY_TRADER);
        assertEq(size, BOUNTY_SIZE, "the impossible predecessor cannot erase this residual exposure");
    }

    function test_ImpossibleCloseFeeAndActionBoundsCannotSupportAFlip() public {
        _position(CfdTypes.Side.SHORT);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.SHORT, true, BOUNTY_SIZE, 0);
        request.targetPrice = BOUNTY_PRICE;
        request.bounds.maxExplicitFeesAssets = 0;
        _rejectImpossible(request);
        request.bounds.maxExplicitFeesAssets = type(uint256).max;
        request.bounds.maxActionChargeAssets = 0;
        _rejectImpossible(request);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
    }

    function test_IncreaseMustRespectCumulativePositionSizeBound() public {
        _position(CfdTypes.Side.LONG);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        request.bounds.maxPostPositionSize = BOUNTY_SIZE;
        _rejectImpossible(request);
        request.bounds.maxPostPositionSize = 2 * BOUNTY_SIZE;
        vm.prank(BOUNTY_TRADER);
        uint64 id = router.commitOrder(request);
        _bountyExecute(id, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        (uint256 size,,,,,,) = engine.positions(BOUNTY_TRADER);
        assertEq(size, 2 * BOUNTY_SIZE);
    }

    function test_NotionalAndFeeCeilingsCannotHideImpossibleReplacementMinimum() public {
        _position(CfdTypes.Side.SHORT);
        _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.SHORT, true, BOUNTY_SIZE, 0);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6);
        request.bounds.maxExecutionNotionalAssets = 999e6;
        _rejectOpen(request, CfdEnginePlanTypes.OpenRevertCode.POSITION_TOO_SMALL);
        request.bounds.maxExecutionNotionalAssets = type(uint256).max;
        // The smallest planner-valid $1000 position costs $0.40 at four bps.
        request.bounds.maxExplicitFeesAssets = 400_000 - 1;
        _rejectOpen(request, CfdEnginePlanTypes.OpenRevertCode.POSITION_TOO_SMALL);
    }

    function test_UnavoidableFeesCannotConsumeTheReplacementReserve() public {
        _position(CfdTypes.Side.SHORT);
        _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.SHORT, true, BOUNTY_SIZE, 0);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1e6),
            CfdEnginePlanTypes.OpenRevertCode.LIQUIDATION_RESERVE_UNFUNDED
        );
    }

    function test_ImpossibleOpenTargetAndPostSizeRejected() public {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        request.targetPrice = CAP_PRICE + 1;
        _rejectImpossible(request);
        request.targetPrice = 1;
        request.bounds.maxPostPositionSize = BOUNTY_SIZE - 1;
        _rejectImpossible(request);
    }

    function test_AboveCapUpperTargetsRemainExecutable() public {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6);
        request.targetPrice = type(uint256).max;
        vm.prank(BOUNTY_TRADER);
        uint64 id = router.commitOrder(request);
        _bountyExecute(id, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.SHORT, true, BOUNTY_SIZE, 0);
        // LONG CLOSE also has an upper target; a value above CAP must not be treated as impossible.
        _fundTrader(BOUNTY_OTHER, 5000e6);
        _open(BOUNTY_OTHER, CfdTypes.Side.LONG, BOUNTY_SIZE, 1000e6, BOUNTY_PRICE);
        request = _bountyRequest(CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);
        request.targetPrice = type(uint256).max;
        vm.prank(BOUNTY_OTHER);
        router.commitOrder(request);
    }

    function test_ValidCloseDoesNotHideTooSmallReplacementEvenWithStaleMark() public {
        _position(CfdTypes.Side.LONG);
        vm.warp(block.timestamp + pletherOracle.orderExecutionStalenessLimit() + 1);
        _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);
        OrderV3Types.OrderRequest memory request =
            _bountyRequest(CfdTypes.Side.LONG, false, CfdTypes.SIZE_QUANTUM, 1000e6);
        _rejectOpen(request, CfdEnginePlanTypes.OpenRevertCode.POSITION_TOO_SMALL);
    }

    function test_ValidCloseDoesNotHideUnfundedReplacement() public {
        _position(CfdTypes.Side.LONG);
        _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 0),
            CfdEnginePlanTypes.OpenRevertCode.LIQUIDATION_RESERVE_UNFUNDED
        );
    }

    function test_ValidCloseDoesNotHideTerminalBookSizeLimit() public {
        _position(CfdTypes.Side.LONG);
        _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);
        uint256 size = (uint256(int256(type(int112).max)) + 1) * CfdTypes.SIZE_QUANTUM;
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.LONG, false, size, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.NUMERIC_DOMAIN_EXCEEDED
        );
    }

    function test_QueuedOpposingFlipsRejectedInBothDirectionsWithFreshAndStaleMarks() public {
        for (uint256 direction; direction < 2; ++direction) {
            for (uint256 stale; stale < 2; ++stale) {
                uint256 saved = vm.snapshotState();
                CfdTypes.Side side = CfdTypes.Side(direction);
                _position(side);
                if (stale != 0) {
                    vm.warp(block.timestamp + pletherOracle.orderExecutionStalenessLimit() + 1);
                }
                uint64 closeId = _bountyCommit(BOUNTY_TRADER, side, true, BOUNTY_SIZE, 0);
                _rejectOpen(
                    _bountyRequest(_opposite(side), false, BOUNTY_SIZE, 1000e6),
                    CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
                );
                _bountyExecute(closeId, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
                uint64 openId = _bountyCommit(BOUNTY_TRADER, _opposite(side), false, BOUNTY_SIZE, 1000e6);
                _bountyExecute(openId, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
                (uint256 size,,,, CfdTypes.Side liveSide,,) = engine.positions(BOUNTY_TRADER);
                assertEq(size, BOUNTY_SIZE);
                assertEq(uint8(liveSide), uint8(_opposite(side)));
                assertEq(router.pendingOrderCounts(BOUNTY_TRADER), 0);
                assertTrue(vm.revertToStateAndDelete(saved));
            }
        }
    }

    function test_StackedPartialClosesPermitSameSideReplacementAndRejectOpposingFlip() public {
        _position(CfdTypes.Side.LONG);
        uint64 first = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, BOUNTY_SIZE / 2, 0);
        uint64 second = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, BOUNTY_SIZE / 2, 0);
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.SHORT, false, BOUNTY_SIZE, 1000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );
        uint64 opening = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        _bountyExecute(first, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        _bountyExecute(second, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        _bountyExecute(opening, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        assertEq(router.pendingCloseSize(BOUNTY_TRADER), 0);
    }

    function test_DeadlineEqualityStillCountsTheClose() public {
        _position(CfdTypes.Side.LONG);
        uint64 closeId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);
        bytes[] memory data = _mockPythUpdateData(BOUNTY_PRICE);
        vm.warp(router.lifecycleBook().orderTiming(closeId).executionDeadline);
        uint64 id = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        // Retain the first authored historical tick and execute at equality rather than after expiry.
        vm.roll(block.number + 1);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(closeId, data);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed));
        _bountyExecute(id, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
    }

    function test_ExactReplaySurvivesExpiryAndConfigurationChange() public {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, 1000e6);
        vm.prank(BOUNTY_TRADER);
        uint64 id = router.commitOrder(request);
        engineAdmin.proposeCalendarConfig(_engineCalendarConfig());
        vm.warp(engineAdmin.calendarConfigActivationTime());
        engineAdmin.finalizeCalendarConfig();
        bytes32 beforeState = _state(request.clientOrderId);
        vm.prank(BOUNTY_TRADER);
        assertEq(router.commitOrder(request), id);
        assertEq(_state(request.clientOrderId), beforeState);
    }

    function test_OwnBountyCannotInvalidateFreshOpenAtUnchangedPrice() public {
        (uint256 fundedMargin, uint256 underfundedMargin) = _bountyBoundary();
        OrderV3Types.OrderRequest memory underfunded =
            _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, underfundedMargin);
        underfunded.targetPrice = CAP_PRICE;
        assertEq(
            engineLens.previewOpenRevertCode(
                BOUNTY_TRADER, underfunded.side, BOUNTY_SIZE, underfundedMargin, CAP_PRICE
            ),
            uint8(CfdEnginePlanTypes.OpenRevertCode.INSUFFICIENT_INITIAL_MARGIN),
            "unreserved bounty cash cannot fund VPI reserve"
        );
        _rejectOpen(underfunded, CfdEnginePlanTypes.OpenRevertCode.INSUFFICIENT_INITIAL_MARGIN);
        // A properly funded control must pass preview, survive its own bounty lock, and execute at the same price.
        OrderV3Types.OrderRequest memory request = _bountyRequest(CfdTypes.Side.LONG, false, BOUNTY_SIZE, fundedMargin);
        request.targetPrice = CAP_PRICE;
        assertEq(
            engineLens.previewOpenRevertCode(BOUNTY_TRADER, request.side, BOUNTY_SIZE, fundedMargin, CAP_PRICE),
            uint8(CfdEnginePlanTypes.OpenRevertCode.OK),
            "funded preview passes"
        );
        vm.prank(BOUNTY_TRADER);
        uint64 id = router.commitOrder(request);
        _bountyExecute(id, CAP_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
    }

    function test_QueuedFlipRejectedBeforeCloseAndPostClosePositiveVpiValidated() public {
        CfdTypes.RiskParams memory params = _riskParams();
        params.vpiFactor = 0.05e18;
        _setRiskParams(params);
        _mark(BOUNTY_PRICE);

        // Build existing SHORT skew so the post-close SHORT open incurs a material positive VPI charge.
        _fundTrader(BOUNTY_OTHER, 100_000e6);
        _open(BOUNTY_OTHER, CfdTypes.Side.SHORT, 200_000e18, 50_000e6, BOUNTY_PRICE);
        _fundTrader(BOUNTY_TRADER, 50_000e6);
        _open(BOUNTY_TRADER, CfdTypes.Side.LONG, BOUNTY_SIZE, 2000e6, BOUNTY_PRICE);
        _mark(BOUNTY_PRICE);

        uint64 closeId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.LONG, true, BOUNTY_SIZE, 0);

        uint256 flipSize = 100_000e18;
        uint256 notional = (flipSize / CfdTypes.SIZE_QUANTUM) * BOUNTY_PRICE;
        uint256 fee = (notional * engine.executionFeeBps()) / 10_000;
        uint256 reserve = (notional * params.bountyBps) / 10_000;
        if (reserve < params.minBountyAssets) {
            reserve = params.minBountyAssets;
        }
        uint256 imr = (notional * params.initMarginBps) / 10_000;
        uint256 zeroVpiMargin = imr + reserve + fee + 1;

        // Opposing open cannot queue behind a pending close even when funded for positive VPI.
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.SHORT, false, flipSize, zeroVpiMargin + 5000e6),
            CfdEnginePlanTypes.OpenRevertCode.MUST_CLOSE_OPPOSING
        );

        _bountyExecute(closeId, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);

        // Once flat, margin covering IMR + reserve + fee (+1) without positive VPI is rejected at commit.
        _rejectOpen(
            _bountyRequest(CfdTypes.Side.SHORT, false, flipSize, zeroVpiMargin),
            CfdEnginePlanTypes.OpenRevertCode.INSUFFICIENT_INITIAL_MARGIN
        );

        // Funding the positive VPI charge allows both commit and execution.
        uint64 flipId = _bountyCommit(BOUNTY_TRADER, CfdTypes.Side.SHORT, false, flipSize, zeroVpiMargin + 5000e6);
        _bountyExecute(flipId, BOUNTY_PRICE, BOUNTY_KEEPER, OrderV3Types.LifecycleStatus.Executed);
        (uint256 liveSize,,,, CfdTypes.Side liveSide,,) = engine.positions(BOUNTY_TRADER);
        assertEq(liveSize, flipSize);
        assertEq(uint8(liveSide), uint8(CfdTypes.Side.SHORT));
    }

    function _bountyBoundary() private returns (uint256 fundedMargin, uint256 underfundedMargin) {
        CfdTypes.RiskParams memory params = _riskParams();
        params.vpiFactor = 0.05e18;
        _setRiskParams(params);
        _mark(CAP_PRICE);
        _fundTrader(BOUNTY_OTHER, 100_000e6);
        _open(BOUNTY_OTHER, CfdTypes.Side.SHORT, 100_000e18, 50_000e6, CAP_PRICE);
        _mark(CAP_PRICE);
        _fundTrader(BOUNTY_TRADER, 1000e6);
        ICfdEngineTypes.OpenPreview memory quote =
            engineLens.previewOpen(BOUNTY_TRADER, CfdTypes.Side.LONG, BOUNTY_SIZE, 1000e6, CAP_PRICE);
        assertLt(quote.vpiAssets, -int256(quote.executionFeeAssets));
        uint256 notional = (BOUNTY_SIZE / CfdTypes.SIZE_QUANTUM) * CAP_PRICE;
        uint256 reserve = notional * params.bountyBps / 10_000;
        if (reserve < params.minBountyAssets) {
            reserve = params.minBountyAssets;
        }
        uint256 bounty = notional * router.openOrderExecutionBountyBps() / 10_000;
        if (bounty < router.minOpenOrderExecutionBountyAssets()) {
            bounty = router.minOpenOrderExecutionBountyAssets();
        }
        if (bounty > router.maxOpenOrderExecutionBountyAssets()) {
            bounty = router.maxOpenOrderExecutionBountyAssets();
        }
        fundedMargin = quote.initialMarginRequirementAssets + reserve + quote.executionFeeAssets + 1;
        underfundedMargin = fundedMargin - bounty;
        uint256 free = clearinghouse.getAccountAssetBuckets(BOUNTY_TRADER).freeSettlementAssets;
        vm.prank(BOUNTY_TRADER);
        clearinghouse.withdraw(BOUNTY_TRADER, free - fundedMargin - bounty);
    }

    function _closeWithCarry() private returns (OrderV3Types.OrderRequest memory request, uint256 carry, uint256 fee) {
        CfdTypes.RiskParams memory params = _riskParams();
        params.baseCarryBps = 500;
        _setRiskParams(params);
        _position(CfdTypes.Side.SHORT);
        vm.warp(block.timestamp + 1 days);
        _mark(BOUNTY_PRICE);
        carry = _expectedIndexedCarryAssets(BOUNTY_TRADER);
        assertGt(carry, 0, "the close must record real collected carry");
        fee = (BOUNTY_SIZE / CfdTypes.SIZE_QUANTUM) * BOUNTY_PRICE * engine.executionFeeBps() / 10_000;
        request = _bountyRequest(CfdTypes.Side.SHORT, true, BOUNTY_SIZE, 0);
        request.targetPrice = BOUNTY_PRICE;
    }

    function _position(
        CfdTypes.Side side
    ) private {
        _fundTrader(BOUNTY_TRADER, 5000e6);
        _open(BOUNTY_TRADER, side, BOUNTY_SIZE, 1000e6, BOUNTY_PRICE);
    }

    function _mark(
        uint256 price
    ) private {
        vm.prank(address(router));
        engine.updateMarkPrice(price, uint64(block.timestamp));
    }

    function _opposite(
        CfdTypes.Side side
    ) private pure returns (CfdTypes.Side) {
        return side == CfdTypes.Side.LONG ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG;
    }

    function _rejectOpen(
        OrderV3Types.OrderRequest memory request,
        CfdEnginePlanTypes.OpenRevertCode code
    ) private {
        _reject(
            request,
            abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__PredictableOpenInvalid.selector, uint8(code))
        );
    }

    function _rejectImpossible(
        OrderV3Types.OrderRequest memory request
    ) private {
        _reject(request, abi.encodeWithSelector(IOrderRouterErrors.OrderRouter__ImpossibleExecutionRequest.selector));
    }

    function _reject(
        OrderV3Types.OrderRequest memory request,
        bytes memory reason
    ) private {
        bytes32 beforeState = _state(request.clientOrderId);
        vm.expectRevert(reason);
        vm.prank(BOUNTY_TRADER);
        router.commitOrder(request);
        assertEq(_state(request.clientOrderId), beforeState, "rejection leaves identity, queue and custody unchanged");
    }

    function _state(
        bytes32 clientOrderId
    ) private view returns (bytes32) {
        return keccak256(
            abi.encode(
                router.nextCommitId(),
                router.nextExecuteId(),
                router.getAccountReservations(BOUNTY_TRADER),
                router.lifecycleBook().clientIntent(BOUNTY_TRADER, clientOrderId),
                clearinghouse.getAccountAssetBuckets(BOUNTY_TRADER),
                clearinghouse.totalBountyReservationsAssets(BOUNTY_TRADER),
                clearinghouse.balanceAssets(BOUNTY_KEEPER),
                engine.positionEpoch(BOUNTY_TRADER),
                pool.totalAssets()
            )
        );
    }

}
