// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {PositionProtectionTypes} from "@plether/perps/interfaces/PositionProtectionTypes.sol";

/// @notice Canonical custom errors and commit event shared by the delayed-order router stack.
interface IOrderRouterErrors {

    /// @notice Close admission was requested for an opening order.
    error OrderRouter__NotCloseOrder();
    error OrderRouter__OrderNotExpired();
    /// @notice A positive settlement minimum requires a flat account's first pending open.
    error OrderRouter__SettlementFloorUnsupported();
    /// @notice A close order cannot pin post-position equity or leverage bounds.
    error OrderRouter__ClosePositionBoundsUnsupported();
    /// @notice A same-side open/increase cannot be queued behind a pending partial close.
    error OrderRouter__SameSideOpenWithPendingPartialClose();
    /// @notice A pending funded-floor open must finish before another fresh order is committed.
    error OrderRouter__SettlementFloorOrderPending(uint64 orderId);
    /// @notice Custody cannot fund both the requested minimum and the complete gross-debit allowance.
    error OrderRouter__SettlementFloorFunding(
        uint64 orderId, uint256 balanceAssets, uint256 minimumAssets, uint256 maxGrossDebitAssets
    );
    /// @notice A withdrawal would make the pending open's funded settlement minimum mutable.
    error OrderRouter__SettlementFloorWithdrawal(
        uint64 orderId, uint256 balanceAssets, uint256 minimumAssets, uint256 maxGrossDebitAssets
    );

    /// @notice Terminal result of one independently isolated liquidation-batch item.
    enum LiquidationBatchResult {
        Liquidated,
        SkippedNoPosition,
        SkippedSolvent,
        Failed
    }

    /// @notice An order commit supplied a zero position-size delta.
    error OrderRouter__ZeroSize();
    /// @notice An order size is not an exact multiple of the canonical 100-token position lot.
    error OrderRouter__InvalidSizeQuantum();
    /// @notice A commit failed a compact economic or planner-derived validation rule.
    /// @param code Numeric validation code; code `11` denotes a below-minimum notional or close-size floor, and
    ///             code `12` denotes an order submitted by the protocol treasury account.
    error OrderRouter__CommitValidation(uint8 code);

    /// @notice A proposed Plether oracle has invalid code, Pyth, engine, or HousePool wiring.
    error OrderRouter__InvalidPletherOracle();
    /// @notice A proposed Plether oracle did not retain the complete active policy after configuration was copied.
    error OrderRouter__OraclePolicyMismatch();
    /// @notice The supplied stateless keeper sidecar has no code or is not bound to this exact Router address.
    error OrderRouter__InvalidKeeperSidecar();
    /// @notice The engine lens has no code, lacks its binding getters, or is bound to another engine.
    error OrderRouter__InvalidEngineLens();
    /// @notice The HousePool has no code, is bound to another engine, or lacks its binding or asset-total getter.
    error OrderRouter__InvalidHousePool();
    /// @notice The V3 policy-evaluator dependency is zero or has no deployed code.
    error OrderRouter__InvalidPolicyEvaluator();
    /// @notice The immutable V3 execution-sidecar dependency is zero or has no deployed code.
    error OrderRouter__InvalidExecutionSidecar();
    /// @notice The supplied lifecycle Book has no code or does not match this Router's immutable protocol bindings.
    error OrderRouter__InvalidLifecycleBook();
    /// @notice Engine execution rejected an oracle publish timestamp older than its cached mark.
    error OrderRouter__MarkPriceOutOfOrder();
    /// @notice Admission needs a real cached oracle mark before it can price notional or keeper bounty.
    error OrderRouter__MarkPriceUnavailable();

    /// @notice Execution was requested while the global FIFO queue has no live head.
    error OrderRouter__NoOrdersToExecute();
    /// @notice Single-order execution targeted an id other than the current global queue head.
    error OrderRouter__OrderNotQueueHead();
    /// @notice A batch upper bound precedes the current global queue head.
    error OrderRouter__BatchBeforeQueueHead();
    /// @notice A batch upper bound is not lower than the next unassigned commit id.
    error OrderRouter__BatchOrderNotCommitted();
    /// @notice An internal path expected the supplied order id to have `Pending` status.
    error OrderRouter__OrderNotPending();
    /// @notice A permissionless cleanup list exceeds the per-call bound.
    error OrderRouter__TooManyCleanupIds(uint256 maximum);
    /// @notice Permissionless cleanup targeted an order that is not an invalidated pre-cutoff open.
    error OrderRouter__OrderNotRiskOff();
    /// @notice Stored committed-margin linked-list pointers are internally inconsistent.
    error OrderRouter__MarginQueueCorrupt();
    /// @notice Stored per-account live-order linked-list pointers are internally inconsistent.
    error OrderRouter__AccountQueueCorrupt();
    /// @notice Stored global FIFO linked-list pointers are internally inconsistent.
    error OrderRouter__GlobalQueueCorrupt();

    /// @notice An open/increase commit was attempted before both tranche seed positions were initialized.
    error OrderRouter__NotInSeedLifecycle();
    /// @notice The HousePool lifecycle or deposit state currently blocks new trader risk.
    error OrderRouter__VaultRiskBlocked();
    /// @notice A close commit supplied a nonzero margin delta.
    error OrderRouter__CloseWithPositiveMargin();
    /// @notice A close commit has no live or earlier-queued position to reduce.
    error OrderRouter__NoQueuedPosition();
    /// @notice A close commit's side differs from the position obtained after replaying earlier queued orders.
    error OrderRouter__SideMismatch();
    /// @notice A close commit would reduce more than the position remaining after earlier queued orders.
    error OrderRouter__SizeExceedsQueued();
    /// @notice Free settlement cannot back the requested margin or execution bounty.
    error OrderRouter__InsufficientFreeEquity();
    /// @notice Committing another order would exceed the per-account pending-order limit.
    error OrderRouter__TooManyPendingOrders();
    /// @notice A fresh V3 request supplied the reserved zero client-order identifier.
    error OrderRouter__ZeroClientOrderId();
    /// @notice A fresh V3 request omitted its mandatory direction-aware target price.
    error OrderRouter__ZeroTargetPrice();
    /// @notice A fresh V3 request supplied an elapsed submission deadline.
    error OrderRouter__InvalidSubmitBy();
    /// @notice A fresh request's execution duration differs from the configured fixed lifetime.
    error OrderRouter__InvalidExecutionWindow();
    /// @notice A fresh V3 request supplied no execution mode or included an undefined mode bit.
    error OrderRouter__InvalidExecutionModeMask();
    /// @notice A fresh V3 request did not pin the currently authoritative execution configuration.
    error OrderRouter__ExecutionConfigMismatch(bytes32 expectedConfigHash, bytes32 currentConfigHash);
    /// @notice A fresh order cannot be accepted before the Engine's terminal NAV book is bound.
    error OrderRouter__TerminalNavBookUnavailable();
    /// @notice A fresh V3 request omitted its mandatory post-position leverage ceiling.
    error OrderRouter__ZeroPostLeverageBound();
    /// @notice The quoted execution bounty alone exceeds the request's gross-account-debit ceiling.
    error OrderRouter__ExecutionBountyAboveGrossDebit(uint256 executionBountyAssets, uint256 maximumGrossDebitAssets);
    /// @notice A router integration or configuration hook was called by an unauthorized engine, sidecar, or admin.
    error OrderRouter__Unauthorized();
    /// @notice An open/increase commit was attempted while engine degraded mode is latched.
    error OrderRouter__DegradedMode();
    /// @notice An open/increase commit or execution is blocked by the active oracle close-only policy.
    error OrderRouter__CloseOnlyWindow();

    /// @notice Existing-position protection was requested for an account without a live position.
    error OrderRouter__NoOpenPosition();
    /// @notice Protection creation or attached-open submission requires an account with no ordinary pending orders.
    error OrderRouter__PendingOrdersExist();
    /// @notice The account already has a pending-open, armed, triggered, or latched protection.
    error OrderRouter__ProtectionAlreadyActive();
    /// @notice No protection record exists for the supplied identifier.
    error OrderRouter__ProtectionNotFound();
    /// @notice The requested lifecycle transition requires an armed protection.
    error OrderRouter__ProtectionNotArmed();
    /// @notice The requested retry requires a latched protection with no live close attempt.
    error OrderRouter__ProtectionNotLatched();
    /// @notice A protection close carried a nonzero keeper bounty despite zero-bounty close policy.
    error OrderRouter__ProtectedCloseBountyNonzero(uint256 bountyAssets);
    /// @notice An ordinary discretionary order was attempted while account protection is active.
    error OrderRouter__ProtectionActive();
    /// @notice Trigger prices are both disabled, out of bounds, or inconsistent with the protected direction.
    error OrderRouter__InvalidProtectionPrices();
    /// @notice A proposed protection threshold is already met at its validation mark.
    error OrderRouter__ProtectionTriggerAlreadyMet();
    /// @notice The cached engine mark is too old to create or replace position protection safely.
    error OrderRouter__ProtectionMarkTooStale();
    /// @notice Neither enabled OCO leg is met at the supplied trigger mark.
    error OrderRouter__TriggerNotMet();
    /// @notice Protection creation, replacement, or triggering was attempted while the oracle is frozen.
    error OrderRouter__ConditionalTriggerFrozen();
    /// @notice The live position no longer exactly matches the side and size bound to the protection.
    error OrderRouter__PositionChanged();
    /// @notice Trigger evaluation was attempted in the block in which protection became armed.
    error OrderRouter__SameBlockTrigger();
    /// @notice The trigger basket has not advanced beyond the oracle publication observed when protection armed.
    error OrderRouter__TriggerPublishTimeNotAdvanced();

    /// @notice The EIP-150-forwardable gas remaining is below the configured minimum for an engine call.
    error OrderRouter__InsufficientGas();
    /// @notice Commit-time planner preflight identified a predictably invalid open/increase.
    /// @param code Numeric `CfdEnginePlanTypes.OpenRevertCode` returned by the engine lens.
    error OrderRouter__PredictableOpenInvalid(uint8 code);
    /// @notice The fixed target or financial bounds cannot permit any execution of the requested order.
    error OrderRouter__ImpossibleExecutionRequest();
    /// @notice A liquidation batch was empty or exceeded the hard 256-account bound.
    error OrderRouter__InvalidLiquidationBatchSize();

    /// @notice Emitted after a delayed order is stored, reserved, and linked into live queues.
    /// @param orderId Monotonically increasing router order id.
    /// @param account Account that submitted and funds the order.
    /// @param side Direction to open/increase or direction of the queued position to close.
    event OrderCommitted(uint64 indexed orderId, address indexed account, CfdTypes.Side side);
    /// @notice Reports the terminal result of one attempted liquidation-batch account.
    /// @param index Zero-based account index in the submitted batch.
    /// @param account Account whose liquidation was attempted.
    /// @param result Success, expected skip, or unexpected failure classification.
    /// @param keeperBountyAssets Bounty credited on success, or zero otherwise.
    /// @param errorSelector Revert selector on a skipped or failed item, or zero on success.
    event LiquidationBatchItem(
        uint256 indexed index,
        address indexed account,
        LiquidationBatchResult result,
        uint256 keeperBountyAssets,
        bytes4 errorSelector
    );
    /// @notice Reports the first unattempted account after a low-gas check or empty-data item revert stops the batch.
    /// @param nextIndex Zero-based index from which a keeper should resume with a fresh oracle update.
    event LiquidationBatchStopped(uint256 indexed nextIndex);

    /// @notice Emitted when protection is created for a live position or attached to a pending open.
    event PositionProtectionCreated(
        uint64 indexed protectionId,
        address indexed account,
        uint64 indexed parentOrderId,
        uint256 takeProfitTriggerPrice,
        uint256 stopLossTriggerPrice,
        uint256 triggerBountyAssets
    );

    /// @notice Emitted when a staged or armed protection's trigger prices and close limits are atomically replaced.
    event PositionProtectionReplaced(
        uint64 indexed protectionId,
        address indexed account,
        uint256 takeProfitTriggerPrice,
        uint256 stopLossTriggerPrice
    );

    /// @notice Emitted when the owner sets financial ceilings for future protection close attempts.
    event PositionProtectionCloseLimitsUpdated(
        uint64 indexed protectionId,
        address indexed account,
        uint256 maxExecutionNotionalAssets,
        uint256 maxGrossAccountDebitAssets,
        uint256 maxActionChargeAssets,
        uint256 maxExplicitFeesAssets
    );

    /// @notice Emitted when a parent open succeeds or existing-position protection becomes armed.
    event PositionProtectionArmed(
        uint64 indexed protectionId,
        address indexed account,
        CfdTypes.Side side,
        uint256 size,
        uint64 armedAt,
        uint64 armedBlock
    );

    /// @notice Emitted when the owner cancels protection before it triggers.
    event PositionProtectionCancelled(uint64 indexed protectionId, address indexed account);

    /// @notice Emitted when an OCO leg activates and creates an ordinary FIFO close.
    event PositionProtectionTriggered(
        uint64 indexed protectionId,
        address indexed account,
        uint64 indexed linkedOrderId,
        PositionProtectionTypes.PositionProtectionTriggerLeg leg,
        uint256 triggerMarkPrice,
        uint64 triggerPublishTime
    );

    /// @notice Emitted whenever the initial or a retried protection close joins the ordinary FIFO queue.
    event PositionProtectionCloseAttemptQueued(
        uint64 indexed protectionId, address indexed account, uint64 indexed linkedOrderId, uint64 previousLinkedOrderId
    );

    /// @notice Emitted when a linked close fails and the protection either relatches or resolves as failed.
    event PositionProtectionCloseAttemptFailed(
        uint64 indexed protectionId,
        address indexed account,
        uint64 indexed linkedOrderId,
        OrderV3Types.TerminalReason reason,
        bool relatched
    );

    /// @notice Emitted when a protection reaches an executed, failed, or liquidated terminal state.
    event PositionProtectionTerminal(
        uint64 indexed protectionId,
        address indexed account,
        uint64 indexed linkedOrderId,
        PositionProtectionTypes.PositionProtectionStatus status
    );

}
