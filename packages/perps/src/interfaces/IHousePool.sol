// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

/// @notice Two-tranche settlement token pool that acts as counterparty to CFD traders.
///         Senior tranche earns a junior-funded target coupon; junior absorbs first-loss and excess profit.
/// @dev Unless stated otherwise, monetary amounts use 6-decimal settlement token, rates use a 10,000 basis-point denominator,
///      and timestamps or durations use seconds.
interface IHousePool {

    /// @notice Economic destination used when routing claimant-owned value into the tranche waterfall.
    enum ClaimantInflowKind {
        /// @notice Trading, carry, or spread revenue owned by tranche claimants.
        Revenue,
        /// @notice Owner-funded value routed as claimant equity restoration without minting LP shares.
        Recapitalization,
        /// @notice Cash recognition whose ownership is already represented by a lifetime-VPI NAV adjustment.
        ///         Never queues a second pending revenue or recapitalization entitlement.
        BalanceOnly
    }

    /// @notice Whether claimant inflow accounting should recognize newly arrived cash.
    enum ClaimantInflowCashMode {
        /// @notice Matching settlement token has already arrived and canonical accounted assets must increase.
        CashArrived,
        /// @notice Matching settlement token is already included in canonical pool assets and only ownership routing changes.
        AlreadyRetained
    }

    /// @notice Pool cash, claimant-reservation, tranche-principal, and runtime-status snapshot.
    /// @param totalAssets Canonical pool backing, capped by raw settlement token custody.
    /// @param freeAssets Assets above maximum position liability, trader claims, pending claimant value, unassigned
    ///        assets, and any supplemental reserve.
    /// @param withdrawalReservedAssets Aggregate amount reserved ahead of tranche withdrawals.
    /// @param pendingRecapitalizationAssets Unsettled recapitalization value awaiting claimant routing.
    /// @param pendingTradingRevenueAssets Unsettled trading revenue awaiting claimant routing.
    /// @param seniorPrincipalAssets Stored value attributed to senior tranche claimants.
    /// @param juniorPrincipalAssets Stored value attributed to junior tranche claimants.
    /// @param seniorHighWaterMarkAssets Protected senior entitlement restored before revenue reaches junior claimants.
    /// @param currentTerminalDeficitAssets Deficit derived from the current engine terminal-NAV snapshot.
    /// @param markFresh Whether the cached mark satisfies the currently applicable HousePool freshness policy.
    /// @param oracleFrozen Whether the engine reports recurring or override-driven frozen-oracle policy.
    /// @param degradedMode Whether the engine's adjusted-insolvency latch is active.
    struct PoolLiquidityView {
        uint256 totalAssets;
        uint256 freeAssets;
        uint256 withdrawalReservedAssets;
        uint256 pendingRecapitalizationAssets;
        uint256 pendingTradingRevenueAssets;
        uint256 seniorPrincipalAssets;
        uint256 juniorPrincipalAssets;
        uint256 seniorHighWaterMarkAssets;
        uint256 currentTerminalDeficitAssets;
        bool markFresh;
        bool oracleFrozen;
        bool degradedMode;
    }

    /// @notice Governed senior coupon, live-mark, frozen-oracle LP fee, and senior-capacity configuration.
    /// @param seniorRateBps Nominal annual senior target coupon rate in basis points, applied linearly to current
    ///        senior principal over each checkpoint interval. Paid coupon is capitalized into senior principal and
    ///        compounds at subsequent checkpoints; effective yield depends on checkpoint frequency and available
    ///        junior NAV.
    /// @param markStalenessLimit HousePool component of the live cached-mark age limit, in seconds.
    /// @param seniorFrozenLpFeeBps Senior vault exit fee while the oracle is frozen, in basis points.
    /// @param juniorFrozenLpFeeBps Junior vault exit fee while the oracle is frozen, in basis points.
    /// @param maxSeniorExposureAssets Maximum protected senior exposure, including accepted reservations, in settlement token.
    /// @param maxSeniorShareBps Maximum senior share of committed tranche capital, in basis points.
    struct PoolConfig {
        uint256 seniorRateBps;
        uint256 markStalenessLimit;
        uint256 seniorFrozenLpFeeBps;
        uint256 juniorFrozenLpFeeBps;
        uint256 maxSeniorExposureAssets;
        uint256 maxSeniorShareBps;
    }

    /// @notice Aggregate result of one synchronized LP epoch settlement.
    /// @dev Withdrawal fields report exact shares burned and settlement token moved into vault claim escrow. Deposit fields report
    ///      the delayed-deposit batches finalized after withdrawal funding. `seniorBacklog` and `juniorBacklog` report
    ///      matured demand left after this bounded call; `entriesDeferred` reports that at least one matured deposit
    ///      batch could not be safely finalized and remains pending. All asset amounts use 6-decimal settlement token.
    /// @param cutoffEpoch Latest withdrawal epoch eligible for funding in this call.
    /// @param seniorFundedShares Senior shares transitioned from pending to claimable and burned.
    /// @param seniorFundedAssets Senior settlement token moved from HousePool custody into claim escrow.
    /// @param juniorFundedShares Junior shares transitioned from pending to claimable and burned.
    /// @param juniorFundedAssets Junior settlement token moved from HousePool custody into claim escrow.
    /// @param seniorProcessedEpochs Number of senior withdrawal epochs visited by the bounded processor.
    /// @param juniorProcessedEpochs Number of junior withdrawal epochs visited by the bounded processor.
    /// @param juniorDepositAssets Junior delayed-deposit assets finalized after withdrawal funding.
    /// @param juniorDepositShares Junior shares minted into delayed-deposit claim escrow.
    /// @param seniorDepositAssets Senior delayed-deposit assets finalized after junior entry.
    /// @param seniorDepositShares Senior shares minted into delayed-deposit claim escrow.
    /// @param seniorBacklog Whether matured senior withdrawal demand remains after the call.
    /// @param juniorBacklog Whether matured junior withdrawal demand remains after the call.
    /// @param entriesDeferred Whether at least one matured delayed-deposit batch remains deferred.
    struct LpEpochSettlementResult {
        uint256 cutoffEpoch;
        uint256 seniorFundedShares;
        uint256 seniorFundedAssets;
        uint256 juniorFundedShares;
        uint256 juniorFundedAssets;
        uint256 seniorProcessedEpochs;
        uint256 juniorProcessedEpochs;
        uint256 juniorDepositAssets;
        uint256 juniorDepositShares;
        uint256 seniorDepositAssets;
        uint256 seniorDepositShares;
        bool seniorBacklog;
        bool juniorBacklog;
        bool entriesDeferred;
    }

    /// @notice A tranche-accounting mutation was called by an address other than either configured vault.
    error HousePool__NotAVault();
    /// @notice A senior-only accounting hook was called by an address other than the configured senior vault.
    error HousePool__NotSeniorVault();
    /// @notice The owner attempted to replace the configured senior vault.
    error HousePool__SeniorVaultAlreadySet();
    /// @notice The owner attempted to replace the configured junior vault.
    error HousePool__JuniorVaultAlreadySet();
    /// @notice A privileged pool hook caller or Router-bound LP settlement mark did not match its authority.
    error HousePool__Unauthorized();
    /// @notice A requested senior withdrawal exceeds the current senior cap.
    error HousePool__ExceedsMaxSeniorWithdraw();
    /// @notice A requested junior withdrawal exceeds the current subordinated junior cap.
    error HousePool__ExceedsMaxJuniorWithdraw();
    /// @notice A permissionless LP settlement call found no queue item it could advance.
    /// @dev Reverting rolls back pool reconciliation. On the Router path it also rolls back the preceding mark
    ///      refresh and its engine carry checkpoint.
    error HousePool__NoLpEpochProgress();
    /// @notice An operation requiring fresh mark-dependent accounting received a stale cached mark.
    error HousePool__MarkPriceStale();
    /// @notice Pool configuration finalization was requested before its activation timestamp.
    error HousePool__TimelockNotReady();
    /// @notice Pool configuration finalization was requested without an active proposal.
    error HousePool__NoProposal();
    /// @notice A tranche deposit would proceed while projected senior principal is below its high-water mark.
    error HousePool__SeniorImpaired();
    /// @notice A withdrawal was attempted while engine degraded mode is latched.
    error HousePool__DegradedMode();
    /// @notice A required vault, receiver, or excess-sweep recipient address is zero.
    error HousePool__ZeroAddress();
    /// @notice A proposed live mark-staleness limit is zero.
    error HousePool__ZeroStaleness();
    /// @notice A proposed annual senior coupon exceeds 10,000 basis points.
    error HousePool__InvalidSeniorRate();
    /// @notice A proposed senior or junior frozen LP fee exceeds the configured maximum.
    error HousePool__InvalidFrozenLpFee();
    /// @notice A proposed maximum senior exposure used the constructor-only unbounded sentinel.
    error HousePool__InvalidMaxSeniorExposure();
    /// @notice A proposed maximum senior share was not strictly below 10,000 basis points.
    error HousePool__InvalidMaxSeniorShareBps();
    /// @notice Trading activation was attempted before finite senior-capacity limits were configured.
    error HousePool__SeniorCapacityNotConfigured();
    /// @notice A senior admission exceeds currently available protected-exposure or ratio capacity.
    error HousePool__ExceedsSeniorDepositCapacity();
    /// @notice Accepted senior reservations no longer fit the active protected-exposure or ratio limits.
    error HousePool__SeniorDepositReservationsExceedLimits();
    /// @notice A reservation release or finalization exceeds aggregate accepted senior reservations.
    error HousePool__InsufficientSeniorDepositReservation();
    /// @notice The owner attempted to account excess when raw settlement token does not exceed canonical accounted assets.
    error HousePool__NoExcessAssets();
    /// @notice An excess sweep exceeds currently unaccounted raw settlement token.
    error HousePool__ExcessAmountTooHigh();
    /// @notice A deposit or initial trading activation was attempted while ownerless value still requires resolution.
    error HousePool__PendingBootstrap();
    /// @notice Explicit bootstrap assignment was requested when no unassigned assets remain.
    error HousePool__NoUnassignedAssets();
    /// @notice Terminal equity cannot cover existing tranche principal and the full unassigned reserve.
    error HousePool__UnassignedAssetsUnderbacked();
    /// @notice Bootstrap or seed pricing produced zero shares, or a seed amount was zero.
    error HousePool__BootstrapSharesZero();
    /// @notice The selected tranche's permanent seed position was already initialized.
    error HousePool__SeedAlreadyInitialized();
    /// @notice Trading activation was requested before both tranche seeds were initialized.
    error HousePool__TradingActivationNotReady();
    /// @notice A caller other than the owner or configured pauser attempted to pause.
    error HousePool__UnauthorizedPauser();
    /// @notice Bootstrap or seed initialization was attempted while the oracle was frozen.
    error HousePool__OracleFrozen();
    /// @notice An ordinary tranche deposit or delayed request is below the pool minimum.
    error HousePool__DepositTooSmall();
    /// @notice The configured redemption-math sidecar is missing or does not expose the expected implementation.
    error HousePool__InvalidRedemptionMathSidecar();
    /// @notice LP epoch settlement was attempted while its emergency hold is active.
    error HousePool__LpEpochSettlementPaused();
    /// @notice Governance attempted to release an LP epoch settlement hold that is not active.
    error HousePool__LpEpochSettlementNotPaused();
    /// @notice A revenue donation supplied a zero settlement-token amount.
    error HousePool__ZeroAmount();
    /// @notice A settlement-token transfer delivered a different amount than expected.
    error HousePool__UnexpectedTransferAmount();

    /// @notice Emitted when finalized governance changes the annual senior target coupon.
    /// @param newRateBps New annual rate in basis points.
    event SeniorRateUpdated(uint256 newRateBps);
    /// @notice Emitted when finalized governance changes the pool's live mark-age component.
    /// @param newLimit New age limit in seconds.
    event MarkStalenessLimitUpdated(uint256 newLimit);
    /// @notice Emitted when a validated pool configuration is staged behind the timelock.
    /// @param seniorRateBps Proposed annual senior coupon in basis points.
    /// @param markStalenessLimit Proposed live mark-age limit in seconds.
    /// @param seniorFrozenLpFeeBps Proposed senior frozen-oracle fee in basis points.
    /// @param juniorFrozenLpFeeBps Proposed junior frozen-oracle fee in basis points.
    /// @param maxSeniorExposureAssets Proposed protected senior-exposure ceiling in settlement token.
    /// @param maxSeniorShareBps Proposed maximum senior share in basis points.
    /// @param activationTime Earliest Unix timestamp at which the proposal can be finalized.
    event PoolConfigProposed(
        uint256 seniorRateBps,
        uint256 markStalenessLimit,
        uint256 seniorFrozenLpFeeBps,
        uint256 juniorFrozenLpFeeBps,
        uint256 maxSeniorExposureAssets,
        uint256 maxSeniorShareBps,
        uint256 activationTime
    );
    /// @notice Emitted after the active pool configuration is replaced by a matured proposal.
    event PoolConfigFinalized();
    /// @notice Emitted when finalized governance changes either frozen-oracle tranche fee.
    /// @param seniorFeeBps New senior frozen-oracle fee in basis points.
    /// @param juniorFeeBps New junior frozen-oracle fee in basis points.
    event FrozenLpFeesUpdated(uint256 seniorFeeBps, uint256 juniorFeeBps);
    /// @notice Emitted when finalized governance changes either senior-capacity limit.
    /// @param maxSeniorExposureAssets New protected senior-exposure ceiling in settlement token.
    /// @param maxSeniorShareBps New maximum senior share in basis points.
    event SeniorCapacityUpdated(uint256 maxSeniorExposureAssets, uint256 maxSeniorShareBps);
    /// @notice Emitted when the owner admits all currently unsolicited raw settlement token into canonical accounting.
    /// @param amountAssets Newly recognized excess in settlement token.
    /// @param accountedAssets Canonical accounted-asset ledger after recognition, in settlement token.
    event ExcessAccounted(uint256 amountAssets, uint256 accountedAssets);
    /// @notice Emitted when the owner transfers unaccounted excess settlement token out of the pool.
    /// @param recipient Recipient of the excess.
    /// @param amountAssets Amount swept without changing canonical accounted assets, in settlement token.
    event ExcessSwept(address indexed recipient, uint256 amountAssets);

    /// @notice Emitted when claimant-owned revenue or recapitalization is routed into pool accounting.
    /// @param caller Authorized engine or settlement sidecar that recorded the inflow.
    /// @param kind Revenue, recapitalization, or balance-only cash recognition.
    /// @param cashMode Whether canonical accounted assets increased or cash was already retained.
    /// @param amountAssets Routed claimant value in settlement token.
    event ClaimantInflowAccounted(
        address indexed caller, ClaimantInflowKind kind, ClaimantInflowCashMode cashMode, uint256 amountAssets
    );
    /// @notice Emitted when all quarantined ownerless assets are assigned to a tranche.
    /// @param toSenior True when assets were assigned to senior, false for junior.
    /// @param receiver Account specified to receive any bootstrap vault shares.
    /// @param amountAssets Principal assigned to the tranche, in settlement token.
    /// @param sharesMinted Vault shares minted to `receiver`, or zero for a credit to existing Junior holders.
    event UnassignedAssetsAssigned(
        bool indexed toSenior, address indexed receiver, uint256 amountAssets, uint256 sharesMinted
    );
    /// @notice Emitted when a permanent real-cash seed position is initialized for a tranche.
    /// @param toSenior True when the senior tranche was seeded, false for junior.
    /// @param receiver Account receiving the permanently floored seed shares.
    /// @param amountAssets Owner-supplied seed principal in settlement token.
    /// @param sharesMinted Vault shares minted and registered as the seed floor.
    event SeedPositionInitialized(
        bool indexed toSenior, address indexed receiver, uint256 amountAssets, uint256 sharesMinted
    );
    /// @notice Emitted when the owner activates trading after both tranche seeds exist.
    event TradingActivated();
    /// @notice Emitted when the dedicated emergency pauser changes.
    /// @param previousPauser Previously configured pauser.
    /// @param newPauser Newly configured pauser, which may be zero.
    event PauserUpdated(address indexed previousPauser, address indexed newPauser);
    /// @notice Emitted whenever the dedicated LP epoch settlement hold changes state.
    /// @param caller Owner or pauser applying the transition.
    /// @param paused True when settlement is held, false when governance releases it.
    event LpEpochSettlementPauseUpdated(address indexed caller, bool paused);
    /// @notice Emitted when the dedicated revenue distributor changes.
    /// @param previousDistributor Previously configured revenue distributor.
    /// @param newDistributor Newly configured revenue distributor, which may be zero.
    event RevenueDistributorUpdated(address indexed previousDistributor, address indexed newDistributor);
    /// @notice Emitted when authorized external revenue is donated directly into canonical pool accounting.
    /// @param caller Owner or configured revenue distributor that funded the donation.
    /// @param amountAssets Donated settlement token recognized in canonical accounting (6 decimals).
    /// @param accountedAssets Canonical accounted-asset ledger after the donation (6 decimals).
    event RevenueDonated(address indexed caller, uint256 amountAssets, uint256 accountedAssets);

    /// @notice Canonical economic settlement token backing recognized by the pool (6 decimals).
    ///         Ignores unsolicited positive token transfers until explicitly accounted, but
    ///         still reflects raw-balance shortfalls if assets leave the pool unexpectedly.
    /// @return Lesser of raw pool settlement token and the canonical accounted-asset ledger
    function totalAssets() external view returns (uint256);

    /// @notice Cash above all current engine and pool reserves, safe to query during engine settlement.
    /// @dev Returns zero while both stored tranche principals are zero; diagnostic free-cash views retain their
    ///      physical reserve calculation regardless of this protocol-fee eligibility rule.
    /// @return Unreserved settlement token available for a protocol-fee top-up.
    function getSettlementFreeAssets() external view returns (uint256);

    /// @notice Returns the terminal deficit persisted by the most recent mark-fresh reconcile.
    /// @return Last reconciled terminal deficit in 6-decimal settlement token
    function terminalDeficitAssets() external view returns (uint256);

    /// @notice Returns the current id of the coordinator's shared LP epoch.
    /// @return Current Unix timestamp divided by the shared LP epoch duration
    function currentLpEpoch() external view returns (uint256);

    /// @notice Returns the start timestamp for a shared LP epoch.
    /// @param epochId Shared LP epoch id
    /// @return Epoch start timestamp in Unix seconds
    function lpEpochStart(
        uint256 epochId
    ) external pure returns (uint256);

    /// @notice Returns whether new LP epoch clearing is held by the dedicated emergency circuit breaker.
    /// @dev Junior deposit and redemption requests and already-funded claims remain independent of this flag.
    ///      Senior requests stop and existing Senior commitments become cancellable while the hold is active.
    function lpEpochSettlementPaused() external view returns (bool);

    /// @notice Activates the dedicated LP epoch settlement hold.
    /// @dev Callable by the owner or configured pauser. Does not pause trading or Junior LP request admission.
    function pauseLpEpochSettlement() external;

    /// @notice Releases the dedicated LP epoch settlement hold.
    /// @dev Governance-only recovery operation.
    function unpauseLpEpochSettlement() external;

    /// @notice Account authorized to donate external revenue alongside the owner; may be the zero address.
    function revenueDistributor() external view returns (address);

    /// @notice Updates the dedicated revenue distributor allowed to call `donateRevenue` alongside the owner.
    /// @dev Only the owner may call. Setting zero disables the separate distributor role.
    /// @param newDistributor New revenue distributor account, or zero to clear the role.
    function setRevenueDistributor(
        address newDistributor
    ) external;

    /// @notice Pulls settlement token from an authorized donor into canonical pool revenue accounting.
    /// @dev Callable only by the owner or configured `revenueDistributor` once both tranche seeds exist.
    ///      Restores any Senior impairment up to its high-water mark first, then accrues non-dilutively to Junior.
    /// @param amountAssets Nonzero settlement token amount to transfer and recognize as LP revenue (6 decimals).
    function donateRevenue(
        uint256 amountAssets
    ) external;

    /// @notice Transfers settlement token from the pool to a recipient.
    /// @dev Callable only by the engine or its current settlement sidecar. Existing trader claims use
    ///      `payOutTraderClaim`. Decreases canonical accounted assets and transfers the same raw amount atomically.
    /// @param recipient Address to receive settlement token
    /// @param amount settlement token amount to transfer (6 decimals)
    function payOut(
        address recipient,
        uint256 amount
    ) external;

    /// @notice Pays an existing trader claim and queues retirement of any pending backing it spent.
    /// @dev Callable only by the engine.
    function payOutTraderClaim(
        address recipient,
        uint256 amount
    ) external;

    /// @notice Records claimant-owned value that should ultimately flow through the tranche waterfall.
    /// @dev Callable only by the engine or settlement sidecar; recapitalization is further restricted to the engine.
    ///      `CashArrived` increments canonical accounted assets but does not transfer tokens, so the caller must have
    ///      already delivered the matching settlement token. `AlreadyRetained` only routes ownership for value already held by
    ///      the pool. Revenue is quarantined when no tranche principal exists; recapitalization is always queued for
    ///      explicit waterfall reconciliation. `BalanceOnly` recognizes cash without adding pending claimant value:
    ///      its ownership is already represented by the lifetime-VPI adjustment in canonical LP NAV.
    /// @param amount settlement token amount to route through claimant accounting (6 decimals)
    /// @param kind Economic source bucket for the claimant inflow
    /// @param cashMode Whether to recognize newly arrived cash or only route value already in canonical pool assets
    function recordClaimantInflow(
        uint256 amount,
        ClaimantInflowKind kind,
        ClaimantInflowCashMode cashMode
    ) external;

    /// @notice Pool-configured live mark-age limit used outside oracle-frozen mode.
    /// @dev The effective live limit can be tightened by the engine's own limit. FAD-only periods still use live
    ///      policy; the engine's separate `fadMaxStaleness` applies only while the oracle is frozen.
    /// @return Pool live mark-age limit in seconds
    function markStalenessLimit() external view returns (uint256);

    /// @notice Governed ceiling on protected senior exposure, including accepted reservations.
    /// @return Maximum protected senior exposure in 6-decimal settlement token
    function maxSeniorExposureAssets() external view returns (uint256);

    /// @notice Governed maximum senior share of committed tranche capital.
    /// @return Maximum senior share in basis points
    function maxSeniorShareBps() external view returns (uint256);

    /// @notice Returns additional senior assets that can currently be admitted under both capacity limits.
    /// @dev Uses conservative pending reconciliation and subtracts all accepted senior reservations. Returns zero
    ///      when residual capacity is below the asynchronous deposit-request minimum.
    /// @return Additional senior admission capacity in 6-decimal settlement token
    function getSeniorDepositCapacity() external view returns (uint256);

    /// @notice Aggregate accepted senior deposit requests not yet cancelled or finalized.
    /// @return Reserved senior deposit assets in 6-decimal settlement token
    function reservedSeniorDepositAssets() external view returns (uint256);

    /// @notice Returns whether projected protected senior exposure plus all reservations fits active limits.
    /// @dev Diagnostic for current headroom; existing firm reservations may settle after passive overage.
    /// @return Whether projected protected exposure and reservations fit the current capacity limits
    function areSeniorDepositReservationsWithinLimits() external view returns (bool);

    /// @notice Returns true once both tranche seed positions exist.
    /// @return Whether both senior and junior seed flags are set
    function isSeedLifecycleComplete() external view returns (bool);

    /// @notice Total settlement token attributed to the senior tranche (6 decimals)
    /// @return Stored senior principal before any pending-reconcile projection
    function seniorPrincipal() external view returns (uint256);

    /// @notice Total settlement token attributed to the junior tranche (6 decimals)
    /// @return Stored junior principal before any pending-reconcile projection
    function juniorPrincipal() external view returns (uint256);

    /// @notice Senior high-water mark used to block dilutive recapitalizing deposits.
    /// @return Protected senior entitlement in settlement token restored before revenue flows to junior
    function seniorHighWaterMark() external view returns (uint256);

    /// @notice Reserve for ownerless LP equity awaiting explicit assignment (6 decimals)
    /// @return Full reserve target, including any shortfall in current backing
    function unassignedAssets() external view returns (uint256);

    /// @notice Unsettled recapitalization reserved from discretionary pool payouts.
    function pendingRecapitalizationAssets() external view returns (uint256);

    /// @notice Unsettled trading revenue reserved from discretionary pool payouts.
    function pendingTradingRevenueAssets() external view returns (uint256);

    /// @notice Commits senior capacity for a delayed deposit request.
    /// @dev Callable only by the configured senior vault. The amount must fit additional capacity when reserved.
    /// @param amount Gross settlement token request amount to reserve (6 decimals)
    function reserveSeniorDeposit(
        uint256 amount
    ) external;

    /// @notice Releases senior capacity after a delayed deposit request is cancelled.
    /// @dev Callable only by the configured senior vault and remains available while deposits are paused.
    /// @param amount Gross settlement token request amount to release (6 decimals)
    function releaseSeniorDepositReservation(
        uint256 amount
    ) external;

    /// @notice Settles one bounded LP epoch pass, using Router-bound mark data whenever open positions require it.
    /// @dev With open positions outside oracle-frozen mode, only `ENGINE.orderRouter()` may call, the supplied mark
    ///      must exactly match the Engine cache, and its publish time must be at or after the current epoch boundary.
    ///      Otherwise settlement is permissionless from the cached mark; arguments are ignored because no-position or
    ///      frozen-oracle settlement does not require an atomic refresh. Frozen settlement retains the FAD-age limit,
    ///      withdrawal fees, and deferred-entry policy. Any no-progress revert rolls back the enclosing oracle update.
    /// @param expectedMarkPrice Router-validated mark expected in the Engine cache, with 8 decimals.
    /// @param expectedPublishTime Router-validated oracle publish timestamp expected in the Engine cache.
    /// @return result Exact withdrawal funding, delayed-entry finalization, and residual-work summary.
    function settleLpEpoch(
        uint256 expectedMarkPrice,
        uint256 expectedPublishTime
    ) external returns (LpEpochSettlementResult memory result);

    /// @notice Explicitly assigns quarantined LP assets to a tranche.
    /// @dev Owner only, outside oracle-frozen mode and with any required mark satisfying active freshness policy.
    ///      Reconciles first and assigns the entire unassigned balance if fully backed. If Junior has zero principal
    ///      and outstanding shares, credits Junior principal without minting. Otherwise the selected vault mints
    ///      matching shares.
    ///      No settlement token moves and the tranche seed-lifecycle flag is not initialized by this action. Senior assignment is
    ///      bounded by the active capacity limits, which are neutral before the first governed configuration.
    ///      Junior assignment requires Senior principal to be at least its high-water mark after reconciliation.
    /// @param toSenior True to assign assets to senior, false to junior
    /// @param receiver Nonzero account receiving any bootstrap tranche shares
    function assignUnassignedAssets(
        bool toSenior,
        address receiver
    ) external;

    /// @notice Seeds a tranche with permanent share-backed minimum ownership using real settlement token.
    /// @dev Owner only, once per tranche and outside oracle-frozen mode. Pulls real settlement token from the owner, increases
    ///      canonical assets and principal, mints shares, and registers the receiver's
    ///      permanent share floor. Senior seeding also raises its high-water mark and is bounded by active capacity;
    ///      neutral constructor limits remain permissive, while activation later requires finite compliant limits.
    /// @param toSenior True to seed senior, false to seed junior
    /// @param amount Nonzero settlement token amount supplied by the owner for the seed (6 decimals)
    /// @param receiver Nonzero account receiving permanent seed shares
    function initializeSeedPosition(
        bool toSenior,
        uint256 amount,
        address receiver
    ) external;

    /// @notice Returns current stored senior principal that conservative pool cash could fund for matured demand.
    /// @dev Returns zero during the settlement hold, degraded mode or applicable mark staleness. This is a raw
    ///      demand-neutral capacity and does not assert that any senior request is matured. With open positions
    ///      outside frozen mode, execution also requires a Router-bound mark published in the current epoch.
    ///      Does not preview pending reconciliation; use `getPendingTrancheState` for reconcile-first pricing.
    /// @return Senior settlement capacity capped by free cash and stored senior principal
    function getMaxSeniorWithdraw() external view returns (uint256);

    /// @notice Returns current stored-state capacity for funding queued junior redemptions.
    /// @dev Returns zero when settlement is not live or any matured senior redemption head exists. Without matured
    ///      senior demand, caps by conservative free cash, junior principal, and the governed active senior-share
    ///      covenant without reserving dormant senior principal. Does not preview pending reconciliation or enforce
    ///      the current-epoch Router-bound mark required for execution with open positions outside frozen mode.
    /// @return Current junior queue-funding capacity in settlement token
    function getMaxJuniorWithdraw() external view returns (uint256);

    /// @notice Read-only tranche state as if `reconcile()` ran immediately with current inputs.
    /// @dev Includes elapsed senior coupon and settleable claimant buckets. Mark-dependent repricing applies only when
    ///      the applicable mark is fresh; residual claimant value and unassigned assets remain reserved. Withdrawal
    ///      caps are zero whenever settlement is not live. The junior cap is also zero while any matured senior head
    ///      exists; otherwise it does not reserve dormant senior principal. These are current queue-funding capacities,
    ///      not promises that settlement will consume the full amounts. With open positions outside frozen mode,
    ///      execution additionally requires a Router-bound mark published in the current epoch.
    /// @return seniorPrincipalAssets Simulated senior principal after reconcile (6 decimals)
    /// @return juniorPrincipalAssets Simulated junior principal after reconcile (6 decimals)
    /// @return maxSeniorWithdrawAssets Simulated senior withdrawal cap after reconcile (6 decimals)
    /// @return maxJuniorWithdrawAssets Simulated junior withdrawal cap after reconcile (6 decimals)
    function getPendingTrancheState()
        external
        view
        returns (
            uint256 seniorPrincipalAssets,
            uint256 juniorPrincipalAssets,
            uint256 maxSeniorWithdrawAssets,
            uint256 maxJuniorWithdrawAssets
        );

    /// @notice Read-only tranche principals for deposit pricing.
    /// @dev Projects the same signed terminal-NAV reconcile used by withdrawals, including trader claims, terminal
    ///      price value, coupon accrual, realized value, and settleable claimant routing.
    ///      Fully asynchronous vaults use this state for indicative request estimates and coordinator-time epoch quotes;
    ///      it does not enable or quote an immediate ERC-4626 entry.
    /// @return seniorPrincipalAssets Simulated senior principal after reconcile (6 decimals)
    /// @return juniorPrincipalAssets Simulated junior principal after reconcile (6 decimals)
    function getPendingDepositTrancheState()
        external
        view
        returns (uint256 seniorPrincipalAssets, uint256 juniorPrincipalAssets);

    /// @notice Whether pending deposit finalization would hit the senior impairment gate after reconcile.
    /// @dev Uses the canonical signed terminal-NAV reconcile snapshot shared by entry and exit pricing.
    /// @return Whether projected senior principal is below its projected high-water mark
    function isSeniorImpairedAfterPendingDepositReconcile() external view returns (bool);

    /// @notice Reconciles canonical pool value through the senior/junior waterfall.
    /// @dev Callable only by a configured vault. Checkpoints the junior-funded senior coupon. With a fresh required
    ///      mark, restores senior impairment before routing revenue to junior and applies losses junior-first. With a
    ///      stale required mark, skips mark-dependent repricing but can still route already-funded pending claimant
    ///      buckets and advance the coupon checkpoint.
    function reconcile() external;

    /// @notice Returns whether the protocol-level redemption-funding status gate is open.
    /// @dev A true result does not guarantee nonzero pool liquidity or matured withdrawal demand. Already funded claims
    ///      are paid from vault escrow and deliberately do not depend on this gate. With open positions outside frozen
    ///      mode, execution additionally requires a Router-bound mark published in the current epoch; this view checks
    ///      only its applicable maximum age, so a true result can precede execution readiness.
    /// @return Whether settlement is not held, the engine is not degraded, and any required mark is fresh for funding
    function isWithdrawalLive() external view returns (bool);

    /// @notice Returns true after either tranche seed position has been initialized.
    /// @return Whether the senior or junior seed flag is set
    function hasSeedLifecycleStarted() external view returns (bool);

    /// @notice Returns whether the lifecycle permits ordinary tranche deposits.
    /// @dev Requires both seeds and owner-activated trading only; does not check pause, freshness, unassigned assets,
    ///      open positions, or senior impairment.
    /// @return Whether both seed flags and the trading-active flag are set
    function canAcceptOrdinaryDeposits() external view returns (bool);

    /// @notice Returns whether a delayed deposit request may be accepted for a tranche.
    /// @dev Requires the ordinary lifecycle, an unpaused pool, applicable mark freshness, no live or projected
    ///      unassigned assets, and no projected senior impairment. Senior requests additionally require at least one
    ///      minimum deposit of remaining governed capacity.
    /// @param isSenior True for senior tranche, false for junior tranche
    /// @return Whether a delayed deposit request currently passes the shared tranche gate
    function canAcceptTrancheDeposits(
        bool isSenior
    ) external view returns (bool);

    /// @notice Returns the projected tranche-neutral pending-deposit activation gate before redemption funding.
    /// @dev Returns false during an LP settlement hold. Otherwise projects post-reconcile state before tranche-specific
    ///      checks. Senior redemption funding can still change principal/HWM rounding, and exact settlement rechecks
    ///      the live post-redemption gate. This diagnostic is not a new-request admission quote or execution commitment.
    /// @return Whether projected post-reconcile state passes the common activation gate before redemption funding
    function canSettleDepositEntries() external view returns (bool);

    /// @notice Returns whether the seed and trading lifecycle allows new trader risk.
    /// @dev Requires both seeds and owner-activated trading; degraded, oracle, and other engine gates are separate.
    /// @return Whether the lifecycle risk-increase gate is open
    function canIncreaseRisk() external view returns (bool);

    /// @notice Returns whether live trading has been activated.
    /// @return Owner-controlled trading-activation flag
    function isTradingActive() external view returns (bool);

    /// @notice Returns whether the engine reports frozen-oracle mode.
    /// @dev Uses the engine's canonical calendar, including weekends, day overrides and scheduled closures.
    /// @return Whether frozen-oracle policy is active
    function isOracleFrozen() external view returns (bool);

    /// @notice Returns the active frozen-oracle LP fee for a tranche, or zero outside frozen mode.
    /// @dev TrancheVault applies this same-tranche fee when funding frozen-oracle redemptions; entry activation is
    ///      deferred while frozen. Funded claims do not reprice. The fee is retained for incumbent LPs rather than
    ///      paid to protocol treasury.
    /// @param isSenior True for senior tranche, false for junior tranche
    /// @return Active tranche fee in basis points, or zero when the oracle is not frozen
    function frozenLpFeeBps(
        bool isSenior
    ) external view returns (uint256);

    /// @notice Minimum gross assets accepted for an asynchronous tranche deposit request (6 decimals).
    /// @dev Deposit admission and Senior request capacity enforce this floor. Redemption admission applies the same
    ///      minimum to estimated assets, except when requesting the owner's entire available share balance. Nonbinding
    ///      conversion estimates do not enforce it. ERC-7575 `deposit` and `mint` are claims, not new entry flows.
    /// @return Minimum asynchronous deposit-request asset amount (1 settlement token)
    function minTrancheDepositAssets() external view returns (uint256);

}
