// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BasePerpTest} from "../BasePerpTest.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterAdminHost} from "@plether/perps/interfaces/IOrderRouterAdminHost.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Public V3 enforcement boundaries. Every permissive twin is checked against a $0.80 golden ledger
/// before its receipt is used to probe one bound at equality and either adjacent native unit.
/// @dev Carry and VPI are disabled in this Cartesian matrix to make every economic amount independently known.
contract OrderExecutionBoundsMatrixTest is BasePerpTest {

    address private constant ACCOUNT = address(0xB0A1);
    address private constant KEEPER = address(0xB0A2);
    uint256 private constant MARK = 80_000_000;
    uint256 private constant SIZE = 10_000e18;
    uint256 private constant MARGIN = 2000e6;
    uint256 private constant FUNDING = 20_000e6;
    uint256 private constant NOTIONAL = 8000e6;
    uint256 private constant FEE = 3_200_000;
    uint256 private executionDelay;
    uint256 private constant BEFORE_FAD = 1_729_284_599;

    struct Row {
        uint8 action; // 0 fresh open, 1 increase, 2 partial close, 3 full close
        uint8 regime; // 0 Live, 1 FAD, 2 Frozen
        CfdTypes.Side side;
        bool self;
    }

    struct Attempt {
        bool rejected;
        uint8 kind;
        uint256 actual;
        uint256 price;
        bool simple;
    }

    struct State {
        uint256 settlement;
        uint256 keeper;
        uint256 poolCash;
        uint256 custody;
        uint256 treasury;
        uint256 size;
        uint256 pledge;
        uint256 entryCost;
        uint256 claim;
        bytes32 curve;
        bytes32 economicState;
        bytes32 carryState;
        uint64 nextCommit;
        uint64 nextExecute;
    }

    function setUp() public override {
        super.setUp();
        CfdTypes.RiskParams memory params = _riskParams();
        params.baseCarryBps = 0;
        _setRiskParams(params);
        IOrderRouterAdminHost.RouterConfig memory config = _routerConfig();
        config.maxExecutionWindowSeconds = 1 hours;
        _setRouterConfig(config);
    }

    function test_Open_AllNineBounds_BothSidesAndExecutors() public {
        _matrix(0, 0);
    }

    function test_Increase_AllNineBounds_BothSidesAndExecutors() public {
        _matrix(1, 0);
    }

    function test_PartialCloseLive_AllNineBounds_BothSidesAndExecutors() public {
        _matrix(2, 0);
    }

    function test_FullCloseLive_AllNineBounds_BothSidesAndExecutors() public {
        _matrix(3, 0);
    }

    function test_PartialCloseFad_AllNineBounds_BothSidesAndExecutors() public {
        _matrix(2, 1);
    }

    function test_FullCloseFad_AllNineBounds_BothSidesAndExecutors() public {
        _matrix(3, 1);
    }

    function test_PartialCloseFrozen_AllNineBounds_BothSidesAndExecutors() public {
        _matrix(2, 2);
    }

    function test_FullCloseFrozen_AllNineBounds_BothSidesAndExecutors() public {
        _matrix(3, 2);
    }

    function _matrix(
        uint8 action,
        uint8 regime
    ) private {
        for (uint8 side; side < 2; side++) {
            for (uint8 executor; executor < 2; executor++) {
                uint256 scenario = vm.snapshotState();
                Row memory row = Row(action, regime, CfdTypes.Side(side), executor == 1);
                _prepare(row);
                uint256 startingState = vm.snapshotState();
                OrderV3Types.OrderReceipt memory twin = _execute(row, _request(row), false, 0, 0);
                _assertGolden(row, twin);
                assertTrue(vm.revertToState(startingState));
                for (uint8 kind = 1; kind <= 9; kind++) {
                    if (kind == 7) {
                        _settlementFloorAdmission(row, twin, startingState);
                        continue;
                    }
                    if (action >= 2 && kind >= 8) {
                        _closeRejectsPositionBounds(row, kind);
                        assertTrue(vm.revertToState(startingState));
                        continue;
                    }
                    _probeBound(row, twin, kind, startingState);
                }
                vm.deleteStateSnapshot(startingState);
                assertTrue(vm.revertToState(scenario));
                vm.deleteStateSnapshot(scenario);
            }
        }
    }

    function _probeBound(
        Row memory row,
        OrderV3Types.OrderReceipt memory twin,
        uint8 kind,
        uint256 startingState
    ) private {
        uint256 actual = _amount(twin, kind);
        if (row.action == 1 && kind == 8) {
            // The increase's equity floor is checked against its own funded pledge as well as
            // the combined position. The standalone amount is the tighter boundary.
            actual = MARGIN - FEE - NOTIONAL / 1000;
        }
        for (uint8 adjacent; adjacent < 3; adjacent++) {
            // A zero maximum has no tighter representable limit.
            if (adjacent == 1 && actual == 0 && !_minimum(kind)) {
                continue;
            }
            uint256 limit = adjacent == 0
                ? actual
                : adjacent == 1
                    ? (_minimum(kind) ? actual + 1 : actual - 1)
                    : (_minimum(kind) ? actual - 1 : actual + 1);
            OrderV3Types.OrderRequest memory request = _request(row);
            _setLimit(request, kind, limit);
            if (kind == 6 && adjacent == 1 && row.action < 2) {
                State memory before_ = _state();
                vm.expectRevert(IOrderRouterErrors.OrderRouter__ImpossibleExecutionRequest.selector);
                vm.prank(ACCOUNT);
                router.commitOrder(request);
                _assertCommitRollback(before_);
            } else if (kind == 1 && adjacent == 1) {
                State memory before_ = _state();
                vm.expectRevert(
                    abi.encodeWithSelector(
                        IOrderLifecycleBook.OrderLifecycleBook__ExecutionBountyAboveBound.selector, actual, limit
                    )
                );
                vm.prank(ACCOUNT);
                router.commitOrder(request);
                _assertCommitRollback(before_);
            } else if (row.action < 2 && kind >= 8 && adjacent == 1) {
                State memory before_ = _state();
                vm.expectRevert(
                    abi.encodeWithSelector(
                        ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                        OrderV3Types.ConstraintKind(kind),
                        actual,
                        limit
                    )
                );
                vm.prank(ACCOUNT);
                router.commitOrder(request);
                _assertCommitRollback(before_);
            } else {
                OrderV3Types.OrderReceipt memory receipt = _execute(row, request, adjacent == 1, kind, actual);
                if (adjacent != 1) {
                    _assertGolden(row, receipt);
                }
            }
            assertTrue(vm.revertToState(startingState));
        }
    }

    /// @dev A positive minimum now has an admission boundary: the flat opening must reserve its full
    /// gross allowance. Self-execution remains conservative because its gross debit includes its bounty.
    function _settlementFloorAdmission(
        Row memory row,
        OrderV3Types.OrderReceipt memory twin,
        uint256 startingState
    ) private {
        uint256 gross = twin.economics.grossAccountDebitAssets;
        uint256 custody = clearinghouse.balanceAssets(ACCOUNT);
        uint256 boundary = row.action == 0 ? custody - gross : twin.economics.postSettlementBalanceAssets;
        for (uint8 adjacent; adjacent < 3; adjacent++) {
            OrderV3Types.OrderRequest memory request = _request(row);
            request.bounds.maxGrossAccountDebitAssets = gross;
            request.bounds.minPostSettlementBalanceAssets =
                adjacent == 0 ? boundary : adjacent == 1 ? boundary + 1 : boundary - 1;
            State memory before_ = _state();
            if (row.action != 0) {
                vm.expectRevert(IOrderRouterErrors.OrderRouter__SettlementFloorUnsupported.selector);
                vm.prank(ACCOUNT);
                router.commitOrder(request);
                _assertCommitRollback(before_);
            } else if (adjacent == 1) {
                vm.expectRevert(
                    abi.encodeWithSelector(
                        IOrderRouterErrors.OrderRouter__SettlementFloorFunding.selector,
                        router.nextCommitId(),
                        custody,
                        request.bounds.minPostSettlementBalanceAssets,
                        gross
                    )
                );
                vm.prank(ACCOUNT);
                router.commitOrder(request);
                _assertCommitRollback(before_);
            } else {
                _assertGolden(row, _execute(row, request, false, 0, 0));
            }
            assertTrue(vm.revertToState(startingState));
        }
    }

    // Timestamp reads must cross the cheatcode boundary: via-IR may reuse block.timestamp across vm.warp.
    function _prepare(
        Row memory row
    ) private {
        _fundTrader(ACCOUNT, FUNDING);
        vm.warp(BEFORE_FAD - 1 hours);
        vm.prank(address(router));
        engine.updateMarkPrice(MARK, uint64(vm.getBlockTimestamp()));
        if (row.action != 0) {
            Row memory seed = Row(0, 0, row.side, false);
            OrderV3Types.OrderRequest memory request = _request(seed);
            if (row.action >= 2) {
                request.sizeDelta = 2 * SIZE;
                request.marginDelta = 2 * MARGIN;
            }
            vm.prank(ACCOUNT);
            uint64 id = router.commitOrder(request);
            bytes[] memory data = _mockPythUpdateData(MARK);
            vm.prank(KEEPER);
            OrderV3Types.ExecutionResult memory result = router.executeOrder(id, data);
            assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed), "Public seed must execute");
            (uint256 size,,,,,,) = engine.positions(ACCOUNT);
            assertEq(size, request.sizeDelta);
            assertEq(engine.positionEntryCostAssetAtoms(ACCOUNT), row.action == 1 ? NOTIONAL : 2 * NOTIONAL);
        }
        if (row.regime != 0) {
            vm.warp(BEFORE_FAD);
        }
        vm.prank(address(router));
        engine.updateMarkPrice(MARK, uint64(vm.getBlockTimestamp()));
    }

    function _request(
        Row memory row
    ) private view returns (OrderV3Types.OrderRequest memory request) {
        request.clientOrderId = bytes32(uint256(router.nextCommitId()) + 0xB000);
        request.side = row.side;
        request.isClose = row.action >= 2;
        request.targetPrice = (row.side == CfdTypes.Side.LONG) != request.isClose ? 1 : CAP_PRICE;
        request.sizeDelta = row.action == 3 ? 2 * SIZE : SIZE;
        request.marginDelta = row.action < 2 ? MARGIN : 0;
        request.bounds = OrderV3Types.ExecutionBounds({
            submitBy: uint64(vm.getBlockTimestamp() + 1 hours),
            executionWindowSeconds: 3600,
            allowedExecutionModes: 7,
            expectedConfigHash: router.lifecycleBook().currentExecutionConfigHash(),
            maxExecutionBountyAssets: type(uint256).max,
            maxExecutionNotionalAssets: type(uint256).max,
            maxGrossAccountDebitAssets: type(uint256).max,
            maxActionChargeAssets: type(uint256).max,
            maxExplicitFeesAssets: type(uint256).max,
            maxPostPositionSize: type(uint256).max,
            minPostSettlementBalanceAssets: 0,
            minPostPositionEquityAssets: 0,
            maxPostLeverageBps: type(uint32).max
        });
    }

    function _execute(
        Row memory row,
        OrderV3Types.OrderRequest memory request,
        bool rejected,
        uint8 kind,
        uint256 actual
    ) private returns (OrderV3Types.OrderReceipt memory receipt) {
        return _run(row, request, Attempt(rejected, kind, actual, MARK, true));
    }

    function _run(
        Row memory row,
        OrderV3Types.OrderRequest memory request,
        Attempt memory attempt
    ) private returns (OrderV3Types.OrderReceipt memory receipt) {
        vm.prank(ACCOUNT);
        uint64 id = router.commitOrder(request);
        // Close commitment can mutate carry: rollback assertions deliberately start AFTER commitment.
        State memory before_ = _state();
        uint256 bounty = router.lifecycleBook().pendingIntent(id).executionBountyAssets;
        if (executionDelay != 0) {
            vm.warp(vm.getBlockTimestamp() + executionDelay);
        }
        if (row.regime == 2) {
            vm.warp(BEFORE_FAD + 601);
        } else if (row.regime == 1) {
            vm.warp(BEFORE_FAD + 1);
        }
        bytes[] memory data = _mockPythUpdateData(attempt.price);
        vm.recordLogs();
        vm.prank(row.self ? ACCOUNT : KEEPER);
        OrderV3Types.ExecutionResult memory result = router.executeOrder(id, data);
        receipt = _receipt(id, vm.getRecordedLogs());
        assertEq(result.orderId, id);
        assertEq(uint8(receipt.status), uint8(result.status));
        assertEq(uint8(receipt.reason), uint8(result.terminalReason));
        assertEq(receipt.clientOrderId, request.clientOrderId);
        assertEq(receipt.expectedConfigHash, request.bounds.expectedConfigHash);
        assertEq(receipt.observedConfigHash, request.bounds.expectedConfigHash);
        assertEq(
            uint8(result.status),
            uint8(attempt.rejected ? OrderV3Types.LifecycleStatus.Failed : OrderV3Types.LifecycleStatus.Executed)
        );
        assertEq(result.receiptHash, router.lifecycleBook().terminalOutcome(id).receiptHash);
        assertEq(uint8(receipt.executionMode), row.regime + 1);
        assertEq(receipt.executor, row.self ? ACCOUNT : KEEPER);
        assertEq(receipt.bountyRecipient, receipt.bountyAssets == 0 ? address(0) : row.self ? ACCOUNT : KEEPER);
        assertEq(
            uint8(receipt.bountyDisposition),
            uint8(receipt.bountyAssets == 0 ? OrderV3Types.BountyDisposition.None : OrderV3Types.BountyDisposition.Paid)
        );
        assertEq(receipt.bountyAssets, bounty);
        assertEq(clearinghouse.balanceAssets(KEEPER), before_.keeper + (row.self ? 0 : bounty));
        assertEq(router.pendingOrderCounts(ACCOUNT), 0);
        assertEq(router.nextExecuteId(), 0);
        assertEq(clearinghouse.totalBountyReservationsAssets(ACCOUNT), 0);
        IOrderRouterAccounting.AccountReservationView memory reservations = router.getAccountReservations(ACCOUNT);
        assertEq(reservations.committedMarginAssets, 0);
        assertEq(reservations.executionBountyAssets, 0);
        assertEq(router.lifecycleBook().pendingIntent(id).account, address(0));
        if (attempt.rejected) {
            _assertFailure(receipt, request, attempt.kind, attempt.actual);
            _assertExecutionRollback(before_, row.self ? 0 : bounty);
            assertEq(receipt.economics.postSettlementBalanceAssets, clearinghouse.balanceAssets(ACCOUNT));
            assertEq(receipt.economics.postPositionSize, before_.size);
            assertEq(receipt.economics.postPositionMarginAssets, before_.pledge);
            assertEq(receipt.economics.postTraderClaimBalanceAssets, before_.claim);
            assertEq(receipt.economics.executionNotionalAssets, 0);
            assertEq(receipt.economics.realizedPnlAssets, 0);
            assertEq(receipt.economics.vpiAssets, 0);
            assertEq(receipt.economics.executionFeeAssets, 0);
            assertEq(receipt.economics.frozenSpreadAssets, 0);
        } else {
            assertEq(uint8(receipt.reason), uint8(OrderV3Types.TerminalReason.Executed));
            assertEq(clearinghouse.balanceAssets(ACCOUNT), receipt.economics.postSettlementBalanceAssets);
            (uint256 size, uint256 margin,,,,,) = engine.positions(ACCOUNT);
            assertEq(size, receipt.economics.postPositionSize);
            assertEq(margin, receipt.economics.postPositionMarginAssets);
            if (attempt.simple) {
                assertEq(
                    clearinghouse.balanceAssets(engine.protocolTreasury()),
                    before_.treasury + receipt.economics.executionFeeAssets
                );
                assertEq(
                    settlementToken.balanceOf(address(pool)), before_.poolCash + receipt.economics.frozenSpreadAssets
                );
                assertEq(
                    settlementToken.balanceOf(address(clearinghouse)),
                    before_.custody - receipt.economics.frozenSpreadAssets
                );
            }
        }
    }

    function _assertFailure(
        OrderV3Types.OrderReceipt memory receipt,
        OrderV3Types.OrderRequest memory request,
        uint8 kind,
        uint256 actual
    ) private pure {
        assertEq(uint8(receipt.reason), uint8(OrderV3Types.TerminalReason.ConstraintViolation));
        assertEq(
            receipt.failure.selector, ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector
        );
        assertEq(uint8(receipt.failure.constraint), kind);
        assertEq(receipt.failure.actual, actual);
        assertEq(receipt.failure.limit, _limit(request, kind));
        assertEq(
            receipt.failure.revertDataHash,
            keccak256(
                abi.encodeWithSelector(
                    ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector,
                    OrderV3Types.ConstraintKind(kind),
                    actual,
                    _limit(request, kind)
                )
            )
        );
    }

    function _assertGolden(
        Row memory row,
        OrderV3Types.OrderReceipt memory receipt
    ) private view {
        uint256 multiplicity = row.action == 3 ? 2 : 1;
        uint256 fee = FEE * multiplicity;
        uint256 spread = row.regime == 2 ? 40e6 * multiplicity : 0;
        uint256 seedFees = row.action == 0 ? 0 : row.action == 1 ? FEE : 2 * FEE;
        uint256 seedBounty = row.action == 0 ? 0 : 200_000;
        uint256 bounty = row.action < 2 ? 200_000 : 0;
        uint256 remaining = row.action == 3 ? 0 : row.action == 1 ? 2 * SIZE : SIZE;
        uint256 pledge = row.action == 3 ? 0 : row.action == 1 ? 3_977_600_000 : 1_988_800_000;
        assertEq(receipt.executionPrice, MARK);
        assertEq(receipt.bountyAssets, bounty, "$0.80 golden bounty");
        OrderV3Types.OrderEconomics memory e = receipt.economics;
        assertEq(e.executionNotionalAssets, multiplicity * NOTIONAL);
        assertEq(e.executionFeeAssets, fee);
        assertEq(e.frozenSpreadAssets, spread);
        assertEq(e.grossAccountDebitAssets, fee + spread + bounty);
        assertEq(e.actionChargeAssessedAssets, fee + spread);
        assertEq(e.actionChargeCollectedAssets, fee + spread);
        assertEq(e.postPositionSize, remaining);
        assertEq(e.postPositionMarginAssets, pledge);
        assertEq(e.postPositionEquityAssets, int256(pledge));
        assertEq(e.postLeverageBps, row.action == 3 ? 0 : 40_226);
        assertEq(
            e.postSettlementBalanceAssets, FUNDING - seedFees - seedBounty - fee - spread - (row.self ? 0 : bounty)
        );
        assertEq(e.realizedPnlAssets, 0);
        assertEq(e.vpiAssets, 0);
        assertEq(e.carryAssets, 0);
        assertEq(e.postTraderClaimBalanceAssets, 0);
        assertEq(engine.positionEntryCostAssetAtoms(ACCOUNT), remaining / 1e20 * MARK);
    }

    /// @dev Offline rational potential vectors: C(S)=S²/(100D), D starts at 1,002,000 settlement token.
    /// Seed: 80,000-settlement token skew costs 63.872255. Its cash arrives with an equal deferred reserve, so
    /// D remains 1,002,000; moving to 88,000 costs 13.413174 and moving to 72,000 rebates 12.135729.
    /// These are independent integer-curve constants, not evaluator outputs.
    struct VpiGolden {
        int256 vpi;
        uint256 charge;
        uint256 gross;
        uint256 settlement;
    }

    function test_VpiChargeAndRebate_GrossActionSettlementBounds_SelfAndExternal() public {
        for (uint8 healing; healing < 2; healing++) {
            for (uint8 self; self < 2; self++) {
                uint256 scenario = vm.snapshotState();
                _vpiRow(healing == 1, self == 1);
                assertTrue(vm.revertToState(scenario));
                vm.deleteStateSnapshot(scenario);
            }
        }
    }

    function _vpiRow(
        bool healing,
        bool self
    ) private {
        CfdTypes.RiskParams memory params = _riskParams();
        params.baseCarryBps = 0;
        params.vpiFactor = 0.02e18;
        _setRiskParams(params);
        _fundTrader(address(0xB0A3), 100_000e6);
        _open(address(0xB0A3), CfdTypes.Side.LONG, 100_000e18, 20_000e6, MARK);
        assertEq(settlementToken.balanceOf(address(pool)), 1_002_063_872_255, "Independent seed potential");
        Row memory row = Row(0, 0, healing ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG, self);
        _prepare(row);
        VpiGolden memory golden;
        golden.vpi = healing ? int256(-12_135_729) : int256(13_413_174);
        golden.charge = healing ? 0 : 16_613_174;
        golden.gross = golden.charge + 200_000;
        golden.settlement = uint256(int256(FUNDING - FEE) - golden.vpi) - (self ? 0 : 200_000);
        _vpiLimit(row, golden, 3);
        _vpiLimit(row, golden, 4);
        _vpiLimit(row, golden, 5);
        _vpiLimit(row, golden, 7);
    }

    function _vpiLimit(
        Row memory row,
        VpiGolden memory golden,
        uint8 kind
    ) private {
        uint256 actual = kind == 3 ? golden.gross : kind == 4 ? golden.charge : kind == 5 ? FEE : FUNDING - golden.gross;
        uint256 startingState = vm.snapshotState();
        for (uint8 adjacent; adjacent < 3; adjacent++) {
            if (actual == 0 && adjacent == 1) {
                continue;
            }
            uint256 limit = adjacent == 0
                ? actual
                : adjacent == 1
                    ? (_minimum(kind) ? actual + 1 : actual - 1)
                    : (_minimum(kind) ? actual - 1 : actual + 1);
            OrderV3Types.OrderRequest memory request = _request(row);
            _setLimit(request, kind, limit);
            if (kind == 7) {
                request.bounds.maxGrossAccountDebitAssets = golden.gross;
                if (adjacent == 1) {
                    State memory before_ = _state();
                    vm.expectRevert(
                        abi.encodeWithSelector(
                            IOrderRouterErrors.OrderRouter__SettlementFloorFunding.selector,
                            router.nextCommitId(),
                            FUNDING,
                            limit,
                            golden.gross
                        )
                    );
                    vm.prank(ACCOUNT);
                    router.commitOrder(request);
                    _assertCommitRollback(before_);
                    assertTrue(vm.revertToState(startingState));
                    continue;
                }
            }
            if (kind == 3 && limit < 200_000) {
                State memory before_ = _state();
                vm.expectRevert(
                    abi.encodeWithSelector(
                        IOrderRouterErrors.OrderRouter__ExecutionBountyAboveGrossDebit.selector, 200_000, limit
                    )
                );
                vm.prank(ACCOUNT);
                router.commitOrder(request);
                _assertCommitRollback(before_);
                assertTrue(vm.revertToState(startingState));
                continue;
            }
            OrderV3Types.OrderReceipt memory receipt =
                _run(row, request, Attempt(adjacent == 1, kind, actual, MARK, false));
            if (adjacent != 1) {
                assertEq(receipt.economics.vpiAssets, golden.vpi);
                assertEq(receipt.economics.executionFeeAssets, FEE);
                assertEq(receipt.economics.grossAccountDebitAssets, golden.gross);
                assertEq(receipt.economics.actionChargeAssessedAssets, golden.charge);
                assertEq(receipt.economics.postSettlementBalanceAssets, golden.settlement);
                assertEq(receipt.economics.postPositionSize, SIZE);
                assertEq(receipt.economics.realizedPnlAssets, 0);
                assertEq(receipt.economics.carryAssets, 0);
                assertEq(clearinghouse.vpiRebateReserveAssets(ACCOUNT), golden.vpi < 0 ? uint256(-golden.vpi) : 0);
            }
            assertTrue(vm.revertToState(startingState));
        }
        vm.deleteStateSnapshot(startingState);
    }

    function test_ClaimConsumptionCountsInGrossDebit_PublicCloseBoundary() public {
        // A real partial close realizes $1,000 profit with no pool cash and leaves a $997.20 same-account claim after its $2.80 fee.
        Row memory row = Row(2, 0, CfdTypes.Side.LONG, false);
        _prepare(row);
        uint256 cashShock = settlementToken.balanceOf(address(pool));
        settlementToken.burn(address(pool), cashShock);
        _close(ACCOUNT, CfdTypes.Side.LONG, SIZE, 70_000_000);
        assertEq(engine.traderClaimBalanceAssets(ACCOUNT), 997_200_000);
        settlementToken.mint(address(pool), cashShock);
        vm.warp(uint256(engine.lastMarkTime()) + 1);
        vm.prank(address(router));
        engine.updateMarkPrice(90_000_000, uint64(vm.getBlockTimestamp()));
        // The remaining 100 lots lose $1,000 at $0.90: $997.20 claims and $2.80 pledge fund that loss.
        // Gross authority includes both sources, plus the $3.60 fee.
        uint256 startingState = vm.snapshotState();
        row.action = 3;
        for (uint8 adjacent; adjacent < 3; adjacent++) {
            uint256 actual = 1_003_600_000;
            OrderV3Types.OrderRequest memory request = _request(row);
            request.sizeDelta = SIZE;
            request.targetPrice = 90_000_000;
            request.bounds.maxGrossAccountDebitAssets = adjacent == 0 ? actual : adjacent == 1 ? actual - 1 : actual + 1;
            uint256 settlement = clearinghouse.balanceAssets(ACCOUNT);
            OrderV3Types.OrderReceipt memory receipt =
                _run(row, request, Attempt(adjacent == 1, 3, actual, 90_000_000, false));
            if (adjacent != 1) {
                assertEq(receipt.economics.realizedPnlAssets, -1000e6);
                assertEq(receipt.economics.close.pricePnlClaimConsumedAssets, 997_200_000);
                assertEq(receipt.economics.close.pricePnlPledgeConsumedAssets, 2_800_000);
                assertEq(receipt.economics.grossAccountDebitAssets, actual);
                assertEq(receipt.economics.actionChargeAssessedAssets, 3_600_000);
                assertEq(receipt.economics.postSettlementBalanceAssets, settlement - 6_400_000);
                assertEq(engine.traderClaimBalanceAssets(ACCOUNT), 0);
                assertEq(receipt.economics.postPositionSize, 0);
            }
            assertTrue(vm.revertToState(startingState));
        }
        vm.deleteStateSnapshot(startingState);
    }

    function test_CommitmentAndDelayedCarry_GrossAndActionAtomBounds_BothSides() public {
        for (uint8 side; side < 2; side++) {
            uint256 scenario = vm.snapshotState();
            CfdTypes.RiskParams memory params = _riskParams();
            params.baseCarryBps = 500;
            _setRiskParams(params);
            Row memory row = Row(2, 0, CfdTypes.Side(side), false);
            _prepare(row);
            vm.warp(vm.getBlockTimestamp() + 1200);
            // Independent integer-rational vectors at 5% annually, unaffected by pledge or depth:
            // Long maximum profit $16,000 ->30,441 atoms in1200s, then7,635 in301s.
            // Short maximum profit $24,000 ->45,662 atoms, then11,453. Collection does not reprice carry.
            uint256 commitmentCarry = side == 0 ? 30_441 : 45_662;
            uint256 delayedCarry = side == 0 ? 7635 : 11_453;
            executionDelay = 300; // MockPyth update advances one additional second.
            _carryLimits(row, commitmentCarry, delayedCarry);
            assertTrue(vm.revertToState(scenario));
            vm.deleteStateSnapshot(scenario);
        }
    }

    function _carryLimits(
        Row memory row,
        uint256 commitmentCarry,
        uint256 delayedCarry
    ) private {
        uint256 startingState = vm.snapshotState();
        for (uint8 kind = 3; kind <= 5; kind++) {
            if (kind <= 4) {
                // Rejection at commitment must roll back its carry collection as well as reservation allocation.
                OrderV3Types.OrderRequest memory tooSmall = _request(row);
                uint256 commitActual = commitmentCarry;
                _setLimit(tooSmall, kind, commitActual - 1);
                State memory beforeCommit = _state();
                vm.expectRevert(
                    abi.encodeWithSelector(
                        IOrderLifecycleBook.OrderLifecycleBook__CommitmentBoundExceeded.selector,
                        OrderV3Types.ConstraintKind(kind),
                        commitActual,
                        commitActual - 1
                    )
                );
                vm.prank(ACCOUNT);
                router.commitOrder(tooSmall);
                _assertCommitRollback(beforeCommit);
            }
            // Execution-time accrued carry (`delayedCarry`) is excluded from debit/charge bounds so carry
            // checkpointing cannot toggle fills, while commitment carry remains bounded and receipts report both.
            uint256 actual = kind == 5 ? FEE : commitmentCarry + FEE;
            for (uint8 adjacent; adjacent < 3; adjacent++) {
                OrderV3Types.OrderRequest memory request = _request(row);
                _setLimit(request, kind, adjacent == 0 ? actual : adjacent == 1 ? actual - 1 : actual + 1);
                State memory before_ = _state();
                OrderV3Types.OrderReceipt memory receipt =
                    _run(row, request, Attempt(adjacent == 1, kind, actual, MARK, false));
                assertEq(
                    receipt.commitment.carryCollectedAssets, commitmentCarry, "Commitment pays historical carry once"
                );
                if (adjacent != 1) {
                    assertEq(receipt.economics.carryAssets, int256(commitmentCarry + delayedCarry));
                    assertEq(receipt.economics.actionChargeAssessedAssets, FEE + commitmentCarry + delayedCarry);
                    assertEq(receipt.economics.grossAccountDebitAssets, FEE + commitmentCarry + delayedCarry);
                    assertEq(
                        receipt.economics.postSettlementBalanceAssets,
                        before_.settlement - FEE - commitmentCarry - delayedCarry
                    );
                    assertEq(
                        settlementToken.balanceOf(address(pool)), before_.poolCash + commitmentCarry + delayedCarry
                    );
                    assertEq(receipt.economics.postPositionSize, SIZE);
                    assertEq(receipt.economics.realizedPnlAssets, 0);
                    assertEq(receipt.economics.vpiAssets, 0);
                }
                assertTrue(vm.revertToState(startingState));
            }
        }
        vm.deleteStateSnapshot(startingState);
    }

    function _closeRejectsPositionBounds(
        Row memory row,
        uint8 kind
    ) private {
        for (uint8 probe; probe < 2; probe++) {
            OrderV3Types.OrderRequest memory request = _request(row);
            if (kind == 8) {
                request.bounds.minPostPositionEquityAssets = probe == 0 ? 1 : type(uint256).max;
            } else {
                request.bounds.maxPostLeverageBps = probe == 0 ? 1 : type(uint32).max - 1;
            }
            State memory before_ = _state();
            vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
            vm.prank(ACCOUNT);
            router.commitOrder(request);
            _assertCommitRollback(before_);
        }
    }

    function test_FullCloseStillRejectsZeroLeverageAtCommit() public {
        Row memory row = Row(3, 0, CfdTypes.Side.LONG, false);
        _prepare(row);
        OrderV3Types.OrderRequest memory request = _request(row);
        request.bounds.maxPostLeverageBps = 0;
        State memory before_ = _state();
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ZeroPostLeverageBound.selector);
        vm.prank(ACCOUNT);
        router.commitOrder(request);
        _assertCommitRollback(before_);
    }

    function _receipt(
        uint64 id,
        Vm.Log[] memory logs
    ) private view returns (OrderV3Types.OrderReceipt memory receipt) {
        IOrderLifecycleBook book = IOrderLifecycleBook(address(router.lifecycleBook()));
        for (uint256 i; i < logs.length; i++) {
            if (
                logs[i].emitter != address(book) || logs[i].topics.length != 4
                    || logs[i].topics[0] != IOrderLifecycleBook.OrderFinalized.selector
            ) {
                continue;
            }
            (bytes32 hash, uint64 terminalBlock, uint64 terminalTime, OrderV3Types.OrderReceipt memory found) =
                abi.decode(logs[i].data, (bytes32, uint64, uint64, OrderV3Types.OrderReceipt));
            if (found.orderId != id) {
                continue;
            }
            assertTrue(book.verifyReceipt(found, terminalTime), "Receipt must authenticate");
            assertEq(hash, book.terminalOutcome(id).receiptHash);
            assertEq(terminalBlock, book.terminalOutcome(id).terminalBlock);
            assertEq(found.account, ACCOUNT);
            return found;
        }
        revert("Missing final receipt");
    }

    function _state() private view returns (State memory s) {
        s.settlement = clearinghouse.balanceAssets(ACCOUNT);
        s.keeper = clearinghouse.balanceAssets(KEEPER);
        s.poolCash = settlementToken.balanceOf(address(pool));
        s.custody = settlementToken.balanceOf(address(clearinghouse));
        s.treasury = clearinghouse.balanceAssets(engine.protocolTreasury());
        (s.size, s.pledge,,,,,) = engine.positions(ACCOUNT);
        s.entryCost = engine.positionEntryCostAssetAtoms(ACCOUNT);
        s.claim = engine.traderClaimBalanceAssets(ACCOUNT);
        s.curve = terminalNavBook.curveHashOf(ACCOUNT);
        (bool ok, bytes memory position) =
            address(engine).staticcall(abi.encodeWithSignature("positions(address)", ACCOUNT));
        assertTrue(ok);
        s.economicState = keccak256(
            abi.encode(
                position,
                engine.unsettledCarryAssets(ACCOUNT),
                clearinghouse.liquidationReserveAssets(ACCOUNT),
                clearinghouse.vpiRebateReserveAssets(ACCOUNT)
            )
        );
        (uint256 maxProfitAssets, uint256 index, uint64 timestamp) = engine.positionCarryState(ACCOUNT);
        s.carryState = keccak256(abi.encode(maxProfitAssets, index, timestamp));
        s.nextCommit = router.nextCommitId();
        s.nextExecute = router.nextExecuteId();
    }

    function _assertCommitRollback(
        State memory before_
    ) private view {
        _assertExecutionRollback(before_, 0);
        assertEq(_state().carryState, before_.carryState);
        assertEq(router.nextCommitId(), before_.nextCommit);
        assertEq(router.nextExecuteId(), before_.nextExecute);
        assertEq(clearinghouse.balanceAssets(KEEPER), before_.keeper);
        assertEq(router.pendingOrderCounts(ACCOUNT), 0);
        assertEq(clearinghouse.totalBountyReservationsAssets(ACCOUNT), 0);
    }

    function _assertExecutionRollback(
        State memory before_,
        uint256 bountyDebit
    ) private view {
        State memory after_ = _state();
        assertEq(after_.settlement, before_.settlement - bountyDebit);
        assertEq(after_.poolCash, before_.poolCash);
        assertEq(after_.custody, before_.custody);
        assertEq(after_.treasury, before_.treasury);
        assertEq(after_.size, before_.size);
        assertEq(after_.pledge, before_.pledge);
        assertEq(after_.entryCost, before_.entryCost);
        assertEq(after_.claim, before_.claim);
        assertEq(after_.curve, before_.curve);
        assertEq(after_.economicState, before_.economicState);
        if (bountyDebit != 0) {
            assertEq(after_.carryState, before_.carryState);
        }
    }

    function _minimum(
        uint8 kind
    ) private pure returns (bool) {
        return kind == 7 || kind == 8;
    }

    function _amount(
        OrderV3Types.OrderReceipt memory receipt,
        uint8 kind
    ) private pure returns (uint256) {
        OrderV3Types.OrderEconomics memory e = receipt.economics;
        if (kind == 1) {
            return receipt.bountyAssets;
        }
        if (kind == 2) {
            return e.executionNotionalAssets;
        }
        if (kind == 3) {
            return e.grossAccountDebitAssets;
        }
        if (kind == 4) {
            return e.actionChargeAssessedAssets;
        }
        if (kind == 5) {
            return e.executionFeeAssets + e.frozenSpreadAssets;
        }
        if (kind == 6) {
            return e.postPositionSize;
        }
        if (kind == 7) {
            return e.postSettlementBalanceAssets;
        }
        if (kind == 8) {
            return uint256(e.postPositionEquityAssets);
        }
        return e.postLeverageBps;
    }

    function _setLimit(
        OrderV3Types.OrderRequest memory r,
        uint8 k,
        uint256 n
    ) private pure {
        if (k == 1) {
            r.bounds.maxExecutionBountyAssets = n;
        } else if (k == 2) {
            r.bounds.maxExecutionNotionalAssets = n;
        } else if (k == 3) {
            r.bounds.maxGrossAccountDebitAssets = n;
        } else if (k == 4) {
            r.bounds.maxActionChargeAssets = n;
        } else if (k == 5) {
            r.bounds.maxExplicitFeesAssets = n;
        } else if (k == 6) {
            r.bounds.maxPostPositionSize = n;
        } else if (k == 7) {
            r.bounds.minPostSettlementBalanceAssets = n;
        } else if (k == 8) {
            r.bounds.minPostPositionEquityAssets = n;
        } else {
            r.bounds.maxPostLeverageBps = uint32(n);
        }
    }

    function _limit(
        OrderV3Types.OrderRequest memory r,
        uint8 k
    ) private pure returns (uint256) {
        if (k == 1) {
            return r.bounds.maxExecutionBountyAssets;
        }
        if (k == 2) {
            return r.bounds.maxExecutionNotionalAssets;
        }
        if (k == 3) {
            return r.bounds.maxGrossAccountDebitAssets;
        }
        if (k == 4) {
            return r.bounds.maxActionChargeAssets;
        }
        if (k == 5) {
            return r.bounds.maxExplicitFeesAssets;
        }
        if (k == 6) {
            return r.bounds.maxPostPositionSize;
        }
        if (k == 7) {
            return r.bounds.minPostSettlementBalanceAssets;
        }
        if (k == 8) {
            return r.bounds.minPostPositionEquityAssets;
        }
        return r.bounds.maxPostLeverageBps;
    }

}
