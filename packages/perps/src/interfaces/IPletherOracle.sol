// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {ICfdEngineCore} from "@plether/perps/interfaces/ICfdEngineCore.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {IPyth} from "@plether/shared/interfaces/IPyth.sol";

/// @title Plether perps basket oracle interface
/// @notice Builds a capped, mode-aware Pyth basket for perps execution, liquidation, and pool accounting.
/// @dev Basket prices and aggregate confidence use 8 decimals. Current-basket updates are Router-only and consume
///      a complete signed Pyth basket within a bounded live window; historical order resolution remains permissionless. The Router installs
///      returned current marks in the Engine in the same transaction.
interface IPletherOracle {

    /// @notice Action whose freshness and component-timing policy is applied to a basket read.
    enum PriceMode {
        /// @notice Delayed order execution or the corresponding neutral current-basket read.
        OrderExecution,
        /// @notice Refresh of the engine's cached mark, including the policy used for voluntary closes.
        MarkRefresh,
        /// @notice Liquidation price resolution.
        Liquidation,
        /// @notice HousePool reconciliation or withdrawal accounting.
        PoolReconcile
    }

    /// @notice Validated basket price and the policy metadata used to produce it.
    /// @param price Action price in 8-decimal units; specialized execution paths may shift it against an account.
    /// @param markPrice Neutral capped basket price in 8-decimal units, before any action-specific adverse shift.
    /// @param publishTime Earliest component publish time as a Unix timestamp.
    /// @param updateFee Funding quoted for this resolution in wei (parse plus update for history), zero for view/cache;
    ///        an unavailable nonreverting historical parse reports the fee even though it is refunded or deferred.
    /// @param maxStaleness Effective maximum component age in seconds for the selected policy.
    /// @param closeOnly Whether current policy prohibits opens and increases; callers enforce this flag.
    /// @param oracleFrozen Whether the frozen-oracle calendar policy was active when the snapshot was built.
    /// @param isFadWindow Whether FAD controls were active when the snapshot was built.
    struct PriceSnapshot {
        uint256 price;
        uint256 markPrice;
        uint64 publishTime;
        uint256 updateFee;
        uint256 maxStaleness;
        bool closeOnly;
        bool oracleFrozen;
        bool isFadWindow;
    }

    /// @notice Validated liquidation prices shared by a batch of accounts.
    /// @param longPrice Price adverse to a LONG position, in 8-decimal units.
    /// @param shortPrice Price adverse to a SHORT position, in 8-decimal units.
    /// @param markPrice Neutral capped basket price, in 8-decimal units.
    /// @param publishTime Earliest component publish time as a Unix timestamp.
    /// @param updateFee Pyth fee paid for the shared update, in wei.
    struct LiquidationBatchSnapshot {
        uint256 longPrice;
        uint256 shortPrice;
        uint256 markPrice;
        uint64 publishTime;
        uint256 updateFee;
    }

    /// @notice Oracle and stored-mark constraints selected for one action under current calendar state.
    /// @param closeOnly Whether the regime prohibits opens and increases.
    /// @param requireStoredMark Whether the action requires a nonzero cached engine mark.
    /// @param allowAnyStoredMark Whether a required cached mark may be used without an age limit.
    /// @param maxStaleness Maximum component or mark age in seconds when age is enforced.
    /// @param oracleFrozen Whether frozen-oracle policy is active.
    /// @param isFadWindow Whether FAD controls are active.
    struct PolicySnapshot {
        bool closeOnly;
        bool requireStoredMark;
        bool allowAnyStoredMark;
        uint256 maxStaleness;
        bool oracleFrozen;
        bool isFadWindow;
    }

    /// @notice Complete mutable oracle-policy configuration.
    /// @param orderExecutionStalenessLimit Maximum live order-execution and mark-refresh component age, in seconds.
    /// @param liquidationStalenessLimit Maximum live liquidation component age, in seconds.
    /// @param basketMaxConfidenceRatioBps Maximum accepted aggregate basket confidence-to-price ratio, in basis points.
    /// @param minOrderSettlementDelay Minimum time after commit before a historical component can qualify, in seconds.
    /// @param orderSettlementWindow Post-commit window for a unique historical execution tick, in seconds.
    /// @param maxComponentPublishTimeDivergence Maximum component-time divergence for a historical basket, in seconds.
    /// @param adverseConfidenceMultiplierBps Basis-point multiplier applied to aggregate confidence for adverse pricing.
    struct OracleConfig {
        uint256 orderExecutionStalenessLimit;
        uint256 liquidationStalenessLimit;
        uint256 basketMaxConfidenceRatioBps;
        uint256 minOrderSettlementDelay;
        uint256 orderSettlementWindow;
        uint256 maxComponentPublishTimeDivergence;
        uint256 adverseConfidenceMultiplierBps;
    }

    /// @notice Inputs that identify and price one delayed order.
    /// @param commitTime Order commit time used to calculate the live historical publish-time window.
    /// @param targetPrice Router-enforced slippage target in 8-decimal units; the oracle does not inspect this field.
    /// @param side Position side used to choose the adverse confidence-shift direction.
    /// @param isClose Whether the order reduces a position; also waives the confidence shift during frozen policy.
    /// @param revertOnHistoricalUnavailable Whether failure to find a unique historical tick reverts instead of
    ///        returning `ok == false`.
    struct OrderExecutionRequest {
        uint64 commitTime;
        uint256 targetPrice;
        CfdTypes.Side side;
        bool isClose;
        bool revertOnHistoricalUnavailable;
    }

    /// @notice Neutral historical basket that a batch caller may offer for a later compatible order.
    /// @dev Callers should pass through a cache returned by `updateBatchOrderExecutionPrice`; fabricated cache contents
    ///      are not independently authenticated by the oracle. Stored-feed timestamp coverage is checked on reuse.
    ///      The Router accepts no external cache and only reuses successful results within its current batch.
    /// @param hasHistoricalBasket Whether the remaining fields contain a reusable historical basket.
    /// @param minReusableCommitTime Earliest commit time for which the cached tick was originally proven valid.
    /// @param price Neutral, pre-cap basket price in 8-decimal units.
    /// @param confidence Aggregate basket confidence in 8-decimal price units.
    /// @param publishTime Newest component publish time for the cached basket and Engine mark.
    /// @param oldestPublishTime Oldest component publish time, used to check the next order's settlement delay.
    /// @param componentPublishTimes Parsed publish times in configured feed order, used to check stored-feed coverage.
    struct BatchOrderPriceCache {
        bool hasHistoricalBasket;
        uint64 minReusableCommitTime;
        uint256 price;
        uint256 confidence;
        uint64 publishTime;
        uint64 oldestPublishTime;
        uint256[] componentPublishTimes;
    }

    /// @notice Thrown when the caller is not the engine's configured order router.
    error PletherOracle__Unauthorized();
    /// @notice Thrown when a caller tries to claim with no deferred ETH refund.
    error PletherOracle__NothingToClaim();
    /// @notice Thrown when sending a deferred ETH refund to its selected recipient fails.
    error PletherOracle__EthTransferFailed();
    /// @notice Thrown when the selected deferred-refund recipient is the zero address.
    error PletherOracle__InvalidRefundRecipient();
    /// @notice Thrown when deployment is attempted with an empty basket.
    error PletherOracle__NoFeeds();
    /// @notice Thrown when basket arrays or parsed feed results have incompatible lengths or ordering.
    /// @param feedIdsLength Number of configured or returned feed ids.
    /// @param quantitiesLength Number of configured weights.
    /// @param basePricesLength Number of configured base prices.
    /// @param inversionsLength Number of configured inversion flags.
    error PletherOracle__ArrayLengthMismatch(
        uint256 feedIdsLength, uint256 quantitiesLength, uint256 basePricesLength, uint256 inversionsLength
    );
    /// @notice Thrown when a configured basket component has a zero normalization base price.
    /// @param index Zero-based component index.
    error PletherOracle__ZeroBasePrice(uint256 index);
    /// @notice Thrown when a configured basket component has zero weight.
    /// @param index Zero-based component index.
    error PletherOracle__ZeroWeight(uint256 index);
    /// @notice Thrown when configured 18-decimal basket weights do not sum exactly to `1e18`.
    /// @param totalWeight Actual sum of the supplied weights.
    error PletherOracle__InvalidTotalWeight(uint256 totalWeight);
    /// @notice Thrown when deployment is attempted with the zero Pyth address.
    error PletherOracle__ZeroPyth();
    /// @notice Thrown when the nonzero Pyth endpoint has no deployed code.
    error PletherOracle__InvalidPyth();
    /// @notice Thrown when a Pyth fee or update is requested with no update payloads.
    error PletherOracle__MissingUpdateData();
    /// @notice Historical parsing failed for a reason other than a missing qualifying update.
    error PletherOracle__HistoricalParserFailure(bytes4 selector, uint256 returndataLength);
    /// @notice Thrown when `msg.value` does not cover Pyth's quoted fee.
    /// @param provided ETH supplied in wei.
    /// @param required ETH required by Pyth in wei.
    error PletherOracle__InsufficientFee(uint256 provided, uint256 required);
    /// @notice Thrown when a current basket predates the engine's cached mark.
    /// @param publishTime Basket publish time.
    /// @param lastMarkTime Engine cached-mark publish time.
    error PletherOracle__PriceOutOfOrder(uint64 publishTime, uint64 lastMarkTime);
    /// @notice A signed live component predates the feed's accepted timestamp or the initial Engine mark floor.
    error PletherOracle__FeedTimeOutOfOrder(bytes32 feedId, uint256 publishTime, uint256 acceptedPublishTime);
    /// @notice A replay disagrees with the Engine mark at the same oracle timestamp.
    error PletherOracle__EqualTimeMarkMismatch(uint64 publishTime, uint256 basketPrice, uint256 enginePrice);
    /// @notice No signed live basket has been accepted yet.
    error PletherOracle__NoAcceptedBasket();
    /// @notice Basket feed identifiers must be distinct and nonzero.
    error PletherOracle__InvalidFeedId(bytes32 feedId);

    /// @notice Stored Pyth data does not cover a parsed component or a reused historical basket.
    /// @param feedId Component whose stored timestamp is behind.
    /// @param storedPublishTime Current stored component timestamp.
    /// @param requiredPublishTime Minimum timestamp required by this resolution.
    error PletherOracle__StoredFeedBehind(bytes32 feedId, uint256 storedPublishTime, uint256 requiredPublishTime);
    /// @notice A reused cache has the wrong number of component times or inconsistent oldest and newest times.
    error PletherOracle__InvalidBatchCacheTimes();
    /// @notice Thrown when a component is future-dated, too old, or required historical data is unavailable.
    /// @param mode Action policy under which validation failed.
    /// @param feedId Failing Pyth feed id, or zero when no individual historical feed is available.
    /// @param publishTime Component publish time or attempted historical-window endpoint.
    /// @param maxStaleness Maximum permitted age in seconds.
    /// @param currentTimestamp Timestamp used for validation.
    error PletherOracle__StalePrice(
        PriceMode mode, bytes32 feedId, uint256 publishTime, uint256 maxStaleness, uint256 currentTimestamp
    );
    /// @notice Thrown when a Pyth component price is nonpositive.
    /// @param feedId Failing Pyth feed id, or zero for an internal normalization failure.
    /// @param price Raw signed Pyth price.
    error PletherOracle__InvalidPrice(bytes32 feedId, int64 price);
    /// @notice An inverted feed's confidence interval reaches a nonpositive raw price.
    error PletherOracle__InvalidInverseConfidence(bytes32 feedId, int64 price, uint64 confidence);
    /// @notice Thrown when the aggregate basket confidence-to-price ratio exceeds its configured limit.
    /// @param mode Action policy under which validation failed.
    /// @param basketConfidence Aggregate weighted confidence in 8-decimal basket-price units.
    /// @param basketPrice Aggregate weighted basket price in 8-decimal units.
    /// @param maxConfidenceBps Maximum permitted basket confidence ratio in basis points.
    error PletherOracle__BasketConfidenceTooWide(
        PriceMode mode, uint256 basketConfidence, uint256 basketPrice, uint256 maxConfidenceBps
    );
    /// @notice Thrown when basket component publish times are too far apart.
    /// @param mode Action policy under which validation failed.
    /// @param minPublishTime Earliest component publish time.
    /// @param maxPublishTime Latest component publish time.
    /// @param maxDivergence Maximum permitted difference in seconds.
    error PletherOracle__PublishTimeDivergence(
        PriceMode mode, uint256 minPublishTime, uint256 maxPublishTime, uint256 maxDivergence
    );
    /// @notice A pool-reconciliation basket contains a feed published before the current LP epoch.
    error PletherOracle__PoolEpochComponentTooOld(uint256 minPublishTime, uint256 epochStart);
    /// @notice Thrown when weighted basket construction rounds or resolves to zero.
    error PletherOracle__ZeroBasketPrice();
    /// @notice Thrown when an execution observation would produce a zero price after the adverse adjustment.
    error PletherOracle__ZeroExecutionPrice();
    /// @notice Thrown when confidence limits exceed their bounds or permit a full-price adverse adjustment.
    error PletherOracle__InvalidConfidenceConfig();
    /// @notice Thrown when configuration contains a zero required window or an excessive component divergence.
    error PletherOracle__InvalidSettlementConfig();

    /// @notice Emitted when an immediate ETH refund fails and becomes claimable.
    /// @param recipient Account credited with the deferred refund.
    /// @param amount Deferred ETH amount in wei.
    event EthRefundDeferred(address indexed recipient, uint256 amount);
    /// @notice Emitted when an account claims its deferred ETH refund.
    /// @param recipient Account that received the refund.
    /// @param amount Claimed ETH amount in wei.
    event EthRefundClaimed(address indexed recipient, uint256 amount);
    /// @notice Emitted when a beneficiary claims its deferred ETH to a selected recipient.
    /// @param beneficiary Account whose deferred credit was consumed.
    /// @param recipient Account receiving the refund.
    /// @param amount Claimed ETH amount in wei.
    event EthRefundClaimedTo(address indexed beneficiary, address indexed recipient, uint256 amount);

    /// @notice Atomically applies oracle update data and returns the validated price snapshot for `mode`.
    /// @dev Router-only. Pays one Pyth parse fee for nonempty live data, validates the accepted neutral basket under the selected freshness,
    ///      confidence, component-timing, and publish-order policy, then caps price at `engine.CAP_PRICE()`. It does not
    ///      update the engine mark. Execution callers should consume this returned snapshot instead of splitting an
    ///      update from a later `getLatestPrice` read. Empty data replays the accepted basket at zero fee. Frozen policy
    ///      replays the Engine mark at zero fee. ETH above the fee is refunded or deferred.
    /// @param refundRecipient Recipient for any ETH left after paying Pyth fees
    /// @param pythUpdateData Pyth price update blobs
    /// @param mode Oracle policy mode to apply
    /// @return snapshot Validated price, mark, publish time, fee, and policy metadata
    function updatePrice(
        address refundRecipient,
        bytes[] calldata pythUpdateData,
        PriceMode mode
    ) external payable returns (PriceSnapshot memory snapshot);

    /// @notice Applies order-execution update data and returns a validated execution price.
    /// @dev Outside frozen-oracle policy, resolves a unique historical basket in
    ///      `[commitTime + minOrderSettlementDelay, min(commitTime + orderSettlementWindow, block.timestamp)]`.
    ///      Frozen policy instead replays the Engine mark at zero fee under the frozen age limit. Historical resolution
    ///      also updates storage from the same payload and verifies coverage before returning. The raw price is shifted
    ///      against the requested side by aggregate confidence and then capped. Frozen voluntary closes skip the shift.
    ///      `markPrice` is the neutral capped price.
    ///      This function reports but does not enforce close-only policy and ignores `request.targetPrice`. Successful
    ///      historical calls do not refund overpayment; supply exactly `getOrderExecutionFee`. Frozen calls refund
    ///      overpayment. If Pyth reports no qualifying update in the supplied payload and the request permits it,
    ///      the full quote is refunded or deferred and `ok` is false. This does not prove history is unavailable
    ///      elsewhere. Other parser failures revert with `HistoricalParserFailure`; synchronization failures revert.
    /// @param refundRecipient Recipient for the Pyth-fee refund when a historical parse is unavailable.
    /// @param pythUpdateData Nonempty Pyth update or unique historical-parse payloads.
    /// @param request Commit, side, close, and unavailable-history inputs; its target price is caller-enforced.
    /// @return ok True when a valid execution snapshot was produced
    /// @return snapshot Validated historical or frozen-mode execution snapshot
    function updateOrderExecutionPrice(
        address refundRecipient,
        bytes[] calldata pythUpdateData,
        OrderExecutionRequest calldata request
    ) external payable returns (bool ok, PriceSnapshot memory snapshot);

    /// @notice Batch variant that can reuse a historical tick already proven unique for later commits.
    /// @dev Outside frozen policy, reuse requires all component publish times to fit the new order's settlement range
    ///      and the new commit to be covered by `minReusableCommitTime`. Reuse pays no
    ///      Pyth fee after checking stored-feed coverage; it does not authenticate cache prices or refund supplied ETH.
    ///      Otherwise, fee handling and price construction
    ///      match `updateOrderExecutionPrice`. Only a successful new parse and synchronization extends `nextCache`; a frozen
    ///      current basket is never cached.
    /// @param refundRecipient Recipient for the Pyth-fee refund when a historical parse is unavailable.
    /// @param pythUpdateData Pyth payloads, which may be unused when `cache` is reusable.
    /// @param request Commit, side, close, and unavailable-history inputs; its target price is caller-enforced.
    /// @param cache Historical basket returned by an earlier batch call.
    /// @return ok True when a valid execution snapshot was produced
    /// @return snapshot Validated historical or frozen-mode execution snapshot
    /// @return nextCache Cache to pass to the next batch order
    function updateBatchOrderExecutionPrice(
        address refundRecipient,
        bytes[] calldata pythUpdateData,
        OrderExecutionRequest calldata request,
        BatchOrderPriceCache calldata cache
    ) external payable returns (bool ok, PriceSnapshot memory snapshot, BatchOrderPriceCache memory nextCache);

    /// @notice Applies one liquidation update and returns prices reusable across many accounts.
    /// @dev Router-only. Resolves a signed live basket or replays the frozen Engine mark under liquidation policy and against the
    ///      engine's cached-mark time, then computes both possible side-adverse prices from the same aggregate
    ///      confidence. The engine mark is not updated; excess ETH is refunded or deferred.
    /// @param refundRecipient Recipient for any ETH left after paying Pyth fees.
    /// @param pythUpdateData Nonempty Pyth update payloads.
    /// @return snapshot LONG-adverse, SHORT-adverse, and neutral prices with the shared publish time and update fee.
    function updateLiquidationBatchPrice(
        address refundRecipient,
        bytes[] calldata pythUpdateData
    ) external payable returns (LiquidationBatchSnapshot memory snapshot);

    /// @notice Applies liquidation update data and returns a price adverse to the liquidated account.
    /// @dev Router-only. Resolves a signed live basket or replays the frozen Engine mark under liquidation policy and against the engine's
    ///      cached-mark time, then shifts price against the account's current position side. An account without a
    ///      position receives the neutral basket. The engine mark is not updated; excess ETH is refunded or deferred.
    /// @param refundRecipient Recipient for any ETH left after paying Pyth fees.
    /// @param pythUpdateData Nonempty Pyth update payloads.
    /// @param account Account whose engine position determines the adverse confidence-shift direction.
    /// @return snapshot Adverse 8-decimal price, neutral mark, newest publish time, fee, and policy metadata.
    function updateLiquidationPrice(
        address refundRecipient,
        bytes[] calldata pythUpdateData,
        address account
    ) external payable returns (PriceSnapshot memory snapshot);

    /// @notice Applies oracle update data and returns the current neutral order-policy basket price.
    /// @dev Equivalent to `updatePrice(refundRecipient, pythUpdateData, PriceMode.OrderExecution).price`. It reads the
    ///      current neutral basket; it neither parses a unique post-commit tick nor applies a side-adverse shift.
    /// @param refundRecipient Recipient for any ETH left after paying Pyth fees.
    /// @param pythUpdateData Nonempty Pyth update payloads.
    /// @return latestPrice Latest validated neutral order-policy basket price in 8-decimal units.
    function updatePrice(
        address refundRecipient,
        bytes[] calldata pythUpdateData
    ) external payable returns (uint256 latestPrice);

    /// @notice Returns the current validated oracle snapshot without applying a Pyth update.
    /// @dev Reads the last accepted live basket, or the frozen Engine mark, then enforces age, confidence, component-timing, and
    ///      publish-order policy. Both prices are the neutral capped basket and `updateFee` is zero. The call may revert
    ///      if the accepted state is absent, invalid, or stale.
    /// @param mode Oracle policy mode to apply.
    /// @return snapshot Validated neutral price, mark, publish time, zero fee, and policy metadata.
    function getLatestPrice(
        PriceMode mode
    ) external view returns (PriceSnapshot memory snapshot);

    /// @notice Returns the current validated PoolReconcile snapshot and its aggregate basket confidence.
    /// @dev Applies exactly the same freshness, confidence-width, component-timing, and publish-order validation as
    ///      `getLatestPrice(PriceMode.PoolReconcile)`. The confidence amount is expressed in 8-decimal basket-price
    ///      units and is the value already computed while constructing the validated basket.
    /// @return snapshot Validated neutral PoolReconcile price, mark, publish time, zero fee, and policy metadata.
    /// @return confidence Aggregate basket confidence in 8-decimal price units.
    function getLatestPoolReconcilePrice() external view returns (PriceSnapshot memory snapshot, uint256 confidence);

    /// @notice Returns the current validated neutral order-policy basket price without applying a Pyth update.
    /// @dev Equivalent to `getLatestPrice(PriceMode.OrderExecution).price`; it is neither historical nor side-adjusted.
    /// @return latestPrice Latest validated neutral order-policy basket price in 8-decimal units.
    function getLatestPrice() external view returns (uint256 latestPrice);

    /// @notice Claims the caller's full deferred ETH refund.
    /// @dev Reverts if the caller has no refund or if the nonreentrant ETH transfer fails; a failed transfer restores the
    ///      claimable balance.
    function claimEthRefund() external;

    /// @notice Claims the caller's full deferred ETH refund to a nonzero recipient.
    /// @dev Only the caller's credit is debited. A failed nonreentrant transfer preserves the credit.
    /// @param recipient Address receiving the caller's refund.
    function claimEthRefundTo(
        address payable recipient
    ) external;

    /// @notice Returns deferred ETH refund balance for an account.
    /// @param account Account to inspect.
    /// @return amount Claimable ETH amount in wei.
    function claimableEth(
        address account
    ) external view returns (uint256 amount);

    /// @notice Returns the order-execution oracle policy for open or close commits.
    /// @dev Opens and increases select `OrderExecution`; closes select `MarkRefresh`. The snapshot reports current engine,
    ///      HousePool, and calendar state without reading or updating Pyth.
    /// @param isClose True for close orders, false for open or increase orders.
    /// @return policy Effective policy snapshot.
    function getOrderExecutionPolicy(
        bool isClose
    ) external view returns (PolicySnapshot memory policy);

    /// @notice Applies oracle policy configuration from the configured router.
    /// @dev Callable only by `engine.orderRouter()`. Both staleness limits, the settlement window, and component
    ///      divergence must be nonzero, and divergence cannot exceed the settlement window. Ratio and multiplier fields
    ///      may be zero. This replaces all mutable policy fields without updating Pyth or engine price state.
    /// @param config Complete replacement oracle-policy configuration.
    function applyConfig(
        OracleConfig calldata config
    ) external;

    /// @notice Quotes the ETH fee for a current signed update.
    /// @dev Returns zero for an empty replay or frozen policy.
    /// @param pythUpdateData Nonempty Pyth price-update blobs.
    /// @return pythFee ETH fee required by Pyth, in wei.
    function getUpdateFee(
        bytes[] calldata pythUpdateData
    ) external view returns (uint256 pythFee);

    /// @notice Last Router-accepted live basket mark before action-specific freshness checks.
    function getAcceptedBasketMark() external view returns (bool accepted, uint256 markPrice, uint64 publishTime);

    /// @notice Accepted publish time for each configured feed, in `pythFeedIds` order.
    /// @dev Returns a zero-filled array before the first live basket. Current feed selection never reads Pyth storage.
    function getAcceptedFeedPublishTimes() external view returns (uint256[] memory publishTimes);

    /// @notice Quotes funding for a new execution basket: two Pyth fees for history, zero when frozen.
    /// @dev Historical execution pays separately for unique parsing and stored-feed synchronization. Proven Router
    ///      batch-cache reuse requires zero funding. This quote does not predict cache reuse. Live history rejects empty data.
    /// @param pythUpdateData Nonempty Pyth payloads used for both historical parsing and storage synchronization.
    /// @return executionFunding Required funding in wei under the current frozen/live policy.
    function getOrderExecutionFee(
        bytes[] calldata pythUpdateData
    ) external view returns (uint256 executionFunding);

    /// @notice Returns whether the market calendar allows frozen-oracle policy.
    /// @dev Delegates to the engine's canonical calendar. The recurring window follows Pyth FX hours from Friday
    ///      17:00 New York time through Sunday 16:59:59 New York time, including US daylight-saving transitions.
    ///      Scheduled closure intervals can add freezing. FAD shoulders do not freeze pricing.
    /// @return Whether frozen-oracle policy is active at the current timestamp.
    function isOracleFrozen() external view returns (bool);

    /// @notice Returns the configured live order-execution and mark-refresh component-age limit.
    /// @dev Also bounds component-time divergence for live OrderExecution, MarkRefresh, and PoolReconcile baskets.
    ///      PoolReconcile age validation separately uses the effective Engine/HousePool mark-age limit.
    ///      Frozen-oracle policy uses `engine.fadMaxStaleness()` for age and does not compare component times.
    /// @return Configured live maximum component age in seconds.
    function orderExecutionStalenessLimit() external view returns (uint256);

    /// @notice Returns the configured live liquidation component-age limit.
    /// @dev Frozen-oracle policy uses `engine.fadMaxStaleness()` instead of this value.
    /// @return Configured live maximum liquidation component age in seconds.
    function liquidationStalenessLimit() external view returns (uint256);

    /// @notice Returns the max accepted aggregate basket confidence ratio in basis points.
    /// @return Maximum basket confidence-to-price ratio in basis points.
    function basketMaxConfidenceRatioBps() external view returns (uint256);

    /// @notice Returns the minimum post-commit delay for historical order execution.
    /// @return Minimum difference in seconds between the commit time and each historical component's publish time.
    function minOrderSettlementDelay() external view returns (uint256);

    /// @notice Returns the post-commit settlement window for historical order execution.
    /// @return Historical execution window in seconds.
    function orderSettlementWindow() external view returns (uint256);

    /// @notice Returns max allowed publish-time divergence across basket components.
    /// @dev This configured value applies only to unique historical order baskets. Live Liquidation baskets use
    ///      `liquidationStalenessLimit`; live OrderExecution, MarkRefresh, and PoolReconcile baskets use
    ///      `orderExecutionStalenessLimit`. PoolReconcile age validation separately uses the effective
    ///      Engine/HousePool mark-age limit. Frozen reads reuse the Engine mark and do not compare component times.
    /// @return Historical basket component-time divergence limit in seconds.
    function maxComponentPublishTimeDivergence() external view returns (uint256);

    /// @notice Returns the multiplier used for adverse order pricing outside oracle-frozen voluntary closes
    ///         and for all liquidation pricing.
    /// @return Aggregate-confidence multiplier in basis points.
    function adverseConfidenceMultiplierBps() external view returns (uint256);

    /// @notice Returns the newest component publish time accepted by a live `PoolReconcile` update.
    /// @dev Live historical order fills start strictly after this timestamp (`lastPoolReconcilePublishTime + 1`) so
    ///      orders committed before an LP epoch settlement cannot execute on an oracle tick older than (or earlier
    ///      within the same second as) the mark that settled the pool.
    /// @return Publish timestamp in Unix seconds, or zero before any live `PoolReconcile` update.
    function lastPoolReconcilePublishTime() external view returns (uint64);

    /// @notice Returns the engine used for cap, side, and calendar state.
    /// @return Configured perps engine.
    function engine() external view returns (ICfdEngineCore);

    /// @notice Returns the HousePool used for pool-side freshness policy.
    /// @return Configured HousePool.
    function housePool() external view returns (IHousePool);

    /// @notice Returns the Pyth contract used for price updates and historical parsing.
    /// @return Configured Pyth endpoint.
    function pyth() external view returns (IPyth);

}
