// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {CfdEngine} from "@plether/perps/CfdEngine.sol";
import {CfdEngineAdmin} from "@plether/perps/CfdEngineAdmin.sol";
import {EmergencyPauseCoordinator} from "@plether/perps/EmergencyPauseCoordinator.sol";
import {HousePool} from "@plether/perps/HousePool.sol";
import {MarginClearinghouse} from "@plether/perps/MarginClearinghouse.sol";
import {OrderLifecycleBook} from "@plether/perps/OrderLifecycleBook.sol";
import {OrderRouter} from "@plether/perps/OrderRouter.sol";
import {OrderRouterAdmin} from "@plether/perps/OrderRouterAdmin.sol";
import {OrderRouterExecutionSidecar} from "@plether/perps/OrderRouterExecutionSidecar.sol";
import {OrderRouterLiquidationBatchSidecar} from "@plether/perps/OrderRouterLiquidationBatchSidecar.sol";
import {IAsyncTrancheVault} from "@plether/perps/interfaces/IAsyncTrancheVault.sol";
import {IAsyncTrancheVaultClaimableRedeem} from "@plether/perps/interfaces/IAsyncTrancheVaultClaimableRedeem.sol";
import {IHousePoolRedemptionMathSidecar} from "@plether/perps/interfaces/IHousePoolRedemptionMathSidecar.sol";
import {ITerminalNavBookV2} from "@plether/perps/interfaces/ITerminalNavBookV2.sol";
import "forge-std/Script.sol";

/// @dev Minimal compatibility surface used to reject an old or partially upgraded tranche pair before bootstrap.
interface IAsyncTrancheVaultMainnetBootstrapView {

    function POOL() external view returns (address);
    function IS_SENIOR() external view returns (bool);
    function LP_REQUEST_CUTOFF_DURATION() external view returns (uint256);
    function asset() external view returns (address);
    function share() external view returns (address);
    function totalSupply() external view returns (uint256);
    function maintenanceFeeAprBps() external view returns (uint256);
    function maintenanceFeeRecipient() external view returns (address);
    function maintenanceFeeConfigActivationTime() external view returns (uint256);
    function pendingMaintenanceFeeConfig() external view returns (uint256 aprBps, address recipient);
    function pendingMaintenanceFeeShares() external view returns (uint256);
    function accruedTotalSupply() external view returns (uint256);
    function getRequestEpochWindow() external view returns (uint256 nextRequestEpoch, uint256 nextRequestCutoffTime);
    function vault(
        address asset_
    ) external view returns (address);
    function supportsInterface(
        bytes4 interfaceId
    ) external view returns (bool);

}

/// @dev Minimal immutable-binding surface for the Router-deployed position-protection book.
interface IPositionProtectionBookMainnetBootstrapView {

    function ROUTER() external view returns (address);
    function ENGINE() external view returns (address);

}

/// @notice Configures the emergency guardian, initializes permanent Junior/Senior seeds from deployer-held canonical
///         Paxos USDG, optionally activates trading, and initiates Ownable2Step ownership transfer across all six
///         ownable Perps contracts to the production multisig (`PERPS_OWNER`).
contract BootstrapPerpsArbitrumOne is Script {

    using SafeERC20 for IERC20;

    uint256 internal constant ARBITRUM_ONE_CHAIN_ID = 42_161;
    address internal constant RELEASE_USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address internal constant RELEASE_PYTH = 0xff1a0f4744e8582DF1aE09D5611b887B6a12925C;
    uint256 internal constant RELEASE_SENIOR_SEED_ASSETS = 1e6;
    uint256 internal constant RELEASE_JUNIOR_SEED_ASSETS = 1e6;
    uint256 internal constant RELEASE_MIN_OPEN_SLIPPAGE_TOLERANCE_BPS = 5;
    uint256 internal constant RELEASE_FAD_RUNWAY_SECONDS = 10 minutes;
    uint256 internal constant RELEASE_MAX_SENIOR_EXPOSURE_ASSETS = 40_000_000e6;
    uint256 internal constant RELEASE_MAX_SENIOR_SHARE_BPS = 8000;
    uint256 internal constant RELEASE_MIN_OPEN_NOTIONAL_ASSETS = 1000e6;
    uint256 internal constant RELEASE_MAX_EXECUTION_WINDOW_SECONDS = 30;
    uint256 internal constant RELEASE_MAX_OPEN_ORDER_EXECUTION_BOUNTY_ASSETS = 250_000;
    uint256 internal constant RELEASE_POSITION_PROTECTION_TRIGGER_BOUNTY_ASSETS = 250_000;
    uint256 internal constant RELEASE_ADVERSE_CONFIDENCE_MULTIPLIER_BPS = 2500;
    uint256 internal constant RELEASE_MIN_ORDER_SETTLEMENT_DELAY = 2;
    uint256 internal constant RELEASE_BASKET_MAX_CONFIDENCE_RATIO_BPS = 25;
    uint256 internal constant RELEASE_MAX_PENDING_ORDERS = 2;
    uint256 internal constant RELEASE_JUNIOR_MAINTENANCE_FEE_APR_BPS = 0;

    bytes4 internal constant ERC165_INTERFACE_ID = 0x01ffc9a7;
    bytes4 internal constant ERC7540_OPERATOR_INTERFACE_ID = 0xe3bc4e65;
    bytes4 internal constant ERC7575_INTERFACE_ID = 0x2f0a18c5;
    bytes4 internal constant ERC7575_SHARE_INTERFACE_ID = 0xf815c03d;
    bytes4 internal constant ERC7540_DEPOSIT_INTERFACE_ID = 0xce3bbe50;
    bytes4 internal constant ERC7540_REDEEM_INTERFACE_ID = 0x620ee8e4;

    function run() external {
        require(block.chainid == ARBITRUM_ONE_CHAIN_ID, "Expected Arbitrum One chain id 42161");

        uint256 privateKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(privateKey);

        address settlementToken = vm.envAddress("PERPS_SETTLEMENT_TOKEN");
        address housePoolAddr = vm.envAddress("PERPS_HOUSE_POOL");
        address redemptionMathSidecarAddr = vm.envAddress("PERPS_HOUSE_POOL_REDEMPTION_MATH_SIDECAR");
        address routerAddr = vm.envAddress("PERPS_ORDER_ROUTER");
        address emergencyCoordinatorAddr = vm.envAddress("PERPS_EMERGENCY_COORDINATOR");
        address desiredGuardian = vm.envAddress("PERPS_GUARDIAN");
        address expectedTreasury = vm.envAddress("PERPS_TREASURY");
        address targetOwner = vm.envAddress("PERPS_OWNER");

        uint256 seniorSeedAssets = vm.envUint("SENIOR_SEED_ASSETS");
        uint256 juniorSeedAssets = vm.envUint("JUNIOR_SEED_ASSETS");
        address seniorSeedReceiver = vm.envAddress("SENIOR_SEED_RECEIVER");
        address juniorSeedReceiver = vm.envAddress("JUNIOR_SEED_RECEIVER");
        bool activateTrading = vm.envBool("ACTIVATE_TRADING");
        bool transferOwnership = vm.envOr("TRANSFER_OWNERSHIP", false);

        HousePool housePool = HousePool(housePoolAddr);
        OrderRouter router = OrderRouter(routerAddr);
        OrderRouterAdmin routerAdmin = OrderRouterAdmin(router.admin());
        EmergencyPauseCoordinator emergencyCoordinator = EmergencyPauseCoordinator(emergencyCoordinatorAddr);

        _validateSettlementToken(settlementToken);
        _validateGovernanceInputs(desiredGuardian, expectedTreasury, targetOwner, deployer);
        _validateReleaseInputs(seniorSeedAssets, juniorSeedAssets, seniorSeedReceiver, juniorSeedReceiver);
        _verifyRedemptionMathSidecar(redemptionMathSidecarAddr);
        _verifyAsyncVaultPair(housePool, settlementToken, expectedTreasury);
        _verifyTerminalNavBook(housePool);
        _verifyRouterWiring(housePool, router);
        _verifyInitialReleaseConfig(housePool, router, routerAdmin);
        _verifyEmergencyCoordinator(housePool, routerAdmin, emergencyCoordinator);
        _verifySeedFunding(housePool, IERC20(settlementToken), seniorSeedAssets, juniorSeedAssets, deployer);

        console.log("Bootstrapping Plether perps on Arbitrum One");
        console.log("Deployer:", deployer);
        console.log("Target multisig owner:", targetOwner);
        console.log("Protocol treasury:", expectedTreasury);
        console.log("Settlement token (USDG):", settlementToken);
        console.log("HousePool:", housePoolAddr);
        console.log("HousePoolRedemptionMathSidecar:", redemptionMathSidecarAddr);
        console.log("OrderRouter:", routerAddr);
        console.log("OrderRouterAdmin:", address(routerAdmin));
        console.log("EmergencyPauseCoordinator:", emergencyCoordinatorAddr);
        console.log("Requested guardian:", desiredGuardian);

        vm.startBroadcast(privateKey);

        _configureGuardian(emergencyCoordinator, desiredGuardian, deployer);
        _seedLifecycle(
            housePool,
            IERC20(settlementToken),
            seniorSeedAssets,
            juniorSeedAssets,
            seniorSeedReceiver,
            juniorSeedReceiver,
            deployer
        );
        _activateTrading(housePool, router, routerAdmin, emergencyCoordinator, activateTrading, deployer);
        if (transferOwnership) {
            _initiateOwnershipTransfer(
                housePool, routerAdmin, emergencyCoordinator, desiredGuardian, targetOwner, deployer
            );
        }

        vm.stopBroadcast();

        console.log("");
        console.log("HousePool trading active:", housePool.isTradingActive());
        console.log("Senior seed initialized:", housePool.seniorSeedInitialized());
        console.log("Junior seed initialized:", housePool.juniorSeedInitialized());
        console.log("Emergency guardian:", emergencyCoordinator.guardian());
        console.log("Transfer ownership initiated:", transferOwnership);
    }

    function _validateSettlementToken(
        address settlementToken
    ) internal view {
        require(settlementToken == RELEASE_USDG, "PERPS_SETTLEMENT_TOKEN must be Arbitrum One USDG");
        require(settlementToken.code.length > 0, "USDG has no code");
        require(IERC20Metadata(settlementToken).decimals() == 6, "USDG decimals mismatch");
        require(
            keccak256(bytes(IERC20Metadata(settlementToken).name())) == keccak256("Global Dollar"), "USDG name mismatch"
        );
        require(keccak256(bytes(IERC20Metadata(settlementToken).symbol())) == keccak256("USDG"), "USDG symbol mismatch");
    }

    function _validateGovernanceInputs(
        address guardian,
        address expectedTreasury,
        address targetOwner,
        address deployer
    ) internal pure {
        require(guardian != address(0), "PERPS_GUARDIAN is zero");
        require(expectedTreasury != address(0), "PERPS_TREASURY is zero");
        require(expectedTreasury != deployer, "PERPS_TREASURY must not be deployer");
        require(targetOwner != address(0), "PERPS_OWNER is zero");
        require(targetOwner != deployer, "PERPS_OWNER must not be deployer");
    }

    function _verifyRedemptionMathSidecar(
        address redemptionMathSidecar
    ) internal view {
        require(redemptionMathSidecar != address(0), "PERPS_HOUSE_POOL_REDEMPTION_MATH_SIDECAR is zero");
        require(redemptionMathSidecar.code.length > 0, "HousePool redemption math sidecar has no code");
        require(
            IHousePoolRedemptionMathSidecar(redemptionMathSidecar).implementationId()
                == keccak256("Plether.HousePoolRedemptionMathSidecar.v3"),
            "HousePool redemption math sidecar ID mismatch"
        );
    }

    function _verifyTerminalNavBook(
        HousePool housePool
    ) internal view {
        CfdEngine engine = CfdEngine(address(housePool.ENGINE()));
        ITerminalNavBookV2 book = engine.terminalNavBook();
        require(address(book) != address(0), "TerminalNavBookV2 is not wired");
        require(address(book).code.length > 0, "TerminalNavBookV2 has no code");
        require(book.ENGINE() == address(engine), "TerminalNavBookV2 engine mismatch");
        require(book.CAP_PRICE() == uint32(engine.CAP_PRICE()), "TerminalNavBookV2 cap mismatch");
        require(book.SIZE_QUANTUM() == 1e20, "TerminalNavBookV2 quantum mismatch");
    }

    function _verifyRouterWiring(
        HousePool housePool,
        OrderRouter router
    ) internal view {
        CfdEngine engine = CfdEngine(address(housePool.ENGINE()));
        require(address(engine.pool()) == address(housePool), "Engine HousePool mismatch");
        MarginClearinghouse clearinghouse = MarginClearinghouse(address(engine.clearinghouse()));
        require(clearinghouse.engine() == address(engine), "Clearinghouse Engine mismatch");
        require(
            address(engine.settlementToken()) == address(housePool.settlementToken()),
            "Engine settlement asset mismatch"
        );
        require(
            clearinghouse.settlementAsset() == address(housePool.settlementToken()),
            "Clearinghouse settlement asset mismatch"
        );
        require(engine.orderRouter() == address(router), "Engine OrderRouter mismatch");
        require(address(router.pletherOracle()).code.length > 0, "PletherOracle has no code");
        require(address(router.pletherOracle().engine()) == address(engine), "PletherOracle Engine mismatch");
        require(address(router.pletherOracle().housePool()) == address(housePool), "PletherOracle HousePool mismatch");
        require(address(router.pletherOracle().pyth()) == RELEASE_PYTH, "Unexpected Pyth contract");
        require(address(router.pletherOracle().pyth()).code.length > 0, "Pyth has no code");

        address policyEvaluator = router.policyEvaluator();
        require(policyEvaluator.code.length > 0, "Order policy evaluator has no code");
        address executionSidecar = router.executionSidecar();
        require(executionSidecar.code.length > 0, "Order execution sidecar has no code");
        require(
            OrderRouterExecutionSidecar(executionSidecar).SELF() == executionSidecar,
            "Order execution sidecar self binding mismatch"
        );

        OrderLifecycleBook lifecycleBook = router.lifecycleBook();
        require(address(lifecycleBook).code.length > 0, "Order lifecycle book has no code");
        require(lifecycleBook.ROUTER() == address(router), "Order lifecycle book Router mismatch");
        require(lifecycleBook.ENGINE() == address(engine), "Order lifecycle book Engine mismatch");
        require(
            lifecycleBook.CLEARINGHOUSE() == address(engine.clearinghouse()),
            "Order lifecycle book Clearinghouse mismatch"
        );
        require(lifecycleBook.HOUSE_POOL() == address(housePool), "Order lifecycle book HousePool mismatch");
        require(lifecycleBook.currentExecutionConfigHash() != bytes32(0), "Order config hash is zero");

        address liquidationBatchSidecar = router.liquidationBatchSidecar();
        require(liquidationBatchSidecar != address(0), "OrderRouter sidecar is not wired");
        require(liquidationBatchSidecar.code.length > 0, "OrderRouter liquidation batch sidecar has no code");
        require(
            OrderRouterLiquidationBatchSidecar(liquidationBatchSidecar).ROUTER() == address(router),
            "OrderRouter sidecar router mismatch"
        );

        address positionProtectionBook = address(router.positionProtectionBook());
        require(positionProtectionBook != address(0), "PositionProtectionBook is not wired");
        require(positionProtectionBook.code.length > 0, "PositionProtectionBook has no code");
        require(liquidationBatchSidecar != positionProtectionBook, "OrderRouter sidecar aliases PositionProtectionBook");
        IPositionProtectionBookMainnetBootstrapView candidate =
            IPositionProtectionBookMainnetBootstrapView(positionProtectionBook);
        require(candidate.ROUTER() == address(router), "PositionProtectionBook router mismatch");
        require(candidate.ENGINE() == address(engine), "PositionProtectionBook engine mismatch");
    }

    function _verifyInitialReleaseConfig(
        HousePool housePool,
        OrderRouter router,
        OrderRouterAdmin routerAdmin
    ) internal view {
        CfdEngine engine = CfdEngine(address(housePool.ENGINE()));
        require(
            engine.minOpenSlippageToleranceBps() == RELEASE_MIN_OPEN_SLIPPAGE_TOLERANCE_BPS,
            "Unexpected minimum open slippage tolerance"
        );
        require(engine.fadRunwaySeconds() == RELEASE_FAD_RUNWAY_SECONDS, "Unexpected FAD runway");
        require(CfdEngineAdmin(engine.admin()).riskConfigActivationTime() == 0, "Outstanding Engine risk proposal");
        require(
            housePool.maxSeniorExposureAssets() == RELEASE_MAX_SENIOR_EXPOSURE_ASSETS,
            "Unexpected maximum senior exposure"
        );
        require(housePool.maxSeniorShareBps() == RELEASE_MAX_SENIOR_SHARE_BPS, "Unexpected maximum senior share");
        require(housePool.poolConfigActivationTime() == 0, "Outstanding HousePool config proposal");
        require(router.minOpenNotionalAssets() == RELEASE_MIN_OPEN_NOTIONAL_ASSETS, "Unexpected opening notional");
        require(
            router.maxExecutionWindowSeconds() == RELEASE_MAX_EXECUTION_WINDOW_SECONDS, "Unexpected execution window"
        );
        require(
            router.maxOpenOrderExecutionBountyAssets() == RELEASE_MAX_OPEN_ORDER_EXECUTION_BOUNTY_ASSETS,
            "Unexpected max open bounty"
        );
        require(
            router.positionProtectionTriggerBountyAssets() == RELEASE_POSITION_PROTECTION_TRIGGER_BOUNTY_ASSETS,
            "Unexpected protection trigger bounty"
        );
        require(
            router.pletherOracle().adverseConfidenceMultiplierBps() == RELEASE_ADVERSE_CONFIDENCE_MULTIPLIER_BPS,
            "Unexpected adverse multiplier"
        );
        require(
            router.pletherOracle().basketMaxConfidenceRatioBps() == RELEASE_BASKET_MAX_CONFIDENCE_RATIO_BPS,
            "Basket confidence changed"
        );
        require(
            router.pletherOracle().minOrderSettlementDelay() == RELEASE_MIN_ORDER_SETTLEMENT_DELAY,
            "Unexpected minimum order settlement delay"
        );
        require(router.maxPendingOrders() == RELEASE_MAX_PENDING_ORDERS, "Pending-order limit changed");
        require(routerAdmin.routerConfigActivationTime() == 0, "Outstanding Router config proposal");
    }

    function _verifyEmergencyCoordinator(
        HousePool housePool,
        OrderRouterAdmin routerAdmin,
        EmergencyPauseCoordinator coordinator
    ) internal view {
        require(address(coordinator) != address(0), "PERPS_EMERGENCY_COORDINATOR is zero");
        require(address(coordinator).code.length > 0, "EmergencyPauseCoordinator has no code");
        require(address(coordinator.ROUTER_ADMIN()) == address(routerAdmin), "Emergency RouterAdmin mismatch");
        require(address(coordinator.HOUSE_POOL()) == address(housePool), "Emergency HousePool mismatch");
        require(housePool.pauser() == address(coordinator), "HousePool pauser is not emergency coordinator");
        require(routerAdmin.pauser() == address(coordinator), "Router pauser is not emergency coordinator");
    }

    function _verifyAsyncVaultPair(
        HousePool housePool,
        address settlementToken,
        address expectedTreasury
    ) internal view {
        require(
            address(housePool.settlementToken()) == settlementToken, "PERPS_SETTLEMENT_TOKEN does not match HousePool"
        );
        require(housePool.LP_EPOCH_DURATION() == 1 hours, "Unexpected LP epoch duration");
        require(housePool.MAX_LP_EPOCHS_PER_PHASE() == 16, "Unexpected LP epoch bound");

        uint256 currentEpoch = housePool.currentLpEpoch();
        require(currentEpoch == block.timestamp / housePool.LP_EPOCH_DURATION(), "Invalid current LP epoch");
        require(
            housePool.lpEpochStart(currentEpoch) == currentEpoch * housePool.LP_EPOCH_DURATION(),
            "Invalid LP epoch start"
        );

        uint256 imminentEpoch = currentEpoch + 1;
        require(
            housePool.lpEpochStart(imminentEpoch) == imminentEpoch * housePool.LP_EPOCH_DURATION(),
            "Invalid imminent LP epoch start"
        );

        address seniorVault = housePool.seniorVault();
        address juniorVault = housePool.juniorVault();
        require(seniorVault != address(0) && juniorVault != address(0), "HousePool vault pair is incomplete");
        require(seniorVault != juniorVault, "HousePool vault pair is duplicated");
        address juniorFeeRecipient = CfdEngine(address(housePool.ENGINE())).protocolTreasury();
        require(juniorFeeRecipient == expectedTreasury, "Protocol treasury mismatch");
        (uint256 seniorNextRequestEpoch, uint256 seniorNextRequestCutoffTime) =
            _verifyAsyncVault(seniorVault, address(housePool), settlementToken, true, 0, address(0), true);
        (uint256 juniorNextRequestEpoch, uint256 juniorNextRequestCutoffTime) = _verifyAsyncVault(
            juniorVault,
            address(housePool),
            settlementToken,
            false,
            RELEASE_JUNIOR_MAINTENANCE_FEE_APR_BPS,
            juniorFeeRecipient,
            !housePool.juniorSeedInitialized()
        );
        require(seniorNextRequestEpoch == juniorNextRequestEpoch, "TrancheVault request epoch mismatch");
        require(seniorNextRequestCutoffTime == juniorNextRequestCutoffTime, "TrancheVault request cutoff mismatch");

        uint256 cutoffDuration = 5 minutes;
        uint256 imminentCutoffTime = housePool.lpEpochStart(imminentEpoch) - cutoffDuration;
        uint256 expectedNextRequestEpoch = block.timestamp < imminentCutoffTime ? imminentEpoch : imminentEpoch + 1;
        uint256 expectedNextRequestCutoffTime = housePool.lpEpochStart(expectedNextRequestEpoch) - cutoffDuration;
        require(seniorNextRequestEpoch == expectedNextRequestEpoch, "Unexpected request epoch");
        require(seniorNextRequestCutoffTime == expectedNextRequestCutoffTime, "Unexpected request cutoff");
        require(seniorNextRequestCutoffTime > block.timestamp, "Request cutoff is not future");

        uint256 targetEpochStart = housePool.lpEpochStart(seniorNextRequestEpoch);
        require(
            targetEpochStart == seniorNextRequestEpoch * housePool.LP_EPOCH_DURATION(),
            "Invalid request target epoch start"
        );
        uint256 targetDelay = targetEpochStart - block.timestamp;
        require(targetDelay > cutoffDuration, "Request target is inside cutoff");
        require(targetDelay <= housePool.LP_EPOCH_DURATION() + cutoffDuration, "Request target exceeds routing window");
    }

    function _verifyAsyncVault(
        address vault,
        address housePool,
        address settlementToken,
        bool isSenior,
        uint256 expectedMaintenanceFeeAprBps,
        address expectedMaintenanceFeeRecipient,
        bool requireZeroPendingFeeShares
    ) internal view returns (uint256 nextRequestEpoch, uint256 nextRequestCutoffTime) {
        IAsyncTrancheVaultMainnetBootstrapView candidate = IAsyncTrancheVaultMainnetBootstrapView(vault);
        require(candidate.POOL() == housePool, "TrancheVault pool mismatch");
        require(candidate.IS_SENIOR() == isSenior, "TrancheVault side mismatch");
        require(candidate.LP_REQUEST_CUTOFF_DURATION() == 5 minutes, "Unexpected LP request cutoff duration");
        require(candidate.asset() == settlementToken, "TrancheVault asset mismatch");
        require(candidate.share() == vault, "TrancheVault share mismatch");
        require(candidate.supportsInterface(ERC165_INTERFACE_ID), "TrancheVault missing ERC165");
        require(candidate.supportsInterface(ERC7540_OPERATOR_INTERFACE_ID), "TrancheVault missing ERC7540 operator");
        require(candidate.supportsInterface(ERC7575_INTERFACE_ID), "TrancheVault missing ERC7575");
        require(candidate.supportsInterface(ERC7575_SHARE_INTERFACE_ID), "TrancheVault missing ERC7575 share lookup");
        require(candidate.supportsInterface(ERC7540_DEPOSIT_INTERFACE_ID), "TrancheVault missing async deposit");
        require(candidate.supportsInterface(ERC7540_REDEEM_INTERFACE_ID), "TrancheVault missing async redeem");
        require(
            candidate.supportsInterface(type(IAsyncTrancheVault).interfaceId),
            "TrancheVault missing custom async interface"
        );
        require(
            candidate.supportsInterface(type(IAsyncTrancheVaultClaimableRedeem).interfaceId),
            "TrancheVault missing claimable redeem interface"
        );
        require(!candidate.supportsInterface(0xffffffff), "TrancheVault accepts invalid ERC165 id");
        require(candidate.vault(settlementToken) == vault, "TrancheVault share lookup mismatch");
        require(
            candidate.maintenanceFeeAprBps() == expectedMaintenanceFeeAprBps,
            "TrancheVault maintenance fee APR mismatch"
        );
        require(
            candidate.maintenanceFeeRecipient() == expectedMaintenanceFeeRecipient,
            "TrancheVault maintenance fee recipient mismatch"
        );
        require(candidate.maintenanceFeeConfigActivationTime() == 0, "Outstanding maintenance fee proposal");
        (uint256 pendingAprBps, address pendingRecipient) = candidate.pendingMaintenanceFeeConfig();
        require(pendingAprBps == 0 && pendingRecipient == address(0), "Pending maintenance fee config is not empty");
        if (requireZeroPendingFeeShares) {
            require(candidate.pendingMaintenanceFeeShares() == 0, "Pending maintenance fee shares must be zero");
            require(candidate.accruedTotalSupply() == candidate.totalSupply(), "Accrued supply must equal raw supply");
        }
        (nextRequestEpoch, nextRequestCutoffTime) = candidate.getRequestEpochWindow();
    }

    function _validateReleaseInputs(
        uint256 seniorSeedAssets,
        uint256 juniorSeedAssets,
        address seniorSeedReceiver,
        address juniorSeedReceiver
    ) internal pure {
        require(seniorSeedAssets == RELEASE_SENIOR_SEED_ASSETS, "Unexpected senior seed");
        require(juniorSeedAssets == RELEASE_JUNIOR_SEED_ASSETS, "Unexpected junior seed");
        require(seniorSeedReceiver != address(0), "SENIOR_SEED_RECEIVER is zero");
        require(juniorSeedReceiver != address(0), "JUNIOR_SEED_RECEIVER is zero");
    }

    function _configureGuardian(
        EmergencyPauseCoordinator coordinator,
        address desiredGuardian,
        address broadcaster
    ) internal {
        if (coordinator.guardian() == desiredGuardian) {
            return;
        }
        require(coordinator.owner() == broadcaster, "Broadcaster is not emergency coordinator owner");
        coordinator.setGuardian(desiredGuardian);
        require(coordinator.guardian() == desiredGuardian, "Emergency guardian update failed");
        console.log("Set emergency guardian:", desiredGuardian);
    }

    function _verifySeedFunding(
        HousePool housePool,
        IERC20 settlementToken,
        uint256 seniorSeedAssets,
        uint256 juniorSeedAssets,
        address seedFunder
    ) internal view {
        uint256 totalSeedAssets;
        if (!housePool.seniorSeedInitialized() && seniorSeedAssets > 0) {
            totalSeedAssets += seniorSeedAssets;
        }
        if (!housePool.juniorSeedInitialized() && juniorSeedAssets > 0) {
            totalSeedAssets += juniorSeedAssets;
        }
        if (totalSeedAssets > 0) {
            require(housePool.owner() == seedFunder, "Broadcaster is not HousePool owner");
            require(settlementToken.balanceOf(seedFunder) >= totalSeedAssets, "Insufficient USDG balance for seeding");
        }
    }

    function _seedLifecycle(
        HousePool housePool,
        IERC20 settlementToken,
        uint256 seniorSeedAssets,
        uint256 juniorSeedAssets,
        address seniorSeedReceiver,
        address juniorSeedReceiver,
        address seedFunder
    ) internal {
        uint256 totalSeedAssets;
        if (!housePool.seniorSeedInitialized() && seniorSeedAssets > 0) {
            totalSeedAssets += seniorSeedAssets;
        }
        if (!housePool.juniorSeedInitialized() && juniorSeedAssets > 0) {
            totalSeedAssets += juniorSeedAssets;
        }

        if (totalSeedAssets > 0) {
            require(housePool.owner() == seedFunder, "Broadcaster is not HousePool owner");
            require(settlementToken.balanceOf(seedFunder) >= totalSeedAssets, "Insufficient USDG balance for seeding");
            settlementToken.forceApprove(address(housePool), totalSeedAssets);
            console.log("Approved deployer USDG for seeding:", totalSeedAssets);
        }

        if (!housePool.juniorSeedInitialized() && juniorSeedAssets > 0) {
            housePool.initializeSeedPosition(false, juniorSeedAssets, juniorSeedReceiver);
            console.log("Initialized junior seed:", juniorSeedAssets);
            console.log("Junior seed receiver:", juniorSeedReceiver);
        }

        if (!housePool.seniorSeedInitialized() && seniorSeedAssets > 0) {
            housePool.initializeSeedPosition(true, seniorSeedAssets, seniorSeedReceiver);
            console.log("Initialized senior seed:", seniorSeedAssets);
            console.log("Senior seed receiver:", seniorSeedReceiver);
        }
    }

    function _activateTrading(
        HousePool housePool,
        OrderRouter router,
        OrderRouterAdmin routerAdmin,
        EmergencyPauseCoordinator coordinator,
        bool activateTrading,
        address broadcaster
    ) internal {
        if (!activateTrading) {
            return;
        }

        bool wasActive = housePool.isTradingActive();
        if (!wasActive) {
            require(housePool.owner() == broadcaster, "Broadcaster is not HousePool owner");
            require(coordinator.guardian() != address(0), "Emergency guardian is disabled");
            require(housePool.pauser() == address(coordinator), "HousePool pauser changed before activation");
            require(routerAdmin.pauser() == address(coordinator), "Router pauser changed before activation");
            require(!housePool.paused(), "HousePool is paused");
            require(!housePool.lpEpochSettlementPaused(), "LP epoch settlement is paused");
            require(!routerAdmin.paused(), "OrderRouterAdmin is paused");

            if (!housePool.seniorSeedInitialized() || !housePool.juniorSeedInitialized()) {
                revert("Cannot activate trading before both seeds exist");
            }
        }

        if (housePool.ENGINE().lastMarkPrice() == 0) {
            bytes[] memory updateData = abi.decode(vm.envBytes("PYTH_UPDATE_DATA"), (bytes[]));
            uint256 pythFee = router.pletherOracle().getUpdateFee(updateData);
            router.updateMarkPrice{value: pythFee}(updateData);
            console.log("Initialized Engine mark:", housePool.ENGINE().lastMarkPrice());
        }

        if (wasActive) {
            return;
        }
        housePool.activateTrading();
        console.log("Activated trading");
    }

    /// @dev Initiates Ownable2Step transfer across all six ownable Perps contracts. Safe multisig must then call
    ///      `acceptOwnership()` on each contract before `VerifyPerpsArbitrumOne` (`VERIFY_PHASE=active`) will pass.
    function _initiateOwnershipTransfer(
        HousePool housePool,
        OrderRouterAdmin routerAdmin,
        EmergencyPauseCoordinator coordinator,
        address desiredGuardian,
        address targetOwner,
        address broadcaster
    ) internal {
        require(
            housePool.seniorSeedInitialized() && housePool.juniorSeedInitialized(),
            "Cannot transfer ownership before both seeds exist"
        );
        require(coordinator.guardian() == desiredGuardian, "Guardian not configured before handoff");

        CfdEngine engine = CfdEngine(address(housePool.ENGINE()));
        MarginClearinghouse clearinghouse = MarginClearinghouse(address(engine.clearinghouse()));
        CfdEngineAdmin engineAdmin = CfdEngineAdmin(engine.admin());

        _proposeOwner("MarginClearinghouse", Ownable2Step(address(clearinghouse)), targetOwner, broadcaster);
        _proposeOwner("CfdEngine", Ownable2Step(address(engine)), targetOwner, broadcaster);
        _proposeOwner("CfdEngineAdmin", Ownable2Step(address(engineAdmin)), targetOwner, broadcaster);
        _proposeOwner("HousePool", Ownable2Step(address(housePool)), targetOwner, broadcaster);
        _proposeOwner("OrderRouterAdmin", Ownable2Step(address(routerAdmin)), targetOwner, broadcaster);
        _proposeOwner("EmergencyPauseCoordinator", Ownable2Step(address(coordinator)), targetOwner, broadcaster);
    }

    function _proposeOwner(
        string memory label,
        Ownable2Step target,
        address newOwner,
        address broadcaster
    ) internal {
        if (target.owner() == newOwner) {
            console.log("Ownership already accepted for:", label, address(target));
            return;
        }
        if (target.pendingOwner() == newOwner) {
            console.log("Ownership transfer already pending for:", label, address(target));
            return;
        }
        require(target.owner() == broadcaster, "Broadcaster does not own contract for handoff");
        target.transferOwnership(newOwner);
        require(target.pendingOwner() == newOwner, "Ownership transfer proposal failed");
        console.log("Proposed Ownable2Step transfer (call acceptOwnership from multisig):", label, address(target));
    }

}
