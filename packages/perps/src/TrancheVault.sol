// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAsyncTrancheVault} from "@plether/perps/interfaces/IAsyncTrancheVault.sol";
import {IAsyncTrancheVaultClaimableRedeem} from "@plether/perps/interfaces/IAsyncTrancheVaultClaimableRedeem.sol";
import {IHousePool} from "@plether/perps/interfaces/IHousePool.sol";
import {JuniorMaintenanceFeeMathLib} from "@plether/perps/libraries/JuniorMaintenanceFeeMathLib.sol";

interface IHousePoolPauseView {

    function paused() external view returns (bool);

    function ENGINE() external view returns (address);

}

interface ICfdEngineDegradedView {

    function degradedMode() external view returns (bool);

}

interface IHousePoolMaintenanceFeeAdminView {

    function owner() external view returns (address);

    function seniorVault() external view returns (address);

    function juniorVault() external view returns (address);

}

/// @title TrancheVault
/// @notice Fully asynchronous ERC-7540-style entry point for one HousePool tranche.
/// @dev The vault escrows request tokens and claim tokens. HousePool alone moves epochs into claimable state.
///      The underlying is the pool's six-decimal settlement token, including MockUSDG on the new testnet stack.
///      All asset amounts refer to that configured token and use its accounting units.
// Legacy integration interfaces are implemented structurally; the pool settlement fragment is intentionally local to HousePool.
// slither-disable-next-line missing-inheritance
contract TrancheVault is ERC4626, IAsyncTrancheVaultClaimableRedeem {

    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant VIRTUAL_SHARES = 1000;
    uint256 internal constant MAX_SHARE_SUPPLY = type(uint256).max - VIRTUAL_SHARES;
    /// @dev One asset atom (0.000001 USDG) per whole nine-decimal Junior share.
    uint256 internal constant JUNIOR_FLOOR_SHARE_UNITS = 1e9;
    uint256 internal constant MAX_REDEEM_HEAD_SKIPS = 16;

    uint256 public constant DEPOSIT_COOLDOWN = 1 hours;
    uint256 public constant LP_REQUEST_CUTOFF_DURATION = 5 minutes;
    uint256 public constant MAINTENANCE_FEE_CONFIG_DELAY = 72 hours;
    uint256 public constant MAX_MAINTENANCE_FEE_APR_BPS = JuniorMaintenanceFeeMathLib.MAX_APR_BPS;
    uint256 public constant MAX_MAINTENANCE_FEE_CHECKPOINT_HOURS = 8760;

    bytes4 internal constant INTERFACE_ID_ERC165 = 0x01ffc9a7;
    bytes4 internal constant INTERFACE_ID_ERC7575 = 0x2f0a18c5;
    bytes4 internal constant INTERFACE_ID_ERC7575_SHARE = 0xf815c03d;
    bytes4 internal constant INTERFACE_ID_ERC7540_OPERATOR = 0xe3bc4e65;
    bytes4 internal constant INTERFACE_ID_ERC7540_DEPOSIT = 0xce3bbe50;
    bytes4 internal constant INTERFACE_ID_ERC7540_REDEEM = 0x620ee8e4;
    /// @dev Custom async surface before the two-argument redemption-cancellation wrapper was declared.
    bytes4 internal constant INTERFACE_ID_ASYNC_TRANCHE_VAULT_LEGACY = 0x8f61af3a;

    IHousePool public immutable POOL;
    bool public immutable IS_SENIOR;

    /// @dev Kept at its legacy five-field shape so the generated getter remains source-compatible.
    struct DepositEpoch {
        uint256 assets;
        uint256 shares;
        uint256 claimedAssets;
        uint256 claimedShares;
        bool finalized;
    }

    struct EpochQueueState {
        uint256 previousEpoch;
        uint256 nextEpoch;
        bool queued;
        bool rejected;
    }

    struct RedeemEpoch {
        uint256 shares;
        uint256 fundedShares;
        uint256 fundedAssets;
        uint256 claimedShares;
        uint256 claimedAssets;
        uint256 refundableShares;
        uint256 refundedShares;
        uint256 fundingBasisClaimed;
        uint256 refundBasisClaimed;
        bool refundEnabled;
    }

    struct DepositPosition {
        uint256 assets;
        uint256 claimedAssets;
        uint256 claimedShares;
        uint256 previousRequestId;
        uint256 nextRequestId;
        bool queued;
    }

    struct RedeemPosition {
        uint256 shares;
        uint256 claimedShares;
        uint256 claimedAssets;
        uint256 refundedShares;
        uint256 previousRequestId;
        uint256 nextRequestId;
        bool queued;
        bool fundingClaimed;
        bool refundClaimed;
    }

    struct MaintenanceFeeConfig {
        uint256 aprBps;
        address recipient;
    }

    mapping(address => uint256) public lastDepositTime;
    mapping(address controller => mapping(address operator => bool approved)) public isOperator;
    mapping(uint256 => DepositEpoch) public depositEpochs;
    mapping(uint256 => uint256) public override depositEpochActivationTime;
    mapping(uint256 => EpochQueueState) public depositEpochQueueState;
    mapping(uint256 => RedeemEpoch) public redeemEpochs;
    mapping(uint256 => EpochQueueState) public redeemEpochQueueState;
    mapping(address => mapping(uint256 => DepositPosition)) public depositRequests;
    mapping(address => mapping(uint256 => RedeemPosition)) public redeemRequests;

    /// @notice Unconsumed deposit contribution basis, reduced by claims, direct redemption, or cancellation/refund.
    mapping(address => mapping(uint256 => uint256)) public pendingDepositAssets;

    uint256 public depositQueueHead;
    uint256 public depositQueueTail;
    uint256 public redeemQueueHead;
    uint256 public redeemQueueTail;
    mapping(address => uint256) public controllerDepositHead;
    mapping(address => uint256) public controllerDepositTail;
    mapping(address => uint256) public controllerRedeemHead;
    mapping(address => uint256) public controllerRedeemTail;

    uint256 public pendingDepositEscrowAssets;
    uint256 public pendingRedeemEscrowShares;
    uint256 public depositClaimEscrowShares;
    uint256 public withdrawalEscrowAssets;

    address public seedReceiver;
    uint256 public seedShareFloor;

    uint256 public maintenanceFeeAprBps;
    address public maintenanceFeeRecipient;
    uint256 public maintenanceFeeCheckpointBoundary;
    MaintenanceFeeConfig public pendingMaintenanceFeeConfig;
    uint256 public maintenanceFeeConfigActivationTime;

    error TrancheVault__AsyncOnly();
    error TrancheVault__AsyncPreviewUnavailable();
    error TrancheVault__DepositCooldown();
    error TrancheVault__TransferDuringCooldown();
    error TrancheVault__NotPool();
    error TrancheVault__NotControllerOrOperator();
    error TrancheVault__SeedFloorBreached();
    error TrancheVault__InvalidSeedPosition();
    error TrancheVault__TerminallyWiped();
    error TrancheVault__TradingNotActive();
    error TrancheVault__DepositTooSmall();
    error TrancheVault__WithdrawalTooSmall();
    error TrancheVault__DepositsUnavailable();
    error TrancheVault__ExceededMaxRequestDeposit(address controller, uint256 assets, uint256 maxAssets);
    error TrancheVault__ExceededMaxRequestRedeem(address owner, uint256 shares, uint256 maxShares);
    error TrancheVault__DepositEpochNotActive();
    error TrancheVault__DepositEpochAlreadyActive();
    error TrancheVault__SeniorDepositCommitted();
    error TrancheVault__DepositEpochFinalized();
    error TrancheVault__DepositEpochNotFinalized();
    error TrancheVault__DepositEpochEmpty();
    error TrancheVault__NoPendingDeposit();
    error TrancheVault__NoPendingRedeem();
    error TrancheVault__ClaimSharesZero();
    error TrancheVault__ZeroAddress();
    error TrancheVault__InvalidEpochHead();
    error TrancheVault__InvalidEpochFunding();
    error TrancheVault__RedeemCancellationUnavailable();
    error TrancheVault__RedeemRefundUnavailable();
    error TrancheVault__EscrowInvariant();
    error TrancheVault__InvalidFee();
    error TrancheVault__ShareSupplyLimitExceeded();
    error TrancheVault__MaintenanceFeeSeniorUnsupported();
    error TrancheVault__MaintenanceFeeVaultPairNotReady();
    error TrancheVault__NotPoolOwner();
    error TrancheVault__InvalidMaintenanceFeeRate();
    error TrancheVault__InvalidMaintenanceFeeRecipient();
    error TrancheVault__MaintenanceFeeTimelockNotReady();
    error TrancheVault__NoMaintenanceFeeProposal();
    /// @dev Prevents a controller from resetting another existing holder's whole-balance cooldown with a share claim.
    error TrancheVault__ReceiverNotController();

    event DepositRequest(
        address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 assets
    );
    event RedeemRequest(
        address indexed controller, address indexed owner, uint256 indexed requestId, address sender, uint256 shares
    );
    event OperatorSet(address indexed controller, address indexed operator, bool approved);
    event DepositRequested(address indexed caller, address indexed controller, uint256 indexed epochId, uint256 assets);
    event DepositRequestCancelled(address indexed controller, uint256 indexed epochId, uint256 assets);
    event AsyncDepositRequestCancelled(
        address indexed controller, address indexed receiver, uint256 indexed epochId, uint256 assets
    );
    event RedeemRequestCancelled(
        address indexed controller, address indexed receiver, uint256 indexed epochId, uint256 shares
    );
    event DepositEpochFinalized(uint256 indexed epochId, bool indexed isSenior, uint256 assets, uint256 shares);
    event DepositEpochRejected(uint256 indexed epochId, bool indexed isSenior, uint256 assets);
    event RedeemEpochFunded(uint256 indexed epochId, bool indexed isSenior, uint256 shares, uint256 assets);
    event RedeemEpochRefundable(uint256 indexed epochId, bool indexed isSenior, uint256 shares);
    event DepositSharesClaimed(address indexed controller, uint256 indexed epochId, uint256 assets, uint256 shares);
    event AsyncDepositSharesClaimed(
        address indexed controller, address indexed receiver, uint256 indexed epochId, uint256 assets, uint256 shares
    );
    event RedeemAssetsClaimed(
        address indexed controller, address indexed receiver, uint256 indexed epochId, uint256 shares, uint256 assets
    );
    event RedeemSharesRefunded(
        address indexed controller, address indexed receiver, uint256 indexed epochId, uint256 shares
    );
    event MaintenanceFeeConfigInitialized(uint256 aprBps, address indexed recipient, uint256 checkpointBoundary);
    event MaintenanceFeeConfigProposed(uint256 aprBps, address indexed recipient, uint256 activationTime);
    event MaintenanceFeeConfigFinalized(
        uint256 previousAprBps,
        address indexed previousRecipient,
        uint256 newAprBps,
        address indexed newRecipient,
        uint256 checkpointBoundary
    );
    event MaintenanceFeeConfigProposalCancelled(uint256 aprBps, address indexed recipient, uint256 activationTime);
    event MaintenanceFeeCheckpointed(
        uint256 indexed previousBoundary,
        uint256 indexed newBoundary,
        address indexed recipient,
        uint256 aprBps,
        uint256 mintedShares,
        uint256 chargedHours,
        uint256 forgivenHours
    );

    modifier onlyPool() {
        _checkPool();
        _;
    }

    modifier onlyPoolOwner() {
        _checkPoolOwner();
        _;
    }

    function _checkPool() internal view {
        if (msg.sender != address(POOL)) {
            revert TrancheVault__NotPool();
        }
    }

    function _checkPoolOwner() internal view {
        if (msg.sender != IHousePoolMaintenanceFeeAdminView(address(POOL)).owner()) {
            revert TrancheVault__NotPoolOwner();
        }
    }

    constructor(
        IERC20 _settlementToken,
        address _pool,
        bool _isSenior,
        string memory _name,
        string memory _symbol,
        uint256 _initialMaintenanceFeeAprBps,
        address _initialMaintenanceFeeRecipient
    ) ERC4626(_settlementToken) ERC20(_name, _symbol) {
        POOL = IHousePool(_pool);
        IS_SENIOR = _isSenior;
        if (_isSenior) {
            if (_initialMaintenanceFeeAprBps != 0 || _initialMaintenanceFeeRecipient != address(0)) {
                revert TrancheVault__MaintenanceFeeSeniorUnsupported();
            }
        } else {
            _validateMaintenanceFeeConfig(_initialMaintenanceFeeAprBps, _initialMaintenanceFeeRecipient);
        }

        maintenanceFeeAprBps = _initialMaintenanceFeeAprBps;
        maintenanceFeeRecipient = _initialMaintenanceFeeRecipient;
        uint256 checkpointBoundary = _nextMaintenanceFeeBoundary(block.timestamp);
        maintenanceFeeCheckpointBoundary = checkpointBoundary;
        emit MaintenanceFeeConfigInitialized(
            _initialMaintenanceFeeAprBps, _initialMaintenanceFeeRecipient, checkpointBoundary
        );
    }

    function _decimalsOffset() internal pure override returns (uint8) {
        return 3;
    }

    function share() external view returns (address) {
        return address(this);
    }

    /// @notice ERC-7575 share-token lookup. This vault is its own share token.
    function vault(
        address asset_
    ) external view returns (address) {
        return asset_ == asset() ? address(this) : address(0);
    }

    function supportsInterface(
        bytes4 interfaceId
    ) external pure returns (bool) {
        return interfaceId == INTERFACE_ID_ERC165 || interfaceId == INTERFACE_ID_ERC7575
            || interfaceId == INTERFACE_ID_ERC7575_SHARE || interfaceId == INTERFACE_ID_ERC7540_OPERATOR
            || interfaceId == INTERFACE_ID_ERC7540_DEPOSIT || interfaceId == INTERFACE_ID_ERC7540_REDEEM
            || interfaceId == INTERFACE_ID_ASYNC_TRANCHE_VAULT_LEGACY
            || interfaceId == type(IAsyncTrancheVault).interfaceId
            || interfaceId == type(IAsyncTrancheVaultClaimableRedeem).interfaceId;
    }

    function setOperator(
        address operator,
        bool approved
    ) external returns (bool) {
        isOperator[msg.sender][operator] = approved;
        emit OperatorSet(msg.sender, operator, approved);
        return true;
    }

    function _update(
        address from,
        address to,
        uint256 amount
    ) internal override {
        if (!IS_SENIOR && amount != 0 && (from == address(0) || to == address(0)) && maintenanceFeeAprBps != 0) {
            _checkpointMaintenanceFee();
        }
        if (!IS_SENIOR && from == address(0) && amount > MAX_SHARE_SUPPLY - totalSupply()) {
            revert TrancheVault__ShareSupplyLimitExceeded();
        }
        if (from == seedReceiver && from != address(0) && balanceOf(from) - amount < seedShareFloor) {
            revert TrancheVault__SeedFloorBreached();
        }
        if (from != address(0) && to != address(0) && from != address(this)) {
            if (block.timestamp < lastDepositTime[from] + DEPOSIT_COOLDOWN) {
                revert TrancheVault__TransferDuringCooldown();
            }
            if (lastDepositTime[to] < lastDepositTime[from]) {
                lastDepositTime[to] = lastDepositTime[from];
            }
        }
        super._update(from, to, amount);
    }

    // ---------------------------------------------------------------------
    // Junior maintenance fee
    // ---------------------------------------------------------------------

    /// @notice Mintable Junior maintenance-fee shares, reserving the virtual-share offset used in pricing.
    function pendingMaintenanceFeeShares() public view returns (uint256) {
        uint256 rawSupply = totalSupply();
        if (IS_SENIOR || maintenanceFeeAprBps == 0 || rawSupply == 0) {
            return 0;
        }
        (uint256 chargeableHours,) = _elapsedMaintenanceFeeHours();
        if (chargeableHours == 0) {
            return 0;
        }
        return JuniorMaintenanceFeeMathLib.pendingFeeShares(
            rawSupply, maintenanceFeeAprBps, chargeableHours, MAX_SHARE_SUPPLY
        );
    }

    /// @notice Issued supply plus currently accrued, not-yet-minted Junior maintenance-fee shares.
    function accruedTotalSupply() public view returns (uint256 rawAndPendingSupply) {
        rawAndPendingSupply = totalSupply();
        if (!IS_SENIOR) {
            rawAndPendingSupply += pendingMaintenanceFeeShares();
        }
    }

    /// @notice Stages a Junior maintenance-fee configuration behind the fixed governance delay.
    function proposeMaintenanceFeeConfig(
        uint256 aprBps,
        address recipient
    ) external onlyPoolOwner {
        _requireJuniorMaintenanceFeeVault();
        _validateMaintenanceFeeConfig(aprBps, recipient);
        uint256 activationTime = block.timestamp + MAINTENANCE_FEE_CONFIG_DELAY;
        pendingMaintenanceFeeConfig = MaintenanceFeeConfig({aprBps: aprBps, recipient: recipient});
        maintenanceFeeConfigActivationTime = activationTime;
        emit MaintenanceFeeConfigProposed(aprBps, recipient, activationTime);
    }

    /// @notice Checkpoints the old fee and activates a matured Junior maintenance-fee configuration.
    function finalizeMaintenanceFeeConfig() external onlyPoolOwner {
        _requireJuniorMaintenanceFeeVault();
        uint256 activationTime = maintenanceFeeConfigActivationTime;
        if (activationTime == 0) {
            revert TrancheVault__NoMaintenanceFeeProposal();
        }
        if (block.timestamp < activationTime) {
            revert TrancheVault__MaintenanceFeeTimelockNotReady();
        }
        MaintenanceFeeConfig memory nextConfig = pendingMaintenanceFeeConfig;
        _validateMaintenanceFeeConfig(nextConfig.aprBps, nextConfig.recipient);

        uint256 previousAprBps = maintenanceFeeAprBps;
        address previousRecipient = maintenanceFeeRecipient;
        if (previousAprBps != 0) {
            _checkpointMaintenanceFee();
        }

        maintenanceFeeAprBps = nextConfig.aprBps;
        maintenanceFeeRecipient = nextConfig.recipient;
        maintenanceFeeCheckpointBoundary = _nextMaintenanceFeeBoundary(block.timestamp);
        delete pendingMaintenanceFeeConfig;
        maintenanceFeeConfigActivationTime = 0;

        emit MaintenanceFeeConfigFinalized(
            previousAprBps, previousRecipient, nextConfig.aprBps, nextConfig.recipient, maintenanceFeeCheckpointBoundary
        );
    }

    /// @notice Cancels the currently staged Junior maintenance-fee configuration.
    function cancelMaintenanceFeeConfigProposal() external onlyPoolOwner {
        _requireJuniorMaintenanceFeeVault();
        uint256 activationTime = maintenanceFeeConfigActivationTime;
        if (activationTime == 0) {
            revert TrancheVault__NoMaintenanceFeeProposal();
        }
        MaintenanceFeeConfig memory cancelledConfig = pendingMaintenanceFeeConfig;
        delete pendingMaintenanceFeeConfig;
        maintenanceFeeConfigActivationTime = 0;
        emit MaintenanceFeeConfigProposalCancelled(cancelledConfig.aprBps, cancelledConfig.recipient, activationTime);
    }

    function _checkpointMaintenanceFee() internal {
        uint256 rawSupply = totalSupply();
        if (rawSupply == 0) {
            uint256 oldBoundary = maintenanceFeeCheckpointBoundary;
            uint256 nextBoundary = _nextMaintenanceFeeBoundary(block.timestamp);
            if (nextBoundary != oldBoundary) {
                maintenanceFeeCheckpointBoundary = nextBoundary;
                emit MaintenanceFeeCheckpointed(
                    oldBoundary, nextBoundary, maintenanceFeeRecipient, maintenanceFeeAprBps, 0, 0, 0
                );
            }
            return;
        }

        (uint256 chargeableHours, uint256 forgivenHours) = _elapsedMaintenanceFeeHours();
        if (chargeableHours == 0 && forgivenHours == 0) {
            return;
        }
        uint256 previousBoundary = maintenanceFeeCheckpointBoundary;
        uint256 currentBoundary = _completedMaintenanceFeeBoundary(block.timestamp);
        uint256 feeShares = pendingMaintenanceFeeShares();
        // Consume these hours even when the supply cap forgives some or all of their fee shares.
        maintenanceFeeCheckpointBoundary = currentBoundary;
        if (feeShares != 0) {
            super._update(address(0), maintenanceFeeRecipient, feeShares);
        }
        emit MaintenanceFeeCheckpointed(
            previousBoundary,
            currentBoundary,
            maintenanceFeeRecipient,
            maintenanceFeeAprBps,
            feeShares,
            chargeableHours,
            forgivenHours
        );
    }

    function _elapsedMaintenanceFeeHours() private view returns (uint256 chargeableHours, uint256 forgivenHours) {
        uint256 currentBoundary = _completedMaintenanceFeeBoundary(block.timestamp);
        uint256 checkpointBoundary = maintenanceFeeCheckpointBoundary;
        if (currentBoundary <= checkpointBoundary) {
            return (0, 0);
        }
        uint256 elapsedHours = (currentBoundary - checkpointBoundary) / 1 hours;
        chargeableHours = Math.min(elapsedHours, MAX_MAINTENANCE_FEE_CHECKPOINT_HOURS);
        forgivenHours = elapsedHours - chargeableHours;
    }

    function _requireJuniorMaintenanceFeeVault() private view {
        if (IS_SENIOR) {
            revert TrancheVault__MaintenanceFeeSeniorUnsupported();
        }
        IHousePoolMaintenanceFeeAdminView poolAdmin = IHousePoolMaintenanceFeeAdminView(address(POOL));
        if (poolAdmin.seniorVault() == address(0) || poolAdmin.juniorVault() != address(this)) {
            revert TrancheVault__MaintenanceFeeVaultPairNotReady();
        }
    }

    function _validateMaintenanceFeeConfig(
        uint256 aprBps,
        address recipient
    ) private view {
        if (aprBps > MAX_MAINTENANCE_FEE_APR_BPS) {
            revert TrancheVault__InvalidMaintenanceFeeRate();
        }
        if (aprBps != 0 && recipient == address(0)) {
            revert TrancheVault__InvalidMaintenanceFeeRecipient();
        }
        if (recipient == address(0)) {
            return;
        }
        IHousePoolMaintenanceFeeAdminView poolAdmin = IHousePoolMaintenanceFeeAdminView(address(POOL));
        if (
            recipient == address(POOL) || recipient == address(this) || recipient == poolAdmin.seniorVault()
                || recipient == poolAdmin.juniorVault()
        ) {
            revert TrancheVault__InvalidMaintenanceFeeRecipient();
        }
    }

    function _completedMaintenanceFeeBoundary(
        uint256 timestamp
    ) private pure returns (uint256) {
        return timestamp - (timestamp % 1 hours);
    }

    function _nextMaintenanceFeeBoundary(
        uint256 timestamp
    ) private pure returns (uint256) {
        uint256 remainder = timestamp % 1 hours;
        return remainder == 0 ? timestamp : timestamp + (1 hours - remainder);
    }

    function totalAssets() public view override returns (uint256) {
        (uint256 seniorPrincipalAssets, uint256 juniorPrincipalAssets,,) = POOL.getPendingTrancheState();
        return IS_SENIOR ? seniorPrincipalAssets : juniorPrincipalAssets;
    }

    function convertToShares(
        uint256 assets
    ) public view override returns (uint256) {
        return _convertToSharesUsingAssets(assets, _depositPricingAssets(), Math.Rounding.Floor);
    }

    function convertToAssets(
        uint256 shares
    ) public view override returns (uint256) {
        return _convertToAssetsUsingAssets(shares, totalAssets(), Math.Rounding.Floor);
    }

    function currentLpEpoch() public view returns (uint256) {
        return POOL.currentLpEpoch();
    }

    function currentDepositEpoch() public view returns (uint256) {
        return currentLpEpoch();
    }

    function depositEpochStart(
        uint256 epochId
    ) public view returns (uint256) {
        return POOL.lpEpochStart(epochId);
    }

    function getRequestEpochWindow() external view returns (uint256 nextRequestEpoch, uint256 nextRequestCutoffTime) {
        return _requestEpochWindow();
    }

    function _requestEpochWindow() private view returns (uint256 nextRequestEpoch, uint256 nextRequestCutoffTime) {
        uint256 currentEpoch = currentLpEpoch();
        uint256 imminentEpoch = currentEpoch + 1;
        uint256 imminentCutoff = POOL.lpEpochStart(imminentEpoch) - LP_REQUEST_CUTOFF_DURATION;

        if (block.timestamp < imminentCutoff) {
            return (imminentEpoch, imminentCutoff);
        }

        nextRequestEpoch = imminentEpoch + 1;
        nextRequestCutoffTime = POOL.lpEpochStart(nextRequestEpoch) - LP_REQUEST_CUTOFF_DURATION;
    }

    // ---------------------------------------------------------------------
    // Requests and status views
    // ---------------------------------------------------------------------

    function requestDeposit(
        uint256 assets,
        address receiver
    ) external returns (uint256 requestId) {
        return _requestDeposit(assets, receiver, msg.sender);
    }

    function requestDeposit(
        uint256 assets,
        address controller,
        address owner
    ) public returns (uint256 requestId) {
        return _requestDeposit(assets, controller, owner);
    }

    function _requestDeposit(
        uint256 assets,
        address controller,
        address owner
    ) internal returns (uint256 requestId) {
        _requireRequestDepositPreflight(assets, controller, owner);
        if (IS_SENIOR) {
            POOL.reserveSeniorDeposit(assets);
        }
        IERC20(asset()).safeTransferFrom(owner, address(this), assets);

        (requestId,) = _requestEpochWindow();
        DepositEpoch storage epoch = depositEpochs[requestId];
        if (!depositEpochQueueState[requestId].queued) {
            _appendDepositEpoch(requestId);
        }
        DepositPosition storage position = depositRequests[controller][requestId];
        if (!position.queued) {
            _appendControllerDeposit(controller, requestId);
        }
        epoch.assets += assets;
        position.assets += assets;
        pendingDepositAssets[controller][requestId] += assets;
        pendingDepositEscrowAssets += assets;

        emit DepositRequest(controller, owner, requestId, msg.sender, assets);
        emit DepositRequested(msg.sender, controller, requestId, assets);
    }

    function requestRedeem(
        uint256 shares,
        address controller,
        address owner
    ) external returns (uint256 requestId) {
        if (controller == address(0) || owner == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        if (controller != owner) {
            _requireControllerAuth(controller);
        }
        if (shares == 0) {
            revert TrancheVault__WithdrawalTooSmall();
        }
        if (block.timestamp < lastDepositTime[owner] + DEPOSIT_COOLDOWN) {
            revert TrancheVault__DepositCooldown();
        }
        uint256 maxShares = maxRequestRedeem(owner);
        if (shares > maxShares) {
            revert TrancheVault__ExceededMaxRequestRedeem(owner, shares, maxShares);
        }
        _requireMinimumRedeemSize(shares, maxShares);
        if (msg.sender != owner && !isOperator[owner][msg.sender]) {
            _spendAllowance(owner, msg.sender, shares);
        }
        _transfer(owner, address(this), shares);

        requestId = _enqueueRedeemRequest(shares, controller);
        emit RedeemRequest(controller, owner, requestId, msg.sender, shares);
    }

    function maxRequestRedeemFromClaimableDeposit(
        uint256 depositRequestId,
        address controller
    ) external view override returns (uint256 maxShares) {
        if (seedReceiver == address(0)) {
            return 0;
        }
        uint256 activationTime = depositEpochActivationTime[depositRequestId];
        unchecked {
            if (block.timestamp < activationTime + DEPOSIT_COOLDOWN) {
                return 0;
            }
        }
        return claimableDepositShares(depositRequestId, controller);
    }

    function requestRedeemFromClaimableDeposit(
        uint256 depositRequestId,
        uint256 shares,
        address controller
    ) external override returns (uint256 redeemRequestId) {
        if (controller == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        _requireControllerAuth(controller);
        if (shares == 0) {
            revert TrancheVault__WithdrawalTooSmall();
        }

        uint256 activationTime = depositEpochActivationTime[depositRequestId];
        if (activationTime == 0) {
            revert TrancheVault__DepositEpochNotFinalized();
        }
        unchecked {
            if (block.timestamp < activationTime + DEPOSIT_COOLDOWN) {
                revert TrancheVault__DepositCooldown();
            }
        }

        DepositEpoch storage depositEpoch = depositEpochs[depositRequestId];
        uint256 maxShares = claimableDepositShares(depositRequestId, controller);
        if (shares > maxShares) {
            revert TrancheVault__ExceededMaxRequestRedeem(controller, shares, maxShares);
        }
        _requireMinimumRedeemSize(shares, maxShares);

        DepositPosition storage depositPosition = depositRequests[controller][depositRequestId];
        uint256 assets = _depositAssetsForShares(depositEpoch, depositPosition, shares, maxShares, controller);
        _consumeDepositEntitlement(depositRequestId, assets, shares, controller);
        redeemRequestId = _enqueueRedeemRequest(shares, controller);

        emit ClaimableDepositRedeemRequest(controller, depositRequestId, redeemRequestId, msg.sender, assets, shares);
    }

    function _enqueueRedeemRequest(
        uint256 shares,
        address controller
    ) internal returns (uint256 requestId) {
        // Both request paths need a permanent receiver for any eventual refund-share dust.
        if (seedReceiver == address(0)) {
            revert TrancheVault__InvalidSeedPosition();
        }
        (requestId,) = _requestEpochWindow();
        RedeemEpoch storage epoch = redeemEpochs[requestId];
        if (!redeemEpochQueueState[requestId].queued) {
            _appendRedeemEpoch(requestId);
        }
        RedeemPosition storage position = redeemRequests[controller][requestId];
        if (!position.queued) {
            _appendControllerRedeem(controller, requestId);
        }
        epoch.shares += shares;
        position.shares += shares;
        pendingRedeemEscrowShares += shares;
    }

    function pendingDepositRequest(
        uint256 requestId,
        address controller
    ) public view returns (uint256) {
        if (depositEpochs[requestId].finalized || depositEpochQueueState[requestId].rejected) {
            return 0;
        }
        return depositRequests[controller][requestId].assets;
    }

    function refundableDepositRequest(
        uint256 requestId,
        address controller
    ) public view returns (uint256) {
        if (!depositEpochQueueState[requestId].rejected) {
            return 0;
        }
        DepositPosition storage position = depositRequests[controller][requestId];
        return position.assets - position.claimedAssets;
    }

    function claimableDepositRequest(
        uint256 requestId,
        address controller
    ) public view returns (uint256) {
        if (!depositEpochs[requestId].finalized) {
            return 0;
        }
        DepositPosition storage position = depositRequests[controller][requestId];
        return position.assets > position.claimedAssets ? position.assets - position.claimedAssets : 0;
    }

    function claimableDepositShares(
        uint256 requestId,
        address controller
    ) public view returns (uint256) {
        DepositEpoch storage epoch = depositEpochs[requestId];
        if (!epoch.finalized || epoch.assets == 0) {
            return 0;
        }
        DepositPosition storage position = depositRequests[controller][requestId];
        uint256 entitled = Math.mulDiv(position.assets, epoch.shares, epoch.assets, Math.Rounding.Floor);
        return entitled > position.claimedShares ? entitled - position.claimedShares : 0;
    }

    function pendingRedeemRequest(
        uint256 requestId,
        address controller
    ) public view returns (uint256) {
        RedeemEpoch storage epoch = redeemEpochs[requestId];
        if (epoch.refundEnabled) {
            return 0;
        }
        RedeemPosition storage position = redeemRequests[controller][requestId];
        if (position.shares == 0 || epoch.shares == 0) {
            return 0;
        }
        uint256 entitled = Math.mulDiv(position.shares, epoch.fundedShares, epoch.shares, Math.Rounding.Floor);
        return position.shares > entitled ? position.shares - entitled : 0;
    }

    function claimableRedeemRequest(
        uint256 requestId,
        address controller
    ) public view returns (uint256) {
        (uint256 shares,) = _claimableRedeemAmounts(requestId, controller);
        return shares;
    }

    function claimableRedeemAssets(
        uint256 requestId,
        address controller
    ) public view returns (uint256) {
        (, uint256 assets) = _claimableRedeemAmounts(requestId, controller);
        return assets;
    }

    function _claimableRedeemAmounts(
        uint256 requestId,
        address controller
    ) internal view returns (uint256 shares, uint256 assets) {
        RedeemPosition storage position = redeemRequests[controller][requestId];
        (uint256 entitledShares, uint256 entitledAssets) = _fundedRedeemEntitlement(redeemEpochs[requestId], position);
        shares = Math.saturatingSub(entitledShares, position.claimedShares);
        assets = Math.saturatingSub(entitledAssets, position.claimedAssets);
    }

    function _fundedRedeemEntitlement(
        RedeemEpoch storage epoch,
        RedeemPosition storage position
    ) internal view returns (uint256 shares, uint256 assets) {
        if (epoch.shares == 0) {
            return (0, 0);
        }
        shares = Math.mulDiv(position.shares, epoch.fundedShares, epoch.shares, Math.Rounding.Floor);
        if (shares != 0) {
            assets = Math.mulDiv(position.shares, epoch.fundedAssets, epoch.shares, Math.Rounding.Floor);
        }
    }

    function refundableRedeemRequest(
        uint256 requestId,
        address controller
    ) public view returns (uint256 shares) {
        RedeemEpoch storage epoch = redeemEpochs[requestId];
        RedeemPosition storage position = redeemRequests[controller][requestId];
        if (!epoch.refundEnabled || position.refundClaimed || position.shares == 0) {
            return 0;
        }
        shares = Math.mulDiv(position.shares, epoch.refundableShares, epoch.shares, Math.Rounding.Floor);
        return shares > position.refundedShares ? shares - position.refundedShares : 0;
    }

    function redeemRefundPending(
        uint256 requestId,
        address controller
    ) public view returns (bool) {
        RedeemPosition storage position = redeemRequests[controller][requestId];
        return redeemEpochs[requestId].refundEnabled && position.shares != 0 && !position.refundClaimed;
    }

    // ---------------------------------------------------------------------
    // Cancellation and zero-value refunds
    // ---------------------------------------------------------------------

    function cancelPendingDeposit(
        uint256 requestId
    ) external returns (uint256 assets) {
        return cancelPendingDeposit(requestId, msg.sender, msg.sender);
    }

    function cancelPendingDeposit(
        uint256 requestId,
        address receiver,
        address controller
    ) public returns (uint256 assets) {
        _requireControllerAuth(controller);
        if (receiver == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        DepositEpoch storage epoch = depositEpochs[requestId];
        EpochQueueState storage queueState = depositEpochQueueState[requestId];
        if (epoch.finalized) {
            revert TrancheVault__DepositEpochFinalized();
        }
        DepositPosition storage position = depositRequests[controller][requestId];
        assets = position.assets;
        if (assets == 0) {
            revert TrancheVault__NoPendingDeposit();
        }
        if (
            (IS_SENIOR || currentLpEpoch() >= requestId) && !queueState.rejected
                && !IHousePoolPauseView(address(POOL)).paused()
                && !ICfdEngineDegradedView(IHousePoolPauseView(address(POOL)).ENGINE()).degradedMode()
                && (!IS_SENIOR || !POOL.lpEpochSettlementPaused()) && !_projectedTerminalWipe()
                && !POOL.isSeniorImpairedAfterPendingDepositReconcile()
        ) {
            if (IS_SENIOR) {
                revert TrancheVault__SeniorDepositCommitted();
            }
            revert TrancheVault__DepositEpochAlreadyActive();
        }
        _removeControllerDeposit(controller, requestId);
        position.assets = 0;
        pendingDepositAssets[controller][requestId] = 0;
        epoch.assets -= assets;
        pendingDepositEscrowAssets -= assets;
        if (epoch.assets == 0 && queueState.queued) {
            _removeDepositEpoch(requestId);
        }
        if (IS_SENIOR && !queueState.rejected) {
            POOL.releaseSeniorDepositReservation(assets);
        }
        IERC20(asset()).safeTransfer(receiver, assets);
        emit DepositRequestCancelled(controller, requestId, assets);
        emit AsyncDepositRequestCancelled(controller, receiver, requestId, assets);
    }

    function cancelRedeemRequest(
        uint256 requestId,
        address receiver
    ) external returns (uint256 shares) {
        return cancelRedeemRequest(requestId, receiver, msg.sender);
    }

    function cancelRedeemRequest(
        uint256 requestId,
        address receiver,
        address controller
    ) public returns (uint256 shares) {
        _requireControllerAuth(controller);
        if (receiver == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        RedeemEpoch storage epoch = redeemEpochs[requestId];
        if (currentLpEpoch() >= requestId || epoch.fundedShares != 0 || epoch.fundedAssets != 0 || epoch.refundEnabled)
        {
            revert TrancheVault__RedeemCancellationUnavailable();
        }
        RedeemPosition storage position = redeemRequests[controller][requestId];
        shares = position.shares;
        if (shares == 0) {
            revert TrancheVault__NoPendingRedeem();
        }
        _requireShareReceiver(controller, receiver);
        _removeControllerRedeem(controller, requestId);
        position.shares = 0;
        epoch.shares -= shares;
        pendingRedeemEscrowShares -= shares;
        if (epoch.shares == 0) {
            _removeRedeemEpoch(requestId);
        }
        lastDepositTime[receiver] = block.timestamp;
        _transfer(address(this), receiver, shares);
        emit RedeemRequestCancelled(controller, receiver, requestId, shares);
    }

    function claimRedeemRefund(
        uint256 requestId,
        address receiver,
        address controller
    ) external returns (uint256 shares) {
        _requireControllerAuth(controller);
        if (receiver == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        RedeemEpoch storage epoch = redeemEpochs[requestId];
        RedeemPosition storage position = redeemRequests[controller][requestId];
        if (!epoch.refundEnabled || position.refundClaimed || position.shares == 0) {
            revert TrancheVault__RedeemRefundUnavailable();
        }
        shares = refundableRedeemRequest(requestId, controller);
        _requireShareReceiver(controller, receiver);
        position.refundClaimed = true;
        epoch.refundBasisClaimed += position.shares;
        if (shares != 0) {
            position.refundedShares += shares;
            epoch.refundedShares += shares;
            pendingRedeemEscrowShares -= shares;
        }
        _maybeProcessRedeemFunding(controller, requestId);
        _sweepRedeemRefundDust(epoch);
        _maybeCloseRedeemPosition(controller, requestId);
        if (shares != 0) {
            lastDepositTime[receiver] = block.timestamp;
            _transfer(address(this), receiver, shares);
        }
        emit RedeemSharesRefunded(controller, receiver, requestId, shares);
    }

    // ---------------------------------------------------------------------
    // Claim functions
    // ---------------------------------------------------------------------

    function deposit(
        uint256 assets,
        address receiver
    ) public override returns (uint256 shares) {
        return _claimDeposit(controllerDepositHead[msg.sender], assets, receiver, msg.sender);
    }

    function deposit(
        uint256 assets,
        address receiver,
        address controller
    ) external returns (uint256 shares) {
        return _claimDeposit(controllerDepositHead[controller], assets, receiver, controller);
    }

    function claimDeposit(
        uint256 requestId,
        uint256 assets,
        address receiver,
        address controller
    ) public returns (uint256 shares) {
        return _claimDeposit(requestId, assets, receiver, controller);
    }

    function claimDepositShares(
        uint256 requestId
    ) external returns (uint256 shares) {
        return _claimDeposit(requestId, claimableDepositRequest(requestId, msg.sender), msg.sender, msg.sender);
    }

    function mint(
        uint256 shares,
        address receiver
    ) public override returns (uint256 assets) {
        return _claimMint(controllerDepositHead[msg.sender], shares, receiver, msg.sender);
    }

    function mint(
        uint256 shares,
        address receiver,
        address controller
    ) external returns (uint256 assets) {
        return _claimMint(controllerDepositHead[controller], shares, receiver, controller);
    }

    function withdraw(
        uint256 assets,
        address receiver,
        address controller
    ) public override returns (uint256 shares) {
        (uint256 requestId,,) = _redeemClaimHead(controller);
        return _claimWithdraw(requestId, assets, receiver, controller);
    }

    function redeem(
        uint256 shares,
        address receiver,
        address controller
    ) public override returns (uint256 assets) {
        (uint256 requestId,,) = _redeemClaimHead(controller);
        return _claimRedeem(requestId, shares, receiver, controller);
    }

    function claimRedeem(
        uint256 requestId,
        uint256 shares,
        address receiver,
        address controller
    ) public returns (uint256 assets) {
        return _claimRedeem(requestId, shares, receiver, controller);
    }

    function _claimDeposit(
        uint256 requestId,
        uint256 assets,
        address receiver,
        address controller
    ) internal returns (uint256 shares) {
        _requireControllerAuth(controller);
        if (receiver == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        DepositEpoch storage epoch = depositEpochs[requestId];
        if (!epoch.finalized) {
            revert TrancheVault__DepositEpochNotFinalized();
        }
        DepositPosition storage position = depositRequests[controller][requestId];
        uint256 remainingAssets = position.assets - position.claimedAssets;
        uint256 remainingShares = claimableDepositShares(requestId, controller);
        if (assets == 0 || assets > remainingAssets) {
            revert ERC4626ExceededMaxDeposit(controller, assets, remainingAssets);
        }
        if (assets == remainingAssets) {
            shares = remainingShares;
        } else {
            shares = Math.mulDiv(assets, epoch.shares, epoch.assets, Math.Rounding.Floor);
            if (shares > remainingShares) {
                shares = remainingShares;
            }
        }
        if (shares == 0 && assets != remainingAssets) {
            revert TrancheVault__ClaimSharesZero();
        }
        _requireShareReceiver(controller, receiver);
        _consumeDepositClaim(requestId, assets, shares, receiver, controller);
    }

    function _claimMint(
        uint256 requestId,
        uint256 shares,
        address receiver,
        address controller
    ) internal returns (uint256 assets) {
        _requireControllerAuth(controller);
        if (receiver == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        DepositEpoch storage epoch = depositEpochs[requestId];
        if (!epoch.finalized) {
            revert TrancheVault__DepositEpochNotFinalized();
        }
        DepositPosition storage position = depositRequests[controller][requestId];
        uint256 remainingShares = claimableDepositShares(requestId, controller);
        if (shares == 0 || shares > remainingShares) {
            revert ERC4626ExceededMaxMint(controller, shares, remainingShares);
        }
        assets = _depositAssetsForShares(epoch, position, shares, remainingShares, controller);
        _requireShareReceiver(controller, receiver);
        _consumeDepositClaim(requestId, assets, shares, receiver, controller);
    }

    function _depositAssetsForShares(
        DepositEpoch storage epoch,
        DepositPosition storage position,
        uint256 shares,
        uint256 remainingShares,
        address controller
    ) internal view returns (uint256 assets) {
        uint256 remainingAssets = position.assets - position.claimedAssets;
        if (shares == remainingShares) {
            return remainingAssets;
        }
        assets = Math.mulDiv(shares, epoch.assets, epoch.shares, Math.Rounding.Ceil);
        if (assets >= remainingAssets) {
            revert ERC4626ExceededMaxMint(controller, shares, remainingShares);
        }
    }

    function _consumeDepositClaim(
        uint256 requestId,
        uint256 assets,
        uint256 shares,
        address receiver,
        address controller
    ) internal {
        _consumeDepositEntitlement(requestId, assets, shares, controller);
        if (shares != 0) {
            uint256 activationTime = depositEpochActivationTime[requestId];
            if (lastDepositTime[receiver] < activationTime) {
                lastDepositTime[receiver] = activationTime;
            }
            _transfer(address(this), receiver, shares);
        }
        // ERC-7540 reinterprets the first ERC-4626 Deposit field as the request controller, including operator claims.
        emit Deposit(controller, receiver, assets, shares);
        emit DepositSharesClaimed(controller, requestId, assets, shares);
        emit AsyncDepositSharesClaimed(controller, receiver, requestId, assets, shares);
    }

    function _consumeDepositEntitlement(
        uint256 requestId,
        uint256 assets,
        uint256 shares,
        address controller
    ) internal {
        DepositEpoch storage epoch = depositEpochs[requestId];
        DepositPosition storage position = depositRequests[controller][requestId];
        position.claimedAssets += assets;
        position.claimedShares += shares;
        epoch.claimedAssets += assets;
        epoch.claimedShares += shares;
        depositClaimEscrowShares -= shares;
        pendingDepositAssets[controller][requestId] = position.assets - position.claimedAssets;
        uint256 positionEntitlement = Math.mulDiv(position.assets, epoch.shares, epoch.assets, Math.Rounding.Floor);
        if (position.claimedAssets == position.assets && position.claimedShares == positionEntitlement) {
            _removeControllerDeposit(controller, requestId);
        }
        if (epoch.claimedAssets == epoch.assets) {
            uint256 shareDust = epoch.shares - epoch.claimedShares;
            if (shareDust != 0) {
                epoch.claimedShares += shareDust;
                depositClaimEscrowShares -= shareDust;
                _burn(address(this), shareDust);
            }
        }
    }

    function _claimRedeem(
        uint256 requestId,
        uint256 shares,
        address receiver,
        address controller
    ) internal returns (uint256 assets) {
        _requireControllerAuth(controller);
        if (receiver == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        (uint256 remainingShares, uint256 remainingAssets) = _claimableRedeemAmounts(requestId, controller);
        if (shares == 0 || shares > remainingShares) {
            revert ERC4626ExceededMaxRedeem(controller, shares, remainingShares);
        }
        assets = shares == remainingShares
            ? remainingAssets
            : Math.mulDiv(shares, remainingAssets, remainingShares, Math.Rounding.Floor);
        _consumeRedeemClaim(requestId, shares, assets, receiver, controller);
    }

    function _claimWithdraw(
        uint256 requestId,
        uint256 assets,
        address receiver,
        address controller
    ) internal returns (uint256 shares) {
        _requireControllerAuth(controller);
        if (receiver == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        (uint256 remainingShares, uint256 remainingAssets) = _claimableRedeemAmounts(requestId, controller);
        if (assets == 0 || assets > remainingAssets) {
            revert ERC4626ExceededMaxWithdraw(controller, assets, remainingAssets);
        }
        if (assets == remainingAssets) {
            shares = remainingShares;
        } else {
            shares = Math.mulDiv(assets, remainingShares, remainingAssets, Math.Rounding.Ceil);
            if (shares >= remainingShares) {
                revert ERC4626ExceededMaxWithdraw(controller, assets, remainingAssets);
            }
        }
        _consumeRedeemClaim(requestId, shares, assets, receiver, controller);
    }

    function _consumeRedeemClaim(
        uint256 requestId,
        uint256 shares,
        uint256 assets,
        address receiver,
        address controller
    ) internal {
        RedeemEpoch storage epoch = redeemEpochs[requestId];
        RedeemPosition storage position = redeemRequests[controller][requestId];
        position.claimedShares += shares;
        position.claimedAssets += assets;
        epoch.claimedShares += shares;
        epoch.claimedAssets += assets;
        withdrawalEscrowAssets -= assets;
        _maybeProcessRedeemFunding(controller, requestId);
        _maybeCloseRedeemPosition(controller, requestId);
        IERC20(asset()).safeTransfer(receiver, assets);
        emit Withdraw(msg.sender, receiver, controller, assets, shares);
        emit RedeemAssetsClaimed(controller, receiver, requestId, shares, assets);
    }

    function _maybeCloseRedeemPosition(
        address controller,
        uint256 requestId
    ) internal {
        RedeemEpoch storage epoch = redeemEpochs[requestId];
        RedeemPosition storage position = redeemRequests[controller][requestId];
        bool terminal = epoch.refundEnabled || epoch.fundedShares == epoch.shares;
        bool refundProcessed = !epoch.refundEnabled || position.refundClaimed;
        if (position.queued && terminal && position.fundingClaimed && refundProcessed) {
            _removeControllerRedeem(controller, requestId);
        }
    }

    function _maybeProcessRedeemFunding(
        address controller,
        uint256 requestId
    ) internal {
        RedeemEpoch storage epoch = redeemEpochs[requestId];
        RedeemPosition storage position = redeemRequests[controller][requestId];
        if (position.fundingClaimed || (!epoch.refundEnabled && epoch.fundedShares != epoch.shares)) {
            return;
        }

        (uint256 entitledShares, uint256 entitledAssets) = _fundedRedeemEntitlement(epoch, position);
        if (position.claimedShares != entitledShares || position.claimedAssets != entitledAssets) {
            return;
        }

        position.fundingClaimed = true;
        epoch.fundingBasisClaimed += position.shares;
        if (epoch.fundingBasisClaimed == epoch.shares) {
            uint256 shareDust = epoch.fundedShares - epoch.claimedShares;
            if (shareDust != 0) {
                epoch.claimedShares += shareDust;
            }
            uint256 assetDust = epoch.fundedAssets - epoch.claimedAssets;
            if (assetDust != 0) {
                epoch.claimedAssets += assetDust;
                withdrawalEscrowAssets -= assetDust;
                IERC20(asset()).safeTransfer(address(POOL), assetDust);
            }
        }
    }

    function _sweepRedeemRefundDust(
        RedeemEpoch storage epoch
    ) internal {
        if (epoch.refundBasisClaimed != epoch.shares) {
            return;
        }
        uint256 shareDust = epoch.refundableShares - epoch.refundedShares;
        if (shareDust == 0) {
            return;
        }
        if (seedReceiver == address(0)) {
            revert TrancheVault__InvalidSeedPosition();
        }
        epoch.refundedShares += shareDust;
        pendingRedeemEscrowShares -= shareDust;
        _transfer(address(this), seedReceiver, shareDust);
    }

    // ---------------------------------------------------------------------
    // ERC-4626 claim limits and explicit estimates
    // ---------------------------------------------------------------------

    function maxDeposit(
        address controller
    ) public view override returns (uint256) {
        uint256 requestId = controllerDepositHead[controller];
        return requestId == 0 ? 0 : claimableDepositRequest(requestId, controller);
    }

    function maxMint(
        address controller
    ) public view override returns (uint256) {
        uint256 requestId = controllerDepositHead[controller];
        return requestId == 0 ? 0 : claimableDepositShares(requestId, controller);
    }

    function maxWithdraw(
        address controller
    ) public view override returns (uint256) {
        (,, uint256 assets) = _redeemClaimHead(controller);
        return assets;
    }

    function maxRedeem(
        address controller
    ) public view override returns (uint256) {
        (, uint256 shares,) = _redeemClaimHead(controller);
        return shares;
    }

    /// @dev Skip only terminal entries whose funded claim is exhausted. Refunds remain claimable by request ID.
    function _redeemClaimHead(
        address controller
    ) internal view returns (uint256 requestId, uint256 shares, uint256 assets) {
        requestId = controllerRedeemHead[controller];
        uint256 skipped;
        while (requestId != 0) {
            (shares, assets) = _claimableRedeemAmounts(requestId, controller);
            if (shares != 0 || assets != 0 || skipped == MAX_REDEEM_HEAD_SKIPS) {
                break;
            }
            RedeemEpoch storage epoch = redeemEpochs[requestId];
            if (!epoch.refundEnabled && epoch.fundedShares != epoch.shares) {
                break;
            }
            requestId = redeemRequests[controller][requestId].nextRequestId;
            unchecked {
                // The loop checks the skip limit before incrementing.
                ++skipped;
            }
        }
    }

    function maxRequestDeposit(
        address controller
    ) public view returns (uint256) {
        if (controller == address(0)) {
            return 0;
        }
        // Same principal as totalAssets(): read once for both the wipe check and the Junior entry floor.
        uint256 pricingAssets = _depositPricingAssets();
        if ((totalSupply() > 0 && pricingAssets == 0) || !POOL.canAcceptTrancheDeposits(IS_SENIOR)) {
            return 0;
        }
        if (IS_SENIOR) {
            return _seniorDepositCapacity();
        }
        return _juniorEntryAvailable(pricingAssets, accruedTotalSupply()) ? type(uint256).max : 0;
    }

    function maxRequestRedeem(
        address owner
    ) public view returns (uint256) {
        if (seedReceiver == address(0) || block.timestamp < lastDepositTime[owner] + DEPOSIT_COOLDOWN) {
            return 0;
        }
        return _unlockedOwnerShares(owner);
    }

    function previewDeposit(
        uint256
    ) public pure override returns (uint256) {
        revert TrancheVault__AsyncPreviewUnavailable();
    }

    function previewMint(
        uint256
    ) public pure override returns (uint256) {
        revert TrancheVault__AsyncPreviewUnavailable();
    }

    function previewWithdraw(
        uint256
    ) public pure override returns (uint256) {
        revert TrancheVault__AsyncPreviewUnavailable();
    }

    function previewRedeem(
        uint256
    ) public pure override returns (uint256) {
        revert TrancheVault__AsyncPreviewUnavailable();
    }

    function estimateDepositShares(
        uint256 assets
    ) public view returns (uint256) {
        uint256 pricingAssets = _depositPricingAssets();
        uint256 pricingSupply = accruedTotalSupply();
        if (pricingAssets == 0 && pricingSupply != 0) {
            return 0;
        }
        return quoteDepositFromState(assets, pricingAssets, pricingSupply, 0);
    }

    function estimateMintAssets(
        uint256 shares
    ) external view returns (uint256) {
        return _previewMintAssets(shares);
    }

    function estimateWithdrawShares(
        uint256 assets
    ) external view returns (uint256) {
        uint256 grossAssets = _grossUpForFee(assets, _frozenLpFeeBps());
        return _convertToSharesUsingAssets(grossAssets, totalAssets(), Math.Rounding.Ceil);
    }

    function estimateRedeemAssets(
        uint256 shares
    ) public view returns (uint256) {
        uint256 grossAssets = _convertToAssetsUsingAssets(shares, totalAssets(), Math.Rounding.Floor);
        return _applyFee(grossAssets, _frozenLpFeeBps());
    }

    function quoteBootstrapDeposit(
        uint256 assets
    ) external view returns (uint256) {
        // Explicit owner bootstrap may restore backing below the ordinary-entry floor.
        return _quoteDepositShares(assets, _depositPricingAssets(), accruedTotalSupply(), 0);
    }

    /// @notice Quotes a cumulative deposit, returning zero when its price or share supply is unsafe.
    function quoteDepositFromState(
        uint256 assets,
        uint256 pricingAssets,
        uint256 pricingSupply,
        uint256 feeBps
    ) public view returns (uint256 shares) {
        if (feeBps > BPS) {
            revert TrancheVault__InvalidFee();
        }
        if (!IS_SENIOR && !_juniorEntryAvailable(pricingAssets, pricingSupply)) {
            return 0;
        }
        return _quoteDepositShares(assets, pricingAssets, pricingSupply, feeBps);
    }

    function _juniorEntryAvailable(
        uint256 pricingAssets,
        uint256 pricingSupply
    ) private pure returns (bool) {
        unchecked {
            // (pricingAssets + 1) * 1e9 >= pricingSupply + 1000, without a product or assets + 1.
            // Short-circuiting the supply bound makes the virtual offset safe.
            return pricingSupply < MAX_SHARE_SUPPLY
                && pricingAssets >= (pricingSupply + VIRTUAL_SHARES - 1) / JUNIOR_FLOOR_SHARE_UNITS;
        }
    }

    /// @dev Fee is validated by the public quote, or fixed to zero by owner bootstrap.
    function _quoteDepositShares(
        uint256 assets,
        uint256 pricingAssets,
        uint256 pricingSupply,
        uint256 feeBps
    ) private pure returns (uint256 shares) {
        if (pricingSupply > MAX_SHARE_SUPPLY) {
            return 0;
        }
        unchecked {
            // The supply bound makes the virtual offset, headroom subtraction and headroom + 1 safe.
            uint256 netAssets = feeBps == 0 ? assets : Math.mulDiv(assets, BPS - feeBps, BPS, Math.Rounding.Floor);
            uint256 retainedAssets = assets - netAssets; // netAssets <= assets for a validated fee.
            if (pricingAssets >= type(uint256).max - retainedAssets) {
                return 0;
            }
            uint256 denominator = pricingAssets + retainedAssets + 1; // Fits by the retained-assets guard.
            uint256 adjustedSupply = pricingSupply + VIRTUAL_SHARES;
            uint256 headroom = MAX_SHARE_SUPPLY - pricingSupply;
            // If shares can exceed net assets, bound the input before mulDiv's quotient could overflow.
            // denominator < adjustedSupply proves this inverse quote fits in headroom + 1.
            if (
                adjustedSupply > denominator
                    && netAssets >= Math.mulDiv(headroom + 1, denominator, adjustedSupply, Math.Rounding.Ceil)
            ) {
                return 0;
            }
            shares = Math.mulDiv(netAssets, adjustedSupply, denominator, Math.Rounding.Floor);
            if (shares > headroom) {
                return 0;
            }
        }
    }

    // ---------------------------------------------------------------------
    // HousePool settlement hooks
    // ---------------------------------------------------------------------

    function getMaturedDepositHead(
        uint256 cutoffEpoch
    ) external view returns (uint256 epochId, uint256 assets) {
        epochId = depositQueueHead;
        if (epochId == 0 || epochId > cutoffEpoch) {
            return (0, 0);
        }
        EpochQueueState storage queueState = depositEpochQueueState[epochId];
        DepositEpoch storage epoch = depositEpochs[epochId];
        if (!queueState.queued || epoch.assets == 0 || epoch.finalized || queueState.rejected) {
            return (0, 0);
        }
        assets = epoch.assets;
    }

    function getMaturedRedeemHead(
        uint256 cutoffEpoch
    ) external view returns (uint256 epochId, uint256 remainingShares) {
        epochId = redeemQueueHead;
        if (epochId == 0 || epochId > cutoffEpoch) {
            return (0, 0);
        }
        RedeemEpoch storage epoch = redeemEpochs[epochId];
        if (!redeemEpochQueueState[epochId].queued || epoch.refundEnabled || epoch.shares <= epoch.fundedShares) {
            return (0, 0);
        }
        remainingShares = epoch.shares - epoch.fundedShares;
    }

    function finalizeDepositEpochFromPool(
        uint256 epochId,
        uint256 shares
    ) external onlyPool returns (uint256 assets) {
        if (epochId != depositQueueHead) {
            revert TrancheVault__InvalidEpochHead();
        }
        DepositEpoch storage epoch = depositEpochs[epochId];
        EpochQueueState storage queueState = depositEpochQueueState[epochId];
        if (currentLpEpoch() < epochId) {
            revert TrancheVault__DepositEpochNotActive();
        }
        if (!queueState.queued || epoch.finalized || queueState.rejected || epoch.assets == 0) {
            revert TrancheVault__DepositEpochEmpty();
        }
        assets = epoch.assets;
        _removeDepositEpoch(epochId);
        if (shares == 0) {
            queueState.rejected = true;
            emit DepositEpochRejected(epochId, IS_SENIOR, assets);
            return assets;
        }

        epoch.finalized = true;
        epoch.shares = shares;
        depositEpochActivationTime[epochId] = block.timestamp;
        pendingDepositEscrowAssets -= assets;
        depositClaimEscrowShares += shares;
        IERC20(asset()).safeTransfer(address(POOL), assets);
        _mint(address(this), shares);
        emit DepositEpochFinalized(epochId, IS_SENIOR, assets, shares);
    }

    function fundRedeemEpoch(
        uint256 epochId,
        uint256 shares,
        uint256 assets
    ) external onlyPool {
        if (epochId != redeemQueueHead) {
            revert TrancheVault__InvalidEpochHead();
        }
        RedeemEpoch storage epoch = redeemEpochs[epochId];
        uint256 remaining = epoch.shares - epoch.fundedShares;
        if (currentLpEpoch() < epochId || epoch.refundEnabled || shares == 0 || assets == 0 || shares > remaining) {
            revert TrancheVault__InvalidEpochFunding();
        }
        epoch.fundedShares += shares;
        epoch.fundedAssets += assets;
        pendingRedeemEscrowShares -= shares;
        withdrawalEscrowAssets += assets;
        if (IERC20(asset()).balanceOf(address(this)) < pendingDepositEscrowAssets + withdrawalEscrowAssets) {
            revert TrancheVault__EscrowInvariant();
        }
        _burn(address(this), shares);
        if (shares == remaining) {
            _removeRedeemEpoch(epochId);
        }
        emit RedeemEpochFunded(epochId, IS_SENIOR, shares, assets);
    }

    function refundRedeemEpochRemainder(
        uint256 epochId,
        uint256 expectedShares
    ) external onlyPool returns (uint256 shares) {
        if (epochId != redeemQueueHead) {
            revert TrancheVault__InvalidEpochHead();
        }
        RedeemEpoch storage epoch = redeemEpochs[epochId];
        shares = epoch.shares - epoch.fundedShares;
        if (
            currentLpEpoch() < epochId || epoch.refundEnabled || shares == 0 || shares != expectedShares
                || !redeemEpochQueueState[epochId].queued
        ) {
            revert TrancheVault__InvalidEpochFunding();
        }
        epoch.refundEnabled = true;
        epoch.refundableShares = shares;
        _removeRedeemEpoch(epochId);
        emit RedeemEpochRefundable(epochId, IS_SENIOR, shares);
    }

    function _deposit(
        address,
        address,
        uint256,
        uint256
    ) internal pure override {
        revert TrancheVault__AsyncOnly();
    }

    function _withdraw(
        address,
        address,
        address,
        uint256,
        uint256
    ) internal pure override {
        revert TrancheVault__AsyncOnly();
    }

    // ---------------------------------------------------------------------
    // Bootstrap and request validation
    // ---------------------------------------------------------------------

    function bootstrapMint(
        uint256 shares,
        address receiver
    ) external onlyPool {
        _mint(receiver, shares);
        lastDepositTime[receiver] = block.timestamp;
    }

    function configureSeedPosition(
        address receiver,
        uint256 floorShares
    ) external onlyPool {
        if (receiver == address(0) || floorShares == 0) {
            revert TrancheVault__InvalidSeedPosition();
        }
        if (seedReceiver != address(0) && seedReceiver != receiver) {
            revert TrancheVault__InvalidSeedPosition();
        }
        if (balanceOf(receiver) < floorShares || floorShares < seedShareFloor) {
            revert TrancheVault__InvalidSeedPosition();
        }
        seedReceiver = receiver;
        seedShareFloor = floorShares;
    }

    function _requireRequestDepositPreflight(
        uint256 assets,
        address controller,
        address owner
    ) internal view {
        if (controller == address(0) || owner == address(0)) {
            revert TrancheVault__ZeroAddress();
        }
        if (msg.sender != owner && !isOperator[owner][msg.sender]) {
            revert TrancheVault__NotControllerOrOperator();
        }
        if (_isTerminallyWiped()) {
            revert TrancheVault__TerminallyWiped();
        }
        if (!POOL.canAcceptOrdinaryDeposits()) {
            revert TrancheVault__TradingNotActive();
        }
        if (assets < POOL.minTrancheDepositAssets()) {
            revert TrancheVault__DepositTooSmall();
        }
        uint256 maxAssets = maxRequestDeposit(controller);
        if (maxAssets == 0) {
            revert TrancheVault__DepositsUnavailable();
        }
        if (assets > maxAssets) {
            revert TrancheVault__ExceededMaxRequestDeposit(controller, assets, maxAssets);
        }
    }

    function _requireControllerAuth(
        address controller
    ) internal view {
        if (msg.sender != controller && !isOperator[controller][msg.sender]) {
            revert TrancheVault__NotControllerOrOperator();
        }
    }

    function _requireMinimumRedeemSize(
        uint256 shares,
        uint256 maxShares
    ) internal view {
        if (estimateRedeemAssets(shares) < POOL.minTrancheDepositAssets() && shares < maxShares) {
            revert TrancheVault__WithdrawalTooSmall();
        }
    }

    function _requireShareReceiver(
        address controller,
        address receiver
    ) internal pure {
        // Keep share delivery independent of receiver balances and require the controller's authority over cooldowns.
        if (receiver != controller) {
            revert TrancheVault__ReceiverNotController();
        }
    }

    function _unlockedOwnerShares(
        address owner
    ) internal view returns (uint256 ownerShares) {
        ownerShares = balanceOf(owner);
        if (owner == seedReceiver && seedReceiver != address(0)) {
            ownerShares = ownerShares > seedShareFloor ? ownerShares - seedShareFloor : 0;
        }
    }

    function _isTerminallyWiped() internal view returns (bool) {
        return totalSupply() > 0 && totalAssets() == 0;
    }

    function _projectedTerminalWipe() internal view returns (bool) {
        (uint256 seniorPricingAssets, uint256 juniorPricingAssets) = POOL.getPendingDepositTrancheState();
        uint256 pricingAssets = IS_SENIOR ? seniorPricingAssets : juniorPricingAssets;
        return totalSupply() > 0 && pricingAssets == 0;
    }

    function _frozenLpFeeBps() internal view returns (uint256) {
        return POOL.frozenLpFeeBps(IS_SENIOR);
    }

    function _seniorDepositCapacity() internal view returns (uint256 capacity) {
        capacity = POOL.getSeniorDepositCapacity();
        if (capacity < POOL.minTrancheDepositAssets()) {
            return 0;
        }
    }

    // ---------------------------------------------------------------------
    // O(1) doubly linked epoch and controller queues
    // ---------------------------------------------------------------------

    function _appendDepositEpoch(
        uint256 epochId
    ) internal {
        EpochQueueState storage state = depositEpochQueueState[epochId];
        state.queued = true;
        uint256 tail = depositQueueTail;
        if (tail == 0) {
            depositQueueHead = epochId;
        } else {
            depositEpochQueueState[tail].nextEpoch = epochId;
            state.previousEpoch = tail;
        }
        depositQueueTail = epochId;
    }

    function _removeDepositEpoch(
        uint256 epochId
    ) internal {
        EpochQueueState storage state = depositEpochQueueState[epochId];
        if (!state.queued) {
            return;
        }
        uint256 previous = state.previousEpoch;
        uint256 next = state.nextEpoch;
        if (previous == 0) {
            depositQueueHead = next;
        } else {
            depositEpochQueueState[previous].nextEpoch = next;
        }
        if (next == 0) {
            depositQueueTail = previous;
        } else {
            depositEpochQueueState[next].previousEpoch = previous;
        }
        state.previousEpoch = 0;
        state.nextEpoch = 0;
        state.queued = false;
    }

    function _appendRedeemEpoch(
        uint256 epochId
    ) internal {
        EpochQueueState storage state = redeemEpochQueueState[epochId];
        state.queued = true;
        uint256 tail = redeemQueueTail;
        if (tail == 0) {
            redeemQueueHead = epochId;
        } else {
            redeemEpochQueueState[tail].nextEpoch = epochId;
            state.previousEpoch = tail;
        }
        redeemQueueTail = epochId;
    }

    function _removeRedeemEpoch(
        uint256 epochId
    ) internal {
        EpochQueueState storage state = redeemEpochQueueState[epochId];
        if (!state.queued) {
            return;
        }
        uint256 previous = state.previousEpoch;
        uint256 next = state.nextEpoch;
        if (previous == 0) {
            redeemQueueHead = next;
        } else {
            redeemEpochQueueState[previous].nextEpoch = next;
        }
        if (next == 0) {
            redeemQueueTail = previous;
        } else {
            redeemEpochQueueState[next].previousEpoch = previous;
        }
        state.previousEpoch = 0;
        state.nextEpoch = 0;
        state.queued = false;
    }

    function _appendControllerDeposit(
        address controller,
        uint256 requestId
    ) internal {
        DepositPosition storage position = depositRequests[controller][requestId];
        position.queued = true;
        uint256 tail = controllerDepositTail[controller];
        if (tail == 0) {
            controllerDepositHead[controller] = requestId;
        } else {
            depositRequests[controller][tail].nextRequestId = requestId;
            position.previousRequestId = tail;
        }
        controllerDepositTail[controller] = requestId;
    }

    function _removeControllerDeposit(
        address controller,
        uint256 requestId
    ) internal {
        DepositPosition storage position = depositRequests[controller][requestId];
        if (!position.queued) {
            return;
        }
        uint256 previous = position.previousRequestId;
        uint256 next = position.nextRequestId;
        if (previous == 0) {
            controllerDepositHead[controller] = next;
        } else {
            depositRequests[controller][previous].nextRequestId = next;
        }
        if (next == 0) {
            controllerDepositTail[controller] = previous;
        } else {
            depositRequests[controller][next].previousRequestId = previous;
        }
        position.previousRequestId = 0;
        position.nextRequestId = 0;
        position.queued = false;
    }

    function _appendControllerRedeem(
        address controller,
        uint256 requestId
    ) internal {
        RedeemPosition storage position = redeemRequests[controller][requestId];
        position.queued = true;
        uint256 tail = controllerRedeemTail[controller];
        if (tail == 0) {
            controllerRedeemHead[controller] = requestId;
        } else {
            redeemRequests[controller][tail].nextRequestId = requestId;
            position.previousRequestId = tail;
        }
        controllerRedeemTail[controller] = requestId;
    }

    function _removeControllerRedeem(
        address controller,
        uint256 requestId
    ) internal {
        RedeemPosition storage position = redeemRequests[controller][requestId];
        if (!position.queued) {
            return;
        }
        uint256 previous = position.previousRequestId;
        uint256 next = position.nextRequestId;
        if (previous == 0) {
            controllerRedeemHead[controller] = next;
        } else {
            redeemRequests[controller][previous].nextRequestId = next;
        }
        if (next == 0) {
            controllerRedeemTail[controller] = previous;
        } else {
            redeemRequests[controller][next].previousRequestId = previous;
        }
        position.previousRequestId = 0;
        position.nextRequestId = 0;
        position.queued = false;
    }

    // ---------------------------------------------------------------------
    // Pricing helpers
    // ---------------------------------------------------------------------

    function _applyFee(
        uint256 grossAssets,
        uint256 feeBps
    ) internal pure returns (uint256) {
        if (feeBps == 0) {
            return grossAssets;
        }
        return Math.mulDiv(grossAssets, BPS - feeBps, BPS, Math.Rounding.Floor);
    }

    function _grossUpForFee(
        uint256 netAssets,
        uint256 feeBps
    ) internal pure returns (uint256) {
        if (feeBps == 0) {
            return netAssets;
        }
        return Math.mulDiv(netAssets, BPS, BPS - feeBps, Math.Rounding.Ceil);
    }

    function _depositPricingAssets() internal view returns (uint256 assets) {
        (uint256 seniorPrincipalAssets, uint256 juniorPrincipalAssets) = POOL.getPendingDepositTrancheState();
        return IS_SENIOR ? seniorPrincipalAssets : juniorPrincipalAssets;
    }

    function _convertToSharesUsingAssets(
        uint256 assets,
        uint256 totalAssets_,
        Math.Rounding rounding
    ) internal view returns (uint256) {
        return Math.mulDiv(assets, accruedTotalSupply() + VIRTUAL_SHARES, totalAssets_ + 1, rounding);
    }

    function _convertToAssetsUsingAssets(
        uint256 shares,
        uint256 totalAssets_,
        Math.Rounding rounding
    ) internal view returns (uint256) {
        return Math.mulDiv(shares, totalAssets_ + 1, accruedTotalSupply() + VIRTUAL_SHARES, rounding);
    }

    function _previewMintAssets(
        uint256 shares
    ) internal view returns (uint256) {
        return _convertToAssetsUsingAssets(shares, _depositPricingAssets(), Math.Rounding.Ceil);
    }

    }
