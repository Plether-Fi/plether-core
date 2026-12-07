// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {LegacyOrderRouterHarness} from "../../../utils/LegacyOrderRouterHarness.sol";
import {MockSettlementToken} from "../../../utils/MockSettlementToken.sol";
import {RecordedOrderReceipts} from "../../../utils/RecordedOrderReceipts.sol";
import {PerpAccountingHandler} from "../handlers/PerpAccountingHandler.sol";
import {CfdEngineHarness} from "../mocks/CfdEngineHarness.sol";
import {MockInvariantHousePool} from "../mocks/MockInvariantHousePool.sol";
import {CfdEngine} from "@plether/perps/CfdEngine.sol";
import {CfdEngineAdmin} from "@plether/perps/CfdEngineAdmin.sol";
import {CfdEngineLens} from "@plether/perps/CfdEngineLens.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdEnginePlanner} from "@plether/perps/CfdEnginePlanner.sol";
import {CfdEngineSettlementSidecar} from "@plether/perps/CfdEngineSettlementSidecar.sol";
import {CfdOrderPolicyEvaluator} from "@plether/perps/CfdOrderPolicyEvaluator.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {MarginClearinghouse} from "@plether/perps/MarginClearinghouse.sol";
import {OrderLifecycleBook} from "@plether/perps/OrderLifecycleBook.sol";
import {OrderRouterExecutionSidecar} from "@plether/perps/OrderRouterExecutionSidecar.sol";
import {OrderRouterLiquidationBatchSidecar} from "@plether/perps/OrderRouterLiquidationBatchSidecar.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {PletherOracle} from "@plether/perps/PletherOracle.sol";
import {TerminalNavBookV2} from "@plether/perps/TerminalNavBookV2.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {MockPyth} from "@plether/test-utils/MockPyth.sol";

contract PerpClosePreviewParityInvariantTest is RecordedOrderReceipts {

    struct ResidualPriceRisk {
        uint256 size;
        uint256 entryCostAssets;
        uint256 notionalAssets;
        int256 pnlAssets;
        int256 equityAssets;
        uint256 requiredAssets;
    }

    MockSettlementToken internal settlementToken;
    CfdEngineHarness internal harness;
    CfdEngine internal engine;
    CfdEngineLens internal engineLens;
    MarginClearinghouse internal clearinghouse;
    MockInvariantHousePool internal housePool;
    MockPyth internal mockPyth;
    LegacyOrderRouterHarness internal router;
    PerpAccountingHandler internal handler;

    uint256 internal constant SETUP_TIMESTAMP = 1_709_532_000;
    uint256 internal constant CAP_PRICE = 2e8;

    function setUp() public {
        settlementToken = new MockSettlementToken();
        clearinghouse = new MarginClearinghouse(address(settlementToken));

        harness = new CfdEngineHarness(address(settlementToken), address(clearinghouse), CAP_PRICE, _riskParams(), 50);
        engine = harness;
        engine.setDependencies(
            address(new CfdEnginePlanner()),
            address(new CfdEngineSettlementSidecar(address(engine))),
            address(new CfdEngineAdmin(address(engine), address(this)))
        );
        engine.setTerminalNavBook(address(new TerminalNavBookV2(address(engine), uint32(CAP_PRICE))));
        engineLens = new CfdEngineLens(address(engine));

        housePool = new MockInvariantHousePool(address(settlementToken), address(engine));
        mockPyth = new MockPyth();
        mockPyth.setSynchronizeLegacyUniquePrices(true);
        mockPyth.setPrice(bytes32(uint256(1)), int64(100_000_000), int32(-8), uint64(SETUP_TIMESTAMP));
        bytes32[] memory feedIds = new bytes32[](1);
        feedIds[0] = bytes32(uint256(1));
        uint256[] memory weights = new uint256[](1);
        weights[0] = 1e18;
        uint256[] memory basePrices = new uint256[](1);
        basePrices[0] = 1e8;
        PletherOracle testOracle = new PletherOracle(
            address(engine), address(housePool), address(mockPyth), feedIds, weights, basePrices, new bool[](1)
        );
        CfdOrderPolicyEvaluator evaluator = new CfdOrderPolicyEvaluator();
        OrderRouterExecutionSidecar executionSidecar = new OrderRouterExecutionSidecar();
        address predictedRouter = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 2);
        OrderLifecycleBook lifecycleBook =
            new OrderLifecycleBook(predictedRouter, address(engine), address(clearinghouse), address(housePool));
        OrderRouterLiquidationBatchSidecar keeperSidecar = new OrderRouterLiquidationBatchSidecar(predictedRouter);
        router = new LegacyOrderRouterHarness(
            address(engine),
            address(engineLens),
            address(housePool),
            address(testOracle),
            address(keeperSidecar),
            address(evaluator),
            address(executionSidecar),
            address(lifecycleBook)
        );
        assertEq(address(router), predictedRouter);

        clearinghouse.setEngine(address(engine));
        vm.warp(SETUP_TIMESTAMP);

        engine.setPool(address(housePool));
        engine.setOrderRouter(address(router));
        housePool.seedAssets(100_000e6);
        bytes[] memory updateData = new bytes[](1);
        updateData[0] = hex"00";
        router.updateMarkPrice(updateData);

        handler = new PerpAccountingHandler(settlementToken, engine, clearinghouse, router, housePool);
        handler.seedActors(50_000e6, 50_000e6);

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = handler.depositCollateral.selector;
        selectors[1] = handler.withdrawCollateral.selector;
        selectors[2] = handler.commitOpenOrder.selector;
        selectors[3] = handler.commitCloseOrder.selector;
        selectors[4] = handler.executeNextOrderBatch.selector;
        selectors[5] = handler.liquidate.selector;
        selectors[6] = handler.setPoolAssets.selector;
        selectors[7] = handler.fundHousePool.selector;
        selectors[8] = handler.drainHousePool.selector;

        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function test_HandlerCanReachLivePositionState() public {
        handler.commitOpenOrder(0, 0, 20, 1000e6, 1e8);
        assertEq(router.nextCommitId(), 2, "handler must commit a valid open order");

        handler.executeNextOrderBatch(1);
        (uint256 size,,,,,,) = engine.positions(_account(handler.actorAt(0)));
        assertGt(size, 0, "handler must execute the open into a live position");
    }

    function test_ClaimBackedPartialCloseExecutesWithPledgeBelowMinimumLiquidationBounty() public {
        // Normalized bounded inputs from a reachable sequence: realize an unfunded price gain, recapitalize the
        // pool, then reopen with funded margin. Accrued carry consumes the pledge while the claim remains.
        address account = handler.actorAt(1);
        handler.fundHousePool(165_528_592_431);
        handler.commitOpenOrder(1, 0, 876, 49_986_000_001, 113_699_324);
        handler.executeNextOrderBatch(1);
        assertEq(uint8(router.lifecycleBook().lifecycleStatus(1)), uint8(OrderV3Types.LifecycleStatus.Executed));
        handler.commitCloseOrder(1, 99_849_603);
        handler.drainHousePool(99_733_018);
        handler.executeNextOrderBatch(1);
        assertEq(uint8(router.lifecycleBook().lifecycleStatus(2)), uint8(OrderV3Types.LifecycleStatus.Executed));
        assertEq(engine.traderClaimBalanceAssets(account), 12_097_368_296);
        handler.fundHousePool(221_020_557_746);
        handler.commitOpenOrder(1, 0, 79, 250e6, 100_007_201);
        handler.executeNextOrderBatch(1);
        assertEq(uint8(router.lifecycleBook().lifecycleStatus(3)), uint8(OrderV3Types.LifecycleStatus.Executed));
        vm.warp(vm.getBlockTimestamp() + 5200 weeks);
        handler.syncMarkNow(100_007_201);
        handler.depositCollateral(1, 10_000e6);
        (uint256 size, uint256 pledge,,,,,) = engine.positions(account);
        assertEq(size, 7900e18);
        assertEq(pledge, 0);
        assertEq(clearinghouse.liquidationReserveAssets(account), 7_110_511);
        ICfdEngineTypes.ClosePreview memory zeroPledgeOneLot =
            engineLens.previewClose(account, CfdTypes.SIZE_QUANTUM, 100_007_201);
        assertFalse(zeroPledgeOneLot.valid, "Zero-pledge partial close cannot fund execution fee from free settlement");
        // Add just enough ordinary pledge to fund the partial-close fee and 1-second carry while leaving residual
        // pledge strictly below the $1 minimum liquidation bounty (and far below the $9 residual maintenance).
        vm.prank(account);
        engine.addMargin(account, 3_200_000);
        ICfdEngineTypes.ClosePreview memory oneLot =
            engineLens.previewClose(account, CfdTypes.SIZE_QUANTUM, 100_007_201);
        assertTrue(oneLot.valid);
        _assertAllInvariants();
        _executeAndCheckClaimBackedPartialClose(account);
    }

    function _executeAndCheckClaimBackedPartialClose(
        address account
    ) internal {
        uint256 price = 100_007_201;
        uint256 closeSize = 6700e18;
        vm.prank(account);
        uint64 orderId = router.commitOrder(CfdTypes.Side.LONG, closeSize, 0, price, true);
        vm.roll(block.number + 1);
        vm.warp(vm.getBlockTimestamp() + 1);
        ICfdEngineTypes.ClosePreview memory preview = engineLens.previewClose(account, closeSize, price);
        assertTrue(preview.valid, "Claim-backed residual must be executable");
        assertLt(preview.remainingMargin, 1e6);
        ResidualPriceRisk memory expected = _independentResidualPriceRisk(
            account, closeSize, preview.remainingMargin, preview.traderClaimBalanceAssets, price
        );
        assertLe(
            int256(preview.remainingMargin) + expected.pnlAssets,
            int256(expected.requiredAssets),
            "Pledge and PnL alone do not satisfy this fixture's residual requirement"
        );
        assertGt(expected.equityAssets, int256(expected.requiredAssets), "Same-account claims provide required backing");
        bytes[] memory updateData = new bytes[](1);
        updateData[0] = abi.encode(price);
        _startRecordingLogs();
        OrderV3Types.ExecutionResult memory result = router.executeOrder(orderId, updateData);
        assertEq(uint8(result.status), uint8(OrderV3Types.LifecycleStatus.Executed));
        OrderV3Types.CompactOutcome memory receipt = _verifiedOutcome(router.lifecycleBook(), orderId);
        assertEq(uint8(receipt.reason), uint8(OrderV3Types.TerminalReason.Executed));
        (uint256 remainingSize, uint256 remainingPledge,,,,,) = engine.positions(account);
        assertEq(remainingSize, expected.size);
        assertEq(remainingPledge, preview.remainingMargin);
        assertEq(engine.traderClaimBalanceAssets(account), preview.traderClaimBalanceAssets);
        assertEq(engine.positionEntryCostAssetAtoms(account), expected.entryCostAssets);
        assertEq(clearinghouse.liquidationReserveAssets(account), expected.notionalAssets * 9 / 10_000);
        _assertAllInvariants();
    }

    function _assertInvariant_ValidPartialClosePreservesExactResidualHealth() internal view {
        uint256 oraclePrice = _previewOraclePrice();
        (,,,,,, uint256 minBountyAssets,,,) = engine.riskParams();

        for (uint256 i = 0; i < handler.actorCount(); i++) {
            address account = _account(handler.actorAt(i));
            (uint256 size, uint256 margin,,,,,) = engine.positions(account);
            if (size < 2 * CfdTypes.SIZE_QUANTUM) {
                continue;
            }
            uint256[3] memory fractions = _closeFractions(size, margin, minBountyAssets);
            for (uint256 f = 0; f < 3; f++) {
                if (fractions[f] == 0 || fractions[f] >= size) {
                    continue;
                }
                _assertValidPartialCloseResidualHealth(account, fractions[f], oraclePrice);
            }
        }
    }

    function _assertValidPartialCloseResidualHealth(
        address account,
        uint256 closeSize,
        uint256 oraclePrice
    ) internal view {
        ICfdEngineTypes.ClosePreview memory preview = engineLens.previewClose(account, closeSize, oraclePrice);
        assertTrue(
            preview.invalidReason != CfdTypes.CloseInvalidReason.DustPosition,
            "Legacy DustPosition is retained in the ABI but is not a current close policy"
        );
        if (!preview.valid) {
            return;
        }
        ResidualPriceRisk memory risk = _independentResidualPriceRisk(
            account, closeSize, preview.remainingMargin, preview.traderClaimBalanceAssets, oraclePrice
        );
        assertEq(preview.remainingSize, risk.size, "Partial preview must retain the unclosed whole lots");
        assertGt(
            risk.equityAssets,
            int256(risk.requiredAssets),
            "Residual pledge plus same-account claims and exact price PnL must exceed required margin"
        );
    }

    /// @dev Independent integer specification: preserve basis dust, cap the mark, and floor the active requirement.
    ///      Pledge is already after carry/action settlement. Dedicated liquidation/VPI reserves and free cash do not
    ///      increase price-risk equity, and minBountyAssets is not a minimum pledge requirement.
    function _independentResidualPriceRisk(
        address account,
        uint256 closeSize,
        uint256 remainingPledgeAssets,
        uint256 remainingClaimsAssets,
        uint256 oraclePrice
    ) internal view returns (ResidualPriceRisk memory risk) {
        (uint256 oldSize,,,, CfdTypes.Side side,,) = engine.positions(account);
        uint256 oldEntryCost = engine.positionEntryCostAssetAtoms(account);
        uint256 oldLots = oldSize / CfdTypes.SIZE_QUANTUM;
        uint256 closedLots = closeSize / CfdTypes.SIZE_QUANTUM;
        risk.size = oldSize - closeSize;
        risk.entryCostAssets = oldEntryCost - oldEntryCost * closedLots / oldLots;
        uint256 cappedPrice = oraclePrice > CAP_PRICE ? CAP_PRICE : oraclePrice;
        risk.notionalAssets = (oldLots - closedLots) * cappedPrice;
        risk.pnlAssets = side == CfdTypes.Side.LONG
            ? int256(risk.entryCostAssets) - int256(risk.notionalAssets)
            : int256(risk.notionalAssets) - int256(risk.entryCostAssets);
        risk.equityAssets = int256(remainingPledgeAssets) + int256(remainingClaimsAssets) + risk.pnlAssets;
        (,, uint256 maintenanceBps,, uint256 fadBps,,,,,) = engine.riskParams();
        risk.requiredAssets = risk.notionalAssets * (engine.isFadWindow() ? fadBps : maintenanceBps) / 10_000;
    }

    function _assertInvariant_PreviewClose_EqualsSimulateCloseAtCanonicalDepth() internal view {
        uint256 oraclePrice = _previewOraclePrice();
        uint256 canonicalDepth = housePool.totalAssets();
        (,,,,,, uint256 minBountyAssets,,,) = engine.riskParams();

        for (uint256 i = 0; i < handler.actorCount(); i++) {
            address account = _account(handler.actorAt(i));
            (uint256 size, uint256 margin,,,,,) = engine.positions(account);
            if (size == 0) {
                continue;
            }

            _assertClosePreviewEquals(
                engineLens.previewClose(account, size, oraclePrice),
                engineLens.simulateClose(account, size, oraclePrice, canonicalDepth)
            );

            if (size < 2 * CfdTypes.SIZE_QUANTUM) {
                continue;
            }

            uint256[3] memory fractions = _closeFractions(size, margin, minBountyAssets);
            for (uint256 f = 0; f < 3; f++) {
                if (fractions[f] == 0 || fractions[f] >= size) {
                    continue;
                }

                _assertClosePreviewEquals(
                    engineLens.previewClose(account, fractions[f], oraclePrice),
                    engineLens.simulateClose(account, fractions[f], oraclePrice, canonicalDepth)
                );
            }
        }
    }

    function _assertInvariant_SampledPartialClosePreviewsDoNotRevert() internal view {
        uint256 oraclePrice = _previewOraclePrice();
        (,,,,,, uint256 minBountyAssets,,,) = engine.riskParams();

        for (uint256 i = 0; i < handler.actorCount(); i++) {
            address account = _account(handler.actorAt(i));
            (uint256 size, uint256 margin,,,,,) = engine.positions(account);
            if (size < 2 * CfdTypes.SIZE_QUANTUM) {
                continue;
            }

            uint256[3] memory fractions = _closeFractions(size, margin, minBountyAssets);
            for (uint256 f = 0; f < 3; f++) {
                if (fractions[f] == 0 || fractions[f] >= size) {
                    continue;
                }
                engineLens.previewClose(account, fractions[f], oraclePrice);
            }
        }
    }

    function _assertInvariant_PartialCloseInvalidOnlyForFundingOrHealth() internal view {
        uint256 oraclePrice = _previewOraclePrice();
        (,,,,,, uint256 minBountyAssets,,,) = engine.riskParams();

        for (uint256 i = 0; i < handler.actorCount(); i++) {
            address account = _account(handler.actorAt(i));
            (uint256 size, uint256 margin,,,,,) = engine.positions(account);
            if (size < 2 * CfdTypes.SIZE_QUANTUM) {
                continue;
            }

            ICfdEngineTypes.ClosePreview memory fullPreview = engineLens.previewClose(account, size, oraclePrice);
            if (!fullPreview.valid) {
                continue;
            }

            uint256[3] memory fractions = _closeFractions(size, margin, minBountyAssets);
            for (uint256 f = 0; f < 3; f++) {
                if (fractions[f] == 0 || fractions[f] >= size) {
                    continue;
                }

                ICfdEngineTypes.ClosePreview memory preview =
                    engineLens.previewClose(account, fractions[f], oraclePrice);

                if (!preview.valid) {
                    CfdTypes.CloseInvalidReason r = preview.invalidReason;
                    assertTrue(
                        r == CfdTypes.CloseInvalidReason.PartialActionChargeUncollectible
                            || r == CfdTypes.CloseInvalidReason.PartialCloseUnhealthy,
                        "A full-valid canonical partial close may fail only for action funding or residual health"
                    );
                }
            }
        }
    }

    function _assertInvariant_ImmediateOrTraderClaimSplitMatchesFreshPayout() internal view {
        uint256 oraclePrice = _previewOraclePrice();
        (,,,,,, uint256 minBountyAssets,,,) = engine.riskParams();

        for (uint256 i = 0; i < handler.actorCount(); i++) {
            address account = _account(handler.actorAt(i));
            (uint256 size, uint256 margin,,,,,) = engine.positions(account);
            if (size == 0) {
                continue;
            }

            _checkPayoutSplit(account, size, oraclePrice);

            if (size < 2 * CfdTypes.SIZE_QUANTUM) {
                continue;
            }

            uint256[3] memory fractions = _closeFractions(size, margin, minBountyAssets);
            for (uint256 f = 0; f < 3; f++) {
                if (fractions[f] == 0 || fractions[f] >= size) {
                    continue;
                }
                _checkPayoutSplit(account, fractions[f], oraclePrice);
            }
        }
    }

    function _checkPayoutSplit(
        address account,
        uint256 sizeDelta,
        uint256 oraclePrice
    ) internal view {
        ICfdEngineTypes.ClosePreview memory preview = engineLens.previewClose(account, sizeDelta, oraclePrice);

        if (!preview.valid) {
            return;
        }

        assertGe(
            preview.traderClaimBalanceAssets,
            preview.existingTraderClaimRemainingAssets,
            "Resulting trader claim must include the unconsumed existing claim"
        );
        uint256 freshTraderClaimAssets = preview.traderClaimBalanceAssets - preview.existingTraderClaimRemainingAssets;
        assertEq(preview.deferredPayoutAssets, freshTraderClaimAssets, "Deferred payout must exclude old claims");
        assertEq(
            preview.immediatePayoutAssets,
            preview.payoutToPnlPledgeAssets + preview.payoutToFreeSettlementAssets,
            "Paid cash must be partitioned by destination"
        );
        if (preview.remainingSize == 0) {
            assertEq(preview.payoutToPnlPledgeAssets, 0, "Full close cannot pledge fresh payout");
        }
        assertEq(
            preview.immediatePayoutAssets + freshTraderClaimAssets,
            preview.freshTraderPayoutAssets,
            "Fresh payout must settle immediately or become a new trader claim"
        );
        if (preview.freshTraderPayoutAssets > 0) {
            assertTrue(
                (preview.immediatePayoutAssets > 0) != (freshTraderClaimAssets > 0),
                "Fresh payout settlement modes must be mutually exclusive"
            );
        }
    }

    function _assertClosePreviewEquals(
        ICfdEngineTypes.ClosePreview memory actual,
        ICfdEngineTypes.ClosePreview memory expected
    ) internal pure {
        assertEq(actual.valid, expected.valid, "Close preview validity should match canonical simulateClose");
        assertEq(uint8(actual.invalidReason), uint8(expected.invalidReason), "Close invalid reason should match");
        assertEq(actual.executionPrice, expected.executionPrice, "Close execution price should match");
        assertEq(actual.sizeDelta, expected.sizeDelta, "Close size delta should match");
        assertEq(actual.realizedPnlAssets, expected.realizedPnlAssets, "Close realized pnl should match");
        assertEq(actual.vpiDeltaAssets, expected.vpiDeltaAssets, "Close VPI delta should match");
        assertEq(actual.vpiAssets, expected.vpiAssets, "Close VPI should match");
        assertEq(actual.executionFeeAssets, expected.executionFeeAssets, "Close execution fee should match");
        assertEq(actual.frozenSpreadAssets, expected.frozenSpreadAssets, "Close assessed frozen spread should match");
        assertEq(
            actual.frozenSpreadPaidAssets, expected.frozenSpreadPaidAssets, "Close paid frozen spread should match"
        );
        assertEq(
            actual.frozenSpreadWaivedAssets,
            expected.frozenSpreadWaivedAssets,
            "Close waived frozen spread should match"
        );
        assertEq(actual.freshTraderPayoutAssets, expected.freshTraderPayoutAssets, "Close fresh payout should match");
        assertEq(
            actual.existingTraderClaimConsumedAssets,
            expected.existingTraderClaimConsumedAssets,
            "Close trader claim consumption should match"
        );
        assertEq(
            actual.existingTraderClaimRemainingAssets,
            expected.existingTraderClaimRemainingAssets,
            "Close trader claim remainder should match"
        );
        assertEq(actual.immediatePayoutAssets, expected.immediatePayoutAssets, "Close immediate payout should match");
        assertEq(actual.payoutToPnlPledgeAssets, expected.payoutToPnlPledgeAssets, "Close pledged payout should match");
        assertEq(
            actual.payoutToFreeSettlementAssets, expected.payoutToFreeSettlementAssets, "Close free payout should match"
        );
        assertEq(actual.deferredPayoutAssets, expected.deferredPayoutAssets, "Close deferred payout should match");
        assertEq(actual.traderClaimBalanceAssets, expected.traderClaimBalanceAssets, "Close trader claim should match");
        assertEq(actual.seizedCollateralAssets, expected.seizedCollateralAssets, "Close seized collateral should match");
        assertEq(actual.remainingSize, expected.remainingSize, "Close remaining size should match");
        assertEq(actual.remainingMargin, expected.remainingMargin, "Close remaining margin should match");
        assertEq(actual.triggersDegradedMode, expected.triggersDegradedMode, "Close degraded trigger should match");
        assertEq(actual.postOpDegradedMode, expected.postOpDegradedMode, "Close post-op degraded mode should match");
        assertEq(
            actual.effectiveAssetsAfterAssets,
            expected.effectiveAssetsAfterAssets,
            "Close effective assets should match"
        );
        assertEq(actual.maxLiabilityAfterAssets, expected.maxLiabilityAfterAssets, "Close max liability should match");
    }

    function _closeFractions(
        uint256 size,
        uint256 margin,
        uint256 minBountyAssets
    ) internal pure returns (uint256[3] memory fractions) {
        uint256 sizeLots = size / CfdTypes.SIZE_QUANTUM;
        if (sizeLots < 2) {
            return fractions;
        }

        fractions[0] = CfdTypes.SIZE_QUANTUM;
        fractions[1] = (sizeLots / 2) * CfdTypes.SIZE_QUANTUM;
        // The nominal bounty scale is only a sampling landmark; health does not impose this amount as a pledge floor.
        if (margin > minBountyAssets) {
            uint256 marginDerivedLots = sizeLots * (margin - minBountyAssets) / margin;
            fractions[2] = marginDerivedLots * CfdTypes.SIZE_QUANTUM;
            if (fractions[2] == 0) {
                fractions[2] = CfdTypes.SIZE_QUANTUM;
            }
            if (fractions[2] >= size) {
                fractions[2] = (sizeLots - 1) * CfdTypes.SIZE_QUANTUM;
            }
        } else {
            fractions[2] = (sizeLots - 1) * CfdTypes.SIZE_QUANTUM;
        }
    }

    function _riskParams() internal pure returns (CfdTypes.RiskParams memory) {
        return CfdTypes.RiskParams({
            vpiFactor: 0,
            maxSkewRatio: 0.4e18,
            maintMarginBps: 100,
            initMarginBps: ((100) * 15) / 10,
            fadMarginBps: 300,
            baseCarryBps: 500,
            minBountyAssets: 1e6,
            bountyBps: 9,
            keeperShareBps: 5000,
            protocolShareBps: 0
        });
    }

    function _previewOraclePrice() internal view returns (uint256) {
        uint256 price = engine.lastMarkPrice();
        return price == 0 ? 1e8 : price;
    }

    function _account(
        address actor
    ) internal pure returns (address) {
        return actor;
    }

    /// forge-config: default.invariant.fail-on-revert = true
    /// forge-config: quick.invariant.fail-on-revert = true
    /// forge-config: ci.invariant.fail-on-revert = true
    /// forge-config: audit.invariant.fail-on-revert = true
    function invariant_ClosePreviewsMatchCanonicalSimulationAndPayoutPolicy() public view {
        _assertAllInvariants();
    }

    function _assertAllInvariants() internal view {
        _assertInvariant_ValidPartialClosePreservesExactResidualHealth();
        _assertInvariant_PreviewClose_EqualsSimulateCloseAtCanonicalDepth();
        _assertInvariant_SampledPartialClosePreviewsDoNotRevert();
        _assertInvariant_PartialCloseInvalidOnlyForFundingOrHealth();
        _assertInvariant_ImmediateOrTraderClaimSplitMatchesFreshPayout();
    }

}
