// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";

/// @notice Keeper-facing order, liquidation, and LP epoch settlement surface for the simplified product API.
interface IPerpsKeeper {

    function expireOrder(
        uint64 orderId
    ) external returns (OrderV3Types.ExecutionResult memory);

    /// @notice Clears expired or configuration-invalid orders by id, including non-head orders.
    /// @dev Ineligible, duplicate, and already terminal ids are skipped. Each eligible item uses the ordinary
    ///      reservation, bounty, protection, and receipt path. A failed item settlement stops without rolling back
    ///      prior items.
    ///      Risk-off precedence still applies to an otherwise eligible order.
    /// @param orderIds Candidate ids in caller-selected order, bounded by the smaller of 64 and maxPruneOrdersPerCall.
    /// @return nextIndex First unattempted id index, or orderIds.length when all were considered.
    /// @return cleared Number of orders made terminal by this call.
    function clearInvalidOrders(
        uint64[] calldata orderIds
    ) external returns (uint256 nextIndex, uint256 cleared);

    /// @notice Permissionlessly executes an eligible delayed order using router-validated oracle data.
    /// @dev Risk-off, expiry, and pinned-config mismatch are checked before oracle work. Slippage and exact-shape typed
    ///      planner/policy rejections terminally fail with canonical receipts. Close-only, MEV, gas, mark ordering, and
    ///      unknown, panic, empty, or malformed failures leave the order pending. The return value is machine-readable.
    /// @param orderId Queue-head id to execute, or a later committed id used as the terminal-head cleanup bound
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover all Pyth fees used by the call
    function executeOrder(
        uint64 orderId,
        bytes[] calldata pythUpdateData
    ) external payable returns (OrderV3Types.ExecutionResult memory result);

    /// @notice Permissionlessly processes consecutive eligible FIFO orders through an inclusive committed id bound.
    /// @dev Each prepared item executes in an independent Router rollback frame. Retryable item/receipt failures stop
    ///      without undoing prior progress; Oracle/Pyth preparation remains batch-atomic outside that frame. Cleanup
    ///      caps report `CleanupLimit`; terminal outcomes are finalized in the lifecycle book. The return value reports
    ///      the next live order, terminal count, and exact stop reason.
    /// @param maxOrderId Last committed order id the batch may process; must be at or after the current head and below
    ///        the next unassigned commit id
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover cumulative Pyth fees used by the batch
    function executeOrderBatch(
        uint64 maxOrderId,
        bytes[] calldata pythUpdateData
    ) external payable returns (OrderV3Types.BatchResult memory result);

    /// @notice Permissionlessly refunds one pending open invalidated by the persistent risk-off cutoff.
    /// @dev This oracle-independent path accepts no ETH, may remove a non-head order, refunds all remaining margin and
    ///      bounty to the submitting account's free internal settlement, and pays no cleaner reward.
    /// @param orderId Pending pre-cutoff open to refund and terminally fail.
    function clearRiskOffOrder(
        uint64 orderId
    ) external;

    /// @notice Atomically refreshes the pool-accounting mark and settles matured LP epochs against that exact mark.
    /// @dev Permissionless and available while the router admin is paused. The router forwards exactly the quoted Pyth
    ///      fee, installs the validated neutral mark in the engine, invokes the Router-bound HousePool settlement path,
    ///      and then refunds unused ETH. Any failure rolls back the oracle update, mark update, and LP settlement.
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover the Pyth update fee.
    function settleLpEpoch(
        bytes[] calldata pythUpdateData
    ) external payable;

    /// @notice Liquidates an unsafe account using fresh oracle data.
    /// @dev Permissionless and available while paused. Uses an account-adverse price. Cutoff-invalid opens are refunded
    ///      before the solvency check; liquidation forfeits unpaid position-protection trigger bounties and fails and
    ///      unlinks queued close orders. Funded queued open orders retain their margin and bounty and remain eligible
    ///      to execute after liquidation, while the engine-planned liquidation bounty is credited to the caller's
    ///      clearinghouse account. The oracle refunds ETH above the Pyth fee to the caller or defers it as a
    ///      caller-claimable balance if transfer fails.
    /// @param account Canonical account whose live position is tested and liquidated
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover the Pyth update fee
    function executeLiquidation(
        address account,
        bytes[] calldata pythUpdateData
    ) external payable;

    /// @notice Attempts up to 256 account liquidations using one shared Pyth update and neutral mark refresh.
    /// @dev Each account executes in an independent rollback frame. No-position and solvent accounts are skipped, while
    ///      unexpected account-local failures are reported without reverting earlier successes. The original caller
    ///      receives each successful engine-planned bounty. Low gas or an empty item revert leaves the returned index
    ///      unattempted. The limit bounds candidates rather than guaranteed executions in one transaction; resume by
    ///      submitting the suffix at `nextIndex` with a fresh Pyth update.
    /// @param accounts Candidate accounts, in keeper-selected processing order.
    /// @param pythUpdateData Pyth price update blobs; `msg.value` funds one shared update.
    /// @return nextIndex First unattempted account index, or `accounts.length` when every account was attempted.
    function executeLiquidationBatch(
        address[] calldata accounts,
        bytes[] calldata pythUpdateData
    ) external payable returns (uint256 nextIndex);

}
