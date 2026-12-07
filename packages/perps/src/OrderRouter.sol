// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {IOrderRouterAccounting} from "@plether/perps/interfaces/IOrderRouterAccounting.sol";
import {IOrderRouterAdminHost} from "@plether/perps/interfaces/IOrderRouterAdminHost.sol";
import {IOrderRouterExecutionHost} from "@plether/perps/interfaces/IOrderRouterExecutionHost.sol";
import {IPerpsKeeper} from "@plether/perps/interfaces/IPerpsKeeper.sol";
import {IPerpsTraderActions} from "@plether/perps/interfaces/IPerpsTraderActions.sol";
import {IPletherOracle} from "@plether/perps/interfaces/IPletherOracle.sol";
import {ExecutionBlockNumberLib} from "@plether/perps/libraries/ExecutionBlockNumberLib.sol";
import {OrderHandler} from "@plether/perps/router/OrderHandler.sol";
import {OrderRouterBase} from "@plether/perps/router/OrderRouterBase.sol";

/// @notice Binding surface exposed by the Router's predeployed stateless keeper sidecar.
interface IOrderRouterKeeperSidecarBinding {

    function ROUTER() external view returns (address);

}

/// @title OrderRouter (The MEV Shield)
/// @notice Queues delayed perps orders and permissionlessly executes them in global FIFO order using Pyth prices.
/// @dev Does not custody trader collateral or settlement token bounty reserves; queued value remains in MarginClearinghouse.
///      A dedicated `OrderRouterAdmin` deployed by the base contract timelocks configuration and gates new
///      risk-increasing commits and protection creation/replacement during an emergency pause. Pending opens through
///      the pause cutoff are invalidated; close commits and execution, protection triggers/retries, mark refresh, and
///      liquidation remain available while that admin is paused.
/// @custom:security-contact contact@plether.com
contract OrderRouter is IPerpsKeeper, IPerpsTraderActions, OrderHandler {

    /// @notice Fixed independently deployed stateless delegate module for V3 order execution and receipts.
    address public immutable executionSidecar;

    /// @notice Fixed stateless delegate module for oracle config, mark refresh, LP settlement, protection triggers,
    ///         and liquidations.
    /// @dev The sidecar is deployed immediately before this Router and constructor-bound to this exact address. Keeping
    ///      its creation payload outside the Router preserves EIP-3860 deployability without trusting storage layout.
    address public immutable liquidationBatchSidecar;

    /// @notice Deploys the router and its owner-controlled timelocked admin.
    /// @dev The admin owner is the constructor caller. Integration addresses are validated by the inherited
    ///      constructors as described there; the router is not upgradeable.
    /// @param _engine CfdEngine that processes trades and liquidations.
    /// @param _engineLens CfdEngineLens used for commit-time open validation previews.
    /// @param _housePool HousePool used for depth and risk-availability queries.
    /// @param _pletherOracle Deployed Plether oracle used for Pyth basket pricing.
    /// @param _keeperSidecar Predeployed stateless keeper logic bound to this Router's address.
    /// @param _policyEvaluator Deployed stateless V3 financial-policy evaluator.
    /// @param _executionSidecar Deployed stateless V3 oracle, execution, and receipt delegate module.
    /// @param _lifecycleBook Predeployed lifecycle Book bound to this predicted Router and protocol stack.
    constructor(
        address _engine,
        address _engineLens,
        address _housePool,
        address _pletherOracle,
        address _keeperSidecar,
        address _policyEvaluator,
        address _executionSidecar,
        address _lifecycleBook
    ) OrderRouterBase(_engine, _engineLens, _housePool, _pletherOracle, _policyEvaluator, _lifecycleBook) {
        if (
            _keeperSidecar.code.length == 0
                || IOrderRouterKeeperSidecarBinding(_keeperSidecar).ROUTER() != address(this)
        ) {
            revert OrderRouter__InvalidKeeperSidecar();
        }
        liquidationBatchSidecar = _keeperSidecar;
        if (_executionSidecar == address(0) || _executionSidecar.code.length == 0) {
            revert OrderRouter__InvalidExecutionSidecar();
        }
        executionSidecar = _executionSidecar;
    }

    /// @notice Submits or idempotently resolves a financially bounded V3 delayed-order intent.
    /// @dev `clientOrderId` is permanent within the caller's account namespace. An exact replay returns the
    ///      original order id before consulting current configuration or market state and creates no reservation,
    ///      queue entry, counter increment, or event. A fresh request pins its execution configuration, permitted
    ///      execution modes, submission deadline and execution duration, and financial limits in the immutable lifecycle book. The
    ///      `0x504c455448455221` client-id prefix is reserved for protocol-generated protection orders.
    /// @param request Canonical account-scoped V3 order intent and execution bounds.
    /// @return orderId Newly assigned order id or the original id for an exact replay.
    function commitOrder(
        OrderV3Types.OrderRequest calldata request
    ) external nonReentrant returns (uint64 orderId) {
        request;
        return uint64(_delegateToKeeperSidecar());
    }

    /// @notice Typed compatibility host used only by the immutable position-protection Book for an attached open.
    /// @dev The Book forwards the caller-authored bounded request outside Router runtime. This host authenticates the
    ///      Book and explicit account, then uses the canonical public V3 registration and commit policy.
    function commitProtectedOpen(
        address account,
        OrderV3Types.OrderRequest calldata request
    ) external nonReentrant returns (uint64 orderId) {
        account;
        request;
        return uint64(_delegateToKeeperSidecar());
    }

    /// @notice Book-only host for a caller-authored full close after atomic protection cancellation.
    /// @dev Uses ordinary bounded-request admission and lifecycle accounting; the Book enforces ownership,
    ///      armed status, exact full-position matching and freshness of the returned order id.
    function commitProtectedClose(
        address account,
        OrderV3Types.OrderRequest calldata request,
        uint256 triggerBountyRefundAssets
    ) external nonReentrant returns (uint64 orderId) {
        account;
        request;
        triggerBountyRefundAssets;
        return uint64(_delegateToKeeperSidecar());
    }

    /// @notice Queues a fresh close attempt for an already-latched position protection.
    /// @dev Only the immutable protection Book may call this entrypoint. The Book tracks the durable trigger and its
    ///      attempt history; delegated logic creates fresh lifecycle evidence and appends an ordinary
    ///      short-lived close with an explicit zero bounty reservation. Parameters are intentionally unnamed because
    ///      the delegated implementation consumes the Router's unchanged original calldata.
    function commitProtectionCloseAttempt(
        uint64,
        address,
        CfdTypes.Side,
        uint256
    ) external nonReentrant returns (uint64 orderId) {
        return uint64(_delegateToKeeperSidecar());
    }

    /// @notice Returns the immutable engine lens to delegated commit validation without exposing storage layout.
    function engineLensForCommit() external view returns (address) {
        return address(engineLens);
    }

    /// @notice Establishes reservations and queues a sidecar-validated, lifecycle-registered order.
    /// @dev The trusted sidecar appends a fixed raw payload to this no-argument selector so Router runtime avoids a
    ///      second large V3 request decoder. The external self-call is the isolated canonical storage mutation frame.
    function executeCommitOrderItem() external {
        _onlySelfCall();
        uint64 orderId;
        address account;
        uint256 sizeDelta;
        uint256 marginDelta;
        uint256 targetPrice;
        CfdTypes.Side side;
        uint256 isCloseWord;
        uint256 executionBountyAssets;
        assembly ("memory-safe") {
            orderId := calldataload(4)
            account := calldataload(36)
            sizeDelta := calldataload(68)
            marginDelta := calldataload(100)
            targetPrice := calldataload(132)
            side := calldataload(164)
            isCloseWord := calldataload(196)
            executionBountyAssets := calldataload(228)
        }
        if (orderId != nextCommitId) {
            revert OrderRouter__Unauthorized();
        }
        nextCommitId = orderId + 1;
        _createPendingOrder(
            CfdTypes.Order({
                account: account,
                sizeDelta: sizeDelta,
                marginDelta: marginDelta,
                targetPrice: targetPrice,
                commitTime: uint64(block.timestamp),
                commitBlock: ExecutionBlockNumberLib.current(),
                orderId: orderId,
                side: side,
                isClose: isCloseWord != 0
            }),
            executionBountyAssets
        );
    }

    /// @notice Returns the pending-order view and next account-queue link for an order id.
    /// @dev Terminal records are deleted from the Router; permanent identity and outcomes are read from `lifecycleBook`.
    /// @param orderId Order id to inspect.
    /// @return pending Order data plus current clearinghouse margin and bounty reservations.
    /// @return nextAccountOrderId Next order id in the live account queue, or zero at the tail.
    function getPendingOrderView(
        uint64 orderId
    ) external view returns (IOrderRouterAccounting.PendingOrderView memory pending, uint64 nextAccountOrderId) {
        return _getPendingOrderView(orderId);
    }

    function expireOrder(
        uint64 orderId
    ) external nonReentrant returns (OrderV3Types.ExecutionResult memory) {
        orderId;
        return abi.decode(_delegateExecutionSidecar(), (OrderV3Types.ExecutionResult));
    }

    /// @notice Permissionlessly clears a bounded list of expired or configuration-invalid orders, even behind a live head.
    function clearInvalidOrders(
        uint64[] calldata orderIds
    ) external nonReentrant returns (uint256 nextIndex, uint256 cleared) {
        orderIds;
        return abi.decode(_delegateExecutionSidecar(), (uint256, uint256));
    }

    /// @notice Recovers an expired mismatched reservation and preserves retry for a matching protected position.
    /// @dev Recovery keeps disputed funds quarantined; protection handling precedes the terminal deletion callback.
    function expireMismatchedOrderFromSidecar(
        uint64 orderId
    ) external returns (IMarginClearinghouse.BountyRecovery memory recovery) {
        _onlySelfCall();
        (, CfdTypes.Order memory order) = _pendingOrder(orderId);
        OrderV3Types.PendingIntent memory pending = lifecycleBook.pendingIntent(orderId);
        if (block.timestamp <= pending.timing.executionDeadline) {
            revert OrderRouter__OrderNotExpired();
        }
        bool protectionAttempt = lifecycleBook.isProtectionAttempt(orderId);
        uint256 freeAssets = protectionAttempt ? pending.executionBountyAssets : pending.commitment.bountyFromFreeAssets;
        recovery = clearinghouse.recoverExpiredBounty(order.account, orderId, freeAssets);
        if (recovery.freeAssets != 0) {
            clearinghouse.releaseReservedExecutionBountyToSource(order.account, recovery.freeAssets);
        }
        // An invalid margin ledger is left protected; expiry must not invent a release.
        try clearinghouse.releaseOrderReservationForTerminalCleanup(orderId) {} catch {}
        if (protectionAttempt) {
            positionProtectionBook.handleFailedProtectionAttempt(
                orderId, order.account, OrderV3Types.TerminalReason.ExpiredReservationMismatch
            );
        }
        _deleteOrder(orderId, IOrderRouterAccounting.OrderStatus.Failed);
    }

    /// @notice Permissionlessly executes or terminally classifies an eligible global queue head.
    /// @dev Risk-off, expiry, and pinned-config mismatch are checked in that order before oracle work. Slippage and
    ///      exact-shape typed planner/policy rejections are terminal and receive canonical receipts. Close-only, MEV,
    ///      insufficient gas, mark ordering, and unknown, panic, empty, or malformed dependency failures leave the
    ///      order pending. Each returned result is machine-readable; terminal state is permanent in `lifecycleBook`.
    /// @param orderId Queue-head id to execute, or a later id used as the terminal-head cleanup bound.
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover all Pyth fees used by the call.
    function executeOrder(
        uint64 orderId,
        bytes[] calldata pythUpdateData
    ) external payable nonReentrant returns (OrderV3Types.ExecutionResult memory result) {
        orderId;
        pythUpdateData;
        return abi.decode(_delegateExecutionSidecar(), (OrderV3Types.ExecutionResult));
    }

    /// @notice Permissionlessly processes consecutive FIFO orders through a committed inclusive id bound.
    /// @dev Every prepared item has its own Router rollback frame, so retryable Engine/policy failures or receipt
    ///      failures leave that item pending without undoing earlier terminal items. Oracle/Pyth preparation and the
    ///      Engine mark update remain batch-atomic outside that frame. The result identifies the next live order,
    ///      terminal count, and exact stop class. Unused ETH is refunded once or deferred to the admin.
    /// @param maxOrderId Last committed order id the batch may process; must be at or after the head and below `nextCommitId`.
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover the cumulative Pyth fees used.
    function executeOrderBatch(
        uint64 maxOrderId,
        bytes[] calldata pythUpdateData
    ) external payable nonReentrant returns (OrderV3Types.BatchResult memory result) {
        maxOrderId;
        pythUpdateData;
        return abi.decode(_delegateExecutionSidecar(), (OrderV3Types.BatchResult));
    }

    /// @notice Returns one canonical live record to the immutable execution sidecar.
    /// @dev Restricted to Router self-calls so only a delegate-executing trusted sidecar can consume the host surface.
    function getOrderForSidecar(
        uint64 orderId
    ) external view returns (IOrderRouterExecutionHost.OrderView memory orderView) {
        _onlySelfCall();
        OrderRecord storage record = orderRecords[orderId];
        orderView.order = record.core;
        orderView.nextGlobalOrderId = record.nextGlobalOrderId;
        orderView.pending = record.status == IOrderRouterAccounting.OrderStatus.Pending;
    }

    /// @notice Re-enters one order item through an independently revertible Router frame.
    /// @dev The outer non-reentrant entrypoint remains active; this callback delegates the exact authenticated calldata.
    function executeOrderItemFromSidecar(
        IOrderRouterExecutionHost.ItemRequest calldata request
    ) external returns (OrderV3Types.ExecutionResult memory result) {
        _onlySelfCall();
        request;
        return abi.decode(_delegateExecutionSidecar(), (OrderV3Types.ExecutionResult));
    }

    /// @notice Releases order margin, settles its bounty record, and deletes its ephemeral Router record.
    /// @dev The recipient is explicit because the item rollback boundary changes msg.sender to the Router.
    ///      Paid opening bounties use the Engine credit path, or release to the source on self-execution.
    ///      Ordinary and protected closes settle their zero record without cash movement or recipient carry.
    ///      A protected failure may latch the protection while its own order record still settles exactly once.
    function settleOrderFromSidecar(
        uint64 orderId,
        bool success,
        OrderV3Types.TerminalReason reason,
        address bountyRecipient,
        uint256 executionPrice,
        uint256 accountingPrice,
        uint64 accountingPublishTime
    ) external returns (IOrderRouterExecutionHost.BountySettlement memory settlement) {
        _onlySelfCall();
        (, CfdTypes.Order memory order) = _pendingOrder(orderId);
        clearinghouse.releaseOrderReservationForTerminalCleanup(orderId);
        settlement =
            _settleTerminalBounty(order, success, reason, bountyRecipient, accountingPrice, accountingPublishTime);
        if (success) {
            emit OrderExecuted(orderId, executionPrice);
        }
        _deleteOrder(
            orderId, success ? IOrderRouterAccounting.OrderStatus.Executed : IOrderRouterAccounting.OrderStatus.Failed
        );
    }

    function _settleTerminalBounty(
        CfdTypes.Order memory order,
        bool success,
        OrderV3Types.TerminalReason reason,
        address bountyRecipient,
        uint256 accountingPrice,
        uint64 accountingPublishTime
    ) private returns (IOrderRouterExecutionHost.BountySettlement memory settlement) {
        uint256 bountyAssets =
            clearinghouse.getBountyReservation(IMarginClearinghouse.BountyKind.Order, order.orderId).amountAssets;
        if (!success && lifecycleBook.isProtectionAttempt(order.orderId)) {
            if (bountyAssets != 0) {
                revert OrderRouter__ProtectedCloseBountyNonzero(bountyAssets);
            }
            positionProtectionBook.handleFailedProtectionAttempt(order.orderId, order.account, reason);
        }
        // Even an unpaid attempt has an authenticated Active record that must terminalize.
        clearinghouse.takeBountyReservation(order.account, IMarginClearinghouse.BountyKind.Order, order.orderId);
        settlement.bountyAssets = bountyAssets;
        if (bountyAssets != 0) {
            settlement.bountyRecipient = bountyRecipient;
            settlement.bountyDisposition = OrderV3Types.BountyDisposition.Paid;
            if (bountyRecipient == order.account) {
                clearinghouse.releaseReservedExecutionBountyToSource(order.account, bountyAssets);
            } else {
                engine.creditBounty(
                    order.account, bountyRecipient, bountyAssets, accountingPrice, accountingPublishTime
                );
            }
        }
    }

    /// @notice Refunds a cutoff-invalid open without carry checkpointing and deletes its ephemeral record.
    function refundRiskOffOrderFromSidecar(
        uint64 orderId,
        uint64 riskOffCutoff
    ) external returns (uint256 refundedBountyAssets) {
        _onlySelfCall();
        (, CfdTypes.Order memory order) = _pendingOrder(orderId);
        if (!_isRiskOffOpen(orderId, order.isClose, riskOffCutoff)) {
            revert OrderRouter__OrderNotRiskOff();
        }

        refundedBountyAssets =
            clearinghouse.takeBountyReservation(order.account, IMarginClearinghouse.BountyKind.Order, orderId);
        uint64[] memory orderIds = new uint64[](1);
        orderIds[0] = orderId;
        emit OrderFailed(orderId, OrderFailReason.RiskOff);
        uint256 protectionBountyAssets = _failPendingOpenProtectionForRiskOff(orderId, order.account);
        _deleteOrder(orderId, IOrderRouterAccounting.OrderStatus.Failed);
        clearinghouse.releaseInvalidatedOrderReserves(
            order.account, orderIds, refundedBountyAssets + protectionBountyAssets
        );
    }

    /// @notice Delegates receipt construction for an order already settled by risk-off or liquidation accounting.
    function recordSettledTerminal(
        IOrderRouterExecutionHost.SettledTerminalInput calldata input
    ) external returns (OrderV3Types.ExecutionResult memory result) {
        _onlySelfCall();
        input;
        return abi.decode(_delegateExecutionSidecar(), (OrderV3Types.ExecutionResult));
    }

    /// @notice Executes the Router's canonical ETH refund-or-defer policy for the trusted sidecar.
    function sendEthFromSidecar(
        address recipient,
        uint256 amount
    ) external {
        _onlySelfCall();
        _sendEth(recipient, amount);
    }

    /// @notice Permissionlessly refunds one pending open invalidated by the persistent risk-off cutoff.
    /// @dev Requires no oracle update or ETH. The complete remaining committed-margin reservation and execution
    ///      bounty are returned to the submitting account's free internal settlement; the caller receives nothing.
    ///      The order may be removed from any position in the global queue.
    /// @param orderId Pending pre-cutoff open to refund and terminally fail.
    function clearRiskOffOrder(
        uint64 orderId
    ) external nonReentrant {
        _clearRiskOffOrder(orderId);
    }

    /// @notice Applies a finalized router risk and queue configuration.
    /// @dev Callable only by this router's deployed admin. Also forwards oracle-policy fields to the
    ///      currently configured Plether oracle.
    /// @param config Timelocked router, bounty, oracle-policy, gas, and queue configuration to apply.
    function applyRouterConfig(
        IOrderRouterAdminHost.RouterConfig calldata config
    ) external nonReentrant {
        _applyRouterConfig(config);
        _delegateToKeeperSidecar();
        _applyRouterConfigAfterOracle(config);
    }

    /// @notice Applies a finalized oracle integration configuration.
    /// @dev Callable only by this router's deployed admin. The new oracle must be deployed, expose a nonzero
    ///      Pyth contract, and be wired to this router's engine and HousePool. The sidecar copies and verifies
    ///      the active policy before this entrypoint installs the candidate, all within the same rollback frame.
    /// @param config Timelocked oracle-address configuration to apply.
    function applyOracleConfig(
        IOrderRouterAdminHost.OracleConfig calldata config
    ) external nonReentrant {
        _validateOracleRotation(config);
        _delegateToKeeperSidecar();
        pletherOracle = IPletherOracle(config.pletherOracle);
    }

    /// @notice Applies a mark-refresh oracle update and pushes its mark price to the engine.
    /// @dev Permissionless and available while the router admin is paused. The oracle handles the Pyth fee and
    ///      normally refunds unused ETH to the caller. The router's immutable position-protection book appends the
    ///      keeper and protection id when dispatching a trigger; that path refunds the keeper and queues the protected
    ///      close through the same delayed FIFO machinery.
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover the Pyth update fee.
    function updateMarkPrice(
        bytes[] calldata pythUpdateData
    ) external payable nonReentrant {
        pythUpdateData;
        _delegateToKeeperSidecar();
    }

    /// @notice Records the already-validated close order produced by a delegated protection trigger.
    /// @dev Callable only through an external self-call from the exactly bound keeper sidecar. The sidecar performs
    ///      Book activation or retry validation and lifecycle registration; this callback alone mutates Router queue
    ///      storage and revalidates the next id across the intervening external calls.
    function executePositionProtectionTriggerItem() external {
        if (msg.sender != address(this)) {
            revert OrderRouter__Unauthorized();
        }
        uint64 linkedOrderId;
        address account;
        CfdTypes.Side side;
        uint256 size;
        assembly ("memory-safe") {
            linkedOrderId := calldataload(4)
            account := calldataload(36)
            side := calldataload(68)
            size := calldataload(100)
        }
        if (linkedOrderId != nextCommitId) {
            revert OrderRouter__Unauthorized();
        }
        nextCommitId = linkedOrderId + 1;
        clearinghouse.recordBountyReservation(account, IMarginClearinghouse.BountyKind.Order, linkedOrderId, 0);
        _recordCommittedOrder(
            CfdTypes.Order({
                account: account,
                sizeDelta: size,
                marginDelta: 0,
                targetPrice: side == CfdTypes.Side.LONG ? engine.CAP_PRICE() : 1,
                commitTime: uint64(block.timestamp),
                commitBlock: ExecutionBlockNumberLib.current(),
                orderId: linkedOrderId,
                side: side,
                isClose: true
            })
        );
    }

    /// @notice Atomically refreshes the pool-accounting mark and settles matured LP epochs against that exact mark.
    /// @dev Permissionless and available while the router admin is paused. Only the exact quoted Pyth fee is sent to
    ///      the oracle, preventing an oracle refund callback between validation and settlement. The engine mark update,
    ///      HousePool settlement, and final caller refund share one rollback frame.
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover the Pyth update fee.
    function settleLpEpoch(
        bytes[] calldata pythUpdateData
    ) external payable nonReentrant {
        pythUpdateData;
        _delegateToKeeperSidecar();
    }

    /// @notice Permissionlessly liquidates an unsafe account using an account-adverse oracle price.
    /// @dev Available while paused. Before liquidation, cutoff-invalid opens are refunded. If the account remains
    ///      eligible, unpaid protection trigger bounties are forfeited through the engine and queued close orders are
    ///      failed and unlinked. Funded queued open orders retain their committed margin and bounty and remain
    ///      eligible to execute after liquidation. The oracle handles Pyth fees and ETH refunds.
    /// @param account Canonical account to liquidate.
    /// @param pythUpdateData Pyth price update blobs; `msg.value` must cover the Pyth update fee.
    function executeLiquidation(
        address account,
        bytes[] calldata pythUpdateData
    ) external payable nonReentrant {
        account;
        pythUpdateData;
        _delegateToKeeperSidecar();
    }

    /// @notice Permissionlessly attempts up to 256 account liquidations from one shared Pyth snapshot.
    /// @dev Available while paused. The neutral mark is updated once, then each account's bounty forfeiture,
    ///      liquidation settlement, and order cleanup execute in an independently caught rollback frame. Accounts with
    ///      no position or a solvent position are skipped. Unexpected account-local failures are reported and do not
    ///      revert earlier successes. Processing stops before the router's reserved gas tail is consumed; an empty
    ///      item revert is treated as possible out-of-gas and leaves that item unattempted. The 256-account limit bounds
    ///      candidates, not successful executions per transaction; resume by submitting `accounts[nextIndex:]` with a
    ///      fresh Pyth update.
    /// @param accounts Candidate accounts, in keeper-selected processing order.
    /// @param pythUpdateData Pyth price update blobs; `msg.value` funds one shared update.
    /// @return nextIndex First unattempted account index, or `accounts.length` when every account was attempted.
    function executeLiquidationBatch(
        address[] calldata accounts,
        bytes[] calldata pythUpdateData
    ) external payable nonReentrant returns (uint256 nextIndex) {
        accounts;
        pythUpdateData;
        nextIndex = _delegateToKeeperSidecar();
    }

    /// @dev Forwards the original selector and calldata to the immutable, exactly Router-bound stateless sidecar.
    ///      Normal Solidity return keeps the outer transient reentrancy guard's cleanup reachable.
    function _delegateToKeeperSidecar() private returns (uint256 outputWord) {
        address logic = liquidationBatchSidecar;
        assembly ("memory-safe") {
            let input := mload(0x40)
            calldatacopy(input, 0, calldatasize())
            let success := delegatecall(gas(), logic, input, calldatasize(), 0, 0)
            let outputSize := returndatasize()
            returndatacopy(input, 0, outputSize)
            if iszero(success) { revert(input, outputSize) }
            outputWord := mload(input)
        }
    }

    /// @dev Restricts sidecar host callbacks to an external call made by this Router itself.
    function _onlySelfCall() private view {
        if (msg.sender != address(this)) {
            revert OrderRouter__Unauthorized();
        }
    }

    /// @dev Delegates the exact current calldata to the immutable V3 execution module and bubbles failures verbatim.
    function _delegateExecutionSidecar() private returns (bytes memory returndata) {
        bool success;
        // The target is immutable and constructor code-validated; Router entrypoints constrain the forwarded selector.
        // slither-disable-next-line controlled-delegatecall
        (success, returndata) = executionSidecar.delegatecall(msg.data);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returndata, 0x20), mload(returndata))
            }
        }
    }

}
