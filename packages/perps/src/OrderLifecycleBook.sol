// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {CfdEnginePlanTypes} from "@plether/perps/CfdEnginePlanTypes.sol";
import {CfdMath} from "@plether/perps/CfdMath.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {ICfdEngineCore} from "@plether/perps/interfaces/ICfdEngineCore.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {IMarginClearinghouse} from "@plether/perps/interfaces/IMarginClearinghouse.sol";
import {IOrderLifecycleBook} from "@plether/perps/interfaces/IOrderLifecycleBook.sol";
import {IOrderRouterEmergencyAdmin} from "@plether/perps/interfaces/IOrderRouterEmergencyAdmin.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {PositionRiskAccountingLib} from "@plether/perps/libraries/PositionRiskAccountingLib.sol";

/// @dev Minimal Router surface used to keep execution-config hashing outside size-constrained Router bytecode.
interface IOrderLifecycleRouterConfigView {

    function policyEvaluator() external view returns (address);

    function executionSidecar() external view returns (address);

    function pletherOracle() external view returns (address);

    function admin() external view returns (address);

    function minOpenNotionalAssets() external view returns (uint256);

}

/// @dev Minimal Engine surface used by the execution-config digest.
interface IOrderLifecycleEngineConfigView {

    function planner() external view returns (address);

    function settlementSidecar() external view returns (address);

    function terminalNavBook() external view returns (address);

    function admin() external view returns (address);

    function protocolTreasury() external view returns (address);

    function totalTraderClaimBalanceAssets() external view returns (uint256);

    function totalPositiveVpiAccruedAssets() external view returns (uint256);

    function positionEntryCostAssetAtoms(
        address account
    ) external view returns (uint256);

}

/// @dev Common finalized-configuration version surface exposed by both immutable admin contracts.
interface IOrderLifecycleAdminConfigView {

    function activeConfigVersion() external view returns (uint64);

}

/// @dev Execution-critical HousePool policy included in the pinned configuration digest.
interface IOrderLifecyclePoolConfigView {

    function markStalenessLimit() external view returns (uint256);

}

/// @title OrderLifecycleBook
/// @notice Immutable Router-owned registry for V3 idempotency and terminal execution evidence.
/// @dev This contract holds no funds and intentionally has no owner, upgrade, migration, or arbitrary mutation path.
/// @custom:security-contact contact@plether.com
contract OrderLifecycleBook is IOrderLifecycleBook {

    /// @inheritdoc IOrderLifecycleBook
    bytes32 public constant override INTENT_TYPEHASH = keccak256(
        "PletherOrderIntentV3(uint256 chainId,address router,address account,bytes32 clientOrderId,uint8 side,"
        "uint256 sizeDelta,uint256 marginDelta,uint256 targetPrice,bool isClose,uint64 submitBy,uint32 executionWindowSeconds,"
        "uint8 allowedExecutionModes,bytes32 expectedConfigHash,uint256 maxExecutionBountyAssets,"
        "uint256 maxExecutionNotionalAssets,uint256 maxGrossAccountDebitAssets,uint256 maxActionChargeAssets,"
        "uint256 maxExplicitFeesAssets,uint256 maxPostPositionSize,uint256 minPostSettlementBalanceAssets,"
        "uint256 minPostPositionEquityAssets,uint32 maxPostLeverageBps)"
    );

    /// @inheritdoc IOrderLifecycleBook
    bytes32 public constant override RECEIPT_TYPEHASH = keccak256(
        "PletherOrderReceiptV5(uint256 chainId,address book,address router,uint64 terminalBlock,uint64 terminalTime,"
        "OrderReceipt receipt)"
    );

    /// @inheritdoc IOrderLifecycleBook
    bytes32 public constant override CONFIG_SCHEMA_HASH = keccak256("PletherExecutionConfigV5");

    /// @inheritdoc IOrderLifecycleBook
    address public immutable override ROUTER;

    /// @inheritdoc IOrderLifecycleBook
    address public immutable override ENGINE;

    /// @inheritdoc IOrderLifecycleBook
    address public immutable override CLEARINGHOUSE;

    /// @inheritdoc IOrderLifecycleBook
    address public immutable override HOUSE_POOL;

    /// @notice Permanent account-scoped client id commitments with enforced public and protocol subdomains.
    mapping(address account => mapping(bytes32 clientOrderId => OrderV3Types.ClientIntent intent)) private
        _clientIntents;

    /// @dev Bounties already fit uint96 in the clearinghouse. Other amounts retain their full uint256 domain.
    ///      Pre-commitment custody is exactly post-commitment custody plus collected carry.
    struct StoredCommitment {
        uint256 carryCollectedAssets;
        uint256 carryOutstandingAssets;
        uint96 bountyFromFreeAssets;
        uint256 settlementAfterAssets;
        uint256 freeSettlementAfterAssets;
    }

    /// @dev Reorders the three narrow policy fields into one slot without narrowing any public bound.
    struct StoredExecutionBounds {
        uint64 submitBy;
        uint32 executionWindowSeconds;
        uint8 allowedExecutionModes;
        uint32 maxPostLeverageBps;
        bytes32 expectedConfigHash;
        uint256 maxExecutionBountyAssets;
        uint256 maxExecutionNotionalAssets;
        uint256 maxGrossAccountDebitAssets;
        uint256 maxActionChargeAssets;
        uint256 maxExplicitFeesAssets;
        uint256 maxPostPositionSize;
        uint256 minPostSettlementBalanceAssets;
        uint256 minPostPositionEquityAssets;
    }

    /// @dev Packed storage representation expanded into the public PendingIntent tuple on reads.
    struct StoredPendingIntent {
        address account;
        bool closeRequiresFullExit;
        bytes32 clientOrderId;
        bytes32 intentHash;
        uint256 executionBountyAssets;
        StoredCommitment commitment;
        StoredExecutionBounds bounds;
        OrderV3Types.OrderTiming timing;
        uint128 reserveLots;
        uint128 reserveClosePayoutAssets;
        uint64 reserveCutoff;
        CfdTypes.Side reserveSide;
        bool reservesClose;
        uint256 commitMaxSkewAssets;
    }

    /// @notice Ephemeral policy and identity required to authenticate terminal settlement.
    mapping(uint64 orderId => StoredPendingIntent intent) private _pendingIntents;

    /// @notice Ephemeral Router-authenticated marker for retryable position-protection child orders.
    mapping(uint64 orderId => bool registered) private _protectionAttempts;

    /// @notice Permanent compact terminal outcomes.
    mapping(uint64 orderId => OrderV3Types.TerminalOutcome terminalOutcome) private _outcomes;
    mapping(uint64 orderId => OrderV3Types.OrderTiming timing) private _terminalTiming;

    // Each successive level covers four buckets of the previous level. Absolute timestamp keys let late cleanup
    // remove old lots without touching the same relative slot in a later interval.
    uint256 private constant DEADLINE_LEVELS = 5;
    uint256 private constant CLOSE_RESERVES = type(uint256).max;
    uint256 private constant CLOSE_PAYOUT_RESERVES = type(uint256).max - 1;

    struct ReserveWindow {
        uint64 latestDeadline;
        uint64 pendingCount;
        uint64 riskOffCutoff;
    }

    ReserveWindow private _openReserveWindow;
    ReserveWindow private _closeReserveWindow;
    mapping(uint256 group => mapping(uint256 bucket => uint256[2] lotsBySide))[DEADLINE_LEVELS] private _lotsByDeadline;

    /// @inheritdoc IOrderLifecycleBook
    function unexpiredOpenLots() public view override returns (uint256 longLots, uint256 shortLots) {
        ReserveWindow memory window = _openReserveWindow;
        if (
            window.pendingCount == 0 || block.timestamp > window.latestDeadline
                || window.riskOffCutoff != _riskOffCutoff()
        ) {
            return (0, 0);
        }
        return _unexpiredLots(window.riskOffCutoff, window.latestDeadline);
    }

    /// @inheritdoc IOrderLifecycleBook
    function unexpiredCloseLots() public view override returns (uint256 longLots, uint256 shortLots) {
        ReserveWindow memory window = _closeReserveWindow;
        if (window.pendingCount == 0 || block.timestamp > window.latestDeadline) {
            return (0, 0);
        }
        return _unexpiredLots(CLOSE_RESERVES, window.latestDeadline);
    }

    /// @inheritdoc IOrderLifecycleBook
    function unexpiredClosePayoutAssets() public view override returns (uint256 payoutAssets) {
        ReserveWindow memory window = _closeReserveWindow;
        if (window.pendingCount == 0 || block.timestamp > window.latestDeadline) {
            return 0;
        }
        (payoutAssets,) = _unexpiredLots(CLOSE_PAYOUT_RESERVES, window.latestDeadline);
    }

    /// @inheritdoc IOrderLifecycleBook
    function pendingOpenSkewRevertCode(
        CfdTypes.Side side,
        uint256 additionalSizeDelta,
        uint256 price
    ) external view override returns (uint8) {
        uint256 pendingSame;
        uint256 closingOpp;
        {
            (uint256 openLong, uint256 openShort) = unexpiredOpenLots();
            (uint256 closeLong, uint256 closeShort) = unexpiredCloseLots();
            bool isLong = side == CfdTypes.Side.LONG;
            pendingSame = isLong ? openLong : openShort;
            closingOpp = isLong ? closeShort : closeLong;
        }
        uint256 pendingClosePayout = unexpiredClosePayoutAssets();
        if (pendingSame == 0 && closingOpp == 0 && pendingClosePayout == 0) {
            return uint8(CfdEnginePlanTypes.OpenRevertCode.OK);
        }
        uint256 projectedSkewLots;
        {
            (, uint256 sameOi,,) = ICfdEngineCore(ENGINE).sides(uint8(side));
            (, uint256 oppOi,,) = ICfdEngineCore(ENGINE)
                .sides(uint8(side == CfdTypes.Side.LONG ? CfdTypes.Side.SHORT : CfdTypes.Side.LONG));
            uint256 sameLots = sameOi / CfdTypes.SIZE_QUANTUM;
            uint256 addedLots = additionalSizeDelta / CfdTypes.SIZE_QUANTUM;
            if (pendingSame > type(uint256).max - sameLots || addedLots > type(uint256).max - sameLots - pendingSame) {
                return uint8(CfdEnginePlanTypes.OpenRevertCode.NUMERIC_DOMAIN_EXCEEDED);
            }
            uint256 projectedSame = sameLots + pendingSame + addedLots;
            uint256 oppLots = Math.saturatingSub(oppOi / CfdTypes.SIZE_QUANTUM, closingOpp);
            if (projectedSame <= oppLots) {
                return uint8(CfdEnginePlanTypes.OpenRevertCode.OK);
            }
            projectedSkewLots = projectedSame - oppLots;
        }
        if (price != 0 && projectedSkewLots > type(uint256).max / price) {
            return uint8(CfdEnginePlanTypes.OpenRevertCode.NUMERIC_DOMAIN_EXCEEDED);
        }
        return projectedSkewLots * price > _currentMaxSkewAssets(pendingClosePayout)
            ? uint8(CfdEnginePlanTypes.OpenRevertCode.SKEW_TOO_HIGH)
            : uint8(CfdEnginePlanTypes.OpenRevertCode.OK);
    }

    function _currentMaxSkewAssets(
        uint256 pendingClosePayoutAssets
    ) private view returns (uint256) {
        uint256 netDepth = PositionRiskAccountingLib.computeNetPoolDepthAssets(
            Math.saturatingSub(IHousePool(HOUSE_POOL).totalAssets(), pendingClosePayoutAssets),
            IOrderLifecycleEngineConfigView(ENGINE).totalTraderClaimBalanceAssets(),
            IOrderLifecycleEngineConfigView(ENGINE).totalPositiveVpiAccruedAssets()
        );
        (, uint256 maxSkewRatio,,,,,,,,) = ICfdEngineCore(ENGINE).riskParams();
        return Math.mulDiv(netDepth, maxSkewRatio, CfdMath.WAD);
    }

    function _unexpiredLots(
        uint256 group,
        uint64 latestDeadline
    ) private view returns (uint256 longLots, uint256 shortLots) {
        uint256 cursor = block.timestamp;
        uint256 last = latestDeadline;

        // Include the deadline itself. Sum the buckets before the next aligned boundary at each level, then sum
        // 256-second buckets up to the latest committed deadline. The Router limits that horizon to one hour.
        for (uint256 level; level < DEADLINE_LEVELS; ++level) {
            uint256 end = level + 1 == DEADLINE_LEVELS ? last + 1 : ((cursor + 3) / 4) * 4;
            for (; cursor < end; ++cursor) {
                uint256[2] storage lots = _lotsByDeadline[level][group][cursor];
                longLots += lots[0];
                shortLots += lots[1];
            }
            cursor /= 4;
            last /= 4;
        }
    }

    function _updateReserveLots(
        uint256 group,
        CfdTypes.Side side,
        uint128 lots,
        uint64 deadline,
        bool add
    ) private {
        uint256 sideIndex = uint256(side);
        uint256 bucket = deadline;
        for (uint256 level; level < DEADLINE_LEVELS; ++level) {
            uint256 total = _lotsByDeadline[level][group][bucket][sideIndex];
            _lotsByDeadline[level][group][bucket][sideIndex] = add ? total + lots : total - lots;
            bucket /= 4;
        }
    }

    function _riskOffCutoff() private view returns (uint64) {
        return IOrderRouterEmergencyAdmin(IOrderLifecycleRouterConfigView(ROUTER).admin()).riskOffOrderCutoff();
    }

    function _addReserve(
        StoredPendingIntent storage pending,
        OrderV3Types.OrderRequest calldata request,
        uint64 deadline
    ) private {
        uint256 lots = request.sizeDelta / CfdTypes.SIZE_QUANTUM;
        if (lots == 0) {
            return;
        }
        pending.reserveLots = request.isClose ? SafeCast.toUint128(lots) : SafeCast.toUint112(lots);
        pending.reserveSide = request.side;
        pending.reservesClose = request.isClose;

        ReserveWindow storage window = _closeReserveWindow;
        uint256 group = CLOSE_RESERVES;
        if (!request.isClose) {
            uint64 cutoff = _riskOffCutoff();
            pending.reserveCutoff = cutoff;
            group = cutoff;
            if (_openReserveWindow.riskOffCutoff != cutoff) {
                // All opens in the earlier group are permanently invalid, including after unpause.
                _openReserveWindow = ReserveWindow({latestDeadline: 0, pendingCount: 0, riskOffCutoff: cutoff});
            }
            window = _openReserveWindow;
        }
        ++window.pendingCount;
        if (deadline > window.latestDeadline) {
            window.latestDeadline = deadline;
        }
        _updateReserveLots(group, request.side, pending.reserveLots, deadline, true);
        if (request.isClose) {
            uint128 closePayout = _pendingClosePayoutAssets(pending.account, request.side, lots);
            if (closePayout != 0) {
                pending.reserveClosePayoutAssets = closePayout;
                _updateReserveLots(CLOSE_PAYOUT_RESERVES, CfdTypes.Side.LONG, closePayout, deadline, true);
            }
        }
    }

    function _pendingClosePayoutAssets(
        address account,
        CfdTypes.Side side,
        uint256 closeLots
    ) private view returns (uint128) {
        if (ENGINE.code.length == 0) {
            return 0;
        }
        (bool ok, bytes memory data) = ENGINE.staticcall(abi.encodeCall(ICfdEngineCore.positions, (account)));
        if (!ok || data.length < 224) {
            return 0;
        }
        (uint256 posSize,,,, CfdTypes.Side posSide,,) =
            abi.decode(data, (uint256, uint256, uint256, uint256, CfdTypes.Side, uint64, int256));
        ICfdEngineCore engine = ICfdEngineCore(ENGINE);
        uint256 posLots = posSize / CfdTypes.SIZE_QUANTUM;
        if (posLots == 0 || posSide != side) {
            return 0;
        }
        uint256 lots = closeLots > posLots ? posLots : closeLots;
        uint256 mark = engine.lastMarkPrice();
        if (mark == 0) {
            return 0;
        }
        uint256 capPrice = engine.CAP_PRICE();
        if (mark > capPrice) {
            mark = capPrice;
        }
        uint256 entryCost = IOrderLifecycleEngineConfigView(ENGINE).positionEntryCostAssetAtoms(account);
        uint256 tolBps = engine.minOpenSlippageToleranceBps();
        uint256 payout;
        if (side == CfdTypes.Side.LONG) {
            uint256 lowPrice = (mark * (10_000 - tolBps)) / 10_000;
            uint256 closeEntry = Math.ceilDiv(entryCost * lots, posLots);
            payout = Math.saturatingSub(closeEntry, lots * lowPrice);
        } else {
            uint256 highPrice = (mark * (10_000 + tolBps) + 9999) / 10_000;
            if (highPrice > capPrice) {
                highPrice = capPrice;
            }
            uint256 closeEntry = (entryCost * lots) / posLots;
            payout = Math.saturatingSub(lots * highPrice, closeEntry);
        }
        return SafeCast.toUint128(payout);
    }

    modifier onlyRouter() {
        if (msg.sender != ROUTER) {
            revert OrderLifecycleBook__Unauthorized();
        }
        _;
    }

    /// @notice Binds the predicted Router and its immutable V3 protocol dependencies.
    /// @dev The Book is deployed separately before its Router to keep Book creation code out of Router initcode.
    ///      The Router constructor validates every binding before accepting this instance.
    constructor(
        address router_,
        address engine_,
        address clearinghouse_,
        address housePool_
    ) {
        if (router_ == address(0) || engine_ == address(0) || clearinghouse_ == address(0) || housePool_ == address(0))
        {
            revert OrderLifecycleBook__ZeroDependency();
        }
        ROUTER = router_;
        ENGINE = engine_;
        CLEARINGHOUSE = clearinghouse_;
        HOUSE_POOL = housePool_;
    }

    /// @inheritdoc IOrderLifecycleBook
    function currentExecutionConfigHash() external view override returns (bytes32 configHash) {
        IOrderLifecycleRouterConfigView router = IOrderLifecycleRouterConfigView(ROUTER);
        IOrderLifecycleEngineConfigView engine = IOrderLifecycleEngineConfigView(ENGINE);
        address routerAdmin = router.admin();
        address engineAdmin = engine.admin();
        // Both fragments contain only static ABI values. Concatenating their encodings is byte-for-byte equivalent to
        // one flat abi.encode call, while keeping low-optimization documentation builds below the Yul stack limit.
        bytes memory routerConfig = abi.encode(
            CONFIG_SCHEMA_HASH,
            block.chainid,
            address(this),
            ROUTER,
            ENGINE,
            CLEARINGHOUSE,
            HOUSE_POOL,
            router.policyEvaluator(),
            router.executionSidecar(),
            router.pletherOracle(),
            routerAdmin,
            IOrderLifecycleAdminConfigView(routerAdmin).activeConfigVersion()
        );
        bytes memory engineConfig = abi.encode(
            engine.planner(),
            engine.settlementSidecar(),
            engine.terminalNavBook(),
            engineAdmin,
            IOrderLifecycleAdminConfigView(engineAdmin).activeConfigVersion(),
            engine.protocolTreasury(),
            IOrderLifecyclePoolConfigView(HOUSE_POOL).markStalenessLimit()
        );
        return keccak256(bytes.concat(routerConfig, engineConfig));
    }

    /// @inheritdoc IOrderLifecycleBook
    function hashOrderRequest(
        address account,
        OrderV3Types.OrderRequest calldata request
    ) public view override returns (bytes32 intentHash) {
        // OrderRequest and its nested ExecutionBounds contain only static ABI values in the canonical field order.
        // Encoding the tuple directly therefore produces the same flat words named by INTENT_TYPEHASH without keeping
        // every individual field live on the compiler stack.
        return keccak256(abi.encode(INTENT_TYPEHASH, block.chainid, ROUTER, account, request));
    }

    /// @inheritdoc IOrderLifecycleBook
    function resolveClientIntent(
        address account,
        OrderV3Types.OrderRequest calldata request
    )
        external
        view
        override
        returns (OrderV3Types.ClientIntentResolution resolution, uint64 orderId, bytes32 intentHash)
    {
        intentHash = hashOrderRequest(account, request);
        OrderV3Types.ClientIntent memory existing = _clientIntents[account][request.clientOrderId];
        orderId = existing.orderId;
        if (orderId == 0) {
            return (OrderV3Types.ClientIntentResolution.Unused, 0, intentHash);
        }
        if (existing.intentHash == intentHash) {
            return (OrderV3Types.ClientIntentResolution.ExactReplay, orderId, intentHash);
        }
        return (OrderV3Types.ClientIntentResolution.Conflict, orderId, intentHash);
    }

    /// @inheritdoc IOrderLifecycleBook
    function registerPending(
        address account,
        uint64 proposedOrderId,
        OrderV3Types.OrderRequest calldata request,
        uint256 executionBountyAssets
    ) external override onlyRouter returns (uint64 resolvedOrderId, bytes32 intentHash, bool replayed) {
        if (account == address(0)) {
            revert OrderLifecycleBook__ZeroAccount();
        }
        if (request.clientOrderId == bytes32(0)) {
            revert OrderLifecycleBook__ZeroClientOrderId();
        }

        intentHash = hashOrderRequest(account, request);
        OrderV3Types.ClientIntent memory existing = _clientIntents[account][request.clientOrderId];
        if (existing.orderId != 0) {
            if (existing.intentHash != intentHash) {
                revert OrderLifecycleBook__ClientIdConflict(
                    account, request.clientOrderId, existing.intentHash, intentHash
                );
            }
            return (existing.orderId, intentHash, true);
        }

        bool protocolIntent = request.bounds.expectedConfigHash == bytes32(0);
        if (OrderV3Types.isProtocolClientOrderId(request.clientOrderId) != protocolIntent) {
            revert OrderLifecycleBook__ClientIdDomainMismatch(request.clientOrderId, protocolIntent);
        }

        if (proposedOrderId == 0) {
            revert OrderLifecycleBook__ZeroOrderId();
        }
        if (executionBountyAssets > request.bounds.maxExecutionBountyAssets) {
            revert OrderLifecycleBook__ExecutionBountyAboveBound(
                executionBountyAssets, request.bounds.maxExecutionBountyAssets
            );
        }
        if (
            _pendingIntents[proposedOrderId].account != address(0)
                || _outcomes[proposedOrderId].status != OrderV3Types.LifecycleStatus.None
        ) {
            revert OrderLifecycleBook__OrderIdAlreadyUsed(proposedOrderId);
        }
        // Identity replays returned above; a new order needs the Engine's terminal accounting book.
        if (IOrderLifecycleEngineConfigView(ENGINE).terminalNavBook() == address(0)) {
            revert IOrderRouterErrors.OrderRouter__TerminalNavBookUnavailable();
        }

        uint256 deadline = block.timestamp + uint256(request.bounds.executionWindowSeconds);
        if (block.timestamp > type(uint64).max || deadline > type(uint64).max) {
            revert OrderLifecycleBook__TerminalClockOverflow();
        }
        OrderV3Types.OrderTiming memory timing = OrderV3Types.OrderTiming({
            submitBy: request.bounds.submitBy,
            executionWindowSeconds: request.bounds.executionWindowSeconds,
            commitTimestamp: uint64(block.timestamp),
            executionDeadline: uint64(deadline)
        });
        _clientIntents[account][request.clientOrderId] =
            OrderV3Types.ClientIntent({orderId: proposedOrderId, intentHash: intentHash});
        StoredPendingIntent storage pending = _pendingIntents[proposedOrderId];
        pending.account = account;
        pending.clientOrderId = request.clientOrderId;
        pending.intentHash = intentHash;
        pending.executionBountyAssets = executionBountyAssets;
        pending.timing = timing;
        _addReserve(pending, request, timing.executionDeadline);
        if (request.isClose && !protocolIntent) {
            // Public registration follows admission, before any commitment effects. Pin the same capped mark test.
            uint256 markPrice = ICfdEngineCore(ENGINE).lastMarkPrice();
            uint256 capPrice = ICfdEngineCore(ENGINE).CAP_PRICE();
            uint256 commitPrice = markPrice > capPrice ? capPrice : markPrice;
            pending.closeRequiresFullExit = (request.sizeDelta / CfdTypes.SIZE_QUANTUM) * commitPrice
                < IOrderLifecycleRouterConfigView(ROUTER).minOpenNotionalAssets();
        }
        pending.bounds = StoredExecutionBounds({
            submitBy: request.bounds.submitBy,
            executionWindowSeconds: request.bounds.executionWindowSeconds,
            allowedExecutionModes: request.bounds.allowedExecutionModes,
            maxPostLeverageBps: request.bounds.maxPostLeverageBps,
            expectedConfigHash: request.bounds.expectedConfigHash,
            maxExecutionBountyAssets: request.bounds.maxExecutionBountyAssets,
            maxExecutionNotionalAssets: request.bounds.maxExecutionNotionalAssets,
            maxGrossAccountDebitAssets: request.bounds.maxGrossAccountDebitAssets,
            maxActionChargeAssets: request.bounds.maxActionChargeAssets,
            maxExplicitFeesAssets: request.bounds.maxExplicitFeesAssets,
            maxPostPositionSize: request.bounds.maxPostPositionSize,
            minPostSettlementBalanceAssets: request.bounds.minPostSettlementBalanceAssets,
            minPostPositionEquityAssets: request.bounds.minPostPositionEquityAssets
        });

        emit IntentRegistered(
            proposedOrderId, account, request.clientOrderId, intentHash, executionBountyAssets, request, timing
        );
        return (proposedOrderId, intentHash, false);
    }

    /// @inheritdoc IOrderLifecycleBook
    function recordCommitment(
        uint64 orderId,
        CfdEnginePlanTypes.CloseCommitment calldata effects,
        bool isClose
    ) external onlyRouter {
        if (isClose) {
            _recordCommitment(orderId, effects);
        } else {
            _recordOpenCommitment(orderId, effects.settlementBeforeAssets);
        }
    }

    function _recordOpenCommitment(
        uint64 orderId,
        uint256 settlementBeforeAssets
    ) private {
        StoredPendingIntent storage pending = _pendingIntents[orderId];
        if (pending.account == address(0)) {
            revert OrderLifecycleBook__OrderNotPending(orderId);
        }
        IMarginClearinghouse.AccountAssetBuckets memory afterBuckets =
            IMarginClearinghouse(CLEARINGHOUSE).getAccountAssetBuckets(pending.account);
        CfdEnginePlanTypes.CloseCommitment memory effects;
        // Reservations only reclassify custody except for their carry checkpoints. Measure across both hooks,
        // including a margin-only reservation, and retain the actual final custody classification.
        effects.carryCollectedAssets = settlementBeforeAssets - afterBuckets.settlementBalanceAssets;
        effects.carryOutstandingAssets = ICfdEngineCore(ENGINE).unsettledCarryAssets(pending.account);
        effects.bountyFromFreeAssets = pending.executionBountyAssets;
        effects.settlementBeforeAssets = settlementBeforeAssets;
        effects.settlementAfterAssets = afterBuckets.settlementBalanceAssets;
        effects.freeSettlementAfterAssets = afterBuckets.freeSettlementAssets;
        _recordCommitment(orderId, effects);
        pending.commitMaxSkewAssets = _currentMaxSkewAssets(0);
    }

    function recordCommitment(
        uint64 orderId,
        CfdEnginePlanTypes.CloseCommitment calldata effects
    ) external onlyRouter {
        _recordCommitment(orderId, effects);
    }

    function _recordCommitment(
        uint64 orderId,
        CfdEnginePlanTypes.CloseCommitment memory effects
    ) private {
        StoredPendingIntent storage pending = _pendingIntents[orderId];
        if (pending.account == address(0)) {
            revert OrderLifecycleBook__OrderNotPending(orderId);
        }
        uint256 gross = effects.carryCollectedAssets + pending.executionBountyAssets;
        if (gross > pending.bounds.maxGrossAccountDebitAssets) {
            revert OrderLifecycleBook__CommitmentBoundExceeded(
                OrderV3Types.ConstraintKind.GrossAccountDebit, gross, pending.bounds.maxGrossAccountDebitAssets
            );
        }
        if (effects.carryCollectedAssets > pending.bounds.maxActionChargeAssets) {
            revert OrderLifecycleBook__CommitmentBoundExceeded(
                OrderV3Types.ConstraintKind.ActionCharge,
                effects.carryCollectedAssets,
                pending.bounds.maxActionChargeAssets
            );
        }
        if (
            effects.settlementBeforeAssets != effects.settlementAfterAssets + effects.carryCollectedAssets
                || effects.bountyFromFreeAssets != pending.executionBountyAssets
        ) {
            revert OrderLifecycleBook__InvalidCommitmentEffects();
        }
        pending.commitment = StoredCommitment({
            carryCollectedAssets: effects.carryCollectedAssets,
            carryOutstandingAssets: effects.carryOutstandingAssets,
            bountyFromFreeAssets: SafeCast.toUint96(effects.bountyFromFreeAssets),
            settlementAfterAssets: effects.settlementAfterAssets,
            freeSettlementAfterAssets: effects.freeSettlementAfterAssets
        });
    }

    /// @inheritdoc IOrderLifecycleBook
    function validateBountyFunding(
        uint64 orderId
    ) external view override {
        StoredPendingIntent storage pending = _pendingIntents[orderId];
        if (pending.account == address(0)) {
            revert OrderLifecycleBook__OrderNotPending(orderId);
        }
        IMarginClearinghouse clearinghouse = IMarginClearinghouse(CLEARINGHOUSE);
        clearinghouse.validateBountyReservation(
            pending.account, IMarginClearinghouse.BountyKind.Order, orderId, pending.executionBountyAssets
        );
        IMarginClearinghouse.BountyReservation memory reservation =
            clearinghouse.getBountyReservation(IMarginClearinghouse.BountyKind.Order, orderId);
        uint256 freeFunded =
            _protectionAttempts[orderId] ? pending.executionBountyAssets : pending.commitment.bountyFromFreeAssets;
        if (reservation.freeFundedAssets != freeFunded) {
            revert OrderLifecycleBook__BountyFundingMismatch(orderId);
        }
    }

    /// @inheritdoc IOrderLifecycleBook
    function registerProtectionAttempt(
        uint64 orderId
    ) external override onlyRouter {
        StoredPendingIntent storage pending = _pendingIntents[orderId];
        if (pending.account == address(0) || pending.bounds.expectedConfigHash != bytes32(0)) {
            revert OrderLifecycleBook__InvalidProtectionAttempt(orderId);
        }
        if (_protectionAttempts[orderId]) {
            revert OrderLifecycleBook__ProtectionAttemptAlreadyRegistered(orderId);
        }
        _protectionAttempts[orderId] = true;
        emit ProtectionAttemptRegistered(orderId);
    }

    /// @inheritdoc IOrderLifecycleBook
    function isProtectionAttempt(
        uint64 orderId
    ) external view override returns (bool registered) {
        return _protectionAttempts[orderId];
    }

    /// @inheritdoc IOrderLifecycleBook
    function finalize(
        OrderV3Types.OrderReceipt calldata receipt
    ) external override onlyRouter returns (bytes32 receiptHash) {
        StoredPendingIntent storage pending = _pendingIntents[receipt.orderId];
        if (pending.account == address(0)) {
            revert OrderLifecycleBook__OrderNotPending(receipt.orderId);
        }
        bool reservationMismatch = receipt.reason == OrderV3Types.TerminalReason.ExpiredReservationMismatch;
        // Discrepancy recovery authenticates the independent committed funding, even if the entitlement word is
        // corrupt. The receipt retains that reported entitlement as evidence; arbitrary partial refunds stay invalid.
        uint256 expectedResolvedBounty = reservationMismatch && !_protectionAttempts[receipt.orderId]
            ? pending.commitment.bountyFromFreeAssets
            : pending.executionBountyAssets;
        if (
            receipt.account != pending.account || receipt.clientOrderId != pending.clientOrderId
                || receipt.intentHash != pending.intentHash
                || receipt.expectedConfigHash != pending.bounds.expectedConfigHash
                || keccak256(abi.encode(receipt.commitment))
                    != keccak256(abi.encode(_expandCommitment(pending.commitment)))
                || receipt.bounty.bountyEntitlementAssets != pending.executionBountyAssets
                || (receipt.bountyAssets != expectedResolvedBounty
                    && !(reservationMismatch && receipt.bountyAssets == 0))
                || keccak256(abi.encode(receipt.timing)) != keccak256(abi.encode(pending.timing))
        ) {
            revert OrderLifecycleBook__ReceiptIdentityMismatch(receipt.orderId);
        }
        _validateTerminalOutcome(receipt, pending.bounds);
        if (block.number > type(uint64).max || block.timestamp > type(uint64).max) {
            revert OrderLifecycleBook__TerminalClockOverflow();
        }

        uint64 terminalBlock = uint64(block.number);
        uint64 terminalTime = uint64(block.timestamp);
        receiptHash = keccak256(
            abi.encode(RECEIPT_TYPEHASH, block.chainid, address(this), ROUTER, terminalBlock, terminalTime, receipt)
        );

        _outcomes[receipt.orderId] = OrderV3Types.TerminalOutcome({
            account: receipt.account,
            terminalBlock: terminalBlock,
            status: receipt.status,
            reason: receipt.reason,
            receiptHash: receiptHash
        });
        _terminalTiming[receipt.orderId] = pending.timing;
        if (pending.reserveLots != 0) {
            uint256 group = pending.reserveCutoff;
            if (pending.reservesClose) {
                group = CLOSE_RESERVES;
                --_closeReserveWindow.pendingCount;
                if (pending.reserveClosePayoutAssets != 0) {
                    _updateReserveLots(
                        CLOSE_PAYOUT_RESERVES,
                        CfdTypes.Side.LONG,
                        pending.reserveClosePayoutAssets,
                        pending.timing.executionDeadline,
                        false
                    );
                }
            } else if (pending.reserveCutoff == _openReserveWindow.riskOffCutoff) {
                --_openReserveWindow.pendingCount;
            }
            _updateReserveLots(group, pending.reserveSide, pending.reserveLots, pending.timing.executionDeadline, false);
        }
        delete _pendingIntents[receipt.orderId];
        delete _protectionAttempts[receipt.orderId];

        // The router unlinks the order before finalizing its receipt. The engine checks that the account queue is empty.
        if (CLEARINGHOUSE.code.length != 0) {
            (uint256 pledged, uint256 released) = IMarginClearinghouse(CLEARINGHOUSE).protectedTopUps(receipt.account);
            if (pledged != 0 || released != 0) {
                ICfdEngineCore(ENGINE).releaseProtectedTopUp(receipt.account);
            }
        }

        emit OrderFinalized(
            receipt.orderId, receipt.account, receipt.clientOrderId, receiptHash, terminalBlock, terminalTime, receipt
        );
    }

    /// @inheritdoc IOrderLifecycleBook
    function clientIntent(
        address account,
        bytes32 clientOrderId
    ) external view override returns (OrderV3Types.ClientIntent memory intent) {
        return _clientIntents[account][clientOrderId];
    }

    /// @inheritdoc IOrderLifecycleBook
    function pendingIntent(
        uint64 orderId
    ) external view override returns (OrderV3Types.PendingIntent memory intent) {
        StoredPendingIntent storage stored = _pendingIntents[orderId];
        intent.account = stored.account;
        intent.clientOrderId = stored.clientOrderId;
        intent.intentHash = stored.intentHash;
        intent.executionBountyAssets = stored.executionBountyAssets;
        intent.commitment = _expandCommitment(stored.commitment);
        intent.bounds = _expandBounds(stored.bounds);
        intent.timing = stored.timing;
    }

    /// @inheritdoc IOrderLifecycleBook
    function closeRequiresFullExit(
        uint64 orderId
    ) external view override returns (bool) {
        return _pendingIntents[orderId].closeRequiresFullExit;
    }

    /// @inheritdoc IOrderLifecycleBook
    function openCommitMaxSkewAssets(
        uint64 orderId
    ) external view override returns (uint256) {
        return _pendingIntents[orderId].commitMaxSkewAssets;
    }

    function _expandCommitment(
        StoredCommitment storage stored
    ) private view returns (CfdEnginePlanTypes.CloseCommitment memory effects) {
        effects.carryCollectedAssets = stored.carryCollectedAssets;
        effects.carryOutstandingAssets = stored.carryOutstandingAssets;
        effects.bountyFromFreeAssets = stored.bountyFromFreeAssets;
        effects.settlementAfterAssets = stored.settlementAfterAssets;
        effects.settlementBeforeAssets = effects.settlementAfterAssets + effects.carryCollectedAssets;
        effects.freeSettlementAfterAssets = stored.freeSettlementAfterAssets;
    }

    /// @inheritdoc IOrderLifecycleBook
    function orderTiming(
        uint64 orderId
    ) external view override returns (OrderV3Types.OrderTiming memory) {
        if (_pendingIntents[orderId].account != address(0)) {
            return _pendingIntents[orderId].timing;
        }
        return _terminalTiming[orderId];
    }

    /// @inheritdoc IOrderLifecycleBook
    function pendingPolicy(
        uint64 orderId
    ) external view override returns (OrderV3Types.ExecutionBounds memory bounds) {
        return _expandBounds(_pendingIntents[orderId].bounds);
    }

    function _expandBounds(
        StoredExecutionBounds storage stored
    ) private view returns (OrderV3Types.ExecutionBounds memory bounds) {
        bounds.submitBy = stored.submitBy;
        bounds.executionWindowSeconds = stored.executionWindowSeconds;
        bounds.allowedExecutionModes = stored.allowedExecutionModes;
        bounds.expectedConfigHash = stored.expectedConfigHash;
        bounds.maxExecutionBountyAssets = stored.maxExecutionBountyAssets;
        bounds.maxExecutionNotionalAssets = stored.maxExecutionNotionalAssets;
        bounds.maxGrossAccountDebitAssets = stored.maxGrossAccountDebitAssets;
        bounds.maxActionChargeAssets = stored.maxActionChargeAssets;
        bounds.maxExplicitFeesAssets = stored.maxExplicitFeesAssets;
        bounds.maxPostPositionSize = stored.maxPostPositionSize;
        bounds.minPostSettlementBalanceAssets = stored.minPostSettlementBalanceAssets;
        bounds.minPostPositionEquityAssets = stored.minPostPositionEquityAssets;
        bounds.maxPostLeverageBps = stored.maxPostLeverageBps;
    }

    /// @inheritdoc IOrderLifecycleBook
    function lifecycleStatus(
        uint64 orderId
    ) external view override returns (OrderV3Types.LifecycleStatus status) {
        if (_pendingIntents[orderId].account != address(0)) {
            return OrderV3Types.LifecycleStatus.Pending;
        }
        return _outcomes[orderId].status;
    }

    /// @inheritdoc IOrderLifecycleBook
    function terminalOutcome(
        uint64 orderId
    ) external view override returns (OrderV3Types.TerminalOutcome memory) {
        return _outcomes[orderId];
    }

    /// @inheritdoc IOrderLifecycleBook
    function verifyReceipt(
        OrderV3Types.OrderReceipt calldata receipt,
        uint64 terminalTime
    ) external view override returns (bool) {
        OrderV3Types.TerminalOutcome storage stored = _outcomes[receipt.orderId];
        if (stored.status == OrderV3Types.LifecycleStatus.None || stored.account != receipt.account) {
            return false;
        }
        bytes32 suppliedHash = keccak256(
            abi.encode(
                RECEIPT_TYPEHASH, block.chainid, address(this), ROUTER, stored.terminalBlock, terminalTime, receipt
            )
        );
        return stored.receiptHash == suppliedHash;
    }

    /// @notice Enforces monotonic and semantically valid terminal transitions.
    function _validateTerminalOutcome(
        OrderV3Types.OrderReceipt calldata receipt,
        StoredExecutionBounds storage bounds
    ) private view {
        if (receipt.executor == address(0)) {
            revert OrderLifecycleBook__InvalidTerminalOutcome();
        }
        if (receipt.reason == OrderV3Types.TerminalReason.ExpiredReservationMismatch) {
            if (
                receipt.status != OrderV3Types.LifecycleStatus.Failed
                    || block.timestamp <= receipt.timing.executionDeadline
                    || receipt.bounty.discrepancy == OrderV3Types.ReservationDiscrepancy.None
                    || receipt.bounty.bountyPaidAssets != 0 || receipt.bounty.bountyForfeitedAssets != 0
                    || receipt.bountyAssets != receipt.bounty.bountyRefundedAssets || !_isEmptyFailure(receipt.failure)
            ) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            if (receipt.bountyAssets == 0
                    ? (receipt.bountyRecipient != address(0)
                            || receipt.bountyDisposition != OrderV3Types.BountyDisposition.None)
                    : (receipt.bountyRecipient != receipt.account
                            || receipt.bountyDisposition != OrderV3Types.BountyDisposition.RefundedToAccount)) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            _validateNoPriceEvidence(receipt);
            return;
        }
        if (
            receipt.bounty.discrepancy != OrderV3Types.ReservationDiscrepancy.None
                || receipt.bounty.bountyPaidAssets + receipt.bounty.bountyRefundedAssets
                        + receipt.bounty.bountyForfeitedAssets != receipt.bountyAssets
        ) {
            revert OrderLifecycleBook__InvalidTerminalOutcome();
        }
        _validateBountyDisposition(receipt);

        if (receipt.status == OrderV3Types.LifecycleStatus.Executed) {
            if (
                receipt.reason != OrderV3Types.TerminalReason.Executed || !receipt.priceReachedEngine
                    || !_isEmptyFailure(receipt.failure)
            ) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            _validateOracleEvidence(receipt);
            return;
        }
        if (
            receipt.status != OrderV3Types.LifecycleStatus.Failed || receipt.reason == OrderV3Types.TerminalReason.None
                || receipt.reason == OrderV3Types.TerminalReason.Executed
        ) {
            revert OrderLifecycleBook__InvalidTerminalOutcome();
        }

        OrderV3Types.TerminalReason reason = receipt.reason;
        if (reason == OrderV3Types.TerminalReason.RiskOff) {
            _validateNoPriceEvidence(receipt);
            if (!_isEmptyFailure(receipt.failure)) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            return;
        }
        if (reason == OrderV3Types.TerminalReason.AccountLiquidated) {
            if (
                receipt.executionMode != OrderV3Types.ExecutionMode.None
                    || receipt.priceSource != OrderV3Types.PriceSource.Liquidation || receipt.executionPrice == 0
                    || receipt.neutralMarkPrice == 0 || receipt.oraclePublishTime == 0 || receipt.priceReachedEngine
                    || !_isEmptyFailure(receipt.failure)
            ) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            return;
        }
        if (reason == OrderV3Types.TerminalReason.Expired || reason == OrderV3Types.TerminalReason.ConfigMismatch) {
            _validateNoPriceEvidence(receipt);
            if (
                !_isEmptyFailure(receipt.failure)
                    || (reason == OrderV3Types.TerminalReason.ConfigMismatch
                        && receipt.expectedConfigHash == receipt.observedConfigHash)
            ) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            return;
        }

        _validateOracleEvidence(receipt);
        if (reason == OrderV3Types.TerminalReason.Slippage) {
            if (receipt.priceReachedEngine || !_isEmptyFailure(receipt.failure)) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            return;
        }
        if (reason == OrderV3Types.TerminalReason.ExecutionModeDisallowed) {
            OrderV3Types.FailureDetails calldata failure = receipt.failure;
            if (
                receipt.priceReachedEngine
                    || failure.selector
                        != ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ExecutionModeDisallowed.selector
                    || failure.category != 0 || failure.code != 0
                    || failure.constraint != OrderV3Types.ConstraintKind.None
                    || failure.actual != uint256(receipt.executionMode) || failure.limit != bounds.allowedExecutionModes
                    || failure.revertDataHash == bytes32(0)
            ) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            return;
        }
        if (reason == OrderV3Types.TerminalReason.ConstraintViolation) {
            OrderV3Types.FailureDetails calldata failure = receipt.failure;
            if (
                receipt.priceReachedEngine
                    || failure.selector
                        != ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__ConstraintViolation.selector
                    || failure.category != 0 || failure.code != 0
                    || failure.constraint == OrderV3Types.ConstraintKind.None
                    || failure.limit != _constraintLimit(bounds, failure.constraint)
                    || failure.revertDataHash == bytes32(0)
            ) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            return;
        }
        if (reason == OrderV3Types.TerminalReason.PlannerRejected) {
            OrderV3Types.FailureDetails calldata failure = receipt.failure;
            if (
                failure.selector != ICfdEngineTypes.CfdEngine__TypedOrderFailure.selector || failure.category == 0
                    || failure.category > 2 || failure.code == 0
                    || failure.constraint != OrderV3Types.ConstraintKind.None || failure.actual != 0
                    || failure.limit != 0 || failure.revertDataHash == bytes32(0)
            ) {
                revert OrderLifecycleBook__InvalidTerminalOutcome();
            }
            return;
        }
        revert OrderLifecycleBook__InvalidTerminalOutcome();
    }

    function _validateBountyDisposition(
        OrderV3Types.OrderReceipt calldata receipt
    ) private view {
        uint256 paid;
        uint256 refunded;
        uint256 forfeited;
        address recipient;
        OrderV3Types.BountyDisposition disposition;
        uint256 bounty = receipt.bountyAssets;
        if (bounty != 0) {
            if (receipt.reason == OrderV3Types.TerminalReason.RiskOff) {
                refunded = bounty;
                recipient = receipt.account;
                disposition = OrderV3Types.BountyDisposition.RefundedToAccount;
            } else if (receipt.reason == OrderV3Types.TerminalReason.AccountLiquidated) {
                forfeited = bounty;
                recipient = ICfdEngineCore(ENGINE).protocolTreasury();
                disposition = OrderV3Types.BountyDisposition.Forfeited;
            } else {
                paid = bounty;
                recipient = receipt.executor;
                disposition = OrderV3Types.BountyDisposition.Paid;
            }
        }

        if (
            receipt.bountyDisposition != disposition || receipt.bountyRecipient != recipient
                || receipt.bounty.bountyPaidAssets != paid || receipt.bounty.bountyRefundedAssets != refunded
                || receipt.bounty.bountyForfeitedAssets != forfeited
        ) {
            revert OrderLifecycleBook__InvalidTerminalOutcome();
        }
    }

    function _validateOracleEvidence(
        OrderV3Types.OrderReceipt calldata receipt
    ) private pure {
        // A zero expectation is the internal protected-order marker; its receipt still carries the observed digest.
        if (
            receipt.executionMode == OrderV3Types.ExecutionMode.None
                || receipt.priceSource != OrderV3Types.PriceSource.OracleExecution || receipt.executionPrice == 0
                || receipt.neutralMarkPrice == 0 || receipt.oraclePublishTime == 0
                || (receipt.expectedConfigHash != bytes32(0)
                    && receipt.expectedConfigHash != receipt.observedConfigHash)
        ) {
            revert OrderLifecycleBook__InvalidTerminalOutcome();
        }
    }

    function _validateNoPriceEvidence(
        OrderV3Types.OrderReceipt calldata receipt
    ) private pure {
        if (
            receipt.executionMode != OrderV3Types.ExecutionMode.None
                || receipt.priceSource != OrderV3Types.PriceSource.None || receipt.executionPrice != 0
                || receipt.oraclePublishTime != 0 || receipt.priceReachedEngine
        ) {
            revert OrderLifecycleBook__InvalidTerminalOutcome();
        }
    }

    function _isEmptyFailure(
        OrderV3Types.FailureDetails calldata failure
    ) private pure returns (bool) {
        return failure.selector == bytes4(0) && failure.category == 0 && failure.code == 0
            && failure.constraint == OrderV3Types.ConstraintKind.None && failure.actual == 0 && failure.limit == 0
            && failure.revertDataHash == bytes32(0);
    }

    function _constraintLimit(
        StoredExecutionBounds storage bounds,
        OrderV3Types.ConstraintKind constraint
    ) private view returns (uint256 limit) {
        if (constraint == OrderV3Types.ConstraintKind.ExecutionBounty) {
            return bounds.maxExecutionBountyAssets;
        }
        if (constraint == OrderV3Types.ConstraintKind.ExecutionNotional) {
            return bounds.maxExecutionNotionalAssets;
        }
        if (constraint == OrderV3Types.ConstraintKind.GrossAccountDebit) {
            return bounds.maxGrossAccountDebitAssets;
        }
        if (constraint == OrderV3Types.ConstraintKind.ActionCharge) {
            return bounds.maxActionChargeAssets;
        }
        if (constraint == OrderV3Types.ConstraintKind.ExplicitFees) {
            return bounds.maxExplicitFeesAssets;
        }
        if (constraint == OrderV3Types.ConstraintKind.PostPositionSize) {
            return bounds.maxPostPositionSize;
        }
        if (constraint == OrderV3Types.ConstraintKind.PostSettlementBalance) {
            return bounds.minPostSettlementBalanceAssets;
        }
        if (constraint == OrderV3Types.ConstraintKind.PostPositionEquity) {
            return bounds.minPostPositionEquityAssets;
        }
        if (constraint == OrderV3Types.ConstraintKind.PostLeverage) {
            return bounds.maxPostLeverageBps;
        }
        revert OrderLifecycleBook__InvalidTerminalOutcome();
    }

    }
