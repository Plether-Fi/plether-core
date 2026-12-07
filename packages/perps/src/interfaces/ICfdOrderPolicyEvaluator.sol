// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";

/// @title ICfdOrderPolicyEvaluator
/// @notice Stateless authoritative planning, normalization, and financial-policy checks for V3 delayed orders.
/// @dev `assessCommittedOrder` resolves authenticated lifecycle authority. `assessOrder` is non-authoritative simulation. The pure entrypoints accept a supplied snapshot and delta for
///      deterministic simulation. Planner business-rule failures retain the existing `CfdEngine__TypedOrderFailure`
///      selector so Router classification remains stable. settlement token values use 6 decimals, prices use 8 decimals, and
///      position sizes use 18 decimals.
interface ICfdOrderPolicyEvaluator {

    /// @notice Checks the live planner result and the opening order's own funding at the Router's reference mark.
    /// @dev Called by the Router, which supplies its configured engine, lens and oracle through its getters.
    function validateOpenCommit(
        address account,
        OrderV3Types.OrderRequest calldata request,
        uint256 commitPrice,
        uint256 executionBountyAssets
    ) external view;

    error CfdOrderPolicyEvaluator__CommittedPolicyChanged(uint64 orderId);

    error CfdOrderPolicyEvaluator__ReservationMismatch(uint64 orderId);

    /// @notice Opening order target price does not satisfy the configured minimum tolerance band around the commit mark.
    /// @param targetPrice Caller-supplied directional target price (8 decimals).
    /// @param requiredBound Directional target-price boundary required by `minOpenSlippageToleranceBps` (8 decimals).
    error CfdOrderPolicyEvaluator__SlippageToleranceTooTight(uint256 targetPrice, uint256 requiredBound);
    function assessCommittedOrder(
        address engine,
        uint64 orderId,
        address executor,
        uint256 executionPrice
    ) external view returns (OrderV3Types.ExecutionAssessment memory assessment);

    /// @notice Assesses a committed opening order under a hypothetical pending-queue OI and close-payout shift.
    /// @dev Used by commit-time tolerance-band validation so earlier pending opens and closes cannot make an
    ///      admitted open fail VPI, skew, solvency, margin, or financial-bound checks only if they fill.
    function assessCommittedOpenWithPendingShift(
        address engine,
        uint64 orderId,
        uint256 executionPrice,
        uint256 extraSameOi,
        uint256 reducedOppOi,
        uint256 pendingClosePayoutAssets
    ) external view returns (OrderV3Types.ExecutionAssessment memory assessment);

    /// @notice A planner returned `OK` without producing a valid delta.
    error CfdOrderPolicyEvaluator__InvalidPlannerResult();

    /// @notice Planned settlement cannot back the terminal bounty debit, including self-execution.
    /// @dev An accounting invariant failure, not a terminal user-policy failure. Routers must leave the order pending.
    error CfdOrderPolicyEvaluator__InsufficientBountyBacking(uint256 settlementAssets, uint256 bountyAssets);

    /// @notice Authoritative market state selected a regime outside the order's allowed mode mask.
    /// @param mode Actual execution regime.
    /// @param allowedExecutionModes Caller-authorized LIVE=1, FAD=2, FROZEN=4 mask.
    error CfdOrderPolicyEvaluator__ExecutionModeDisallowed(
        OrderV3Types.ExecutionMode mode, uint8 allowedExecutionModes
    );

    /// @notice A normalized value violated the inclusive maximum or minimum identified by `constraint`.
    /// @dev Maximum kinds fail when `actual > limit`; minimum kinds fail when `actual < limit`. Negative position
    ///      equity always fails `PostPositionEquity` with zero-valued evidence. Exact zero can pass a zero equity floor
    ///      but then fails `PostLeverage` while a position remains.
    error CfdOrderPolicyEvaluator__ConstraintViolation(
        OrderV3Types.ConstraintKind constraint, uint256 actual, uint256 limit
    );

    /// @notice Reads Engine state, calls one open/close planning entrypoint, and enforces caller financial bounds.
    /// @dev `executor` is explicit because a bounty paid back to `order.account` is a gross debit but has no net effect
    ///      on that account's settlement balance. The supplied Engine and its configured dependencies are read-only;
    ///      this evaluator has no storage and performs no writes. Before assessing a pending open, the caller must
    ///      release that order's committed-margin classification through a no-carry path so the planner does not
    ///      require the same `marginDelta` twice. A caller that subsequently asks the Engine to apply the order must
    ///      preserve the same price, depth, and protocol state between both calls. The order's bounty
    ///      must already be reserved. For a prospective close, use CfdClosePreview.previewClose instead.
    function assessOrder(
        address engine,
        CfdTypes.Order calldata order,
        address executor,
        uint256 currentOraclePrice,
        uint256 poolDepthAssets,
        OrderV3Types.ExecutionBounds calldata bounds,
        uint256 executionBountyAssets
    ) external view returns (OrderV3Types.ExecutionAssessment memory assessment);

    /// @notice Normalizes and validates a successful open/increase plan.
    /// @dev Treats the bounty as leaving the account. Use `assessOrder` when the executor may equal the account.
    function evaluateOpen(
        CfdEnginePlanTypes.RawSnapshot calldata snapshot,
        CfdEnginePlanTypes.OpenDelta calldata delta,
        OrderV3Types.ExecutionBounds calldata bounds,
        uint256 executionBountyAssets
    ) external pure returns (OrderV3Types.ExecutionAssessment memory assessment);

    /// @notice Normalizes and validates a successful close/decrease plan.
    /// @dev Treats the bounty as leaving the account. Use `assessOrder` when the executor may equal the account.
    function evaluateClose(
        CfdEnginePlanTypes.RawSnapshot calldata snapshot,
        CfdEnginePlanTypes.CloseDelta calldata delta,
        OrderV3Types.ExecutionBounds calldata bounds,
        uint256 executionBountyAssets
    ) external pure returns (OrderV3Types.ExecutionAssessment memory assessment);

}
