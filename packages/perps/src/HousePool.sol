// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CfdEngineProtocolLens} from "@plether/perps/CfdEngineProtocolLens.sol";
import {HousePoolEngineViewTypes} from "@plether/perps/interfaces/HousePoolEngineViewTypes.sol";
import {ICfdEngineCore} from "@plether/perps/interfaces/ICfdEngineCore.sol";
import {ICfdEngineProtocolLens} from "@plether/perps/interfaces/ICfdEngineProtocolLens.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {IHousePoolRedemptionMathSidecar} from "@plether/perps/interfaces/IHousePoolRedemptionMathSidecar.sol";
import {IPerpsLPActions} from "@plether/perps/interfaces/IPerpsLPActions.sol";
import {ITrancheVaultBootstrap} from "@plether/perps/interfaces/ITrancheVaultBootstrap.sol";
import {HousePoolAccountingLib} from "@plether/perps/libraries/HousePoolAccountingLib.sol";
import {HousePoolFreshnessLib} from "@plether/perps/libraries/HousePoolFreshnessLib.sol";
import {HousePoolPendingPreviewLib} from "@plether/perps/libraries/HousePoolPendingPreviewLib.sol";
import {HousePoolSeedLifecycleLib} from "@plether/perps/libraries/HousePoolSeedLifecycleLib.sol";
import {HousePoolSeniorCapacityLib} from "@plether/perps/libraries/HousePoolSeniorCapacityLib.sol";
import {HousePoolTrancheGateLib} from "@plether/perps/libraries/HousePoolTrancheGateLib.sol";
import {HousePoolWaterfallAccountingLib} from "@plether/perps/libraries/HousePoolWaterfallAccountingLib.sol";
import {HousePoolWithdrawalPreviewLib} from "@plether/perps/libraries/HousePoolWithdrawalPreviewLib.sol";

/// @dev Pool-only queue hooks implemented by both asynchronous tranche vaults.
interface ITrancheVaultEpochSettlement {

    function accruedTotalSupply() external view returns (uint256);

    function getMaturedRedeemHead(
        uint256 cutoffEpoch
    ) external view returns (uint256 epochId, uint256 remainingShares);

    function fundRedeemEpoch(
        uint256 epochId,
        uint256 shares,
        uint256 assets
    ) external;

    function refundRedeemEpochRemainder(
        uint256 epochId,
        uint256 expectedShares
    ) external returns (uint256 shares);

    function getMaturedDepositHead(
        uint256 cutoffEpoch
    ) external view returns (uint256 epochId, uint256 assets);

    function quoteDepositFromState(
        uint256 assets,
        uint256 pricingAssets,
        uint256 pricingSupply,
        uint256 feeBps
    ) external view returns (uint256 shares);

    /// @dev A zero `shares` value rejects the epoch into its refundable state without moving its escrowed assets.
    function finalizeDepositEpochFromPool(
        uint256 epochId,
        uint256 shares
    ) external returns (uint256 assets);

}

/// @title HousePool
/// @notice Tranched house pool. Senior tranche gets a junior-funded target coupon with last-loss protection.
///         Junior tranche pays senior carry, absorbs first loss, and captures surplus revenue.
/// @dev Maintains a canonical accounted-asset boundary separate from the raw settlement-token balance, reserves
///      trader and unassigned claims from LP withdrawals, and prices the two asynchronous tranche vaults through a
///      senior-first waterfall. Ordinary LP deposits and new trader risk remain disabled until both seed positions exist and
///      the owner activates trading. Asset amounts use six-decimal settlement-token units,
///      including MockUSDG on the new testnet stack. Unsolicited tokens require explicit recognition before accounting.
/// @custom:security-contact contact@plether.com
contract HousePool is IHousePool, IPerpsLPActions, Ownable2Step, Pausable, ReentrancyGuardTransient {

    using SafeERC20 for IERC20;

    /// @dev Engine snapshots and derived pending state used to keep preview and live accounting aligned.
    struct HousePoolContext {
        /// @dev Engine values used for liquidity and waterfall accounting.
        HousePoolEngineViewTypes.HousePoolInputSnapshot accountingSnapshot;
        /// @dev Engine mark timestamp and runtime-mode flags.
        HousePoolEngineViewTypes.HousePoolStatusSnapshot statusSnapshot;
        /// @dev Projected tranche accounting after applying currently settleable value.
        HousePoolPendingPreviewLib.PendingAccountingState pendingState;
        /// @dev Pending claimant value that remains unsettled after previewed reconcile, in 6-decimal settlement token.
        uint256 residualPendingClaimantAssets;
        /// @dev Portion of `residualPendingClaimantAssets` that remains freshly queued after previewed reconcile.
        uint256 residualFreshPendingClaimantAssets;
    }

    /// @dev Frozen pricing inputs and aggregate output for one tranche's redemption phase.
    struct RedemptionPhase {
        uint256 pricingPrincipal;
        uint256 pricingSupply;
        uint256 budget;
        uint256 fundedShares;
        uint256 fundedAssets;
        uint256 grossAssets;
        uint256 processedEpochs;
        bool backlog;
        bool debitGrossFromPrincipal;
    }

    /// @dev Frozen pricing inputs and aggregate output for one tranche's deposit phase.
    struct DepositPhase {
        uint256 pricingAssets;
        uint256 pricingSupply;
        uint256 acceptedAssets;
        uint256 mintedShares;
        uint256 processedEpochs;
        bool backlog;
    }

    /// @notice A configured vault returned data or moved funds inconsistently with its advertised queue head.
    error HousePool__VaultSettlementInvariant();

    /// @notice Emitted after one permissionless, atomic LP epoch clearing pass.
    event LpEpochSettled(
        uint256 indexed cutoffEpoch,
        uint256 seniorRedeemAssets,
        uint256 juniorRedeemAssets,
        uint256 juniorDepositAssets,
        uint256 seniorDepositAssets,
        bool seniorBacklog,
        bool juniorBacklog,
        bool entriesDeferred
    );

    /// @notice Six-decimal settlement token held as pool collateral and used for all accounting amounts.
    /// @dev Token identity comes from the configured collateral address.
    IERC20 public immutable settlementToken;
    /// @notice CfdEngine authorized to settle pool cash flows and provide protocol state.
    ICfdEngineCore public immutable ENGINE;
    /// @notice Accounting lens deployed for engine snapshots consumed by this pool.
    ICfdEngineProtocolLens public immutable ENGINE_PROTOCOL_LENS;
    /// @dev Constructor-validated stateless exact redemption-pricing dependency.
    IHousePoolRedemptionMathSidecar internal immutable REDEMPTION_MATH_SIDECAR;

    /// @notice Senior asynchronous vault authorized to mutate pool tranche accounting.
    address public seniorVault;
    /// @notice Junior asynchronous vault authorized to mutate pool tranche accounting.
    address public juniorVault;
    /// @notice Account authorized to pause deposits alongside the owner; may be the zero address.
    address public pauser;
    /// @notice Account authorized to donate external revenue alongside the owner; may be the zero address.
    address public override revenueDistributor;
    /// @notice Whether new LP epoch settlement is held by the dedicated emergency circuit breaker.
    bool public override lpEpochSettlementPaused;

    /// @notice Stored senior-tranche claim in settlement token (6 decimals), before any pending reconcile preview.
    uint256 public seniorPrincipal;
    /// @notice Stored junior-tranche claim in settlement token (6 decimals), before any pending reconcile preview.
    uint256 public juniorPrincipal;
    /// @notice Protected senior claim watermark in settlement token (6 decimals), including paid coupon ratchets.
    uint256 public seniorHighWaterMark;
    /// @notice Canonical recognized asset ledger in settlement token (6 decimals); `totalAssets()` also caps it by raw cash.
    uint256 public accountedAssets;
    /// @notice Reserve target for assets awaiting explicit assignment, including any shortfall (6 decimals).
    uint256 public unassignedAssets;
    /// @notice Unsettled claimant recapitalization intent reserved from withdrawals (6-decimal settlement token).
    uint256 public pendingRecapitalizationAssets;
    /// @notice Unsettled claimant trading revenue reserved from withdrawals (6-decimal settlement token).
    uint256 public pendingTradingRevenueAssets;
    /// @dev Claimant inflows queued since the last reconcile that applied any pending value. Lets a fresh receipt
    ///      fund its first allocation and remain reserved from withdrawals without double-reserving already-deferred
    ///      claimant residuals on top of the liabilities that deferred them.
    uint256 internal freshlyQueuedClaimantAssets;
    /// @dev Trader-claim payouts since the last reconcile, bounded by pending claimant intent. A fresh canonical snapshot
    ///      decides whether that payout actually consumed backing for a pending claimant bucket.
    uint256 internal pendingClaimantPayoutDebitAssets;
    /// @notice Accepted senior delayed-deposit assets not yet cancelled or finalized (6-decimal settlement token).
    uint256 public override reservedSeniorDepositAssets;
    /// @notice Explicit terminal LP deficit captured by the most recent mark-fresh reconcile (6-decimal settlement token).
    uint256 public override terminalDeficitAssets;

    /// @notice Deployment time or Unix timestamp of the most recent mark-fresh waterfall reconcile.
    uint256 public lastReconcileTime;
    /// @notice Unix timestamp through which the junior-funded senior coupon clock has been checkpointed.
    uint256 public lastSeniorCouponCheckpointTime;
    /// @dev Active governed pool configuration.
    PoolConfig internal poolConfig;
    /// @notice Maximum configurable frozen-oracle LP fee, in basis points (10%).
    uint256 public constant MAX_FROZEN_LP_FEE_BPS = 1000;
    /// @notice Minimum asynchronous tranche deposit request, in 6-decimal settlement token (1 settlement token).
    uint256 public constant MIN_TRANCHE_DEPOSIT_ASSETS = 1e6;
    /// @notice Duration shared by delayed LP deposit and redemption epochs.
    uint256 public constant LP_EPOCH_DURATION = 1 hours;
    /// @notice Maximum nonempty epochs examined in any tranche phase of one coordinated settlement.
    uint256 public constant MAX_LP_EPOCHS_PER_PHASE = 16;
    /// @notice Whether the owner has activated live trading after both seed positions were initialized.
    bool public override isTradingActive;
    /// @notice Whether the junior tranche's permanent seed position has been initialized.
    bool public juniorSeedInitialized;

    /// @notice Delay between proposing and finalizing pool configuration changes, in seconds.
    uint256 public constant TIMELOCK_DELAY = 72 hours;

    /// @notice Most recently proposed pool configuration awaiting finalization.
    /// @dev Rate, fee, and share fields use basis points; `markStalenessLimit` uses seconds and maximum senior
    ///      exposure uses 6-decimal settlement token. Consult `poolConfigActivationTime` to distinguish an active proposal from
    ///      the zero-value default getter.
    PoolConfig public pendingPoolConfig;
    /// @notice Earliest Unix timestamp at which the pending configuration may be finalized, or zero if none.
    uint256 public poolConfigActivationTime;
    /// @dev The exact floor registered on the Senior vault during one-time seeding.
    uint256 private _seniorSeedShareFloor;

    modifier onlyPauserOrOwner() {
        _checkPauserOrOwner();
        _;
    }

    modifier onlyVault() {
        _checkVault();
        _;
    }

    modifier onlySeniorVault() {
        _checkSeniorVault();
        _;
    }

    function _checkPauserOrOwner() private view {
        if (msg.sender != owner() && msg.sender != pauser) {
            revert HousePool__UnauthorizedPauser();
        }
    }

    function _checkVault() private view {
        if (msg.sender != seniorVault && msg.sender != juniorVault) {
            revert HousePool__NotAVault();
        }
    }

    function _checkSeniorVault() private view {
        if (msg.sender != seniorVault) {
            revert HousePool__NotSeniorVault();
        }
    }

    /// @notice Deploys a pool and its dedicated engine-accounting lens with the default pool configuration.
    /// @dev Makes the deployer owner, initializes both reconcile clocks, and configures an 8% annual senior
    ///      target rate, a 60-second live mark limit, and 25/75-bps senior/junior frozen-oracle LP fees. Senior
    ///      capacity starts at neutral unbounded sentinels that governance must replace before trading activation.
    ///      Deployment neither initializes tranche vaults nor activates trading.
    /// @param _settlementToken Settlement token address used as 6-decimal collateral
    /// @param _engine CfdEngine that manages positions, liabilities, and PnL
    /// @param _redemptionMathSidecar Stateless exact redemption-pricing implementation
    constructor(
        address _settlementToken,
        address _engine,
        address _redemptionMathSidecar
    ) Ownable(msg.sender) {
        if (_redemptionMathSidecar.code.length == 0) {
            revert HousePool__InvalidRedemptionMathSidecar();
        }
        IHousePoolRedemptionMathSidecar redemptionMathSidecar = IHousePoolRedemptionMathSidecar(_redemptionMathSidecar);
        try redemptionMathSidecar.implementationId() returns (bytes32 implementationId) {
            if (implementationId != keccak256("Plether.HousePoolRedemptionMathSidecar.v3")) {
                revert HousePool__InvalidRedemptionMathSidecar();
            }
        } catch {
            revert HousePool__InvalidRedemptionMathSidecar();
        }
        settlementToken = IERC20(_settlementToken);
        ENGINE = ICfdEngineCore(_engine);
        ENGINE_PROTOCOL_LENS = ICfdEngineProtocolLens(address(new CfdEngineProtocolLens(_engine)));
        REDEMPTION_MATH_SIDECAR = redemptionMathSidecar;
        lastReconcileTime = block.timestamp;
        lastSeniorCouponCheckpointTime = block.timestamp;
        poolConfig = PoolConfig({
            seniorRateBps: 800,
            markStalenessLimit: 60,
            seniorFrozenLpFeeBps: 25,
            juniorFrozenLpFeeBps: 75,
            maxSeniorExposureAssets: type(uint256).max,
            maxSeniorShareBps: 10_000
        });
    }

    // ==========================================
    // ADMIN (set-once pattern)
    // ==========================================

    /// @notice Ownership cannot be renounced because governance must retain emergency recovery authority.
    function renounceOwnership() public view override onlyOwner {
        revert OwnableInvalidOwner(address(0));
    }

    /// @notice Sets the senior tranche vault address once.
    /// @dev Only the owner may call. The address cannot be zero and cannot be changed after it is set.
    /// @param _vault Senior tranche ERC4626 vault address
    function setSeniorVault(
        address _vault
    ) external onlyOwner {
        if (_vault == address(0)) {
            revert HousePool__ZeroAddress();
        }
        if (seniorVault != address(0)) {
            revert HousePool__SeniorVaultAlreadySet();
        }
        seniorVault = _vault;
    }

    /// @notice Sets the junior tranche vault address once.
    /// @dev Only the owner may call. The address cannot be zero and cannot be changed after it is set.
    /// @param _vault Junior tranche ERC4626 vault address
    function setJuniorVault(
        address _vault
    ) external onlyOwner {
        if (_vault == address(0)) {
            revert HousePool__ZeroAddress();
        }
        if (juniorVault != address(0)) {
            revert HousePool__JuniorVaultAlreadySet();
        }
        juniorVault = _vault;
    }

    /// @notice Propose a new pool config, subject to a 72h timelock.
    /// @dev Only the owner may call. A valid proposal supersedes any existing proposal and restarts the timelock.
    ///      The annual senior rate is capped at 10,000 bps, mark staleness must be nonzero, and each frozen LP
    ///      fee is capped by `MAX_FROZEN_LP_FEE_BPS`. Senior-capacity proposals must replace both constructor-only
    ///      unbounded sentinels; zero limits are permitted to close senior admission.
    /// @param newConfig Pool configuration to validate and stage; fee, rate, and share fields are in basis points,
    ///        `markStalenessLimit` is in seconds, and maximum senior exposure is in 6-decimal settlement token
    function proposePoolConfig(
        PoolConfig calldata newConfig
    ) external onlyOwner {
        _validatePoolConfig(newConfig);
        pendingPoolConfig = newConfig;
        poolConfigActivationTime = block.timestamp + TIMELOCK_DELAY;
        emit PoolConfigProposed(
            newConfig.seniorRateBps,
            newConfig.markStalenessLimit,
            newConfig.seniorFrozenLpFeeBps,
            newConfig.juniorFrozenLpFeeBps,
            newConfig.maxSeniorExposureAssets,
            newConfig.maxSeniorShareBps,
            poolConfigActivationTime
        );
    }

    /// @notice Finalizes the proposed pool config after the timelock expires.
    /// @dev Only the owner may call. Senior-rate changes require a fresh mark under the current pool limit and
    ///      effective reconciliation policy, and checkpoint the old coupon rate before the new rate becomes active.
    ///      Clears the pending proposal and emits field-specific update events for values that changed.
    function finalizePoolConfig() external onlyOwner {
        if (poolConfigActivationTime == 0) {
            revert HousePool__NoProposal();
        }
        if (block.timestamp < poolConfigActivationTime) {
            revert HousePool__TimelockNotReady();
        }
        PoolConfig memory currentConfig = poolConfig;
        PoolConfig memory nextConfig = pendingPoolConfig;
        if (nextConfig.seniorRateBps != currentConfig.seniorRateBps) {
            HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot = _getHousePoolStatusSnapshot();
            _requireRateChangeMarkFresh(statusSnapshot);
            HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot = _getHousePoolInputSnapshot();
            _requireFreshMark(accountingSnapshot, statusSnapshot);
            _reconcile(accountingSnapshot, statusSnapshot);
        }
        poolConfig = nextConfig;
        delete pendingPoolConfig;
        poolConfigActivationTime = 0;

        if (nextConfig.seniorRateBps != currentConfig.seniorRateBps) {
            emit SeniorRateUpdated(nextConfig.seniorRateBps);
        }
        if (nextConfig.markStalenessLimit != currentConfig.markStalenessLimit) {
            emit MarkStalenessLimitUpdated(nextConfig.markStalenessLimit);
        }
        if (
            nextConfig.seniorFrozenLpFeeBps != currentConfig.seniorFrozenLpFeeBps
                || nextConfig.juniorFrozenLpFeeBps != currentConfig.juniorFrozenLpFeeBps
        ) {
            emit FrozenLpFeesUpdated(nextConfig.seniorFrozenLpFeeBps, nextConfig.juniorFrozenLpFeeBps);
        }
        if (
            nextConfig.maxSeniorExposureAssets != currentConfig.maxSeniorExposureAssets
                || nextConfig.maxSeniorShareBps != currentConfig.maxSeniorShareBps
        ) {
            emit SeniorCapacityUpdated(nextConfig.maxSeniorExposureAssets, nextConfig.maxSeniorShareBps);
        }
        emit PoolConfigFinalized();
    }

    /// @notice Cancels the pending pool config proposal.
    /// @dev Only the owner may call. Also succeeds when no proposal is active.
    function cancelPoolConfigProposal() external onlyOwner {
        delete pendingPoolConfig;
        poolConfigActivationTime = 0;
    }

    /// @notice Updates the dedicated emergency pauser.
    /// @dev Only the owner may call. The owner retains pause and unpause authority; setting zero clears the role.
    /// @param newPauser Account allowed to pause alongside the owner, or the zero address to clear the role
    function setPauser(
        address newPauser
    ) external onlyOwner {
        emit PauserUpdated(pauser, newPauser);
        pauser = newPauser;
    }

    /// @inheritdoc IHousePool
    function setRevenueDistributor(
        address newDistributor
    ) external override onlyOwner {
        emit RevenueDistributorUpdated(revenueDistributor, newDistributor);
        revenueDistributor = newDistributor;
    }

    /// @notice Pauses new deposit requests and defers deposit activation in both tranches.
    /// @dev Callable by the owner or dedicated pauser. Does not pause redemption funding, escrowed claims,
    ///      reconciliation, or trading.
    function pause() external onlyPauserOrOwner {
        _pause();
    }

    /// @notice Reopens deposit requests and activation, subject to the other lifecycle and settlement gates.
    /// @dev Only the owner may call.
    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Holds new LP epoch clearing and Senior request admission without pausing Junior requests or trading.
    /// @dev Callable by the owner or dedicated pauser. Governance alone can release the hold.
    function pauseLpEpochSettlement() external override onlyPauserOrOwner {
        if (lpEpochSettlementPaused) {
            revert HousePool__LpEpochSettlementPaused();
        }
        lpEpochSettlementPaused = true;
        emit LpEpochSettlementPauseUpdated(msg.sender, true);
    }

    /// @notice Releases the dedicated LP epoch settlement hold.
    /// @dev Only the owner may recover settlement after an incident.
    function unpauseLpEpochSettlement() external override onlyOwner {
        if (!lpEpochSettlementPaused) {
            revert HousePool__LpEpochSettlementNotPaused();
        }
        lpEpochSettlementPaused = false;
        emit LpEpochSettlementPauseUpdated(msg.sender, false);
    }

    // ==========================================
    // IHousePool INTERFACE
    // ==========================================

    /// @notice Canonical economic settlement token backing recognized by the pool.
    ///         Unsolicited positive transfers are ignored until explicitly accounted,
    ///         while raw-balance shortfalls still reduce the effective backing.
    /// @return Canonical pool backing, equal to the lesser of raw settlement token and `accountedAssets` (6 decimals)
    function totalAssets() public view returns (uint256) {
        uint256 raw = settlementToken.balanceOf(address(this));
        return raw < accountedAssets ? raw : accountedAssets;
    }

    /// @notice Returns the current shared LP epoch id.
    /// @return Current Unix timestamp divided by the one-hour LP epoch duration.
    function currentLpEpoch() public view override returns (uint256) {
        return block.timestamp / LP_EPOCH_DURATION;
    }

    /// @notice Returns the activation timestamp for a shared LP epoch.
    /// @param epochId Shared LP epoch id.
    /// @return Epoch start timestamp in Unix seconds.
    function lpEpochStart(
        uint256 epochId
    ) public pure override returns (uint256) {
        return epochId * LP_EPOCH_DURATION;
    }

    /// @notice Whether the senior tranche's permanent seed position has been initialized.
    function seniorSeedInitialized() public view returns (bool) {
        return _seniorSeedShareFloor != 0;
    }

    /// @notice Returns true once both tranche seed positions have been initialized.
    /// @return True when both the senior and junior seed flags are set
    function isSeedLifecycleComplete() public view returns (bool) {
        return HousePoolSeedLifecycleLib.isSeedLifecycleComplete(seniorSeedInitialized(), juniorSeedInitialized);
    }

    /// @notice Returns true after either tranche seed position has been initialized.
    /// @return True when at least one tranche seed flag is set
    function hasSeedLifecycleStarted() public view override returns (bool) {
        return HousePoolSeedLifecycleLib.hasSeedLifecycleStarted(seniorSeedInitialized(), juniorSeedInitialized);
    }

    /// @notice Returns whether the seed and trading lifecycle permits ordinary tranche deposits.
    /// @dev This lifecycle-only predicate requires both seed positions and owner-activated trading. It does not
    ///      check pause, mark freshness, unassigned assets, open positions, or senior impairment.
    /// @return True when both seed flags and `isTradingActive` are set
    function canAcceptOrdinaryDeposits() public view override returns (bool) {
        return HousePoolSeedLifecycleLib.canAcceptOrdinaryDeposits(
            seniorSeedInitialized(), juniorSeedInitialized, isTradingActive
        );
    }

    /// @notice Returns whether a delayed deposit request may be accepted for a tranche.
    /// @dev Requires the ordinary lifecycle to be active, deposits to be unpaused, any required mark to satisfy the
    ///      applicable freshness policy, no live or projected unassigned assets, and no projected senior impairment.
    ///      Senior requests additionally require at least one minimum deposit of remaining governed capacity.
    /// @param isSenior True for senior tranche, false for junior tranche
    /// @return True when the shared delayed-deposit gate is open
    function canAcceptTrancheDeposits(
        bool isSenior
    ) public view override returns (bool) {
        return _canAcceptTrancheDeposits(isSenior);
    }

    function _canAcceptTrancheDeposits(
        bool isSenior
    ) internal view returns (bool) {
        if (isSenior && lpEpochSettlementPaused) {
            return false;
        }
        (
            HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
            HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
        ) = (_getEntryInputSnapshot(), _getHousePoolStatusSnapshot());
        if (_entryStatusBlocked(accountingSnapshot, statusSnapshot)) {
            return false;
        }
        HousePoolContext memory ctx = _buildHousePoolContext(accountingSnapshot, statusSnapshot);
        if (isSenior
                ? ctx.pendingState.waterfall.seniorPrincipal == 0 && ctx.pendingState.seniorSupply != 0
                : ctx.pendingState.waterfall.juniorPrincipal == 0 && ctx.pendingState.juniorSupply != 0) {
            return false;
        }
        if (!_projectedEntriesMaySettle(accountingSnapshot, statusSnapshot, ctx, unassignedAssets)) {
            return false;
        }
        return !isSenior || _seniorDepositCapacity(ctx.pendingState.waterfall) >= MIN_TRANCHE_DEPOSIT_ASSETS;
    }

    /// @inheritdoc IHousePool
    function canSettleDepositEntries() external view override returns (bool) {
        if (lpEpochSettlementPaused) {
            return false;
        }
        (
            HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
            HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
        ) = (_getEntryInputSnapshot(), _getHousePoolStatusSnapshot());
        if (_entryStatusBlocked(accountingSnapshot, statusSnapshot)) {
            return false;
        }
        HousePoolContext memory ctx = _buildHousePoolContext(accountingSnapshot, statusSnapshot);
        return _projectedEntriesMaySettle(accountingSnapshot, statusSnapshot, ctx, ctx.pendingState.unassignedAssets);
    }

    /// @notice Returns whether the seed and trading lifecycle allows new trader risk.
    /// @dev Requires both seed positions and owner-activated trading; other engine risk checks are separate.
    /// @return True when the lifecycle gate for risk-increasing actions is open
    function canIncreaseRisk() public view override returns (bool) {
        return
            HousePoolSeedLifecycleLib.canIncreaseRisk(seniorSeedInitialized(), juniorSeedInitialized, isTradingActive);
    }

    /// @notice Enables live trading after both tranche seed positions are initialized.
    /// @dev Only the owner may call. Requires finite governed senior limits, compliant seeded protected exposure,
    ///      and no unresolved ownerless assets on initial activation. It does not itself validate oracle freshness.
    ///      Repeated calls leave the flag set and emit the event again.
    function activateTrading() external onlyOwner {
        if (!HousePoolSeedLifecycleLib.tradingActivationReady(seniorSeedInitialized(), juniorSeedInitialized)) {
            revert HousePool__TradingActivationNotReady();
        }
        if (poolConfig.maxSeniorExposureAssets == type(uint256).max || poolConfig.maxSeniorShareBps >= 10_000) {
            revert HousePool__SeniorCapacityNotConfigured();
        }
        HousePoolContext memory ctx = _buildEntryHousePoolContext();
        if (!_seniorCommitmentsWithinLimits(ctx.pendingState.waterfall)) {
            revert HousePool__ExceedsSeniorDepositCapacity();
        }
        if (
            !isTradingActive
                && (unassignedAssets != 0
                    || ctx.pendingState.unassignedAssets != 0
                    || ctx.residualPendingClaimantAssets != 0)
        ) {
            revert HousePool__PendingBootstrap();
        }
        isTradingActive = true;
        emit TradingActivated();
    }

    /// @notice Returns the literal settlement token balance held by the pool, including unsolicited transfers.
    /// @return Raw token balance in 6-decimal settlement token
    function rawAssets() public view returns (uint256) {
        return settlementToken.balanceOf(address(this));
    }

    /// @notice Returns raw settlement token held above the canonical accounted-asset ledger.
    /// @return Unrecognized excess in 6-decimal settlement token, floored at zero
    function excessAssets() public view returns (uint256) {
        uint256 raw = rawAssets();
        return raw > accountedAssets ? raw - accountedAssets : 0;
    }

    /// @notice Explicitly converts unsolicited settlement token into accounted protocol assets.
    /// @dev Only the owner may call. Admits the entire current excess and moves no tokens. Pool liquidity does not
    ///      affect flat carry, so this does not checkpoint the engine. Reverts when there is no excess.
    function accountExcess() external onlyOwner {
        uint256 amount = excessAssets();
        if (amount == 0) {
            revert HousePool__NoExcessAssets();
        }
        accountedAssets += amount;
        emit ExcessAccounted(amount, accountedAssets);
    }

    /// @inheritdoc IHousePool
    /// @dev Verifies exact balance increase so existing unsolicited excess cannot substitute for the incoming transfer.
    ///      Pool liquidity does not affect flat carry, so this does not checkpoint the engine. Remains available while
    ///      paused, frozen, or under an LP settlement hold. When both stored tranche principals are zero after a wipeout,
    ///      queues claimant revenue continuity matching `recordClaimantInflow(..., Revenue, CashArrived)`.
    function donateRevenue(
        uint256 amountAssets
    ) external override nonReentrant {
        if (msg.sender != owner() && msg.sender != revenueDistributor) {
            revert HousePool__Unauthorized();
        }
        if (amountAssets == 0) {
            revert HousePool__ZeroAmount();
        }
        if (!isSeedLifecycleComplete()) {
            revert HousePool__TradingActivationNotReady();
        }
        uint256 rawBefore = rawAssets();
        settlementToken.safeTransferFrom(msg.sender, address(this), amountAssets);
        if (rawAssets() != rawBefore + amountAssets) {
            revert HousePool__UnexpectedTransferAmount();
        }
        accountedAssets += amountAssets;
        if (seniorPrincipal + juniorPrincipal == 0) {
            _recordPendingClaimantInflow(IHousePool.ClaimantInflowKind.Revenue, amountAssets);
            freshlyQueuedClaimantAssets += amountAssets;
        }
        emit RevenueDonated(msg.sender, amountAssets, accountedAssets);
    }

    /// @notice Sweeps unsolicited settlement token that has not been accounted into protocol economics.
    /// @dev Only the owner may call. Transfers at most `excessAssets()` and does not change `accountedAssets`.
    /// @param recipient Address receiving swept excess settlement token
    /// @param amount Excess settlement token amount to sweep (6 decimals)
    function sweepExcess(
        address recipient,
        uint256 amount
    ) external onlyOwner {
        if (recipient == address(0)) {
            revert HousePool__ZeroAddress();
        }
        if (amount > excessAssets()) {
            revert HousePool__ExcessAmountTooHigh();
        }
        settlementToken.safeTransfer(recipient, amount);
        emit ExcessSwept(recipient, amount);
    }

    /// @notice Transfers settlement token from the pool for protocol-authorized settlement.
    /// @dev Callable only by the engine or its current settlement sidecar. Decreases `accountedAssets` by the
    ///      amount and transfers the same raw settlement token; existing trader claims use `payOutTraderClaim`.
    ///      The operation reverts atomically if either balance is short.
    /// @param recipient Address to receive settlement token
    /// @param amount settlement token amount to transfer (6 decimals)
    function payOut(
        address recipient,
        uint256 amount
    ) external {
        if (msg.sender != address(ENGINE) && msg.sender != ENGINE.settlementSidecar()) {
            revert HousePool__Unauthorized();
        }
        _payOut(recipient, amount);
    }

    function _payOut(
        address recipient,
        uint256 amount
    ) private {
        accountedAssets -= amount;
        settlementToken.safeTransfer(recipient, amount);
    }

    /// @notice Pays an existing trader claim from pool cash.
    /// @dev The Engine alone can identify claim settlement. Retire its pending backing before allocating later gains.
    function payOutTraderClaim(
        address recipient,
        uint256 amount
    ) external {
        if (msg.sender != address(ENGINE)) {
            revert HousePool__Unauthorized();
        }
        _payOut(recipient, amount);
        // The Engine may still be inside a terminal-book mutation. Defer ownership clipping until the next stable
        // reconcile rather than reading a transient claim balance here.
        pendingClaimantPayoutDebitAssets += Math.min(
            amount, _pendingClaimantBucketAssets() - pendingClaimantPayoutDebitAssets
        );
    }

    /// @notice Records claimant-owned value into the tranche claimant path.
    /// @dev Revenue and recapitalization remain distinct economic buckets, but share one API. The engine or
    ///      settlement sidecar may record revenue; recapitalization is engine-only. `CashArrived` increments
    ///      `accountedAssets`, whereas `AlreadyRetained` only routes ownership. This function never transfers or
    ///      verifies raw settlement token. Recapitalization is queued for claimant routing; revenue is explicitly queued when
    ///      both stored tranche principals are zero. Balance-only cash never adds pending claimant value because its
    ///      ownership is already represented by the lifetime-VPI NAV adjustment. A zero amount is a no-op.
    /// @param amount settlement token amount to route through claimant accounting (6 decimals)
    /// @param kind Economic source bucket for the claimant inflow
    /// @param cashMode Whether the inflow arrived with this call or was already retained by the pool
    function recordClaimantInflow(
        uint256 amount,
        IHousePool.ClaimantInflowKind kind,
        IHousePool.ClaimantInflowCashMode cashMode
    ) external {
        if (msg.sender != address(ENGINE) && msg.sender != ENGINE.settlementSidecar()) {
            revert HousePool__Unauthorized();
        }
        if (amount == 0) {
            return;
        }

        if (kind == IHousePool.ClaimantInflowKind.Recapitalization && msg.sender != address(ENGINE)) {
            revert HousePool__Unauthorized();
        }

        if (cashMode == IHousePool.ClaimantInflowCashMode.CashArrived) {
            accountedAssets += amount;
        }

        if (
            kind == IHousePool.ClaimantInflowKind.Recapitalization
                || (kind == IHousePool.ClaimantInflowKind.Revenue && seniorPrincipal + juniorPrincipal == 0)
        ) {
            _recordPendingClaimantInflow(kind, amount);
            freshlyQueuedClaimantAssets += amount;
        }

        emit ClaimantInflowAccounted(msg.sender, kind, cashMode, amount);
    }

    /// @inheritdoc IHousePool
    function assignUnassignedAssets(
        bool toSenior,
        address receiver
    ) external onlyOwner {
        if (receiver == address(0)) {
            revert HousePool__ZeroAddress();
        }

        (
            HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
            HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
        ) = _getHousePoolSnapshots();
        _requireBootstrapOracleLive(statusSnapshot);
        _requireFreshMark(accountingSnapshot, statusSnapshot);
        _reconcile(accountingSnapshot, statusSnapshot);

        uint256 amount = unassignedAssets;
        if (amount == 0) {
            revert HousePool__NoUnassignedAssets();
        }
        uint256 distributable = HousePoolAccountingLib.buildReconcileSnapshot(accountingSnapshot).distributable;
        if (distributable < seniorPrincipal + juniorPrincipal + amount + _pendingClaimantBucketAssets()) {
            revert HousePool__UnassignedAssetsUnderbacked();
        }
        if (toSenior) {
            _requireSeniorDepositCapacity(amount, _getWaterfallState());
        } else if (seniorPrincipal < seniorHighWaterMark) {
            revert HousePool__SeniorImpaired();
        }

        address targetVault = toSenior ? seniorVault : juniorVault;
        if (targetVault == address(0)) {
            revert HousePool__ZeroAddress();
        }
        if (toSenior
                ? seniorPrincipal == 0 && _seniorShareSupply() != 0
                : juniorPrincipal == 0 && _juniorShareSupply() != 0) {
            if (toSenior) {
                seniorPrincipal = amount;
                if (amount > seniorHighWaterMark) {
                    seniorHighWaterMark = amount;
                }
            } else {
                juniorPrincipal = amount;
            }
            unassignedAssets = 0;
            emit UnassignedAssetsAssigned(toSenior, receiver, amount, 0);
            return;
        }

        uint256 shares = _quoteBootstrapShares(targetVault, amount);

        if (toSenior) {
            seniorHighWaterMark = seniorPrincipal == 0 ? amount : seniorHighWaterMark + amount;
            seniorPrincipal += amount;
        } else {
            juniorPrincipal += amount;
        }
        unassignedAssets = 0;
        ITrancheVaultBootstrap(targetVault).bootstrapMint(shares, receiver);
        emit UnassignedAssetsAssigned(toSenior, receiver, amount, shares);
    }

    /// @notice Seeds a tranche with a permanent minimum share supply backed by real settlement token.
    /// @dev Only the owner may call, once per tranche and only outside oracle-frozen mode. Pulls settlement token from the
    ///      owner, increases canonical assets and selected principal, mints shares through the configured vault,
    ///      and locks those shares as its seed floor. Senior seeding also raises the high-water mark. This action
    ///      does not activate trading; both seeds must exist before `activateTrading()` can do so.
    /// @param toSenior True to seed senior, false to seed junior
    /// @param amount Nonzero settlement token amount supplied by the owner for the seed (6 decimals)
    /// @param receiver Account receiving permanent seed shares
    function initializeSeedPosition(
        bool toSenior,
        uint256 amount,
        address receiver
    ) external onlyOwner {
        if (amount == 0) {
            revert HousePool__BootstrapSharesZero();
        }
        if (receiver == address(0)) {
            revert HousePool__ZeroAddress();
        }

        address targetVault = toSenior ? seniorVault : juniorVault;
        if (targetVault == address(0)) {
            revert HousePool__ZeroAddress();
        }
        if (toSenior ? seniorSeedInitialized() : juniorSeedInitialized) {
            revert HousePool__SeedAlreadyInitialized();
        }

        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot = _getHousePoolStatusSnapshot();
        _requireBootstrapOracleLive(statusSnapshot);
        _reconcile(_getHousePoolInputSnapshot());

        uint256 shares = _quoteBootstrapShares(targetVault, amount);

        if (toSenior) {
            _requireSeniorDepositCapacity(amount, _getWaterfallState());
        }
        settlementToken.safeTransferFrom(msg.sender, address(this), amount);

        accountedAssets += amount;
        if (toSenior) {
            seniorPrincipal += amount;
            seniorHighWaterMark += amount;
            _seniorSeedShareFloor = shares;
        } else {
            juniorPrincipal += amount;
            juniorSeedInitialized = true;
        }
        ITrancheVaultBootstrap(targetVault).bootstrapMint(shares, receiver);
        ITrancheVaultBootstrap(targetVault).configureSeedPosition(receiver, shares);
        emit SeedPositionInitialized(toSenior, receiver, amount, shares);
    }

    // ==========================================
    // TRANCHE DEPOSITS & WITHDRAWALS
    // ==========================================

    /// @notice Reserves governed capacity for a delayed senior deposit request.
    /// @dev Uses the same conservative pending accounting projection as final admission. The exact configured senior
    ///      vault is the only authorized caller.
    function reserveSeniorDeposit(
        uint256 amount
    ) external override(IHousePool, IPerpsLPActions) onlySeniorVault whenNotPaused {
        if (lpEpochSettlementPaused) {
            revert HousePool__LpEpochSettlementPaused();
        }
        _requireMinimumTrancheDeposit(amount);
        HousePoolContext memory ctx = _buildEntryHousePoolContext();
        _requireSeniorDepositCapacity(amount, ctx.pendingState.waterfall);
        reservedSeniorDepositAssets += amount;
    }

    /// @notice Releases capacity after a delayed senior deposit request is cancelled.
    /// @dev Deliberately remains callable while deposits are paused so escrowed funds retain an exit path.
    function releaseSeniorDepositReservation(
        uint256 amount
    ) external override(IHousePool, IPerpsLPActions) onlySeniorVault {
        if (amount > reservedSeniorDepositAssets) {
            revert HousePool__InsufficientSeniorDepositReservation();
        }
        reservedSeniorDepositAssets -= amount;
    }

    /// @notice Clears matured LP epochs using Router-bound mark data whenever open positions require atomic refresh.
    /// @dev No-position and oracle-frozen settlement remain permissionless from the cached mark. With live or FAD-only
    ///      open positions, the caller must be the Router and its exact Engine-cached mark must not predate the epoch.
    function settleLpEpoch(
        uint256 expectedMarkPrice,
        uint256 expectedPublishTime
    ) external override nonReentrant returns (IHousePool.LpEpochSettlementResult memory result) {
        if (lpEpochSettlementPaused) {
            revert HousePool__LpEpochSettlementPaused();
        }
        (
            HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
            HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
        ) = _getHousePoolSnapshots();
        uint256 cutoffEpoch = block.timestamp / LP_EPOCH_DURATION;
        if (accountingSnapshot.hasOpenPositions && !statusSnapshot.oracleFrozen) {
            if (
                msg.sender != ENGINE.orderRouter() || ENGINE.lastMarkPrice() != expectedMarkPrice
                    || statusSnapshot.lastMarkTime != expectedPublishTime
            ) {
                revert HousePool__Unauthorized();
            }
            if (expectedPublishTime / LP_EPOCH_DURATION < cutoffEpoch) {
                revert HousePool__MarkPriceStale();
            }
        }
        return _settleLpEpoch(accountingSnapshot, statusSnapshot, cutoffEpoch);
    }

    /// @dev Shared bounded settlement body. The caller supplies exactly one Engine snapshot pair and epoch cutoff.
    function _settleLpEpoch(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot,
        uint256 cutoffEpoch
    ) internal returns (IHousePool.LpEpochSettlementResult memory result) {
        if (seniorVault == address(0) || juniorVault == address(0)) {
            revert HousePool__ZeroAddress();
        }
        _requireWithdrawalsLive(statusSnapshot);
        _requireFreshMark(accountingSnapshot, statusSnapshot);

        _reconcile(accountingSnapshot, statusSnapshot);

        result.cutoffEpoch = cutoffEpoch;
        RedemptionPhase memory juniorPhase;
        juniorPhase.pricingPrincipal = juniorPrincipal;
        juniorPhase.pricingSupply = _juniorShareSupply();
        uint256 freeAssets = _getWithdrawalSnapshot(accountingSnapshot).freeAssets;

        RedemptionPhase memory seniorPhase = RedemptionPhase({
            pricingPrincipal: seniorPrincipal,
            pricingSupply: _seniorShareSupply(),
            budget: Math.min(freeAssets, seniorPrincipal),
            fundedShares: 0,
            fundedAssets: 0,
            grossAssets: 0,
            processedEpochs: 0,
            backlog: false,
            debitGrossFromPrincipal: seniorHighWaterMark <= seniorPrincipal
        });
        seniorPhase = _fundRedemptionPhase(
            seniorVault, result.cutoffEpoch, seniorPhase, _settlementFeeBps(true, statusSnapshot.oracleFrozen)
        );
        if (seniorPhase.fundedAssets > 0) {
            (seniorPrincipal, seniorHighWaterMark) = HousePoolWaterfallAccountingLib.scaleSeniorOnWithdraw(
                seniorPhase.pricingPrincipal,
                seniorHighWaterMark,
                seniorPhase.grossAssets,
                seniorPhase.fundedShares,
                seniorPhase.pricingSupply
            );
            uint256 seniorExitFee = seniorPhase.grossAssets - seniorPhase.fundedAssets;
            if (seniorExitFee > 0) {
                if (seniorPrincipal < seniorHighWaterMark) {
                    uint256 restore = Math.min(seniorExitFee, seniorHighWaterMark - seniorPrincipal);
                    seniorPrincipal += restore;
                    seniorExitFee -= restore;
                }
                if (seniorExitFee > 0) {
                    if (juniorPhase.pricingSupply > 0) {
                        juniorPrincipal += seniorExitFee;
                    } else {
                        unassignedAssets += seniorExitFee;
                    }
                }
            }
            accountedAssets -= seniorPhase.fundedAssets;
            // Canonical redemption math caps aggregate funding by the phase budget, which cannot exceed freeAssets.
            unchecked {
                freeAssets -= seniorPhase.fundedAssets;
            }
        }
        result.seniorFundedShares = seniorPhase.fundedShares;
        result.seniorFundedAssets = seniorPhase.fundedAssets;
        result.seniorProcessedEpochs = seniorPhase.processedEpochs;
        result.seniorBacklog = seniorPhase.backlog;

        bool seniorWorkCapHit = seniorPhase.processedEpochs == MAX_LP_EPOCHS_PER_PHASE && seniorPhase.backlog
            && seniorPhase.fundedAssets < seniorPhase.budget;
        if (seniorWorkCapHit) {
            result.juniorBacklog = _hasMaturedRedeemHead(juniorVault, result.cutoffEpoch);
            result.entriesDeferred = _hasMaturedDepositHead(result.cutoffEpoch);
            _emitLpEpochSettled(result, 0);
            return result;
        }

        if (seniorPhase.backlog) {
            juniorPhase.backlog = _hasMaturedRedeemHead(juniorVault, result.cutoffEpoch);
        } else {
            juniorPhase.budget = _juniorSettlementCapacity(freeAssets, _getWaterfallState(), _seniorShareSupply());
            juniorPhase = _fundRedemptionPhase(
                juniorVault, result.cutoffEpoch, juniorPhase, _settlementFeeBps(false, statusSnapshot.oracleFrozen)
            );
            if (juniorPhase.fundedAssets > 0) {
                juniorPrincipal -= juniorPhase.fundedAssets;
                accountedAssets -= juniorPhase.fundedAssets;
            }
        }
        result.juniorFundedShares = juniorPhase.fundedShares;
        result.juniorFundedAssets = juniorPhase.fundedAssets;
        result.juniorProcessedEpochs = juniorPhase.processedEpochs;
        result.juniorBacklog = juniorPhase.backlog;

        bool juniorWorkCapHit = juniorPhase.processedEpochs == MAX_LP_EPOCHS_PER_PHASE && juniorPhase.backlog
            && juniorPhase.fundedAssets < juniorPhase.budget;
        if (juniorWorkCapHit) {
            result.entriesDeferred = _hasMaturedDepositHead(result.cutoffEpoch);
            _emitLpEpochSettled(result, 0);
            return result;
        }

        if (paused()) {
            result.entriesDeferred = _hasMaturedDepositHead(result.cutoffEpoch);
            _emitLpEpochSettled(result, 0);
            return result;
        }
        if (!_entriesMaySettle(accountingSnapshot, statusSnapshot)) {
            result.entriesDeferred = _hasMaturedDepositHead(result.cutoffEpoch);
            _emitLpEpochSettled(result, 0);
            return result;
        }

        DepositPhase memory juniorDepositPhase;
        juniorDepositPhase.pricingAssets = juniorPrincipal;
        juniorDepositPhase.pricingSupply = _juniorShareSupply();
        bool juniorActivationDeferred = juniorDepositPhase.pricingAssets == 0 && juniorDepositPhase.pricingSupply != 0;
        if (!juniorActivationDeferred) {
            juniorDepositPhase = _settleDepositPhase(juniorVault, result.cutoffEpoch, juniorDepositPhase, 0, false);
        }
        result.juniorDepositAssets = juniorDepositPhase.acceptedAssets;
        result.juniorDepositShares = juniorDepositPhase.mintedShares;
        if (juniorDepositPhase.backlog) {
            result.entriesDeferred = true;
            _emitLpEpochSettled(result, juniorDepositPhase.processedEpochs);
            return result;
        }

        DepositPhase memory seniorDepositPhase;
        seniorDepositPhase.pricingAssets = seniorPrincipal;
        seniorDepositPhase.pricingSupply = _seniorShareSupply();
        bool seniorActivationDeferred = seniorDepositPhase.pricingAssets == 0 && seniorDepositPhase.pricingSupply != 0;
        if (!seniorActivationDeferred) {
            seniorDepositPhase = _settleDepositPhase(seniorVault, result.cutoffEpoch, seniorDepositPhase, 0, true);
        }
        result.seniorDepositAssets = seniorDepositPhase.acceptedAssets;
        result.seniorDepositShares = seniorDepositPhase.mintedShares;
        result.entriesDeferred = seniorDepositPhase.backlog
            || ((juniorActivationDeferred || seniorActivationDeferred) && _hasMaturedDepositHead(result.cutoffEpoch));

        _emitLpEpochSettled(result, juniorDepositPhase.processedEpochs + seniorDepositPhase.processedEpochs);
    }

    function _fundRedemptionPhase(
        address vaultAddress,
        uint256 cutoffEpoch,
        RedemptionPhase memory phase,
        uint256 feeBps
    ) internal returns (RedemptionPhase memory) {
        ITrancheVaultEpochSettlement vault = ITrancheVaultEpochSettlement(vaultAddress);
        while (phase.processedEpochs < MAX_LP_EPOCHS_PER_PHASE) {
            (uint256 epochId, uint256 remainingShares) = vault.getMaturedRedeemHead(cutoffEpoch);
            if (remainingShares == 0) {
                break;
            }

            // Burns at the phase snapshot price cannot lower the post-burn share price. Refund only heads that
            // still pay zero there. Funding below retains the snapshot quote, deferring heads newly worth something.
            uint256 supplyBefore = vault.accruedTotalSupply();
            if (
                REDEMPTION_MATH_SIDECAR.netAssetsForShares(
                        remainingShares,
                        phase.pricingPrincipal
                            - (phase.debitGrossFromPrincipal ? phase.grossAssets : phase.fundedAssets),
                        supplyBefore,
                        1,
                        1000,
                        feeBps
                    ) == 0
            ) {
                _refundZeroPayoutRedeemEpoch(vault, vaultAddress, epochId, remainingShares);
                unchecked {
                    // The loop bounds this counter below MAX_LP_EPOCHS_PER_PHASE.
                    ++phase.processedEpochs;
                }
                continue;
            }
            if (phase.fundedAssets >= phase.budget) {
                break;
            }

            (uint256 fundedShares, uint256 fundedAssets) = REDEMPTION_MATH_SIDECAR.maxSharesForNetBudget(
                phase.budget - phase.fundedAssets,
                remainingShares,
                phase.pricingPrincipal,
                phase.pricingSupply,
                1,
                1000,
                feeBps
            );
            if (fundedShares == 0 || fundedAssets == 0) {
                break;
            }

            uint256 escrowAssetsBefore = settlementToken.balanceOf(vaultAddress);
            settlementToken.safeTransfer(vaultAddress, fundedAssets);
            vault.fundRedeemEpoch(epochId, fundedShares, fundedAssets);
            if (settlementToken.balanceOf(vaultAddress) != escrowAssetsBefore + fundedAssets) {
                revert HousePool__VaultSettlementInvariant();
            }
            uint256 supplyAfter = IERC20(vaultAddress).totalSupply();
            if (supplyAfter > supplyBefore) {
                revert HousePool__VaultSettlementInvariant();
            }
            if (supplyBefore - supplyAfter != fundedShares) {
                revert HousePool__VaultSettlementInvariant();
            }
            phase.fundedShares += fundedShares;
            phase.fundedAssets += fundedAssets;
            phase.grossAssets += feeBps == 0
                ? fundedAssets
                : Math.mulDiv(fundedShares, phase.pricingPrincipal + 1, phase.pricingSupply + 1000);
            unchecked {
                // The loop bounds this counter below MAX_LP_EPOCHS_PER_PHASE.
                ++phase.processedEpochs;
            }
            if (fundedShares < remainingShares) {
                break;
            }
        }
        phase.backlog = _hasMaturedRedeemHead(vaultAddress, cutoffEpoch);
        return phase;
    }

    function _refundZeroPayoutRedeemEpoch(
        ITrancheVaultEpochSettlement vault,
        address vaultAddress,
        uint256 epochId,
        uint256 remainingShares
    ) internal {
        uint256 supplyBeforeRefund = IERC20(vaultAddress).totalSupply();
        uint256 escrowSharesBeforeRefund = IERC20(vaultAddress).balanceOf(vaultAddress);
        uint256 poolAssetsBeforeRefund = rawAssets();
        uint256 vaultAssetsBeforeRefund = settlementToken.balanceOf(vaultAddress);
        if (vault.refundRedeemEpochRemainder(epochId, remainingShares) != remainingShares) {
            revert HousePool__VaultSettlementInvariant();
        }
        if (IERC20(vaultAddress).totalSupply() != supplyBeforeRefund) {
            revert HousePool__VaultSettlementInvariant();
        }
        if (IERC20(vaultAddress).balanceOf(vaultAddress) != escrowSharesBeforeRefund) {
            revert HousePool__VaultSettlementInvariant();
        }
        if (rawAssets() != poolAssetsBeforeRefund) {
            revert HousePool__VaultSettlementInvariant();
        }
        if (settlementToken.balanceOf(vaultAddress) != vaultAssetsBeforeRefund) {
            revert HousePool__VaultSettlementInvariant();
        }
    }

    function _settleDepositPhase(
        address vaultAddress,
        uint256 cutoffEpoch,
        DepositPhase memory phase,
        uint256 feeBps,
        bool isSenior
    ) internal returns (DepositPhase memory) {
        ITrancheVaultEpochSettlement vault = ITrancheVaultEpochSettlement(vaultAddress);
        while (phase.processedEpochs < MAX_LP_EPOCHS_PER_PHASE) {
            (uint256 epochId, uint256 epochAssets) = vault.getMaturedDepositHead(cutoffEpoch);
            if (epochAssets == 0) {
                break;
            }
            // Senior capacity was committed at request admission. Later coupon or limit drift closes new admission
            // but must not veto activation of an already accepted epoch.
            // Quote the cumulative batch and mint only its marginal delta so retained-fee pricing is split-neutral.
            uint256 cumulativeShares = vault.quoteDepositFromState(
                phase.acceptedAssets + epochAssets, phase.pricingAssets, phase.pricingSupply, feeBps
            );
            uint256 shares = _saturatingSubtract(cumulativeShares, phase.mintedShares);
            if (shares == 0) {
                uint256 rawBeforeRejection = rawAssets();
                uint256 supplyBeforeRejection = IERC20(vaultAddress).totalSupply();
                uint256 rejectedAssets = vault.finalizeDepositEpochFromPool(epochId, 0);
                if (
                    rejectedAssets != epochAssets || rawAssets() != rawBeforeRejection
                        || IERC20(vaultAddress).totalSupply() != supplyBeforeRejection
                ) {
                    revert HousePool__VaultSettlementInvariant();
                }
                if (isSenior) {
                    if (epochAssets > reservedSeniorDepositAssets) {
                        revert HousePool__VaultSettlementInvariant();
                    }
                    reservedSeniorDepositAssets -= epochAssets;
                }
                phase.processedEpochs += 1;
                continue;
            }

            uint256 rawBefore = rawAssets();
            uint256 supplyBefore = vault.accruedTotalSupply();
            uint256 settledAssets = vault.finalizeDepositEpochFromPool(epochId, shares);
            uint256 supplyAfter = IERC20(vaultAddress).totalSupply();
            if (
                settledAssets != epochAssets || rawAssets() != rawBefore + epochAssets || supplyAfter < supplyBefore
                    || supplyAfter - supplyBefore != shares
            ) {
                revert HousePool__VaultSettlementInvariant();
            }

            accountedAssets += epochAssets;
            if (isSenior) {
                if (epochAssets > reservedSeniorDepositAssets) {
                    revert HousePool__VaultSettlementInvariant();
                }
                reservedSeniorDepositAssets -= epochAssets;
                seniorPrincipal += epochAssets;
                seniorHighWaterMark += epochAssets;
            } else {
                juniorPrincipal += epochAssets;
            }
            phase.acceptedAssets += epochAssets;
            phase.mintedShares += shares;
            phase.processedEpochs += 1;
        }
        phase.backlog = _hasMaturedDepositHead(vaultAddress, cutoffEpoch);
        return phase;
    }

    function _entriesMaySettle(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal view returns (bool) {
        if (_entryStatusBlocked(accountingSnapshot, statusSnapshot)) {
            return false;
        }
        // The gate consumes only zero/nonzero state, so OR preserves the predicate without addition overflow.
        uint256 projectedUnassignedAssets = unassignedAssets | _pendingClaimantBucketAssets();
        return HousePoolTrancheGateLib.trancheDepositsAllowed(
            canAcceptOrdinaryDeposits(),
            paused(),
            unassignedAssets,
            _markIsFreshForReconcile(accountingSnapshot, statusSnapshot),
            projectedUnassignedAssets,
            seniorPrincipal,
            seniorHighWaterMark
        );
    }

    function _projectedEntriesMaySettle(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot,
        HousePoolContext memory ctx,
        uint256 liveUnassignedAssets
    ) internal view returns (bool) {
        // The gate consumes only zero/nonzero state, so OR preserves the predicate without addition overflow.
        uint256 projectedUnassignedAssets = ctx.pendingState.unassignedAssets | ctx.residualPendingClaimantAssets;
        return HousePoolTrancheGateLib.trancheDepositsAllowed(
            canAcceptOrdinaryDeposits(),
            paused(),
            liveUnassignedAssets,
            _markIsFreshForReconcile(accountingSnapshot, statusSnapshot),
            projectedUnassignedAssets,
            ctx.pendingState.waterfall.seniorPrincipal,
            ctx.pendingState.waterfall.seniorHighWaterMark
        );
    }

    function _entryStatusBlocked(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal pure returns (bool) {
        return statusSnapshot.oracleFrozen || statusSnapshot.degradedMode
            || HousePoolAccountingLib.buildReconcileSnapshot(accountingSnapshot).deficit != 0;
    }

    function _settlementFeeBps(
        bool isSenior,
        bool oracleFrozen
    ) internal view returns (uint256) {
        if (!oracleFrozen) {
            return 0;
        }
        return isSenior ? poolConfig.seniorFrozenLpFeeBps : poolConfig.juniorFrozenLpFeeBps;
    }

    function _hasMaturedRedeemHead(
        address vaultAddress,
        uint256 cutoffEpoch
    ) internal view returns (bool) {
        (, uint256 remainingShares) = ITrancheVaultEpochSettlement(vaultAddress).getMaturedRedeemHead(cutoffEpoch);
        return remainingShares != 0;
    }

    function _hasMaturedDepositHead(
        uint256 cutoffEpoch
    ) internal view returns (bool) {
        return _hasMaturedDepositHead(seniorVault, cutoffEpoch) || _hasMaturedDepositHead(juniorVault, cutoffEpoch);
    }

    function _hasMaturedDepositHead(
        address vaultAddress,
        uint256 cutoffEpoch
    ) internal view returns (bool) {
        (, uint256 assets) = ITrancheVaultEpochSettlement(vaultAddress).getMaturedDepositHead(cutoffEpoch);
        return assets != 0;
    }

    function _emitLpEpochSettled(
        IHousePool.LpEpochSettlementResult memory result,
        uint256 depositProcessedEpochs
    ) internal {
        if (result.seniorProcessedEpochs == 0 && result.juniorProcessedEpochs == 0 && depositProcessedEpochs == 0) {
            revert HousePool__NoLpEpochProgress();
        }
        emit LpEpochSettled(
            result.cutoffEpoch,
            result.seniorFundedAssets,
            result.juniorFundedAssets,
            result.juniorDepositAssets,
            result.seniorDepositAssets,
            result.seniorBacklog,
            result.juniorBacklog,
            result.entriesDeferred
        );
    }

    function _juniorSettlementCapacity(
        uint256 freeAssets,
        HousePoolWaterfallAccountingLib.WaterfallState memory state,
        uint256 seniorSupply
    ) internal view returns (uint256) {
        // A reserved deposit can activate after Junior settles, bringing the whole Senior balance back under the ratio.
        if (
            reservedSeniorDepositAssets == 0
                && _isSeniorSeedOnly(seniorSupply, state.seniorPrincipal, state.seniorHighWaterMark)
        ) {
            return Math.min(freeAssets, state.juniorPrincipal);
        }
        uint256 ratioCap = HousePoolSeniorCapacityLib.juniorWithdrawalRatioCap(
            state.seniorPrincipal,
            state.seniorHighWaterMark,
            state.juniorPrincipal,
            reservedSeniorDepositAssets,
            poolConfig.maxSeniorShareBps
        );
        return Math.min(freeAssets, ratioCap);
    }

    function _saturatingSubtract(
        uint256 a,
        uint256 b
    ) internal pure returns (uint256) {
        return a > b ? a - b : 0;
    }

    // ==========================================
    // WITHDRAWAL LIMITS
    // ==========================================

    /// @notice Returns canonical settlement token not reserved for protocol or exceptional claimant obligations.
    /// @dev Starts from `totalAssets()` and reserves the larger directional position liability, realized trader
    ///      claims, refundable positive VPI, supplemental engine reserves, unassigned assets, freshly queued claimant
    ///      inflows, and any deferred pending claimant residual exceeding claims, positive VPI, and adverse mark.
    ///      This accounting view does not itself apply degraded-mode or mark-freshness liveness gates.
    /// @return Free settlement token available to the tranche withdrawal waterfall (6 decimals)
    function getFreeAssets() public view returns (uint256) {
        return _getWithdrawalSnapshot(_getHousePoolInputSnapshot()).freeAssets;
    }

    /// @inheritdoc IHousePool
    /// @dev Reads live side aggregates because the terminal-NAV lens rejects reads during engine settlement.
    ///      Positive lifetime VPI remains reserved; negative VPI backing is not cash. Pending-open capacity applies
    ///      to LP withdrawals; engine settlement uses the live-position reserve. Returns zero while both stored
    ///      tranche principals are zero so a fee top-up cannot consume value awaiting claimant ownership.
    function getSettlementFreeAssets() public view override returns (uint256) {
        if (seniorPrincipal + juniorPrincipal == 0) {
            return 0;
        }
        return CfdEngineProtocolLens(address(ENGINE_PROTOCOL_LENS))
            .getSettlementFreeAssets(unassignedAssets + _pendingClaimantBucketAssets());
    }

    /// @notice Returns the current stored senior principal that pool liquidity permits withdrawing.
    /// @dev Returns zero during the settlement hold, degraded mode or applicable mark staleness. Does not require
    ///      matured demand or preview reconciliation. Execution with open positions outside frozen mode additionally
    ///      requires a Router-bound mark published in the current epoch.
    /// @return Withdrawable senior settlement token, capped by free settlement token and `seniorPrincipal` (6 decimals)
    function getMaxSeniorWithdraw() public view returns (uint256) {
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot = _getHousePoolInputSnapshot();
        if (!_withdrawalsLive(accountingSnapshot, _getHousePoolStatusSnapshot())) {
            return 0;
        }
        return HousePoolWithdrawalPreviewLib.seniorWithdrawCap(
            _getWithdrawalSnapshot(accountingSnapshot).freeAssets, seniorPrincipal
        );
    }

    /// @notice Returns stored-state capacity available to matured junior redemption demand.
    /// @dev Returns zero when settlement is not live or matured senior demand is queued ahead of junior. Otherwise it
    ///      does not reserve dormant senior principal: free cash, junior principal, and the protected-senior share
    ///      covenant independently cap the result. The covenant is waived when only the Senior seed remains and there
    ///      are no reserved Senior deposits. Does not preview pending reconciliation or enforce the current-epoch
    ///      Router-bound mark required for execution with open positions outside frozen mode.
    /// @return Junior funding capacity in settlement token, before controller-specific queue limits
    function getMaxJuniorWithdraw() public view returns (uint256) {
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot = _getHousePoolInputSnapshot();
        if (!_withdrawalsLive(accountingSnapshot, _getHousePoolStatusSnapshot())) {
            return 0;
        }
        if (seniorVault != address(0) && _hasMaturedRedeemHead(seniorVault, currentLpEpoch())) {
            return 0;
        }
        return _juniorSettlementCapacity(
            _getWithdrawalSnapshot(accountingSnapshot).freeAssets, _getWaterfallState(), _seniorShareSupply()
        );
    }

    /// @notice Returns tranche principals and withdrawal caps as if reconcile ran right now.
    /// @dev Read-only preview for ERC4626 consumers that need same-transaction parity with reconcile-first vault
    ///      flows. Includes elapsed senior coupon and any settleable claimant buckets. Mark-dependent waterfall
    ///      changes apply only when the applicable mark is fresh. Unassigned assets, unsettled fresh claimant inflows,
    ///      and any non-overlapping deferred claimant residual remain reserved; both withdrawal caps are zero whenever
    ///      withdrawals are not live. Execution with open positions outside frozen mode additionally requires a
    ///      Router-bound mark published in the current epoch.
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
        )
    {
        HousePoolContext memory ctx = _buildCurrentHousePoolContext();
        HousePoolAccountingLib.WithdrawalSnapshot memory withdrawalSnapshot = _buildWithdrawalSnapshot(
            ctx.accountingSnapshot,
            ctx.pendingState.unassignedAssets,
            ctx.residualPendingClaimantAssets,
            ctx.residualFreshPendingClaimantAssets
        );
        if (!_withdrawalsLive(ctx.accountingSnapshot, ctx.statusSnapshot)) {
            seniorPrincipalAssets = ctx.pendingState.waterfall.seniorPrincipal;
            juniorPrincipalAssets = ctx.pendingState.waterfall.juniorPrincipal;
            return (seniorPrincipalAssets, juniorPrincipalAssets, 0, 0);
        }
        seniorPrincipalAssets = ctx.pendingState.waterfall.seniorPrincipal;
        juniorPrincipalAssets = ctx.pendingState.waterfall.juniorPrincipal;

        maxSeniorWithdrawAssets =
            HousePoolWithdrawalPreviewLib.seniorWithdrawCap(withdrawalSnapshot.freeAssets, seniorPrincipalAssets);
        if (seniorVault == address(0) || !_hasMaturedRedeemHead(seniorVault, currentLpEpoch())) {
            maxJuniorWithdrawAssets = _juniorSettlementCapacity(
                withdrawalSnapshot.freeAssets, ctx.pendingState.waterfall, ctx.pendingState.seniorSupply
            );
        }
    }

    /// @notice Returns tranche principals for deposit pricing under the canonical terminal-NAV reconcile.
    /// @dev Entry and exit project the same signed, collateral-capped terminal price delta, trader claims, coupon
    ///      accrual, realized value, and settleable claimant-bucket routing from one Engine snapshot.
    /// @return seniorPrincipalAssets Simulated senior principal after deposit reconcile (6 decimals)
    /// @return juniorPrincipalAssets Simulated junior principal after deposit reconcile (6 decimals)
    function getPendingDepositTrancheState()
        external
        view
        returns (uint256 seniorPrincipalAssets, uint256 juniorPrincipalAssets)
    {
        HousePoolContext memory ctx = _buildEntryHousePoolContext();
        seniorPrincipalAssets = ctx.pendingState.waterfall.seniorPrincipal;
        juniorPrincipalAssets = ctx.pendingState.waterfall.juniorPrincipal;
    }

    /// @notice Returns whether a reconcile triggered by deposit finalization would leave senior impaired.
    /// @dev Uses the same signed terminal-NAV snapshot that settlement reconciles before accepting assets.
    /// @return True when projected senior principal is below its projected high-water mark
    function isSeniorImpairedAfterPendingDepositReconcile() external view returns (bool) {
        HousePoolContext memory ctx = _buildEntryHousePoolContext();
        return ctx.pendingState.waterfall.seniorPrincipal < ctx.pendingState.waterfall.seniorHighWaterMark;
    }

    /// @notice Returns whether new redemption funding is live under the settlement hold, mark freshness, and runtime
    ///         mode.
    /// @dev This is a status gate only: a true result does not guarantee nonzero liquidity, unlocked vault shares,
    ///      or satisfaction of the vault's holder cooldown. Execution with open positions outside frozen mode also
    ///      requires a Router-bound mark published in the current epoch; this gate checks only its applicable maximum
    ///      age. Already-funded claims do not depend on this gate.
    /// @return True when settlement is not held, the engine is not degraded, and any required mark is fresh
    function isWithdrawalLive() external view returns (bool) {
        return _withdrawalsLive(_getEntryInputSnapshot(), _getHousePoolStatusSnapshot());
    }

    /// @notice Returns the configured annualized senior target coupon rate.
    /// @return Annual coupon rate in basis points
    function seniorRateBps() public view returns (uint256) {
        return poolConfig.seniorRateBps;
    }

    /// @notice Returns the pool-configured live mark staleness limit used by reconcile and withdrawal policy.
    /// @dev The engine staleness limit may make the effective live limit more restrictive; frozen mode uses the
    ///      engine's separate frozen-window policy.
    /// @return Pool mark staleness limit in seconds
    function markStalenessLimit() public view returns (uint256) {
        return poolConfig.markStalenessLimit;
    }

    /// @notice Returns the governed protected senior-exposure ceiling.
    function maxSeniorExposureAssets() public view returns (uint256) {
        return poolConfig.maxSeniorExposureAssets;
    }

    /// @notice Returns the governed maximum senior share of committed tranche capital.
    function maxSeniorShareBps() public view returns (uint256) {
        return poolConfig.maxSeniorShareBps;
    }

    /// @notice Returns additional senior admission capacity after conservative pending reconciliation.
    /// @dev Accepted reservations consume capacity. Residual capacity below the ordinary 1-settlement token minimum is reported
    ///      as zero so vault maximum-entry views cannot quote an amount that execution rejects.
    function getSeniorDepositCapacity() public view override returns (uint256) {
        HousePoolContext memory ctx = _buildEntryHousePoolContext();
        uint256 capacity = _seniorDepositCapacity(ctx.pendingState.waterfall);
        return capacity >= MIN_TRANCHE_DEPOSIT_ASSETS ? capacity : 0;
    }

    /// @notice Returns whether projected protected exposure plus every accepted reservation fits active limits.
    function areSeniorDepositReservationsWithinLimits() public view override returns (bool) {
        HousePoolContext memory ctx = _buildEntryHousePoolContext();
        return _seniorCommitmentsWithinLimits(ctx.pendingState.waterfall);
    }

    /// @notice Returns the configured senior LP exit fee for oracle-frozen settlement.
    /// @return Configured senior frozen-oracle fee in basis points
    function seniorFrozenLpFeeBps() public view returns (uint256) {
        return poolConfig.seniorFrozenLpFeeBps;
    }

    /// @notice Returns the configured junior LP exit fee for oracle-frozen settlement.
    /// @return Configured junior frozen-oracle fee in basis points
    function juniorFrozenLpFeeBps() public view returns (uint256) {
        return poolConfig.juniorFrozenLpFeeBps;
    }

    /// @notice Returns whether the engine reports frozen-oracle mode.
    /// @return True when the engine's market calendar reports the oracle-frozen window
    function isOracleFrozen() public view override returns (bool) {
        return ENGINE.isOracleFrozen();
    }

    /// @notice Returns the active frozen-oracle LP fee for a tranche, or zero outside frozen mode.
    /// @dev TrancheVault applies this same-tranche fee to exit quotes; entry requests and activations are unavailable
    ///      while the oracle is frozen. The fee is retained for incumbent LPs rather than paid to the protocol treasury.
    /// @param isSenior True for senior tranche, false for junior tranche
    /// @return Active fee in basis points, or zero when the oracle is not frozen
    function frozenLpFeeBps(
        bool isSenior
    ) public view override returns (uint256) {
        return _settlementFeeBps(isSenior, isOracleFrozen());
    }

    /// @notice Returns the minimum assets accepted by asynchronous tranche deposit requests.
    /// @return Minimum deposit in 6-decimal settlement token (1 settlement token)
    function minTrancheDepositAssets() external pure override returns (uint256) {
        return MIN_TRANCHE_DEPOSIT_ASSETS;
    }

    /// @notice Returns current pool liquidity, stored tranche principals, and engine health for frontends.
    /// @dev Principal fields are stored values rather than pending-reconcile projections. `freeAssets` and
    ///      `withdrawalReservedAssets` include unassigned and pending claimant reservations.
    /// @return viewData Balances and reserves in 6-decimal settlement token, plus current mark and runtime status flags
    function getPoolLiquidityView() external view returns (PoolLiquidityView memory viewData) {
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot = _getHousePoolInputSnapshot();
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot = _getHousePoolStatusSnapshot();
        HousePoolAccountingLib.WithdrawalSnapshot memory withdrawalSnapshot = _getWithdrawalSnapshot(accountingSnapshot);
        viewData.totalAssets = totalAssets();
        viewData.freeAssets = withdrawalSnapshot.freeAssets;
        viewData.withdrawalReservedAssets = withdrawalSnapshot.reserved;
        viewData.pendingRecapitalizationAssets = pendingRecapitalizationAssets;
        viewData.pendingTradingRevenueAssets = pendingTradingRevenueAssets;
        viewData.seniorPrincipalAssets = seniorPrincipal;
        viewData.juniorPrincipalAssets = juniorPrincipal;
        viewData.seniorHighWaterMarkAssets = seniorHighWaterMark;
        HousePoolAccountingLib.ReconcileSnapshot memory reconcileSnapshot =
            HousePoolAccountingLib.buildReconcileSnapshot(accountingSnapshot);
        viewData.currentTerminalDeficitAssets = reconcileSnapshot.deficit;
        viewData.markFresh = HousePoolFreshnessLib.markFresh(accountingSnapshot, statusSnapshot, block.timestamp);
        viewData.oracleFrozen = statusSnapshot.oracleFrozen;
        viewData.degradedMode = statusSnapshot.degradedMode;
    }

    // ==========================================
    // RECONCILIATION (Revenue & Loss Waterfall)
    // ==========================================

    /// @notice Reconciles canonical pool value through the senior/junior waterfall.
    /// @dev Only a configured tranche vault may call. Checkpoints the senior coupon, capped by available junior
    ///      principal; with a sufficiently fresh required mark, restores impaired senior principal before routing
    ///      surplus to junior and applies losses junior-first, senior-last. If the required mark is stale, skips
    ///      mark-dependent revenue/loss repricing but still advances the coupon checkpoint and may route
    ///      already-funded pending claimant buckets. Updates `lastReconcileTime` only for a mark-fresh reconcile.
    function reconcile() external onlyVault {
        _reconcile(_getHousePoolInputSnapshot());
    }

    function _requireFreshMark(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal view {
        if (!HousePoolFreshnessLib.markFresh(accountingSnapshot, statusSnapshot, block.timestamp)) {
            revert HousePool__MarkPriceStale();
        }
    }

    function _requireRateChangeMarkFresh(
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal view {
        if (!HousePoolAccountingLib.isMarkFresh(
                statusSnapshot.lastMarkTime, poolConfig.markStalenessLimit, block.timestamp
            )) {
            revert HousePool__MarkPriceStale();
        }
    }

    function _quoteBootstrapShares(
        address vault,
        uint256 assets
    ) private view returns (uint256 shares) {
        shares = ITrancheVaultBootstrap(vault).quoteBootstrapDeposit(assets);
        if (shares == 0) {
            revert HousePool__BootstrapSharesZero();
        }
    }

    function _requireBootstrapOracleLive(
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal pure {
        if (statusSnapshot.oracleFrozen) {
            revert HousePool__OracleFrozen();
        }
    }

    function _requireMinimumTrancheDeposit(
        uint256 amount
    ) internal pure {
        if (amount < MIN_TRANCHE_DEPOSIT_ASSETS) {
            revert HousePool__DepositTooSmall();
        }
    }

    function _requireSeniorDepositCapacity(
        uint256 amount,
        HousePoolWaterfallAccountingLib.WaterfallState memory state
    ) internal view {
        if (amount > _seniorDepositCapacity(state)) {
            revert HousePool__ExceedsSeniorDepositCapacity();
        }
    }

    function _seniorDepositCapacity(
        HousePoolWaterfallAccountingLib.WaterfallState memory state
    ) internal view returns (uint256) {
        return HousePoolSeniorCapacityLib.depositCapacity(
            state.seniorPrincipal,
            state.seniorHighWaterMark,
            state.juniorPrincipal,
            reservedSeniorDepositAssets,
            poolConfig.maxSeniorExposureAssets,
            poolConfig.maxSeniorShareBps
        );
    }

    function _seniorCommitmentsWithinLimits(
        HousePoolWaterfallAccountingLib.WaterfallState memory state
    ) internal view returns (bool) {
        return HousePoolSeniorCapacityLib.commitmentsWithinLimits(
            state.seniorPrincipal,
            state.seniorHighWaterMark,
            state.juniorPrincipal,
            reservedSeniorDepositAssets,
            poolConfig.maxSeniorExposureAssets,
            poolConfig.maxSeniorShareBps
        );
    }

    function _reconcile(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot
    ) internal {
        _reconcile(accountingSnapshot, _getHousePoolStatusSnapshot());
    }

    function _reconcile(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal {
        uint256 couponElapsed =
            block.timestamp > lastSeniorCouponCheckpointTime ? block.timestamp - lastSeniorCouponCheckpointTime : 0;
        bool markFresh = _markIsFreshForReconcile(accountingSnapshot, statusSnapshot);
        bool markValid =
            markFresh && (!accountingSnapshot.hasOpenPositions || statusSnapshot.lastMarkTime <= block.timestamp);
        HousePoolAccountingLib.ReconcileSnapshot memory reconcileSnapshot =
            HousePoolAccountingLib.buildReconcileSnapshot(accountingSnapshot);
        HousePoolPendingPreviewLib.ClaimantPendingBuckets memory claimantBuckets = _getPendingClaimantBuckets();
        (
            HousePoolPendingPreviewLib.ClaimantPendingBuckets memory settleableClaimantBuckets,
            HousePoolPendingPreviewLib.ClaimantPendingBuckets memory remainingClaimantBuckets,
            uint256 freshClaimantAssets
        ) = _resolvePendingClaimantBuckets(accountingSnapshot, reconcileSnapshot, claimantBuckets, markValid);
        HousePoolPendingPreviewLib.PendingAccountingState memory nextState = _previewPendingAccountingState(
            reconcileSnapshot,
            settleableClaimantBuckets,
            freshClaimantAssets,
            accountingSnapshot.terminalLpPriceDeltaAssets,
            couponElapsed,
            markFresh
        );

        if (couponElapsed > 0) {
            lastSeniorCouponCheckpointTime = block.timestamp;
        }

        _setWaterfallState(nextState.waterfall);
        unassignedAssets = nextState.unassignedAssets;

        if (markFresh) {
            terminalDeficitAssets = reconcileSnapshot.deficit;
            lastReconcileTime = block.timestamp;
        }

        pendingRecapitalizationAssets = remainingClaimantBuckets.recapitalizationAssets;
        pendingTradingRevenueAssets = remainingClaimantBuckets.revenueAssets;
        uint256 remainingPendingAssets = _pendingClaimantBucketAssets(remainingClaimantBuckets);
        freshlyQueuedClaimantAssets = _pendingClaimantBucketAssets(settleableClaimantBuckets) != 0
            ? 0
            : Math.min(freshlyQueuedClaimantAssets, remainingPendingAssets);
        pendingClaimantPayoutDebitAssets =
            markValid ? 0 : Math.min(pendingClaimantPayoutDebitAssets, remainingPendingAssets);
    }

    function _getWithdrawalSnapshot(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot
    ) internal view returns (HousePoolAccountingLib.WithdrawalSnapshot memory) {
        return _buildWithdrawalSnapshot(
            accountingSnapshot, unassignedAssets, _pendingClaimantBucketAssets(), freshlyQueuedClaimantAssets
        );
    }

    function _buildHousePoolContext(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal view returns (HousePoolContext memory ctx) {
        ctx.accountingSnapshot = accountingSnapshot;
        ctx.statusSnapshot = statusSnapshot;
        HousePoolAccountingLib.ReconcileSnapshot memory reconcileSnapshot =
            HousePoolAccountingLib.buildReconcileSnapshot(accountingSnapshot);
        HousePoolPendingPreviewLib.ClaimantPendingBuckets memory claimantBuckets = _getPendingClaimantBuckets();
        bool markFresh = _markIsFreshForReconcile(accountingSnapshot, statusSnapshot);
        bool markValid =
            markFresh && (!accountingSnapshot.hasOpenPositions || statusSnapshot.lastMarkTime <= block.timestamp);
        (
            HousePoolPendingPreviewLib.ClaimantPendingBuckets memory settleableClaimantBuckets,
            HousePoolPendingPreviewLib.ClaimantPendingBuckets memory remainingClaimantBuckets,
            uint256 freshClaimantAssets
        ) = _resolvePendingClaimantBuckets(accountingSnapshot, reconcileSnapshot, claimantBuckets, markValid);
        ctx.residualPendingClaimantAssets = _pendingClaimantBucketAssets(remainingClaimantBuckets);
        ctx.residualFreshPendingClaimantAssets = _pendingClaimantBucketAssets(settleableClaimantBuckets) != 0
            ? 0
            : Math.min(freshlyQueuedClaimantAssets, ctx.residualPendingClaimantAssets);
        uint256 couponElapsed =
            block.timestamp > lastSeniorCouponCheckpointTime ? block.timestamp - lastSeniorCouponCheckpointTime : 0;
        ctx.pendingState = _previewPendingAccountingState(
            reconcileSnapshot,
            settleableClaimantBuckets,
            freshClaimantAssets,
            accountingSnapshot.terminalLpPriceDeltaAssets,
            couponElapsed,
            markFresh
        );
    }

    function _buildCurrentHousePoolContext() internal view returns (HousePoolContext memory ctx) {
        return _buildHousePoolContext(_getHousePoolInputSnapshot(), _getHousePoolStatusSnapshot());
    }

    function _buildEntryHousePoolContext() internal view returns (HousePoolContext memory ctx) {
        return _buildHousePoolContext(_getEntryInputSnapshot(), _getHousePoolStatusSnapshot());
    }

    function _previewPendingAccountingState(
        HousePoolAccountingLib.ReconcileSnapshot memory reconcileSnapshot,
        HousePoolPendingPreviewLib.ClaimantPendingBuckets memory settleableClaimantBuckets,
        uint256 freshClaimantAssets,
        int256 terminalLpPriceDeltaAssets,
        uint256 couponElapsed,
        bool markFresh
    ) internal view returns (HousePoolPendingPreviewLib.PendingAccountingState memory pendingState) {
        HousePoolPendingPreviewLib.PendingAccountingState memory currentState = _currentPendingAccountingState();
        return REDEMPTION_MATH_SIDECAR.previewPendingAccountingState(
            currentState,
            reconcileSnapshot,
            settleableClaimantBuckets,
            freshClaimantAssets,
            terminalLpPriceDeltaAssets,
            _isSeniorSeedOnly(
                currentState.seniorSupply,
                currentState.waterfall.seniorPrincipal,
                currentState.waterfall.seniorHighWaterMark
            )
                ? 0
                : poolConfig.seniorRateBps,
            couponElapsed,
            markFresh
        );
    }

    function _markIsFreshForReconcile(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal view returns (bool) {
        return HousePoolFreshnessLib.markIsFreshForReconcile(accountingSnapshot, statusSnapshot, block.timestamp);
    }

    function _withdrawalsLive(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal view returns (bool) {
        return !lpEpochSettlementPaused
            && HousePoolFreshnessLib.withdrawalsLive(accountingSnapshot, statusSnapshot, block.timestamp);
    }

    function _validatePoolConfig(
        PoolConfig memory config
    ) internal pure {
        if (config.seniorRateBps > 10_000) {
            revert HousePool__InvalidSeniorRate();
        }
        if (config.markStalenessLimit == 0) {
            revert HousePool__ZeroStaleness();
        }
        if (config.seniorFrozenLpFeeBps > MAX_FROZEN_LP_FEE_BPS || config.juniorFrozenLpFeeBps > MAX_FROZEN_LP_FEE_BPS)
        {
            revert HousePool__InvalidFrozenLpFee();
        }
        if (config.maxSeniorExposureAssets == type(uint256).max) {
            revert HousePool__InvalidMaxSeniorExposure();
        }
        if (config.maxSeniorShareBps >= 10_000) {
            revert HousePool__InvalidMaxSeniorShareBps();
        }
    }

    function _juniorShareSupply() internal view returns (uint256) {
        if (juniorVault == address(0)) {
            return 0;
        }
        return ITrancheVaultEpochSettlement(juniorVault).accruedTotalSupply();
    }

    function _seniorShareSupply() internal view returns (uint256) {
        if (seniorVault == address(0)) {
            return 0;
        }
        return ITrancheVaultEpochSettlement(seniorVault).accruedTotalSupply();
    }

    function _isSeniorSeedOnly(
        uint256 seniorSupply,
        uint256 seniorPrincipalAssets,
        uint256 seniorHighWaterMarkAssets
    ) internal view returns (bool) {
        uint256 floor = _seniorSeedShareFloor;
        if (floor == 0) {
            return false;
        }
        if (seniorSupply <= floor) {
            return true;
        }
        uint256 exposure =
            seniorHighWaterMarkAssets > seniorPrincipalAssets ? seniorHighWaterMarkAssets : seniorPrincipalAssets;
        // Treat unburnable zero-payout share dust above the permanent seed floor as seed-only.
        return Math.mulDiv(seniorSupply - floor, exposure + 1, seniorSupply + 1000) == 0;
    }

    function _buildWithdrawalSnapshot(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        uint256 reservedUnassignedAssets,
        uint256 totalPendingClaimantAssets,
        uint256 freshPendingClaimantAssets
    ) internal pure returns (HousePoolAccountingLib.WithdrawalSnapshot memory snapshot) {
        snapshot = HousePoolAccountingLib.buildWithdrawalSnapshot(accountingSnapshot);
        uint256 reservedPendingClaimantAssets = _nonOverlappingPendingClaimantReserve(
            accountingSnapshot, totalPendingClaimantAssets, freshPendingClaimantAssets
        );
        snapshot = HousePoolWithdrawalPreviewLib.reserveAssets(snapshot, reservedPendingClaimantAssets);
        snapshot = HousePoolWithdrawalPreviewLib.reserveAssets(snapshot, reservedUnassignedAssets);
    }

    function _nonOverlappingPendingClaimantReserve(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        uint256 totalPendingAssets,
        uint256 freshPendingAssets
    ) internal pure returns (uint256) {
        uint256 freshAssets = Math.min(freshPendingAssets, totalPendingAssets);
        uint256 deferredResidualAssets = totalPendingAssets - freshAssets;
        if (deferredResidualAssets == 0) {
            return freshAssets;
        }
        uint256 overlapAssets = _pendingClaimantDeferredCapacity(accountingSnapshot, deferredResidualAssets);
        return freshAssets + (deferredResidualAssets - overlapAssets);
    }

    function _pendingClaimantDeferredCapacity(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        uint256 capAssets
    ) internal pure returns (uint256 deferredCapacityAssets) {
        uint256 adverseMarkAssets = accountingSnapshot.terminalLpPriceDeltaAssets < 0
            ? uint256(-(accountingSnapshot.terminalLpPriceDeltaAssets + 1)) + 1
            : 0;
        deferredCapacityAssets = Math.min(accountingSnapshot.traderClaimBalanceAssets, capAssets);
        deferredCapacityAssets += Math.min(
            accountingSnapshot.totalPositiveVpiAccruedAssets, capAssets - deferredCapacityAssets
        );
        deferredCapacityAssets += Math.min(adverseMarkAssets, capAssets - deferredCapacityAssets);
    }

    function _getPendingClaimantBuckets()
        internal
        view
        returns (HousePoolPendingPreviewLib.ClaimantPendingBuckets memory buckets)
    {
        buckets.recapitalizationAssets = pendingRecapitalizationAssets;
        buckets.revenueAssets = pendingTradingRevenueAssets;
    }

    function _recordPendingClaimantInflow(
        IHousePool.ClaimantInflowKind kind,
        uint256 amount
    ) internal {
        if (kind == IHousePool.ClaimantInflowKind.Recapitalization) {
            pendingRecapitalizationAssets += amount;
        } else {
            pendingTradingRevenueAssets += amount;
        }
    }

    /// @dev Reads a fresh memory state at each preview or live accounting initialization point.
    function _currentPendingAccountingState()
        internal
        view
        returns (HousePoolPendingPreviewLib.PendingAccountingState memory state)
    {
        state = HousePoolPendingPreviewLib.PendingAccountingState({
            waterfall: _getWaterfallState(),
            unassignedAssets: unassignedAssets,
            seniorSupply: _seniorShareSupply(),
            juniorSupply: _juniorShareSupply()
        });
    }

    function _pendingClaimantBucketAssets() internal view returns (uint256) {
        return _pendingClaimantBucketAssets(_getPendingClaimantBuckets());
    }

    function _pendingClaimantBucketAssets(
        HousePoolPendingPreviewLib.ClaimantPendingBuckets memory claimantBuckets
    ) internal pure returns (uint256) {
        return HousePoolPendingPreviewLib.claimantBucketAssets(claimantBuckets);
    }

    /// @dev Retire paid claims and unsupported pending revenue before allocating new value above the unassigned
    ///      reserve. Keep fresh intent backed by physical cash or a collectible mark even when an unrelated payout
    ///      temporarily reduces LP equity.
    function _resolvePendingClaimantBuckets(
        HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
        HousePoolAccountingLib.ReconcileSnapshot memory reconcileSnapshot,
        HousePoolPendingPreviewLib.ClaimantPendingBuckets memory claimantBuckets,
        bool markValid
    )
        internal
        view
        returns (
            HousePoolPendingPreviewLib.ClaimantPendingBuckets memory settleableClaimantBuckets,
            HousePoolPendingPreviewLib.ClaimantPendingBuckets memory remainingClaimantBuckets,
            uint256 freshAssets
        )
    {
        uint256 distributableToClaims = reconcileSnapshot.distributable > unassignedAssets
            ? reconcileSnapshot.distributable - unassignedAssets
            : 0;
        {
            uint256 totalPending = _pendingClaimantBucketAssets(claimantBuckets);
            uint256 freshBeforeDebit = Math.min(freshlyQueuedClaimantAssets, totalPending);
            // Claim settlement leaves net distributable unchanged; keep fresh claimant inflows still backed by
            // distributable from being stripped into ordinary revenue before their first reconcile.
            uint256 maxClaimDebit = totalPending - Math.min(freshBeforeDebit, distributableToClaims);
            uint256 claimDebit = markValid ? Math.min(pendingClaimantPayoutDebitAssets, maxClaimDebit) : 0;
            claimantBuckets = HousePoolPendingPreviewLib.capClaimantBuckets(claimantBuckets, totalPending - claimDebit);
        }
        // The sidecar returns min(revenueAssets, backing): zero revenue stays zero, so skip the external call.
        if (claimantBuckets.revenueAssets != 0) {
            (claimantBuckets.revenueAssets,,) = REDEMPTION_MATH_SIDECAR.capPendingClaimantBuckets(
                accountingSnapshot.physicalAssets,
                accountingSnapshot.terminalLpPriceDeltaAssets,
                reconcileSnapshot.distributable,
                unassignedAssets,
                claimantBuckets.recapitalizationAssets,
                claimantBuckets.revenueAssets
            );
        }
        freshAssets = Math.min(freshlyQueuedClaimantAssets, _pendingClaimantBucketAssets(claimantBuckets));
        settleableClaimantBuckets = HousePoolPendingPreviewLib.settleableClaimantBuckets(
            claimantBuckets, distributableToClaims, seniorPrincipal + juniorPrincipal, freshAssets
        );
        remainingClaimantBuckets =
            HousePoolPendingPreviewLib.subtractClaimantBuckets(claimantBuckets, settleableClaimantBuckets);
        if (markValid) {
            if (freshAssets != 0) {
                uint256 physicalAssets = Math.min(rawAssets(), accountedAssets);
                uint256 backingAssets =
                    physicalAssets > reconcileSnapshot.distributable ? physicalAssets : reconcileSnapshot.distributable;
                // Settled buckets already fit within distributable, so only fresh intent above total backing is lost.
                uint256 unsupportedFreshAssets = freshAssets > backingAssets ? freshAssets - backingAssets : 0;
                uint256 remainingAssets = _pendingClaimantBucketAssets(remainingClaimantBuckets);
                remainingClaimantBuckets = HousePoolPendingPreviewLib.capClaimantBuckets(
                    remainingClaimantBuckets, remainingAssets - Math.min(unsupportedFreshAssets, remainingAssets)
                );
            }
            // Residual claimant intent can remain deferred only to the extent unpaid claims, deferred positive VPI,
            // or an adverse mark actually defer settlement; any overlap with preserved unassigned reserves must not
            // linger and freeze LP liquidity.
            uint256 remainingAssetsAfterFresh = _pendingClaimantBucketAssets(remainingClaimantBuckets);
            if (remainingAssetsAfterFresh != 0) {
                uint256 deferredCapacityAssets =
                    _pendingClaimantDeferredCapacity(accountingSnapshot, remainingAssetsAfterFresh);
                remainingClaimantBuckets =
                    HousePoolPendingPreviewLib.capClaimantBuckets(remainingClaimantBuckets, deferredCapacityAssets);
            }
        }
    }

    function _getHousePoolInputSnapshot()
        internal
        view
        returns (HousePoolEngineViewTypes.HousePoolInputSnapshot memory snapshot)
    {
        return ENGINE_PROTOCOL_LENS.getHousePoolInputSnapshot(poolConfig.markStalenessLimit);
    }

    /// @dev Deposit and status paths never build a withdrawal snapshot, so they skip the pending-open supplement.
    function _getEntryInputSnapshot()
        internal
        view
        returns (HousePoolEngineViewTypes.HousePoolInputSnapshot memory snapshot)
    {
        return ENGINE_PROTOCOL_LENS.getHousePoolInputSnapshotFor(poolConfig.markStalenessLimit, false);
    }

    function _getHousePoolStatusSnapshot()
        internal
        view
        returns (HousePoolEngineViewTypes.HousePoolStatusSnapshot memory snapshot)
    {
        return ENGINE_PROTOCOL_LENS.getHousePoolStatusSnapshot();
    }

    function _getHousePoolSnapshots()
        internal
        view
        returns (
            HousePoolEngineViewTypes.HousePoolInputSnapshot memory accountingSnapshot,
            HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
        )
    {
        accountingSnapshot = _getHousePoolInputSnapshot();
        statusSnapshot = _getHousePoolStatusSnapshot();
    }

    function _requireWithdrawalsLive(
        HousePoolEngineViewTypes.HousePoolStatusSnapshot memory statusSnapshot
    ) internal pure {
        if (statusSnapshot.degradedMode) {
            revert HousePool__DegradedMode();
        }
    }

    function _getWaterfallState() internal view returns (HousePoolWaterfallAccountingLib.WaterfallState memory state) {
        state.seniorPrincipal = seniorPrincipal;
        state.juniorPrincipal = juniorPrincipal;
        state.seniorHighWaterMark = seniorHighWaterMark;
    }

    function _setWaterfallState(
        HousePoolWaterfallAccountingLib.WaterfallState memory state
    ) internal {
        seniorPrincipal = state.seniorPrincipal;
        juniorPrincipal = state.juniorPrincipal;
        seniorHighWaterMark = state.seniorHighWaterMark;
    }

    }
