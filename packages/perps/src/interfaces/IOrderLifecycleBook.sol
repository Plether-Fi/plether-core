// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";

/// @title Immutable V3 order lifecycle book
/// @notice Permanent idempotency records and authenticated terminal receipts for delayed orders.
interface IOrderLifecycleBook {

    error OrderLifecycleBook__InvalidCommitmentEffects();

    error OrderLifecycleBook__CommitmentBoundExceeded(
        OrderV3Types.ConstraintKind constraint, uint256 actual, uint256 limit
    );

    /// @notice Records close effects or reconciles open custody across both reservation hooks.
    function recordCommitment(
        uint64 orderId,
        CfdEnginePlanTypes.CloseCommitment calldata effects,
        bool isClose
    ) external;

    /// @notice Records the Router's close-admission commitment for a pending order.
    /// @param orderId Pending order whose commitment is recorded.
    /// @param effects Carry and bounty effects returned by the Engine.
    function recordCommitment(
        uint64 orderId,
        CfdEnginePlanTypes.CloseCommitment calldata effects
    ) external;

    /// @notice A pending order's bounty reservation differs from its committed funding.
    error OrderLifecycleBook__BountyFundingMismatch(uint64 orderId);

    /// @notice Authenticates the pending order's clearinghouse bounty reservation and committed funding.
    function validateBountyFunding(
        uint64 orderId
    ) external view;

    /// @notice A mutation was attempted by an address other than the immutable Router.
    error OrderLifecycleBook__Unauthorized();
    /// @notice An immutable protocol dependency was configured as the zero address.
    error OrderLifecycleBook__ZeroDependency();
    /// @notice A pending registration supplied the zero account address.
    error OrderLifecycleBook__ZeroAccount();
    /// @notice A pending registration supplied the reserved zero order identifier.
    error OrderLifecycleBook__ZeroOrderId();
    /// @notice A pending registration supplied the reserved zero client identifier.
    error OrderLifecycleBook__ZeroClientOrderId();
    /// @notice A client id was previously committed to a different intent.
    error OrderLifecycleBook__ClientIdConflict(
        address account, bytes32 clientOrderId, bytes32 existingIntentHash, bytes32 suppliedIntentHash
    );
    /// @notice A fresh request used the public client-id namespace for an internal intent, or vice versa.
    error OrderLifecycleBook__ClientIdDomainMismatch(bytes32 clientOrderId, bool protocolIntent);
    /// @notice An order id already has a pending or terminal lifecycle record.
    error OrderLifecycleBook__OrderIdAlreadyUsed(uint64 orderId);
    /// @notice The actual quoted bounty exceeds the user's committed maximum.
    error OrderLifecycleBook__ExecutionBountyAboveBound(uint256 actualBountyAssets, uint256 maximumBountyAssets);
    /// @notice A finalization referenced an order that is not pending.
    error OrderLifecycleBook__OrderNotPending(uint64 orderId);
    /// @notice A protection-attempt marker referenced a missing or externally pinned pending intent.
    error OrderLifecycleBook__InvalidProtectionAttempt(uint64 orderId);
    /// @notice A pending order was already registered as a position-protection execution attempt.
    error OrderLifecycleBook__ProtectionAttemptAlreadyRegistered(uint64 orderId);
    /// @notice Receipt identity or its pinned configuration differs from the pending intent.
    error OrderLifecycleBook__ReceiptIdentityMismatch(uint64 orderId);
    /// @notice A receipt supplied an impossible terminal status/reason combination.
    error OrderLifecycleBook__InvalidTerminalOutcome();
    /// @notice The chain's terminal block number or timestamp cannot fit the canonical receipt encoding.
    error OrderLifecycleBook__TerminalClockOverflow();

    /// @notice Emitted once after a previously unused client id becomes pending.
    event IntentRegistered(
        uint64 indexed orderId,
        address indexed account,
        bytes32 indexed clientOrderId,
        bytes32 intentHash,
        uint256 executionBountyAssets,
        OrderV3Types.OrderRequest request,
        OrderV3Types.OrderTiming timing
    );

    /// @notice Emitted after the Router authenticates a pending internal intent as a position-protection attempt.
    event ProtectionAttemptRegistered(uint64 indexed orderId);

    /// @notice Canonical fixed-shape evidence for one terminal order.
    /// @dev The receipt hash commits to the complete receipt, terminal clock, chain, Book, and Router.
    event OrderFinalized(
        uint64 indexed orderId,
        address indexed account,
        bytes32 indexed clientOrderId,
        bytes32 receiptHash,
        uint64 terminalBlock,
        uint64 terminalTime,
        OrderV3Types.OrderReceipt receipt
    );

    function ROUTER() external view returns (address);

    function ENGINE() external view returns (address);

    function CLEARINGHOUSE() external view returns (address);

    function HOUSE_POOL() external view returns (address);

    function INTENT_TYPEHASH() external view returns (bytes32);

    function RECEIPT_TYPEHASH() external view returns (bytes32);

    function CONFIG_SCHEMA_HASH() external view returns (bytes32);

    /// @notice Whether a pending public close qualified at submission only under the full-exit exemption.
    function closeRequiresFullExit(
        uint64 orderId
    ) external view returns (bool);

    /// @notice Commit-time skew cap recorded for a pending open order; zero for closes or unset intents.
    function openCommitMaxSkewAssets(
        uint64 orderId
    ) external view returns (uint256);

    /// @notice Hashes every mutable execution-critical integration and finalized admin version.
    function currentExecutionConfigHash() external view returns (bytes32 configHash);

    /// @notice Computes the canonical account-scoped intent hash.
    function hashOrderRequest(
        address account,
        OrderV3Types.OrderRequest calldata request
    ) external view returns (bytes32 intentHash);

    /// @notice Resolves a request before current-state commit validation.
    function resolveClientIntent(
        address account,
        OrderV3Types.OrderRequest calldata request
    ) external view returns (OrderV3Types.ClientIntentResolution resolution, uint64 orderId, bytes32 intentHash);

    /// @notice Permanently binds a new client id and stores its pending policy.
    /// @dev Exact replay is a no-op and returns the original order id; conflicting reuse reverts. Fresh requests with
    ///      a zero expected-config hash must use the reserved protocol namespace, which public requests cannot claim.
    function registerPending(
        address account,
        uint64 proposedOrderId,
        OrderV3Types.OrderRequest calldata request,
        uint256 executionBountyAssets
    ) external returns (uint64 resolvedOrderId, bytes32 intentHash, bool replayed);

    /// @notice Marks a pending internal intent as a position-protection execution attempt.
    /// @dev Router-only. The intent must already be pending, use the internal unpinned configuration domain, and not
    ///      already carry the marker. Finalization deletes the marker regardless of terminal outcome.
    function registerProtectionAttempt(
        uint64 orderId
    ) external;

    /// @notice Returns whether a pending order is registered as a position-protection execution attempt.
    function isProtectionAttempt(
        uint64 orderId
    ) external view returns (bool registered);

    /// @notice Atomically deletes pending policy, stores a terminal summary, and emits the full receipt.
    function finalize(
        OrderV3Types.OrderReceipt calldata receipt
    ) external returns (bytes32 receiptHash);

    function clientIntent(
        address account,
        bytes32 clientOrderId
    ) external view returns (OrderV3Types.ClientIntent memory intent);

    function pendingIntent(
        uint64 orderId
    ) external view returns (OrderV3Types.PendingIntent memory intent);

    /// @notice Timing from the canonical commitment, retained after finalization; zero for an unknown order.
    function orderTiming(
        uint64 orderId
    ) external view returns (OrderV3Types.OrderTiming memory);

    /// @notice Pending opening lots by side through their deadlines, excluding risk-off invalidated orders.
    function unexpiredOpenLots() external view returns (uint256 longLots, uint256 shortLots);

    /// @notice Queued closing lots by side through their deadlines.
    function unexpiredCloseLots() external view returns (uint256 longLots, uint256 shortLots);

    /// @notice Upper-bound positive PnL payout reserved by unexpired pending close orders (6 decimals).
    function unexpiredClosePayoutAssets() external view returns (uint256 payoutAssets);

    /// @notice Returns the open revert code (`OK`, `SKEW_TOO_HIGH`, or `NUMERIC_DOMAIN_EXCEEDED`) when projecting
    ///         unexpired pending opens and opposing closes plus `additionalSizeDelta` at `price`.
    /// @dev Pass `additionalSizeDelta == 0` when the candidate open has already been registered in the book.
    function pendingOpenSkewRevertCode(
        CfdTypes.Side side,
        uint256 additionalSizeDelta,
        uint256 price
    ) external view returns (uint8);

    function pendingPolicy(
        uint64 orderId
    ) external view returns (OrderV3Types.ExecutionBounds memory bounds);

    /// @notice Returns Pending while live, otherwise the permanent terminal status or None for an unknown id.
    function lifecycleStatus(
        uint64 orderId
    ) external view returns (OrderV3Types.LifecycleStatus status);

    /// @notice Durable summary only. Detailed fields remain in OrderFinalized, authenticated by receiptHash.
    function terminalOutcome(
        uint64 orderId
    ) external view returns (OrderV3Types.TerminalOutcome memory);

    /// @notice Verifies a supplied full receipt using its stored terminal block and caller-supplied event timestamp.
    /// @dev Returns false for unknown/pending orders or any altered receipt, timestamp, chain or Book domain.
    function verifyReceipt(
        OrderV3Types.OrderReceipt calldata receipt,
        uint64 terminalTime
    ) external view returns (bool);

}
