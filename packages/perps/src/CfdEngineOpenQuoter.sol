// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdMath} from "@plether/perps/CfdMath.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {ICfdEngineLens} from "@plether/perps/interfaces/ICfdEngineLens.sol";
import {ICfdEnginePlanner} from "@plether/perps/interfaces/ICfdEnginePlanner.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {CfdEnginePlanLib} from "@plether/perps/libraries/CfdEnginePlanLib.sol";
import {MarginClearinghouseAccountingLib} from "@plether/perps/libraries/MarginClearinghouseAccountingLib.sol";
import {PositionRiskAccountingLib} from "@plether/perps/libraries/PositionRiskAccountingLib.sol";
import {SolvencyAccountingLib} from "@plether/perps/libraries/SolvencyAccountingLib.sol";

/// @title CfdEngineOpenQuoter
/// @notice Stateless interval search for the largest canonical planner-valid open.
/// @dev Deployed by CfdEngineLens to keep the lens runtime within EIP-170. Like the planner, this helper trusts its
///      supplied snapshot; applications should call the lens. Only optimistic interval bounds can discard a range.
///      Exact candidates always go through the supplied planner with the original, unmodified snapshot.
contract CfdEngineOpenQuoter {

    /// @notice Maximum interval evaluations before an explicit failure instead of an unproven quote.
    uint256 public constant MAX_SEARCH_NODES = 512;

    struct Interval {
        uint256 low;
        uint256 high;
    }

    // Keep canonical probe inputs together while retaining the original snapshot separately in calldata.
    struct ProbeContext {
        ICfdEnginePlanner planner;
        CfdTypes.Order order;
        uint256 executionPrice;
    }

    struct Context {
        CfdEnginePlanTypes.RawSnapshot snap;
        uint256 price;
        uint256 marginDelta;
        uint256 currentLots;
        uint256 selectedLots;
        uint256 opposingLots;
        uint256 selectedLiability;
        uint256 opposingLiability;
        uint256 profitPerLot;
        uint256 netDepthAssets;
        int256 pricePnl;
        int256 preSkewCost;
    }

    /// @notice Quotes a global maximum, with a canonical plan and a diagnostic rejection at the next quantum.
    /// @dev A zero result includes the failed plan at the minimum notional-admissible size (one lot at zero price).
    ///      Out-of-domain margin uses a one-lot diagnostic probe before computing size bounds.
    ///      Numeric/dependency failures propagate as in previewOpen. This does not check router or terminal-book gates.
    /// @param planner Canonical planner bound to the caller's engine.
    /// @param raw Original snapshot, retained unchanged for every probe.
    /// @param order Account, side and margin budget; its size is replaced for each candidate.
    /// @param executionPrice Hypothetical execution price before capping.
    /// @return maxSizeDelta Largest valid size, or zero when the entire feasible domain is empty.
    /// @return delta Canonical plan for the maximum, or the minimum candidate on a zero quote.
    /// @return limitingReason Next-quantum rejection, or the diagnostic plan's rejection on a zero quote.
    function quote(
        ICfdEnginePlanner planner,
        CfdEnginePlanTypes.RawSnapshot calldata raw,
        CfdTypes.Order memory order,
        uint256 executionPrice
    )
        external
        pure
        returns (
            uint256 maxSizeDelta,
            CfdEnginePlanTypes.OpenDelta memory delta,
            CfdEnginePlanTypes.OpenRevertCode limitingReason
        )
    {
        ProbeContext memory probe = ProbeContext(planner, order, executionPrice);
        return _quote(raw, probe);
    }

    function _quote(
        CfdEnginePlanTypes.RawSnapshot calldata raw,
        ProbeContext memory probe
    )
        private
        pure
        returns (
            uint256 maxSizeDelta,
            CfdEnginePlanTypes.OpenDelta memory delta,
            CfdEnginePlanTypes.OpenRevertCode limitingReason
        )
    {
        // The planner rejects this margin domain before carry, skew or funding checks. Preserve that typed
        // result before bound construction casts/adds the budget. One lot is sufficient for this size-independent check.
        if (probe.order.marginDelta > uint256(type(int256).max)) {
            delta = _probe(raw, probe, 1);
            return (0, delta, delta.revertCode);
        }
        uint256 price = Math.min(probe.executionPrice, raw.capPrice);
        uint256 currentLots = raw.position.size / CfdTypes.SIZE_QUANTUM;
        uint256 minimumLots = price == 0
            ? currentLots + 1
            : Math.mulDiv(raw.riskParams.minBountyAssets, 10_000, price * raw.riskParams.bountyBps, Math.Rounding.Ceil);
        uint256 low = minimumLots > currentLots ? minimumLots - currentLots : 1;

        // Calldata-to-memory copies isolate the bound projection from every canonical planner probe.
        CfdEnginePlanTypes.RawSnapshot memory projected = raw;
        bool carryCollectible = CfdEnginePlanLib.projectOpenCarry(projected);
        if (
            price == 0 || !carryCollectible || projected.degradedMode
                || PositionRiskAccountingLib.computeNetPoolDepthAssets(
                        projected.poolAssets,
                        projected.totalTraderClaimBalanceAssets,
                        projected.totalPositiveVpiAccruedAssets
                    ) == 0 || (projected.position.size > 0 && projected.position.side != probe.order.side)
                || projected.vpiRebateReserveAssets < _negativeReserve(projected.position.vpiAccrued)
        ) {
            delta = _probe(raw, probe, low);
            return (0, delta, delta.revertCode);
        }

        Context memory ctx = _context(projected, probe.order, price);
        // planOpen locks only the order margin left after carry that pledge and other free cash could not pay.
        ctx.marginDelta = CfdEnginePlanLib.openMarginAfterCarry(
            raw.accountBuckets.freeSettlementAssets, projected.accountBuckets.freeSettlementAssets, ctx.marginDelta
        );
        return _search(raw, probe, ctx, low, _upperBound(ctx));
    }

    function _search(
        CfdEnginePlanTypes.RawSnapshot calldata raw,
        ProbeContext memory probe,
        Context memory ctx,
        uint256 low,
        uint256 high
    )
        private
        pure
        returns (
            uint256 maxSizeDelta,
            CfdEnginePlanTypes.OpenDelta memory delta,
            CfdEnginePlanTypes.OpenRevertCode limitingReason
        )
    {
        if (high >= low) {
            // An ABI size has at most 190 lot bits (uint256 / 1e20). Right-first bisection therefore needs at most
            // 191 pending intervals, regardless of the number of nodes visited or the shape of planner validity.
            Interval[192] memory pending;
            uint256 count = 1;
            uint256 visited = 0;
            pending[0] = Interval(low, high);
            while (count > 0) {
                if (++visited > MAX_SEARCH_NODES) {
                    revert ICfdEngineLens.CfdEngineLens__QuoteSearchLimitExceeded();
                }
                Interval memory range = pending[--count];
                if (!_mayContainValid(ctx, range.low, range.high)) {
                    continue;
                }
                delta = _probe(raw, probe, range.high);
                if (delta.valid) {
                    maxSizeDelta = range.high * CfdTypes.SIZE_QUANTUM;
                    CfdEnginePlanTypes.OpenDelta memory next = _probe(raw, probe, range.high + 1);
                    return (maxSizeDelta, delta, next.revertCode);
                }
                // Only this single tested endpoint is known to fail. Both remaining halves stay in the search.
                if (range.low < range.high) {
                    uint256 last = range.high - 1;
                    uint256 mid = range.low + (last - range.low) / 2;
                    pending[count++] = Interval(range.low, mid);
                    if (mid < last) {
                        pending[count++] = Interval(mid + 1, last);
                    }
                }
            }
        }
        delta = _probe(raw, probe, low);
        return (0, delta, delta.revertCode);
    }

    function _probe(
        CfdEnginePlanTypes.RawSnapshot calldata raw,
        ProbeContext memory probe,
        uint256 lots
    ) private pure returns (CfdEnginePlanTypes.OpenDelta memory) {
        probe.order.sizeDelta = lots * CfdTypes.SIZE_QUANTUM;
        return probe.planner.planOpen(raw, probe.order, probe.executionPrice);
    }

    function _context(
        CfdEnginePlanTypes.RawSnapshot memory snap,
        CfdTypes.Order memory order,
        uint256 price
    ) private pure returns (Context memory ctx) {
        ctx.snap = snap;
        ctx.netDepthAssets = PositionRiskAccountingLib.computeNetPoolDepthAssets(
            snap.poolAssets, snap.totalTraderClaimBalanceAssets, snap.totalPositiveVpiAccruedAssets
        );
        ctx.price = price;
        ctx.marginDelta = order.marginDelta;
        ctx.currentLots = snap.position.size / CfdTypes.SIZE_QUANTUM;
        bool isLong = order.side == CfdTypes.Side.LONG;
        CfdEnginePlanTypes.SideSnapshot memory selected = isLong ? snap.longSide : snap.shortSide;
        CfdEnginePlanTypes.SideSnapshot memory opposing = isLong ? snap.shortSide : snap.longSide;
        ctx.selectedLots = selected.openInterest / CfdTypes.SIZE_QUANTUM;
        ctx.opposingLots = opposing.openInterest / CfdTypes.SIZE_QUANTUM;
        ctx.selectedLiability = selected.maxProfitAssets;
        ctx.opposingLiability = opposing.maxProfitAssets;
        ctx.profitPerLot = isLong ? price : snap.capPrice - price;
        (bool profit, uint256 pnl) = CfdMath.calculateExactPnl(
            ctx.currentLots, snap.positionEntryCostAssetAtoms, order.side, price, snap.capPrice
        );
        ctx.pricePnl = profit ? SafeCast.toInt256(pnl) : -SafeCast.toInt256(pnl);
        ctx.preSkewCost = SafeCast.toInt256(_skewCost(ctx, _skew(ctx, 0)));
    }

    /// @dev Pledge can grow by at most marginDelta plus released liquidation reserve. Exact price PnL is unchanged.
    ///      Invert FLOOR(notional * IM / BPS) < equity using CEIL(equity * BPS / denominator) - 1.
    ///      Skew uses the carry-projected depth. Healing exceptions still cannot finish above opposing OI + the cap.
    function _upperBound(
        Context memory ctx
    ) private pure returns (uint256 high) {
        // Every planner-valid open must fit P+C into the terminal book's uint144 field. Cap the optimistic
        // collateral bound accordingly; a near-int256 budget plus existing pledge must not overflow the cast.
        uint256 collateralCeiling = Math.min(
            ctx.snap.position.margin + ctx.marginDelta + ctx.snap.traderClaimBalanceForAccount, type(uint144).max
        );
        uint256 minReserve = ctx.snap.riskParams.minBountyAssets;
        if (ctx.snap.liquidationReserveAssets > minReserve) {
            collateralCeiling += Math.min(
                ctx.snap.liquidationReserveAssets - minReserve, type(uint144).max - collateralCeiling
            );
        }
        int256 equity = SafeCast.toInt256(collateralCeiling - ctx.snap.protectedPositionMarginAssets) + ctx.pricePnl;
        if (equity <= 0) {
            return 0;
        }
        uint256 maxTotalLots =
            Math.mulDiv(uint256(equity), 10_000, ctx.price * ctx.snap.riskParams.initMarginBps, Math.Rounding.Ceil) - 1;
        // New pledge can increase by at most marginDelta, so liquidationReserveAfter <= liquidationReserveBefore + marginDelta.
        (bool reserveCapFits, uint256 maxLiqReserve) = Math.tryAdd(ctx.snap.liquidationReserveAssets, ctx.marginDelta);
        if (reserveCapFits && maxLiqReserve < type(uint144).max) {
            uint256 maxReserveTotalLots = Math.mulDiv(
                maxLiqReserve + 1, 10_000, ctx.price * ctx.snap.riskParams.bountyBps, Math.Rounding.Ceil
            ) - 1;
            maxTotalLots = Math.min(maxTotalLots, maxReserveTotalLots);
        }
        if (maxTotalLots <= ctx.currentLots) {
            return 0;
        }
        high = Math.min(maxTotalLots - ctx.currentLots, type(uint256).max / CfdTypes.SIZE_QUANTUM - ctx.currentLots);
        uint256 maxSkew = Math.mulDiv(ctx.netDepthAssets, ctx.snap.riskParams.maxSkewRatio, 1e18);
        uint256 maxSelectedLots = ctx.opposingLots + maxSkew / ctx.price;
        if (maxSelectedLots <= ctx.selectedLots) {
            return 0;
        }
        high = Math.min(high, maxSelectedLots - ctx.selectedLots);
    }

    /// @dev Conservative interval arithmetic, NOT a monotonicity assumption about planOpen.valid:
    ///      - the VPI extrema come from the min/max absolute skew, including zero when the interval crosses balance;
    ///      - fees, liquidation reserves, margin requirements and added liability are minimized at low;
    ///      - minimum action cost and maximum reserve release overestimate affordable pledge and free cash;
    ///      - maximum VPI and the fee ceiling bound cash before any pool-funded fee top-up;
    ///        minimum VPI minimizes the positive accrued reserve.
    ///      Combining incompatible optimistic extrema can retain extra intervals but cannot discard a valid size.
    ///      Each retained endpoint is tested with the exact canonical planner.
    function _mayContainValid(
        Context memory ctx,
        uint256 low,
        uint256 high
    ) private pure returns (bool) {
        (int256 minVpi, int256 maxVpi) = _vpiBounds(ctx, low, high);
        if (!_mayMeetMarginRequirements(ctx, low, minVpi, maxVpi)) {
            return false;
        }

        uint256 maxCash = ctx.snap.poolCashAssets;
        if (maxVpi >= 0) {
            maxCash += uint256(maxVpi);
        } else {
            // The planner nets the execution fee against the rebate before spending pool cash. A later top-up
            // can only reduce cash. Use the fee at the upper lot bound to keep this estimate optimistic.
            uint256 feeCeiling = Math.mulDiv(high * ctx.price, ctx.snap.executionFeeBps, 10_000);
            uint256 rebate = uint256(-maxVpi);
            uint256 debit = rebate > feeCeiling ? rebate - feeCeiling : 0;
            maxCash = maxCash > debit ? maxCash - debit : 0;
        }
        uint256 oldPositiveVpi = ctx.snap.position.vpiAccrued > 0 ? uint256(ctx.snap.position.vpiAccrued) : 0;
        (bool reserveFits, uint256 minimumPositiveVpi) = Math.tryAdd(
            ctx.snap.totalPositiveVpiAccruedAssets - oldPositiveVpi,
            _positiveAccrualAfterDelta(ctx.snap.position.vpiAccrued, minVpi)
        );
        if (!reserveFits) {
            return false;
        }
        uint256 maxEffective = PositionRiskAccountingLib.computeNetPoolDepthAssets(
            maxCash, ctx.snap.totalTraderClaimBalanceAssets, minimumPositiveVpi
        );
        uint256 minLiability = Math.max(ctx.selectedLiability + low * ctx.profitPerLot, ctx.opposingLiability);
        return
            SolvencyAccountingLib.hasRequiredSettlementBuffer(maxEffective, minLiability, ctx.snap.settlementBufferBps);
    }

    /// @dev Computes max(accrued + delta, 0) without a potentially overflowing signed addition. Both positive
    ///      operands fit int256, so their unsigned sum fits uint256 even when the planner would reject the signed sum.
    function _positiveAccrualAfterDelta(
        int256 accrued,
        int256 delta
    ) private pure returns (uint256) {
        if (delta >= 0) {
            if (accrued >= 0) {
                return uint256(accrued) + uint256(delta);
            }
            uint256 negativeAccrual = uint256(-(accrued + 1)) + 1;
            return uint256(delta) > negativeAccrual ? uint256(delta) - negativeAccrual : 0;
        }
        if (accrued <= 0) {
            return 0;
        }
        uint256 negativeDelta = uint256(-(delta + 1)) + 1;
        return uint256(accrued) > negativeDelta ? uint256(accrued) - negativeDelta : 0;
    }

    function _optimisticCostPlan(
        Context memory ctx,
        uint256 low,
        int256 minVpi,
        int256 maxVpi
    ) private pure returns (MarginClearinghouseAccountingLib.OpenCostPlan memory cost, uint256 minVpiReserve) {
        uint256 feeFloor = Math.mulDiv(low * ctx.price, ctx.snap.executionFeeBps, 10_000);
        int256 minCost = minVpi + SafeCast.toInt256(feeFloor);
        minVpiReserve = _negativeReserve(ctx.snap.position.vpiAccrued + maxVpi);
        uint256 maxRelease =
            ctx.snap.vpiRebateReserveAssets > minVpiReserve ? ctx.snap.vpiRebateReserveAssets - minVpiReserve : 0;

        IMarginClearinghouse.AccountAssetBuckets memory buckets = ctx.snap.accountBuckets;
        // Copy this nested struct before changing it: memory assignment alone aliases the search context.
        buckets = abi.decode(abi.encode(buckets), (IMarginClearinghouse.AccountAssetBuckets));
        buckets.otherLockedMarginAssets -= maxRelease;
        buckets.totalLockedMarginAssets -= maxRelease;
        buckets.freeSettlementAssets = buckets.settlementBalanceAssets > buckets.totalLockedMarginAssets
            ? buckets.settlementBalanceAssets - buckets.totalLockedMarginAssets
            : 0;
        cost = MarginClearinghouseAccountingLib.planOpenCostApplication(buckets, ctx.marginDelta, minCost);
    }

    function _mayMeetMarginRequirements(
        Context memory ctx,
        uint256 low,
        int256 minVpi,
        int256 maxVpi
    ) private pure returns (bool) {
        (bool affordable, uint256 maxMargin, uint256 totalNotionalFloor) =
            _maxAffordableMargin(ctx, low, minVpi, maxVpi);
        if (!affordable) {
            return false;
        }
        int256 maxEquity = SafeCast.toInt256(
            maxMargin - ctx.snap.protectedPositionMarginAssets + ctx.snap.traderClaimBalanceForAccount
        ) + ctx.pricePnl;
        uint256 minInitial = Math.max(
            Math.mulDiv(totalNotionalFloor, ctx.snap.riskParams.initMarginBps, 10_000),
            ctx.snap.riskParams.minBountyAssets
        );
        uint256 activeMarginBps =
            ctx.snap.isFadWindow ? ctx.snap.riskParams.fadMarginBps : ctx.snap.riskParams.maintMarginBps;
        uint256 minMaintenance = Math.mulDiv(totalNotionalFloor, activeMarginBps, 10_000);
        return maxEquity > SafeCast.toInt256(minInitial) && maxEquity > SafeCast.toInt256(minMaintenance);
    }

    function _maxAffordableMargin(
        Context memory ctx,
        uint256 low,
        int256 minVpi,
        int256 maxVpi
    ) private pure returns (bool affordable, uint256 maxMargin, uint256 totalNotionalFloor) {
        (bool pledgeAffordable, uint256 maxNetNewPledge) = _maxNetNewPledge(ctx, low, minVpi, maxVpi);
        if (!pledgeAffordable) {
            return (false, 0, 0);
        }

        totalNotionalFloor = (ctx.currentLots + low) * ctx.price;
        uint256 minLiquidationReserve = Math.max(
            Math.mulDiv(totalNotionalFloor, ctx.snap.riskParams.bountyBps, 10_000), ctx.snap.riskParams.minBountyAssets
        );
        uint256 minReserveIncrease = minLiquidationReserve > ctx.snap.liquidationReserveAssets
            ? minLiquidationReserve - ctx.snap.liquidationReserveAssets
            : 0;
        if (minReserveIncrease > maxNetNewPledge) {
            return (false, 0, totalNotionalFloor);
        }
        maxMargin = ctx.snap.position.margin + maxNetNewPledge - minReserveIncrease;
        if (ctx.snap.liquidationReserveAssets > minLiquidationReserve) {
            maxMargin += ctx.snap.liquidationReserveAssets - minLiquidationReserve;
        }
        return (true, maxMargin, totalNotionalFloor);
    }

    function _maxNetNewPledge(
        Context memory ctx,
        uint256 low,
        int256 minVpi,
        int256 maxVpi
    ) private pure returns (bool affordable, uint256 maxNetNewPledge) {
        bool minVpiIncreases;
        {
            (MarginClearinghouseAccountingLib.OpenCostPlan memory cost, uint256 minVpiReserve) =
                _optimisticCostPlan(ctx, low, minVpi, maxVpi);
            if (cost.insufficientFreeEquity) {
                return (false, 0);
            }

            uint256 minVpiIncrease =
                minVpiReserve > ctx.snap.vpiRebateReserveAssets ? minVpiReserve - ctx.snap.vpiRebateReserveAssets : 0;
            minVpiIncreases = minVpiIncrease > 0;
            uint256 minVpiFromPledge = CfdEnginePlanLib.vpiReserveFromNewPledge(cost, minVpiIncrease);
            uint256 maxNewPledge = cost.resultingPositionMarginAssets - ctx.snap.position.margin;
            if (minVpiFromPledge > maxNewPledge) {
                return (false, 0);
            }
            maxNetNewPledge = maxNewPledge - minVpiFromPledge;
        }

        // Coupled VPI-rebate/reserve bound: for any single size in [low, high], a negative VPI rebate cannot fund
        // fees or reserves beyond existing positive accrual plus excess VPI reserve because the -vpi terms cancel.
        uint256 coupledPledgeCost = _coupledPledgeCost(ctx, low);
        if (coupledPledgeCost > ctx.marginDelta) {
            // Only a non-rebating point (vpi >= -cushion and vpi + fee >= marginDelta, leaving newPledge == 0) can pass.
            if (minVpiIncreases) {
                return (false, 0);
            }
            return (true, 0);
        }
        return (true, Math.min(maxNetNewPledge, ctx.marginDelta - coupledPledgeCost));
    }

    function _coupledPledgeCost(
        Context memory ctx,
        uint256 low
    ) private pure returns (uint256) {
        uint256 feeFloor = Math.mulDiv(low * ctx.price, ctx.snap.executionFeeBps, 10_000);
        uint256 cushion = _vpiReserveCushion(ctx.snap.position.vpiAccrued, ctx.snap.vpiRebateReserveAssets);
        return feeFloor > cushion ? feeFloor - cushion : 0;
    }

    function _vpiBounds(
        Context memory ctx,
        uint256 low,
        uint256 high
    ) private pure returns (int256 minVpi, int256 maxVpi) {
        uint256 lowSkew = _skew(ctx, low);
        uint256 highSkew = _skew(ctx, high);
        uint256 minSkew = Math.min(lowSkew, highSkew);
        if (ctx.selectedLots + low <= ctx.opposingLots && ctx.selectedLots + high >= ctx.opposingLots) {
            minSkew = 0;
        }
        minVpi = SafeCast.toInt256(_skewCost(ctx, minSkew)) - ctx.preSkewCost;
        maxVpi = SafeCast.toInt256(_skewCost(ctx, Math.max(lowSkew, highSkew))) - ctx.preSkewCost;
    }

    function _skew(
        Context memory ctx,
        uint256 lots
    ) private pure returns (uint256) {
        uint256 selected = ctx.selectedLots + lots;
        return (selected > ctx.opposingLots ? selected - ctx.opposingLots : ctx.opposingLots - selected) * ctx.price;
    }

    function _skewCost(
        Context memory ctx,
        uint256 skew
    ) private pure returns (uint256) {
        return CfdMath.getSkewCost(skew, ctx.netDepthAssets, ctx.snap.riskParams.vpiFactor);
    }

    function _vpiReserveCushion(
        int256 vpiAccrued,
        uint256 vpiReserve
    ) private pure returns (uint256) {
        if (vpiAccrued >= 0) {
            (bool ok, uint256 sum) = Math.tryAdd(uint256(vpiAccrued), vpiReserve);
            return ok ? sum : type(uint256).max;
        }
        return vpiReserve - _negativeReserve(vpiAccrued);
    }

    function _negativeReserve(
        int256 vpi
    ) private pure returns (uint256) {
        return vpi < 0 ? uint256(-(vpi + 1)) + 1 : 0;
    }

}
