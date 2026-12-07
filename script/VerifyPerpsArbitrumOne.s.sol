// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {CfdClosePreview} from "@plether/perps/CfdClosePreview.sol";
import {CfdEngine} from "@plether/perps/CfdEngine.sol";
import {CfdEngineAccountLens} from "@plether/perps/CfdEngineAccountLens.sol";
import {CfdEngineAdmin} from "@plether/perps/CfdEngineAdmin.sol";
import {CfdEngineLens} from "@plether/perps/CfdEngineLens.sol";
import {CfdEngineProtocolLens} from "@plether/perps/CfdEngineProtocolLens.sol";
import {CfdEngineSettlementSidecar} from "@plether/perps/CfdEngineSettlementSidecar.sol";
import {CfdOrderAdmissionValidator} from "@plether/perps/CfdOrderAdmissionValidator.sol";
import {CfdOrderPolicyEvaluator} from "@plether/perps/CfdOrderPolicyEvaluator.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {EmergencyPauseCoordinator} from "@plether/perps/EmergencyPauseCoordinator.sol";
import {HousePool} from "@plether/perps/HousePool.sol";
import {HousePoolRedemptionMathSidecar} from "@plether/perps/HousePoolRedemptionMathSidecar.sol";
import {MarginClearinghouse} from "@plether/perps/MarginClearinghouse.sol";
import {OrderLifecycleBook} from "@plether/perps/OrderLifecycleBook.sol";
import {OrderRouter} from "@plether/perps/OrderRouter.sol";
import {OrderRouterAdmin} from "@plether/perps/OrderRouterAdmin.sol";
import {OrderRouterExecutionSidecar} from "@plether/perps/OrderRouterExecutionSidecar.sol";
import {OrderRouterLiquidationBatchSidecar} from "@plether/perps/OrderRouterLiquidationBatchSidecar.sol";
import {PerpsPublicLens} from "@plether/perps/PerpsPublicLens.sol";
import {PletherOracle} from "@plether/perps/PletherOracle.sol";
import {PositionProtectionBook} from "@plether/perps/PositionProtectionBook.sol";
import {SettlementMonitorLens} from "@plether/perps/SettlementMonitorLens.sol";
import {SettlementMonitorLensSidecar} from "@plether/perps/SettlementMonitorLensSidecar.sol";
import {TerminalNavBookV2} from "@plether/perps/TerminalNavBookV2.sol";
import {TrancheVault} from "@plether/perps/TrancheVault.sol";
import {IAsyncTrancheVault} from "@plether/perps/interfaces/IAsyncTrancheVault.sol";
import {IAsyncTrancheVaultClaimableRedeem} from "@plether/perps/interfaces/IAsyncTrancheVaultClaimableRedeem.sol";
import "forge-std/Script.sol";

/// @notice Read-only release verifier for the complete Arbitrum One Perps deployment graph.
/// @dev Never broadcasts. `VERIFY_PHASE` must be `deployed`, `seeded`, `handoff_pending`, or `active`.
///      `active` requires all six `Ownable2Step` contracts to have completed ownership transfer to `PERPS_OWNER`
///      (with zero pending owner) and `PERPS_OWNER != PERPS_DEPLOYER`, `PERPS_TREASURY != PERPS_DEPLOYER`.
contract VerifyPerpsArbitrumOne is Script {

    uint256 internal constant ARBITRUM_ONE_CHAIN_ID = 42_161;
    address internal constant RELEASE_USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address internal constant RELEASE_PYTH = 0xff1a0f4744e8582DF1aE09D5611b887B6a12925C;
    uint256 internal constant RELEASE_SENIOR_SEED_ASSETS = 1e6;
    uint256 internal constant RELEASE_JUNIOR_SEED_ASSETS = 1e6;
    uint256 internal constant RELEASE_MAX_SENIOR_EXPOSURE_ASSETS = 40_000_000e6;
    uint256 internal constant RELEASE_MAX_SENIOR_SHARE_BPS = 8000;
    uint256 internal constant RELEASE_MIN_OPEN_NOTIONAL_ASSETS = 1000e6;
    uint256 internal constant RELEASE_MAX_EXECUTION_WINDOW_SECONDS = 30;
    uint256 internal constant RELEASE_MAX_PENDING_ORDERS = 2;
    uint256 internal constant RELEASE_MAX_OPEN_ORDER_EXECUTION_BOUNTY_ASSETS = 250_000;
    uint256 internal constant RELEASE_POSITION_PROTECTION_TRIGGER_BOUNTY_ASSETS = 250_000;
    uint256 internal constant RELEASE_ADVERSE_CONFIDENCE_MULTIPLIER_BPS = 2500;
    uint256 internal constant RELEASE_BASKET_MAX_CONFIDENCE_RATIO_BPS = 25;
    uint256 internal constant RELEASE_MIN_ORDER_SETTLEMENT_DELAY = 2;
    uint256 internal constant RELEASE_MIN_OPEN_SLIPPAGE_TOLERANCE_BPS = 5;
    uint256 internal constant RELEASE_FAD_RUNWAY_SECONDS = 10 minutes;
    uint256 internal constant RELEASE_JUNIOR_MAINTENANCE_FEE_APR_BPS = 0;

    bytes32 internal constant PHASE_DEPLOYED = keccak256("deployed");
    bytes32 internal constant PHASE_SEEDED = keccak256("seeded");
    bytes32 internal constant PHASE_HANDOFF_PENDING = keccak256("handoff_pending");
    bytes32 internal constant PHASE_ACTIVE = keccak256("active");

    struct Deployment {
        address deployer;
        address owner;
        address protocolTreasury;
        address guardian;
        address settlementToken;
        MarginClearinghouse clearinghouse;
        CfdEngine engine;
        TerminalNavBookV2 terminalNavBook;
        address planner;
        CfdEngineSettlementSidecar settlementSidecar;
        CfdEngineAdmin engineAdmin;
        HousePoolRedemptionMathSidecar redemptionMathSidecar;
        HousePool housePool;
        TrancheVault seniorVault;
        TrancheVault juniorVault;
        CfdEngineAccountLens accountLens;
        CfdEngineLens engineLens;
        CfdOrderPolicyEvaluator orderPolicyEvaluator;
        CfdClosePreview closePreview;
        OrderRouterExecutionSidecar orderExecutionSidecar;
        OrderRouter router;
        OrderRouterLiquidationBatchSidecar liquidationBatchSidecar;
        OrderLifecycleBook lifecycleBook;
        PositionProtectionBook positionProtectionBook;
        PletherOracle oracle;
        OrderRouterAdmin routerAdmin;
        PerpsPublicLens publicLens;
        SettlementMonitorLens monitor;
        SettlementMonitorLensSidecar monitorSidecar;
        EmergencyPauseCoordinator emergencyCoordinator;
    }

    function run() external view {
        require(block.chainid == ARBITRUM_ONE_CHAIN_ID, "Unexpected chain id");
        bytes32 phase = keccak256(bytes(vm.envString("VERIFY_PHASE")));
        require(
            phase == PHASE_DEPLOYED || phase == PHASE_SEEDED || phase == PHASE_HANDOFF_PENDING || phase == PHASE_ACTIVE,
            "Invalid VERIFY_PHASE"
        );

        Deployment memory deployed = _loadDeployment();
        _verifyCode(deployed);
        _verifyCoreGraph(deployed);
        _verifyReleaseEconomics(deployed);
        _verifyGovernanceAndPhase(deployed, phase);

        console.log("Arbitrum One Perps release verification passed");
        console.log("Phase:", vm.envString("VERIFY_PHASE"));
        console.log("Engine:", address(deployed.engine));
        console.log("HousePool:", address(deployed.housePool));
        console.log("OrderRouter:", address(deployed.router));
        console.log("ProtocolTreasury:", deployed.engine.protocolTreasury());
        console.log("Owner (EngineAdmin):", deployed.engineAdmin.owner());
        console.log("Junior effective supply:", deployed.juniorVault.accruedTotalSupply());
        console.log("Junior pending fee shares:", deployed.juniorVault.pendingMaintenanceFeeShares());
    }

    /// @notice Additional read-only gate for an inactive atomic-synchronization release on Arbitrum One.
    /// @dev Invoke with --sig 'verifyOracleSynchronization()'. Missing fixture/hash is a failure, never a skip.
    function verifyOracleSynchronization() external view {
        require(block.chainid == ARBITRUM_ONE_CHAIN_ID, "Unexpected chain id");
        Deployment memory deployed = _loadDeployment();
        _verifyCode(deployed);
        _verifyCoreGraph(deployed);
        _verifyReleaseEconomics(deployed);
        _verifyGovernanceAndPhase(deployed, PHASE_DEPLOYED);
        require(!deployed.housePool.isTradingActive(), "Candidate trading must remain inactive");
        string memory fixture = vm.readFile(vm.envString("ORACLE_SYNC_FIXTURE"));
        bytes[] memory updateData = abi.decode(vm.parseJson(fixture, ".updateData"), (bytes[]));
        uint256 updateFee = deployed.oracle.getUpdateFee(updateData);
        uint256 executionFee = deployed.oracle.getOrderExecutionFee(updateData);
        require(
            executionFee == (deployed.oracle.isOracleFrozen() ? updateFee : 2 * updateFee),
            "Execution fee quote mismatch"
        );
        bytes32 expectedHash = vm.envBytes32("PERPS_EXECUTION_CONFIG_HASH");
        require(expectedHash != bytes32(0), "Missing execution config hash");
        require(deployed.lifecycleBook.currentExecutionConfigHash() == expectedHash, "Execution config hash mismatch");
        uint64 markTime = deployed.engine.lastMarkTime();
        for (uint256 i; i < 6; ++i) {
            require(
                deployed.oracle.pyth().getPriceUnsafe(deployed.oracle.pythFeedIds(i)).publishTime >= markTime,
                "Stored feed does not cover mark"
            );
        }
        console.log("Inactive Arbitrum One atomic oracle synchronization release verified at block:", block.number);
    }

    function _loadDeployment() internal view returns (Deployment memory deployed) {
        deployed.deployer = vm.envAddress("PERPS_DEPLOYER");
        deployed.owner = vm.envAddress("PERPS_OWNER");
        deployed.protocolTreasury = vm.envAddress("PERPS_TREASURY");
        deployed.guardian = vm.envAddress("PERPS_GUARDIAN");
        deployed.settlementToken = vm.envAddress("PERPS_SETTLEMENT_TOKEN");
        deployed.clearinghouse = MarginClearinghouse(vm.envAddress("PERPS_CLEARINGHOUSE"));
        deployed.engine = CfdEngine(vm.envAddress("PERPS_ENGINE"));
        deployed.terminalNavBook = TerminalNavBookV2(vm.envAddress("PERPS_TERMINAL_NAV_BOOK"));
        deployed.planner = vm.envAddress("PERPS_ENGINE_PLANNER");
        deployed.settlementSidecar = CfdEngineSettlementSidecar(vm.envAddress("PERPS_ENGINE_SETTLEMENT_SIDECAR"));
        deployed.engineAdmin = CfdEngineAdmin(vm.envAddress("PERPS_ENGINE_ADMIN"));
        deployed.redemptionMathSidecar =
            HousePoolRedemptionMathSidecar(vm.envAddress("PERPS_HOUSE_POOL_REDEMPTION_MATH_SIDECAR"));
        deployed.housePool = HousePool(vm.envAddress("PERPS_HOUSE_POOL"));
        deployed.seniorVault = TrancheVault(vm.envAddress("PERPS_SENIOR_VAULT"));
        deployed.juniorVault = TrancheVault(vm.envAddress("PERPS_JUNIOR_VAULT"));
        deployed.accountLens = CfdEngineAccountLens(vm.envAddress("PERPS_ACCOUNT_LENS"));
        deployed.engineLens = CfdEngineLens(vm.envAddress("PERPS_ENGINE_LENS"));
        deployed.orderPolicyEvaluator = CfdOrderPolicyEvaluator(vm.envAddress("PERPS_ORDER_POLICY_EVALUATOR"));
        deployed.closePreview = CfdClosePreview(vm.envAddress("PERPS_CLOSE_PREVIEW"));
        deployed.orderExecutionSidecar = OrderRouterExecutionSidecar(vm.envAddress("PERPS_ORDER_EXECUTION_SIDECAR"));
        deployed.router = OrderRouter(vm.envAddress("PERPS_ORDER_ROUTER"));
        deployed.liquidationBatchSidecar =
            OrderRouterLiquidationBatchSidecar(vm.envAddress("PERPS_LIQUIDATION_BATCH_SIDECAR"));
        deployed.lifecycleBook = OrderLifecycleBook(vm.envAddress("PERPS_ORDER_LIFECYCLE_BOOK"));
        deployed.positionProtectionBook = PositionProtectionBook(vm.envAddress("PERPS_POSITION_PROTECTION_BOOK"));
        deployed.oracle = PletherOracle(vm.envAddress("PERPS_ORACLE"));
        deployed.routerAdmin = OrderRouterAdmin(vm.envAddress("PERPS_ORDER_ROUTER_ADMIN"));
        deployed.publicLens = PerpsPublicLens(vm.envAddress("PERPS_PUBLIC_LENS"));
        deployed.monitor = SettlementMonitorLens(vm.envAddress("PERPS_SETTLEMENT_MONITOR_LENS"));
        deployed.monitorSidecar = SettlementMonitorLensSidecar(vm.envAddress("PERPS_SETTLEMENT_MONITOR_SIDECAR"));
        deployed.emergencyCoordinator = EmergencyPauseCoordinator(vm.envAddress("PERPS_EMERGENCY_COORDINATOR"));
    }

    function _verifyCode(
        Deployment memory deployed
    ) internal view {
        require(deployed.deployer != address(0), "Deployer is zero");
        require(deployed.owner != address(0), "Owner is zero");
        require(deployed.owner != deployed.deployer, "Owner must not be deployer");
        require(deployed.protocolTreasury != address(0), "Protocol treasury is zero");
        require(deployed.protocolTreasury != deployed.deployer, "Protocol treasury must not be deployer");
        require(deployed.guardian != address(0), "Guardian is zero");
        require(deployed.settlementToken == RELEASE_USDG, "Settlement token must be Arbitrum One USDG");
        _requireCode(deployed.settlementToken, "Settlement token has no code");
        _requireCode(address(deployed.clearinghouse), "Clearinghouse has no code");
        _requireCode(address(deployed.engine), "Engine has no code");
        _requireCode(address(deployed.engine.planningReader()), "Engine planning reader has no code");
        _requireCode(address(deployed.terminalNavBook), "Terminal NAV book has no code");
        _requireCode(deployed.planner, "Planner has no code");
        _requireCode(address(deployed.settlementSidecar), "Settlement sidecar has no code");
        _requireCode(address(deployed.engineAdmin), "Engine admin has no code");
        _requireCode(address(deployed.redemptionMathSidecar), "Redemption math sidecar has no code");
        _requireCode(address(deployed.housePool), "HousePool has no code");
        _requireCode(address(deployed.seniorVault), "Senior vault has no code");
        _requireCode(address(deployed.juniorVault), "Junior vault has no code");
        _requireCode(address(deployed.accountLens), "Account lens has no code");
        _requireCode(address(deployed.engineLens), "Engine lens has no code");
        _requireCode(address(deployed.engineLens.orderAdmissionValidator()), "Order admission validator has no code");
        _requireCode(address(deployed.orderPolicyEvaluator), "Order policy evaluator has no code");
        _requireCode(address(deployed.closePreview), "Close preview has no code");
        _requireCode(address(deployed.orderExecutionSidecar), "Order execution sidecar has no code");
        _requireCode(deployed.orderExecutionSidecar.recoverySidecar(), "Order recovery sidecar has no code");
        require(
            deployed.orderExecutionSidecar.recoverySidecar() == vm.envAddress("PERPS_ORDER_RECOVERY_SIDECAR"),
            "Order recovery sidecar mismatch"
        );
        _requireCode(address(deployed.router), "Router has no code");
        _requireCode(address(deployed.liquidationBatchSidecar), "Liquidation sidecar has no code");
        _requireCode(address(deployed.lifecycleBook), "Order lifecycle book has no code");
        _requireCode(address(deployed.positionProtectionBook), "Position protection book has no code");
        _requireCode(address(deployed.oracle), "Oracle has no code");
        _requireCode(address(deployed.routerAdmin), "Router admin has no code");
        _requireCode(address(deployed.publicLens), "Public lens has no code");
        _requireCode(address(deployed.monitor), "Settlement monitor has no code");
        _requireCode(address(deployed.monitorSidecar), "Settlement monitor sidecar has no code");
        _requireCode(address(deployed.emergencyCoordinator), "Emergency coordinator has no code");
        _requireCode(RELEASE_PYTH, "Release Pyth has no code");
    }

    function _verifyCoreGraph(
        Deployment memory deployed
    ) internal view {
        require(IERC20Metadata(deployed.settlementToken).decimals() == 6, "Settlement token decimals mismatch");
        require(
            keccak256(bytes(IERC20Metadata(deployed.settlementToken).name())) == keccak256("Global Dollar"),
            "Settlement token name mismatch"
        );
        require(
            keccak256(bytes(IERC20Metadata(deployed.settlementToken).symbol())) == keccak256("USDG"),
            "Settlement token symbol mismatch"
        );
        require(deployed.clearinghouse.settlementAsset() == deployed.settlementToken, "Clearinghouse asset mismatch");
        require(deployed.clearinghouse.engine() == address(deployed.engine), "Clearinghouse engine mismatch");
        require(
            address(deployed.engine.settlementToken()) == deployed.settlementToken, "Engine settlement token mismatch"
        );
        require(deployed.engine.protocolTreasury() == deployed.protocolTreasury, "Engine protocol treasury mismatch");
        require(
            address(deployed.engine.clearinghouse()) == address(deployed.clearinghouse), "Engine clearinghouse mismatch"
        );
        require(address(deployed.engine.pool()) == address(deployed.housePool), "Engine pool mismatch");
        require(address(deployed.engine.planner()) == deployed.planner, "Engine planner mismatch");
        require(
            address(deployed.engine.planningReader().ENGINE()) == address(deployed.engine),
            "Engine planning reader binding mismatch"
        );
        require(
            address(deployed.engine.settlementSidecar()) == address(deployed.settlementSidecar),
            "Engine settlement sidecar mismatch"
        );
        require(deployed.engine.admin() == address(deployed.engineAdmin), "Engine admin mismatch");
        require(
            address(deployed.engine.terminalNavBook()) == address(deployed.terminalNavBook), "Terminal NAV mismatch"
        );
        require(deployed.engine.orderRouter() == address(deployed.router), "Engine Router mismatch");
        require(deployed.settlementSidecar.ENGINE() == address(deployed.engine), "Settlement sidecar binding mismatch");
        require(address(deployed.engineAdmin.engine()) == address(deployed.engine), "Engine admin binding mismatch");
        require(deployed.terminalNavBook.ENGINE() == address(deployed.engine), "Terminal NAV engine mismatch");
        require(
            deployed.terminalNavBook.CAP_PRICE() == uint32(deployed.engine.CAP_PRICE()), "Terminal NAV cap mismatch"
        );
        require(deployed.terminalNavBook.SIZE_QUANTUM() == 1e20, "Position quantum mismatch");
        require(
            deployed.redemptionMathSidecar.implementationId() == keccak256("Plether.HousePoolRedemptionMathSidecar.v3"),
            "Redemption math implementation mismatch"
        );

        require(
            address(deployed.housePool.settlementToken()) == deployed.settlementToken,
            "HousePool settlement token mismatch"
        );
        require(address(deployed.housePool.ENGINE()) == address(deployed.engine), "HousePool engine mismatch");
        require(deployed.housePool.seniorVault() == address(deployed.seniorVault), "Senior vault mismatch");
        require(deployed.housePool.juniorVault() == address(deployed.juniorVault), "Junior vault mismatch");
        require(
            address(CfdEngineProtocolLens(address(deployed.housePool.ENGINE_PROTOCOL_LENS())).engineContract())
                == address(deployed.engine),
            "Protocol lens engine mismatch"
        );
        _verifyVault(deployed.seniorVault, deployed, true);
        _verifyVault(deployed.juniorVault, deployed, false);

        require(address(deployed.accountLens.engineContract()) == address(deployed.engine), "Account lens mismatch");
        require(deployed.engineLens.engine() == address(deployed.engine), "Engine lens mismatch");
        require(
            address(CfdOrderAdmissionValidator(address(deployed.engineLens.orderAdmissionValidator())).engine())
                == address(deployed.engine),
            "Order admission validator binding mismatch"
        );
        require(address(deployed.router.engine()) == address(deployed.engine), "Router engine mismatch");
        require(
            deployed.router.policyEvaluator() != address(deployed.closePreview),
            "Close preview must not be the router evaluator"
        );
        require(
            deployed.router.policyEvaluator() == address(deployed.orderPolicyEvaluator),
            "Router policy evaluator mismatch"
        );
        require(
            deployed.router.executionSidecar() == address(deployed.orderExecutionSidecar),
            "Router execution sidecar mismatch"
        );
        require(
            deployed.orderExecutionSidecar.SELF() == address(deployed.orderExecutionSidecar),
            "Execution sidecar self binding mismatch"
        );
        require(address(deployed.router.lifecycleBook()) == address(deployed.lifecycleBook), "Lifecycle book mismatch");
        require(deployed.lifecycleBook.ROUTER() == address(deployed.router), "Lifecycle Router mismatch");
        require(deployed.lifecycleBook.ENGINE() == address(deployed.engine), "Lifecycle Engine mismatch");
        require(
            deployed.lifecycleBook.CLEARINGHOUSE() == address(deployed.clearinghouse),
            "Lifecycle clearinghouse mismatch"
        );
        require(deployed.lifecycleBook.HOUSE_POOL() == address(deployed.housePool), "Lifecycle pool mismatch");
        require(deployed.lifecycleBook.currentExecutionConfigHash() != bytes32(0), "Execution config hash is zero");
        require(deployed.router.admin() == address(deployed.routerAdmin), "Router admin mismatch");
        require(address(deployed.router.pletherOracle()) == address(deployed.oracle), "Router oracle mismatch");
        require(
            deployed.router.liquidationBatchSidecar() == address(deployed.liquidationBatchSidecar),
            "Router sidecar mismatch"
        );
        require(
            address(deployed.router.positionProtectionBook()) == address(deployed.positionProtectionBook),
            "Position protection book mismatch"
        );
        require(
            address(deployed.lifecycleBook) != address(deployed.liquidationBatchSidecar)
                && address(deployed.lifecycleBook) != address(deployed.positionProtectionBook)
                && address(deployed.liquidationBatchSidecar) != address(deployed.positionProtectionBook),
            "Router helper contracts alias"
        );
        require(
            deployed.liquidationBatchSidecar.ROUTER() == address(deployed.router),
            "Liquidation sidecar binding mismatch"
        );
        require(deployed.positionProtectionBook.ROUTER() == address(deployed.router), "Protection Router mismatch");
        require(
            address(deployed.positionProtectionBook.ENGINE()) == address(deployed.engine), "Protection Engine mismatch"
        );
        require(address(deployed.oracle.engine()) == address(deployed.engine), "Oracle engine mismatch");
        require(address(deployed.oracle.housePool()) == address(deployed.housePool), "Oracle pool mismatch");
        require(address(deployed.oracle.pyth()) == RELEASE_PYTH, "Oracle Pyth mismatch");
        require(address(deployed.routerAdmin.router()) == address(deployed.router), "Router admin binding mismatch");

        require(
            address(deployed.publicLens.ACCOUNT_LENS()) == address(deployed.accountLens), "Public account lens mismatch"
        );
        require(address(deployed.publicLens.ENGINE()) == address(deployed.engine), "Public engine mismatch");
        require(address(deployed.publicLens.ORDER_ROUTER()) == address(deployed.router), "Public Router mismatch");
        require(address(deployed.publicLens.HOUSE_POOL()) == address(deployed.housePool), "Public pool mismatch");
        require(address(deployed.monitor.ROUTER()) == address(deployed.router), "Monitor Router mismatch");
        require(address(deployed.monitor.ENGINE()) == address(deployed.engine), "Monitor Engine mismatch");
        require(address(deployed.monitor.HOUSE_POOL()) == address(deployed.housePool), "Monitor pool mismatch");
        require(
            address(deployed.monitor.CLEARINGHOUSE()) == address(deployed.clearinghouse),
            "Monitor clearinghouse mismatch"
        );
        require(
            address(deployed.monitor.TERMINAL_NAV_BOOK()) == address(deployed.terminalNavBook), "Monitor NAV mismatch"
        );
        require(address(deployed.monitor.SENIOR_VAULT()) == address(deployed.seniorVault), "Monitor Senior mismatch");
        require(address(deployed.monitor.JUNIOR_VAULT()) == address(deployed.juniorVault), "Monitor Junior mismatch");
        require(
            address(deployed.monitor.settlementToken()) == deployed.settlementToken, "Monitor settlement token mismatch"
        );
        require(address(deployed.monitor.SIDECAR()) == address(deployed.monitorSidecar), "Monitor sidecar mismatch");
        require(deployed.monitorSidecar.MONITOR() == address(deployed.monitor), "Monitor sidecar binding mismatch");

        require(
            address(deployed.emergencyCoordinator.ROUTER_ADMIN()) == address(deployed.routerAdmin),
            "Emergency Router mismatch"
        );
        require(
            address(deployed.emergencyCoordinator.HOUSE_POOL()) == address(deployed.housePool),
            "Emergency pool mismatch"
        );
        require(deployed.housePool.pauser() == address(deployed.emergencyCoordinator), "HousePool pauser mismatch");
        require(deployed.routerAdmin.pauser() == address(deployed.emergencyCoordinator), "Router pauser mismatch");
    }

    function _verifyVault(
        TrancheVault vault,
        Deployment memory deployed,
        bool isSenior
    ) internal view {
        require(address(vault.POOL()) == address(deployed.housePool), "Vault pool mismatch");
        require(vault.IS_SENIOR() == isSenior, "Vault side mismatch");
        require(vault.asset() == deployed.settlementToken, "Vault asset mismatch");
        require(vault.supportsInterface(type(IAsyncTrancheVault).interfaceId), "Vault missing custom async interface");
        require(
            vault.supportsInterface(type(IAsyncTrancheVaultClaimableRedeem).interfaceId),
            "Vault missing claimable redeem interface"
        );
        require(vault.maintenanceFeeConfigActivationTime() == 0, "Outstanding fee proposal");
        (uint256 pendingAprBps, address pendingRecipient) = vault.pendingMaintenanceFeeConfig();
        require(pendingAprBps == 0 && pendingRecipient == address(0), "Pending fee config is not empty");
        if (isSenior) {
            require(vault.maintenanceFeeAprBps() == 0, "Senior fee is nonzero");
            require(vault.maintenanceFeeRecipient() == address(0), "Senior fee recipient is nonzero");
            require(vault.pendingMaintenanceFeeShares() == 0, "Senior pending fee shares are nonzero");
        } else {
            require(vault.maintenanceFeeAprBps() == RELEASE_JUNIOR_MAINTENANCE_FEE_APR_BPS, "Junior fee mismatch");
            require(vault.maintenanceFeeRecipient() == deployed.protocolTreasury, "Junior fee recipient mismatch");
            require(
                vault.accruedTotalSupply() == vault.totalSupply() + vault.pendingMaintenanceFeeShares(),
                "Junior supply mismatch"
            );
        }
    }

    function _verifyReleaseEconomics(
        Deployment memory deployed
    ) internal view {
        CfdTypes.RiskParams memory params;
        (
            params.vpiFactor,
            params.maxSkewRatio,
            params.maintMarginBps,
            params.initMarginBps,
            params.fadMarginBps,
            params.baseCarryBps,
            params.minBountyAssets,
            params.bountyBps,
            params.keeperShareBps,
            params.protocolShareBps
        ) = deployed.engine.riskParams();
        require(params.vpiFactor == 0.01e18, "VPI mismatch");
        require(params.maxSkewRatio == 0.4e18, "Maximum skew mismatch");
        require(params.maintMarginBps == 10, "Maintenance margin mismatch");
        require(params.initMarginBps == 30, "Initial margin mismatch");
        require(params.fadMarginBps == 200, "FAD mismatch");
        require(params.baseCarryBps == 500, "Base carry mismatch");
        require(params.minBountyAssets == 1e6, "Minimum liquidation charge mismatch");
        require(params.bountyBps == 10, "Liquidation charge mismatch");
        require(params.keeperShareBps == 5000, "Keeper share mismatch");
        require(params.protocolShareBps == 0, "Protocol share mismatch");
        require(deployed.engine.executionFeeBps() == 4, "Execution fee mismatch");
        require(deployed.engine.frozenCloseSpreadBps() == 50, "Frozen-close spread mismatch");
        require(
            deployed.engine.minOpenSlippageToleranceBps() == RELEASE_MIN_OPEN_SLIPPAGE_TOLERANCE_BPS,
            "Minimum open slippage tolerance mismatch"
        );
        require(deployed.engine.fadRunwaySeconds() == RELEASE_FAD_RUNWAY_SECONDS, "FAD runway mismatch");
        require(
            deployed.oracle.basketMaxConfidenceRatioBps() == RELEASE_BASKET_MAX_CONFIDENCE_RATIO_BPS,
            "Basket confidence mismatch"
        );
        require(
            deployed.oracle.minOrderSettlementDelay() == RELEASE_MIN_ORDER_SETTLEMENT_DELAY,
            "Minimum order settlement delay mismatch"
        );
        require(
            deployed.oracle.adverseConfidenceMultiplierBps() == RELEASE_ADVERSE_CONFIDENCE_MULTIPLIER_BPS,
            "Adverse multiplier mismatch"
        );
        require(deployed.router.maxPendingOrders() == RELEASE_MAX_PENDING_ORDERS, "Pending-order limit mismatch");
        require(
            deployed.router.minOpenNotionalAssets() == RELEASE_MIN_OPEN_NOTIONAL_ASSETS, "Opening notional mismatch"
        );
        require(
            deployed.router.maxExecutionWindowSeconds() == RELEASE_MAX_EXECUTION_WINDOW_SECONDS,
            "Execution window mismatch"
        );
        require(
            deployed.router.maxOpenOrderExecutionBountyAssets() == RELEASE_MAX_OPEN_ORDER_EXECUTION_BOUNTY_ASSETS,
            "Max open bounty mismatch"
        );
        require(
            deployed.router.positionProtectionTriggerBountyAssets()
                == RELEASE_POSITION_PROTECTION_TRIGGER_BOUNTY_ASSETS,
            "Protection trigger bounty mismatch"
        );
        require(deployed.housePool.maxSeniorExposureAssets() == RELEASE_MAX_SENIOR_EXPOSURE_ASSETS, "Exposure mismatch");
        require(deployed.housePool.maxSeniorShareBps() == RELEASE_MAX_SENIOR_SHARE_BPS, "Senior share mismatch");
    }

    function _verifyGovernanceAndPhase(
        Deployment memory deployed,
        bytes32 phase
    ) internal view {
        require(deployed.engineAdmin.riskConfigActivationTime() == 0, "Outstanding Engine risk proposal");
        require(deployed.engineAdmin.calendarConfigActivationTime() == 0, "Outstanding Engine calendar proposal");
        require(deployed.engineAdmin.freshnessConfigActivationTime() == 0, "Outstanding Engine freshness proposal");
        require(deployed.routerAdmin.oracleConfigActivationTime() == 0, "Outstanding Router oracle proposal");
        require(deployed.housePool.poolConfigActivationTime() == 0, "Outstanding HousePool proposal");
        require(deployed.routerAdmin.routerConfigActivationTime() == 0, "Outstanding Router proposal");

        if (phase == PHASE_DEPLOYED) {
            _requireAllOwnedBy(deployed, deployed.deployer, address(0));
            require(
                deployed.emergencyCoordinator.guardian() == address(0), "Guardian must be disabled in deployed phase"
            );
            require(!deployed.housePool.seniorSeedInitialized(), "Senior seed already initialized");
            require(!deployed.housePool.juniorSeedInitialized(), "Junior seed already initialized");
            require(deployed.juniorVault.pendingMaintenanceFeeShares() == 0, "Pre-seed Junior fee shares are nonzero");
            require(!deployed.housePool.isTradingActive(), "Trading active in deployed phase");
            return;
        }

        require(deployed.housePool.seniorSeedInitialized(), "Senior seed missing");
        require(deployed.housePool.juniorSeedInitialized(), "Junior seed missing");
        require(deployed.seniorVault.seedShareFloor() != 0, "Senior seed floor missing");
        require(deployed.juniorVault.seedShareFloor() != 0, "Junior seed floor missing");
        require(
            deployed.seniorVault.seedReceiver() == vm.envAddress("SENIOR_SEED_RECEIVER"), "Senior receiver mismatch"
        );
        require(
            deployed.juniorVault.seedReceiver() == vm.envAddress("JUNIOR_SEED_RECEIVER"), "Junior receiver mismatch"
        );
        require(deployed.housePool.seniorPrincipal() >= RELEASE_SENIOR_SEED_ASSETS, "Senior seed backing mismatch");
        require(deployed.housePool.juniorPrincipal() >= RELEASE_JUNIOR_SEED_ASSETS, "Junior seed backing mismatch");
        require(deployed.emergencyCoordinator.guardian() == deployed.guardian, "Guardian mismatch");

        if (phase == PHASE_SEEDED) {
            _requireAllOwnedBy(deployed, deployed.deployer, address(0));
            require(!deployed.housePool.isTradingActive(), "Trading active in seeded phase");
        } else if (phase == PHASE_HANDOFF_PENDING) {
            _requireAllHandoffInitiated(deployed, deployed.deployer, deployed.owner);
        } else {
            _requireAllOwnedBy(deployed, deployed.owner, address(0));
            require(deployed.housePool.isTradingActive(), "Trading is not active");
            require(!deployed.housePool.paused(), "HousePool is paused");
            require(!deployed.housePool.lpEpochSettlementPaused(), "LP settlement is paused");
            require(!deployed.routerAdmin.paused(), "Router is paused");
        }
    }

    function _requireAllOwnedBy(
        Deployment memory deployed,
        address expectedOwner,
        address expectedPendingOwner
    ) internal view {
        _requireOwnership(
            Ownable2Step(address(deployed.clearinghouse)), expectedOwner, expectedPendingOwner, "Clearinghouse"
        );
        _requireOwnership(Ownable2Step(address(deployed.engine)), expectedOwner, expectedPendingOwner, "Engine");
        _requireOwnership(
            Ownable2Step(address(deployed.engineAdmin)), expectedOwner, expectedPendingOwner, "EngineAdmin"
        );
        _requireOwnership(Ownable2Step(address(deployed.housePool)), expectedOwner, expectedPendingOwner, "HousePool");
        _requireOwnership(
            Ownable2Step(address(deployed.routerAdmin)), expectedOwner, expectedPendingOwner, "RouterAdmin"
        );
        _requireOwnership(
            Ownable2Step(address(deployed.emergencyCoordinator)), expectedOwner, expectedPendingOwner, "Coordinator"
        );
    }

    function _requireAllHandoffInitiated(
        Deployment memory deployed,
        address deployer,
        address targetOwner
    ) internal view {
        _requireHandoffState(Ownable2Step(address(deployed.clearinghouse)), deployer, targetOwner, "Clearinghouse");
        _requireHandoffState(Ownable2Step(address(deployed.engine)), deployer, targetOwner, "Engine");
        _requireHandoffState(Ownable2Step(address(deployed.engineAdmin)), deployer, targetOwner, "EngineAdmin");
        _requireHandoffState(Ownable2Step(address(deployed.housePool)), deployer, targetOwner, "HousePool");
        _requireHandoffState(Ownable2Step(address(deployed.routerAdmin)), deployer, targetOwner, "RouterAdmin");
        _requireHandoffState(Ownable2Step(address(deployed.emergencyCoordinator)), deployer, targetOwner, "Coordinator");
    }

    function _requireOwnership(
        Ownable2Step target,
        address expectedOwner,
        address expectedPendingOwner,
        string memory label
    ) internal view {
        require(target.owner() == expectedOwner, string.concat(label, " owner mismatch"));
        require(target.pendingOwner() == expectedPendingOwner, string.concat(label, " pending owner mismatch"));
    }

    function _requireHandoffState(
        Ownable2Step target,
        address deployer,
        address targetOwner,
        string memory label
    ) internal view {
        bool pending = target.owner() == deployer && target.pendingOwner() == targetOwner;
        bool accepted = target.owner() == targetOwner && target.pendingOwner() == address(0);
        require(pending || accepted, string.concat(label, " handoff state invalid"));
    }

    function _requireCode(
        address target,
        string memory message
    ) internal view {
        require(target != address(0) && target.code.length != 0, message);
    }

}
