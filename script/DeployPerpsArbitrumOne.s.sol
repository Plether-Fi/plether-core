// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {CfdClosePreview} from "@plether/perps/CfdClosePreview.sol";
import {CfdEngine} from "@plether/perps/CfdEngine.sol";
import {CfdEngineAccountLens} from "@plether/perps/CfdEngineAccountLens.sol";
import {CfdEngineAdmin} from "@plether/perps/CfdEngineAdmin.sol";
import {CfdEngineLens} from "@plether/perps/CfdEngineLens.sol";
import {CfdEnginePlanner} from "@plether/perps/CfdEnginePlanner.sol";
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
import {SettlementMonitorLens} from "@plether/perps/SettlementMonitorLens.sol";
import {SettlementMonitorLensSidecar} from "@plether/perps/SettlementMonitorLensSidecar.sol";
import {TerminalNavBookV2} from "@plether/perps/TerminalNavBookV2.sol";
import {TrancheVault} from "@plether/perps/TrancheVault.sol";
import {IAsyncTrancheVault} from "@plether/perps/interfaces/IAsyncTrancheVault.sol";
import {IAsyncTrancheVaultClaimableRedeem} from "@plether/perps/interfaces/IAsyncTrancheVaultClaimableRedeem.sol";
import "forge-std/Script.sol";

/// @dev Minimal deployment-time compatibility surface for async LP vaults.
interface IAsyncTrancheVaultMainnetDeploymentView {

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
interface IPositionProtectionBookMainnetDeploymentView {

    function ROUTER() external view returns (address);
    function ENGINE() external view returns (address);

}

/// @dev Release-only constructor wrapper for the Arbitrum One Engine's initial release defaults.
///      Later changes flow exclusively through the 72-hour CfdEngineAdmin proposal/finalization path.
contract ArbitrumOneReleaseEngine is CfdEngine {

    constructor(
        address settlementToken_,
        address clearinghouse_,
        uint256 capPrice_,
        CfdTypes.RiskParams memory riskParams_,
        uint256 frozenCloseSpreadBps_
    ) CfdEngine(settlementToken_, clearinghouse_, capPrice_, riskParams_, frozenCloseSpreadBps_) {
        minOpenSlippageToleranceBps = 5;
        fadRunwaySeconds = 10 minutes;
    }

}

/// @dev Release-only constructor wrapper for the Arbitrum One HousePool capacity bounds.
contract ArbitrumOneReleaseHousePool is HousePool {

    constructor(
        address settlementToken,
        address engine,
        address redemptionMathSidecar
    ) HousePool(settlementToken, engine, redemptionMathSidecar) {
        poolConfig.maxSeniorExposureAssets = 40_000_000e6;
        poolConfig.maxSeniorShareBps = 8000;
        _validatePoolConfig(poolConfig);
    }

}

/// @dev Release-only constructor wrapper for the Arbitrum One PletherOracle policy defaults.
contract ArbitrumOneReleaseOracle is PletherOracle {

    constructor(
        address engine,
        address housePool,
        address pyth,
        bytes32[] memory feedIds,
        uint256[] memory quantities,
        uint256[] memory basePrices,
        bool[] memory inversions
    ) PletherOracle(engine, housePool, pyth, feedIds, quantities, basePrices, inversions) {
        basketMaxConfidenceRatioBps = 25;
        adverseConfidenceMultiplierBps = 2500;
        minOrderSettlementDelay = 2;
    }

}

/// @dev Release-only constructor wrapper for the Arbitrum One OrderRouter limits and keeper bounties.
contract ArbitrumOneReleaseRouter is OrderRouter {

    constructor(
        address engine,
        address engineLens,
        address housePool,
        address pletherOracle_,
        address keeperSidecar,
        address policyEvaluator,
        address executionSidecar,
        address lifecycleBook
    )
        OrderRouter(
            engine,
            engineLens,
            housePool,
            pletherOracle_,
            keeperSidecar,
            policyEvaluator,
            executionSidecar,
            lifecycleBook
        )
    {
        minOpenNotionalAssets = 1000e6;
        maxExecutionWindowSeconds = 30;
        maxPendingOrders = 2;
        maxOpenOrderExecutionBountyAssets = 250_000;
        positionProtectionTriggerBountyAssets = 250_000;
    }

}

/// @notice Deploys and wires an inactive Plether Perps stack on Arbitrum One (chainId 42161) using canonical Paxos USDG.
/// @dev Sets `PERPS_TREASURY` before deploying `TrancheVault` so Junior's deployment-time fee-recipient snapshot binds
///      the production treasury rather than the deployer EOA. Trading starts inactive and emergency guardian starts
///      disabled; run `BootstrapPerpsArbitrumOne` for seeding, guardian setup, activation, and Ownable2Step multisig
///      handoff across all six ownable contracts.
contract DeployPerpsArbitrumOne is Script {

    uint256 internal constant ARBITRUM_ONE_CHAIN_ID = 42_161;
    address internal constant USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address internal constant PYTH = 0xff1a0f4744e8582DF1aE09D5611b887B6a12925C;
    uint32 internal constant CAP_PRICE = 2e8;
    uint256 internal constant FROZEN_CLOSE_SPREAD_BPS = 50;
    uint256 internal constant JUNIOR_MAINTENANCE_FEE_APR_BPS = 0;

    bytes4 internal constant ERC165_INTERFACE_ID = 0x01ffc9a7;
    bytes4 internal constant ERC7540_OPERATOR_INTERFACE_ID = 0xe3bc4e65;
    bytes4 internal constant ERC7575_INTERFACE_ID = 0x2f0a18c5;
    bytes4 internal constant ERC7575_SHARE_INTERFACE_ID = 0xf815c03d;
    bytes4 internal constant ERC7540_DEPOSIT_INTERFACE_ID = 0xce3bbe50;
    bytes4 internal constant ERC7540_REDEEM_INTERFACE_ID = 0x620ee8e4;

    bytes32 internal constant PYTH_EUR_USD = 0xa995d00bb36a63cef7fd2c287dc105fc8f3d93779f062f09551b0af3e81ec30b;
    bytes32 internal constant PYTH_USD_JPY = 0xef2c98c804ba503c6a707e38be4dfbb16683775f195b091252bf24693042fd52;
    bytes32 internal constant PYTH_GBP_USD = 0x84c2dde9633d93d1bcad84e7dc41c9d56578b7ec52fabedc1f335d673df0a7c1;
    bytes32 internal constant PYTH_USD_CAD = 0x3112b03a41c910ed446852aacf67118cb1bec67b2cd0b9a214c58cc0eaa2ecca;
    bytes32 internal constant PYTH_USD_SEK = 0x8ccb376aa871517e807358d4e3cf0bc7fe4950474dbe6c9ffc21ef64e43fc676;
    bytes32 internal constant PYTH_USD_CHF = 0x0b1e3297e69f162877b577b0d6a47a0d63b2392bc8499e6540da4187a63e28f8;

    uint256 internal constant WEIGHT_EUR = 576 * 10 ** 15;
    uint256 internal constant WEIGHT_JPY = 136 * 10 ** 15;
    uint256 internal constant WEIGHT_GBP = 119 * 10 ** 15;
    uint256 internal constant WEIGHT_CAD = 91 * 10 ** 15;
    uint256 internal constant WEIGHT_SEK = 42 * 10 ** 15;
    uint256 internal constant WEIGHT_CHF = 36 * 10 ** 15;

    uint256 internal constant BASE_EUR_USD = 117_500_000;
    uint256 internal constant BASE_JPY_USD = 638_000;
    uint256 internal constant BASE_GBP_USD = 134_480_000;
    uint256 internal constant BASE_CAD_USD = 72_880_000;
    uint256 internal constant BASE_SEK_USD = 10_860_000;
    uint256 internal constant BASE_CHF_USD = 126_100_000;

    struct DeployedContracts {
        address settlementToken;
        MarginClearinghouse clearinghouse;
        CfdEngine engine;
        TerminalNavBookV2 terminalNavBook;
        CfdEnginePlanner planner;
        CfdEngineSettlementSidecar settlementSidecar;
        CfdEngineAdmin engineAdmin;
        HousePoolRedemptionMathSidecar housePoolRedemptionMathSidecar;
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
        address positionProtectionBook;
        OrderLifecycleBook lifecycleBook;
        address pletherOracle;
        address routerAdmin;
        PerpsPublicLens publicLens;
        SettlementMonitorLens settlementMonitorLens;
        SettlementMonitorLensSidecar settlementMonitorLensSidecar;
        EmergencyPauseCoordinator emergencyPauseCoordinator;
    }

    function run() external returns (DeployedContracts memory deployed) {
        require(block.chainid == ARBITRUM_ONE_CHAIN_ID, "Expected Arbitrum One chain id 42161");

        uint256 privateKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(privateKey);
        address protocolTreasury = vm.envAddress("PERPS_TREASURY");
        _validateDeployerInputs(deployer, protocolTreasury);

        _verifyExternalDependencies();

        console.log("Deploying Plether perps to Arbitrum One");
        console.log("Deployer:", deployer);
        console.log("Protocol treasury:", protocolTreasury);
        console.log("Settlement token (USDG):", USDG);
        console.log("Pyth:", PYTH);

        vm.startBroadcast(privateKey);

        deployed.settlementToken = USDG;
        deployed.clearinghouse = new MarginClearinghouse(USDG);
        deployed.engine = new ArbitrumOneReleaseEngine(
            USDG, address(deployed.clearinghouse), CAP_PRICE, _riskParams(), FROZEN_CLOSE_SPREAD_BPS
        );
        deployed.engine.setProtocolTreasury(protocolTreasury);
        require(deployed.engine.protocolTreasury() == protocolTreasury, "Engine protocol treasury mismatch");

        deployed.terminalNavBook = new TerminalNavBookV2(address(deployed.engine), CAP_PRICE);
        deployed.engine.setTerminalNavBook(address(deployed.terminalNavBook));
        require(
            address(deployed.engine.terminalNavBook()) == address(deployed.terminalNavBook),
            "Engine terminal NAV book mismatch"
        );

        deployed.planner = new CfdEnginePlanner();
        deployed.settlementSidecar = new CfdEngineSettlementSidecar(address(deployed.engine));
        deployed.engineAdmin = new CfdEngineAdmin(address(deployed.engine), deployer);
        deployed.engine
            .setDependencies(
                address(deployed.planner), address(deployed.settlementSidecar), address(deployed.engineAdmin)
            );

        deployed.housePoolRedemptionMathSidecar = new HousePoolRedemptionMathSidecar();
        require(
            address(deployed.housePoolRedemptionMathSidecar).code.length > 0,
            "HousePool redemption math sidecar has no code"
        );
        require(
            deployed.housePoolRedemptionMathSidecar.implementationId()
                == keccak256("Plether.HousePoolRedemptionMathSidecar.v3"),
            "HousePool redemption math sidecar ID mismatch"
        );
        deployed.housePool = new ArbitrumOneReleaseHousePool(
            USDG, address(deployed.engine), address(deployed.housePoolRedemptionMathSidecar)
        );
        deployed.seniorVault = new TrancheVault(
            IERC20(USDG), address(deployed.housePool), true, "Plether Senior LP", "psLP", 0, address(0)
        );
        deployed.housePool.setSeniorVault(address(deployed.seniorVault));

        address juniorFeeRecipient = deployed.engine.protocolTreasury();
        require(juniorFeeRecipient == protocolTreasury, "Protocol treasury snapshot mismatch");
        deployed.juniorVault = new TrancheVault(
            IERC20(USDG),
            address(deployed.housePool),
            false,
            "Plether Junior LP",
            "pjLP",
            JUNIOR_MAINTENANCE_FEE_APR_BPS,
            juniorFeeRecipient
        );

        deployed.housePool.setJuniorVault(address(deployed.juniorVault));
        _verifyAsyncVaultPair(deployed.housePool, deployed.seniorVault, deployed.juniorVault, USDG, protocolTreasury);
        deployed.engine.setPool(address(deployed.housePool));

        deployed.accountLens = new CfdEngineAccountLens(address(deployed.engine));
        deployed.engineLens = new CfdEngineLens(address(deployed.engine));
        address admissionValidator = address(deployed.engineLens.orderAdmissionValidator());
        require(admissionValidator.code.length > 0, "Order admission validator has no code");
        require(
            address(CfdOrderAdmissionValidator(admissionValidator).engine()) == address(deployed.engine),
            "Order admission validator Engine mismatch"
        );
        deployed.pletherOracle = address(
            new ArbitrumOneReleaseOracle(
                address(deployed.engine),
                address(deployed.housePool),
                PYTH,
                _pythFeedIds(),
                _quantities(),
                _basePrices(),
                _inversions()
            )
        );
        deployed.orderPolicyEvaluator = new CfdOrderPolicyEvaluator();
        deployed.closePreview = new CfdClosePreview();
        require(address(deployed.closePreview).code.length > 0, "Close preview has no code");
        deployed.orderExecutionSidecar = new OrderRouterExecutionSidecar();
        uint64 routerDependencyNonce = vm.getNonce(deployer);
        address expectedRouter = vm.computeCreateAddress(deployer, uint256(routerDependencyNonce) + 2);
        deployed.lifecycleBook = new OrderLifecycleBook(
            expectedRouter, address(deployed.engine), address(deployed.clearinghouse), address(deployed.housePool)
        );
        deployed.liquidationBatchSidecar = new OrderRouterLiquidationBatchSidecar(expectedRouter);
        require(
            PletherOracle(deployed.pletherOracle).adverseConfidenceMultiplierBps() == 2500,
            "Unexpected initial adverse multiplier"
        );
        deployed.router = new ArbitrumOneReleaseRouter(
            address(deployed.engine),
            address(deployed.engineLens),
            address(deployed.housePool),
            deployed.pletherOracle,
            address(deployed.liquidationBatchSidecar),
            address(deployed.orderPolicyEvaluator),
            address(deployed.orderExecutionSidecar),
            address(deployed.lifecycleBook)
        );
        require(address(deployed.router) == expectedRouter, "OrderRouter CREATE address mismatch");
        deployed.positionProtectionBook = _verifyPositionProtectionBook(deployed.router, deployed.engine);
        deployed.routerAdmin = deployed.router.admin();
        _verifyInitialReleaseConfig(deployed.housePool, deployed.router, OrderRouterAdmin(deployed.routerAdmin));

        deployed.engine.setOrderRouter(address(deployed.router));
        deployed.clearinghouse.setEngine(address(deployed.engine));
        require(deployed.engine.orderRouter() == address(deployed.router), "Engine OrderRouter mismatch");
        OrderLifecycleBook verifiedLifecycleBook = _verifyOrderStack(
            deployed.engine,
            deployed.clearinghouse,
            deployed.housePool,
            deployed.orderPolicyEvaluator,
            deployed.orderExecutionSidecar,
            deployed.router
        );
        require(
            address(verifiedLifecycleBook) == address(deployed.lifecycleBook), "OrderRouter lifecycle book mismatch"
        );
        require(
            address(PletherOracle(deployed.pletherOracle).engine()) == address(deployed.engine),
            "PletherOracle Engine mismatch"
        );
        require(
            address(PletherOracle(deployed.pletherOracle).housePool()) == address(deployed.housePool),
            "PletherOracle HousePool mismatch"
        );

        deployed.publicLens = new PerpsPublicLens(
            address(deployed.accountLens),
            address(deployed.engine),
            address(deployed.router),
            address(deployed.housePool)
        );
        deployed.settlementMonitorLens = new SettlementMonitorLens(address(deployed.router));
        deployed.settlementMonitorLensSidecar = deployed.settlementMonitorLens.SIDECAR();
        require(
            address(deployed.settlementMonitorLensSidecar).code.length > 0, "SettlementMonitorLens Sidecar has no code"
        );
        require(
            address(deployed.settlementMonitorLens.ROUTER()) == address(deployed.router),
            "SettlementMonitorLens Router mismatch"
        );
        require(
            address(deployed.settlementMonitorLens.ENGINE()) == address(deployed.engine),
            "SettlementMonitorLens Engine mismatch"
        );
        require(
            address(deployed.settlementMonitorLens.HOUSE_POOL()) == address(deployed.housePool),
            "SettlementMonitorLens HousePool mismatch"
        );
        require(
            address(deployed.settlementMonitorLens.ENGINE_PROTOCOL_LENS())
                == address(deployed.housePool.ENGINE_PROTOCOL_LENS()),
            "SettlementMonitorLens ProtocolLens mismatch"
        );
        require(
            address(deployed.settlementMonitorLens.CLEARINGHOUSE()) == address(deployed.clearinghouse),
            "SettlementMonitorLens Clearinghouse mismatch"
        );
        require(
            address(deployed.settlementMonitorLens.TERMINAL_NAV_BOOK()) == address(deployed.terminalNavBook),
            "SettlementMonitorLens TerminalNavBook mismatch"
        );
        require(
            address(deployed.settlementMonitorLens.SENIOR_VAULT()) == address(deployed.seniorVault),
            "SettlementMonitorLens SeniorVault mismatch"
        );
        require(
            address(deployed.settlementMonitorLens.JUNIOR_VAULT()) == address(deployed.juniorVault),
            "SettlementMonitorLens JuniorVault mismatch"
        );
        require(
            address(deployed.settlementMonitorLens.settlementToken()) == USDG,
            "SettlementMonitorLens settlement token mismatch"
        );
        require(
            deployed.settlementMonitorLensSidecar.MONITOR() == address(deployed.settlementMonitorLens),
            "SettlementMonitorLens Sidecar monitor mismatch"
        );

        deployed.emergencyPauseCoordinator =
            new EmergencyPauseCoordinator(deployed.routerAdmin, address(deployed.housePool), deployer);
        require(address(deployed.emergencyPauseCoordinator).code.length > 0, "Emergency coordinator has no code");
        require(
            address(deployed.emergencyPauseCoordinator.ROUTER_ADMIN()) == deployed.routerAdmin,
            "Emergency coordinator RouterAdmin mismatch"
        );
        require(
            address(deployed.emergencyPauseCoordinator.HOUSE_POOL()) == address(deployed.housePool),
            "Emergency coordinator HousePool mismatch"
        );
        require(deployed.emergencyPauseCoordinator.owner() == deployer, "Emergency coordinator owner mismatch");
        require(deployed.emergencyPauseCoordinator.guardian() == address(0), "Emergency guardian must start disabled");
        require(
            deployed.emergencyPauseCoordinator.ROUTER_ADMIN().riskOffOrderCutoff() == 0,
            "Unexpected initial risk-off cutoff"
        );
        require(!deployed.emergencyPauseCoordinator.ROUTER_ADMIN().paused(), "OrderRouterAdmin unexpectedly paused");
        require(!deployed.emergencyPauseCoordinator.HOUSE_POOL().paused(), "HousePool unexpectedly paused");
        require(
            !deployed.emergencyPauseCoordinator.HOUSE_POOL().lpEpochSettlementPaused(),
            "LP epoch settlement unexpectedly paused"
        );

        deployed.housePool.setPauser(address(deployed.emergencyPauseCoordinator));
        deployed.emergencyPauseCoordinator.ROUTER_ADMIN().setPauser(address(deployed.emergencyPauseCoordinator));
        require(
            deployed.housePool.pauser() == address(deployed.emergencyPauseCoordinator),
            "HousePool emergency coordinator mismatch"
        );
        require(
            deployed.emergencyPauseCoordinator.ROUTER_ADMIN().pauser() == address(deployed.emergencyPauseCoordinator),
            "OrderRouterAdmin emergency coordinator mismatch"
        );

        _verifyInitialOwnership(deployed, deployer);

        vm.stopBroadcast();

        _logDeployment(deployed);
        console.log("Trading remains inactive until junior and senior seed positions are initialized,");
        console.log("guardian is configured, Ownable2Step multisig handoff is completed,");
        console.log("and HousePool.activateTrading() is called.");
    }

    function _validateDeployerInputs(
        address deployer,
        address protocolTreasury
    ) internal pure {
        require(protocolTreasury != address(0), "PERPS_TREASURY is zero");
        require(protocolTreasury != deployer, "PERPS_TREASURY must not be deployer");
    }

    function _verifyExternalDependencies() internal view {
        require(PYTH.code.length > 0, "Pyth has no code");
        require(USDG.code.length > 0, "USDG has no code");
        require(IERC20Metadata(USDG).decimals() == 6, "USDG decimals mismatch");
        require(keccak256(bytes(IERC20Metadata(USDG).name())) == keccak256("Global Dollar"), "USDG name mismatch");
        require(keccak256(bytes(IERC20Metadata(USDG).symbol())) == keccak256("USDG"), "USDG symbol mismatch");
    }

    function _verifyInitialOwnership(
        DeployedContracts memory deployed,
        address deployer
    ) internal view {
        require(deployed.clearinghouse.owner() == deployer, "Clearinghouse owner mismatch");
        require(deployed.clearinghouse.pendingOwner() == address(0), "Clearinghouse pending owner nonzero");
        require(deployed.engine.owner() == deployer, "Engine owner mismatch");
        require(deployed.engine.pendingOwner() == address(0), "Engine pending owner nonzero");
        require(deployed.engineAdmin.owner() == deployer, "EngineAdmin owner mismatch");
        require(deployed.engineAdmin.pendingOwner() == address(0), "EngineAdmin pending owner nonzero");
        require(deployed.housePool.owner() == deployer, "HousePool owner mismatch");
        require(deployed.housePool.pendingOwner() == address(0), "HousePool pending owner nonzero");
        require(OrderRouterAdmin(deployed.routerAdmin).owner() == deployer, "RouterAdmin owner mismatch");
        require(
            OrderRouterAdmin(deployed.routerAdmin).pendingOwner() == address(0), "RouterAdmin pending owner nonzero"
        );
        require(deployed.emergencyPauseCoordinator.owner() == deployer, "Coordinator owner mismatch");
        require(deployed.emergencyPauseCoordinator.pendingOwner() == address(0), "Coordinator pending owner nonzero");
    }

    function _riskParams() internal pure returns (CfdTypes.RiskParams memory) {
        return CfdTypes.RiskParams({
            vpiFactor: 0.01e18,
            maxSkewRatio: 0.4e18,
            maintMarginBps: 10,
            initMarginBps: 30,
            fadMarginBps: 200,
            baseCarryBps: 500,
            minBountyAssets: 1e6,
            bountyBps: 10,
            keeperShareBps: 5000,
            protocolShareBps: 0
        });
    }

    function _verifyInitialReleaseConfig(
        HousePool housePool,
        OrderRouter router,
        OrderRouterAdmin routerAdmin
    ) internal view {
        CfdEngine engine = CfdEngine(address(housePool.ENGINE()));
        require(engine.minOpenSlippageToleranceBps() == 5, "Initial minimum open slippage tolerance mismatch");
        require(engine.fadRunwaySeconds() == 10 minutes, "Initial FAD runway mismatch");
        require(CfdEngineAdmin(engine.admin()).riskConfigActivationTime() == 0, "Unexpected initial Engine proposal");
        require(housePool.maxSeniorExposureAssets() == 40_000_000e6, "Initial maximum senior exposure mismatch");
        require(housePool.maxSeniorShareBps() == 8000, "Initial maximum senior share mismatch");
        require(housePool.poolConfigActivationTime() == 0, "Unexpected initial HousePool proposal");
        require(router.minOpenNotionalAssets() == 1000e6, "Initial opening notional mismatch");
        require(router.maxExecutionWindowSeconds() == 30, "Initial execution window mismatch");
        require(router.maxOpenOrderExecutionBountyAssets() == 250_000, "Initial max open bounty mismatch");
        require(router.positionProtectionTriggerBountyAssets() == 250_000, "Initial protection trigger bounty mismatch");
        require(router.pletherOracle().minOrderSettlementDelay() == 2, "Initial order settlement delay mismatch");
        require(router.pletherOracle().adverseConfidenceMultiplierBps() == 2500, "Initial adverse multiplier mismatch");
        require(router.pletherOracle().basketMaxConfidenceRatioBps() == 25, "Initial basket confidence mismatch");
        require(router.maxPendingOrders() == 2, "Initial pending-order limit mismatch");
        require(routerAdmin.routerConfigActivationTime() == 0, "Unexpected initial Router proposal");
    }

    function _pythFeedIds() internal pure returns (bytes32[] memory feedIds) {
        feedIds = new bytes32[](6);
        feedIds[0] = PYTH_EUR_USD;
        feedIds[1] = PYTH_USD_JPY;
        feedIds[2] = PYTH_GBP_USD;
        feedIds[3] = PYTH_USD_CAD;
        feedIds[4] = PYTH_USD_SEK;
        feedIds[5] = PYTH_USD_CHF;
    }

    function _quantities() internal pure returns (uint256[] memory quantities) {
        quantities = new uint256[](6);
        quantities[0] = WEIGHT_EUR;
        quantities[1] = WEIGHT_JPY;
        quantities[2] = WEIGHT_GBP;
        quantities[3] = WEIGHT_CAD;
        quantities[4] = WEIGHT_SEK;
        quantities[5] = WEIGHT_CHF;
    }

    function _basePrices() internal pure returns (uint256[] memory basePrices) {
        basePrices = new uint256[](6);
        basePrices[0] = BASE_EUR_USD;
        basePrices[1] = BASE_JPY_USD;
        basePrices[2] = BASE_GBP_USD;
        basePrices[3] = BASE_CAD_USD;
        basePrices[4] = BASE_SEK_USD;
        basePrices[5] = BASE_CHF_USD;
    }

    function _inversions() internal pure returns (bool[] memory inversions) {
        inversions = new bool[](6);
        inversions[1] = true;
        inversions[3] = true;
        inversions[4] = true;
        inversions[5] = true;
    }

    function _verifyPositionProtectionBook(
        OrderRouter router,
        CfdEngine engine
    ) internal view returns (address book) {
        book = address(router.positionProtectionBook());
        require(book != address(0), "PositionProtectionBook is not wired");
        require(book.code.length > 0, "PositionProtectionBook has no code");
        address sidecar = router.liquidationBatchSidecar();
        require(sidecar != address(0), "OrderRouter sidecar is not wired");
        require(sidecar.code.length > 0, "OrderRouter sidecar has no code");
        require(sidecar != book, "OrderRouter sidecar aliases PositionProtectionBook");
        require(
            OrderRouterLiquidationBatchSidecar(sidecar).ROUTER() == address(router),
            "OrderRouter sidecar router mismatch"
        );
        IPositionProtectionBookMainnetDeploymentView candidate = IPositionProtectionBookMainnetDeploymentView(book);
        require(candidate.ROUTER() == address(router), "PositionProtectionBook router mismatch");
        require(candidate.ENGINE() == address(engine), "PositionProtectionBook engine mismatch");
    }

    function _verifyOrderStack(
        CfdEngine engine,
        MarginClearinghouse clearinghouse,
        HousePool housePool,
        CfdOrderPolicyEvaluator orderPolicyEvaluator,
        OrderRouterExecutionSidecar orderExecutionSidecar,
        OrderRouter router
    ) internal view returns (OrderLifecycleBook lifecycleBook) {
        require(address(engine.terminalNavBook()) != address(0), "Engine terminal NAV book unset");
        require(address(engine.pool()) == address(housePool), "Engine HousePool mismatch");
        require(address(housePool.ENGINE()) == address(engine), "HousePool Engine mismatch");
        require(address(engine.clearinghouse()) == address(clearinghouse), "Engine Clearinghouse mismatch");
        require(clearinghouse.engine() == address(engine), "Clearinghouse Engine mismatch");
        require(
            address(engine.settlementToken()) == address(housePool.settlementToken()),
            "Engine settlement asset mismatch"
        );
        require(
            clearinghouse.settlementAsset() == address(housePool.settlementToken()),
            "Clearinghouse settlement asset mismatch"
        );
        require(address(orderPolicyEvaluator).code.length > 0, "Order policy evaluator has no code");
        require(address(orderExecutionSidecar).code.length > 0, "Order execution sidecar has no code");
        require(orderExecutionSidecar.recoverySidecar().code.length > 0, "Order recovery sidecar has no code");
        require(
            orderExecutionSidecar.SELF() == address(orderExecutionSidecar),
            "Order execution sidecar self binding mismatch"
        );
        require(router.policyEvaluator() == address(orderPolicyEvaluator), "OrderRouter policy evaluator mismatch");
        require(router.executionSidecar() == address(orderExecutionSidecar), "OrderRouter execution sidecar mismatch");

        lifecycleBook = router.lifecycleBook();
        require(address(lifecycleBook).code.length > 0, "Order lifecycle book has no code");
        require(lifecycleBook.ROUTER() == address(router), "Order lifecycle book Router mismatch");
        require(lifecycleBook.ENGINE() == address(engine), "Order lifecycle book Engine mismatch");
        require(lifecycleBook.CLEARINGHOUSE() == address(clearinghouse), "Order lifecycle book Clearinghouse mismatch");
        require(lifecycleBook.HOUSE_POOL() == address(housePool), "Order lifecycle book HousePool mismatch");
        require(lifecycleBook.currentExecutionConfigHash() != bytes32(0), "Order config hash is zero");
    }

    function _verifyAsyncVaultPair(
        HousePool housePool,
        TrancheVault seniorVault,
        TrancheVault juniorVault,
        address settlementToken,
        address expectedTreasury
    ) internal view {
        require(address(seniorVault) != address(juniorVault), "HousePool vault pair is duplicated");
        require(housePool.seniorVault() == address(seniorVault), "HousePool senior vault mismatch");
        require(housePool.juniorVault() == address(juniorVault), "HousePool junior vault mismatch");
        require(address(housePool.settlementToken()) == settlementToken, "HousePool asset mismatch");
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

        address juniorFeeRecipient = CfdEngine(address(housePool.ENGINE())).protocolTreasury();
        require(juniorFeeRecipient == expectedTreasury, "Protocol treasury mismatch");
        (uint256 seniorNextRequestEpoch, uint256 seniorNextRequestCutoffTime) =
            _verifyAsyncVault(address(seniorVault), address(housePool), settlementToken, true, 0, address(0));
        (uint256 juniorNextRequestEpoch, uint256 juniorNextRequestCutoffTime) = _verifyAsyncVault(
            address(juniorVault),
            address(housePool),
            settlementToken,
            false,
            JUNIOR_MAINTENANCE_FEE_APR_BPS,
            juniorFeeRecipient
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
        address expectedMaintenanceFeeRecipient
    ) internal view returns (uint256 nextRequestEpoch, uint256 nextRequestCutoffTime) {
        IAsyncTrancheVaultMainnetDeploymentView candidate = IAsyncTrancheVaultMainnetDeploymentView(vault);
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
        require(candidate.pendingMaintenanceFeeShares() == 0, "Pending maintenance fee shares must be zero");
        require(candidate.accruedTotalSupply() == candidate.totalSupply(), "Accrued supply must equal raw supply");
        (nextRequestEpoch, nextRequestCutoffTime) = candidate.getRequestEpochWindow();
    }

    function _logDeployment(
        DeployedContracts memory deployed
    ) internal view {
        console.log("");
        console.log("USDG:", deployed.settlementToken);
        console.log("MarginClearinghouse:", address(deployed.clearinghouse));
        console.log("CfdEngine:", address(deployed.engine));
        console.log("ProtocolTreasury:", deployed.engine.protocolTreasury());
        console.log("CfdEnginePlanningReader:", address(deployed.engine.planningReader()));
        console.log("TerminalNavBookV2:", address(deployed.terminalNavBook));
        console.log("PositionSizeQuantum:", deployed.terminalNavBook.SIZE_QUANTUM());
        console.log("FrozenCloseSpreadBps:", deployed.engine.frozenCloseSpreadBps());
        console.log("SettlementBufferBps:", deployed.engine.settlementBufferBps());
        console.log("MinOpenSlippageToleranceBps:", deployed.engine.minOpenSlippageToleranceBps());
        console.log("FadRunwaySeconds:", deployed.engine.fadRunwaySeconds());
        console.log("CfdEnginePlanner:", address(deployed.planner));
        console.log("CfdEngineSettlementSidecar:", address(deployed.settlementSidecar));
        console.log("CfdEngineAdmin:", address(deployed.engineAdmin));
        console.log("HousePoolRedemptionMathSidecar:", address(deployed.housePoolRedemptionMathSidecar));
        console.logBytes32(deployed.housePoolRedemptionMathSidecar.implementationId());
        console.log("HousePool:", address(deployed.housePool));
        console.log("MaximumSeniorExposureAssets:", deployed.housePool.maxSeniorExposureAssets());
        console.log("MaximumSeniorShareBps:", deployed.housePool.maxSeniorShareBps());
        console.log("LpEpochDuration:", deployed.housePool.LP_EPOCH_DURATION());
        console.log("MaxLpEpochsPerPhase:", deployed.housePool.MAX_LP_EPOCHS_PER_PHASE());
        console.log("CurrentLpEpoch:", deployed.housePool.currentLpEpoch());
        console.log("SeniorVault:", address(deployed.seniorVault));
        console.log("JuniorVault:", address(deployed.juniorVault));
        console.log("JuniorMaintenanceFeeAprBps:", deployed.juniorVault.maintenanceFeeAprBps());
        console.log("JuniorMaintenanceFeeRecipient:", deployed.juniorVault.maintenanceFeeRecipient());
        console.log("CfdEngineAccountLens:", address(deployed.accountLens));
        console.log("CfdEngineLens:", address(deployed.engineLens));
        console.log("CfdOrderAdmissionValidator:", address(deployed.engineLens.orderAdmissionValidator()));
        console.log("CfdOrderPolicyEvaluator:", address(deployed.orderPolicyEvaluator));
        console.log("CfdClosePreview:", address(deployed.closePreview));
        console.log("OrderRouterExecutionSidecar:", address(deployed.orderExecutionSidecar));
        console.log("OrderRecoverySidecar:", deployed.orderExecutionSidecar.recoverySidecar());
        console.log("OrderRouter:", address(deployed.router));
        console.log("MinimumOpenNotionalAssets:", deployed.router.minOpenNotionalAssets());
        console.log("MaxExecutionWindowSeconds:", deployed.router.maxExecutionWindowSeconds());
        console.log("MaxOpenOrderExecutionBountyAssets:", deployed.router.maxOpenOrderExecutionBountyAssets());
        console.log("MinOrderSettlementDelay:", deployed.router.pletherOracle().minOrderSettlementDelay());
        console.log("AdverseConfidenceMultiplierBps:", deployed.router.pletherOracle().adverseConfidenceMultiplierBps());
        console.log("OrderRouterLiquidationBatchSidecar:", address(deployed.liquidationBatchSidecar));
        console.log("PositionProtectionBook:", deployed.positionProtectionBook);
        console.log("PositionProtectionTriggerBountyAssets:", deployed.router.positionProtectionTriggerBountyAssets());
        console.log("OrderLifecycleBook:", address(deployed.lifecycleBook));
        console.log("OrderExecutionConfigHash:");
        console.logBytes32(deployed.lifecycleBook.currentExecutionConfigHash());
        console.log("PletherOracle:", deployed.pletherOracle);
        console.log("BasketMaxConfidenceRatioBps:", PletherOracle(deployed.pletherOracle).basketMaxConfidenceRatioBps());
        console.log("OrderRouterAdmin:", deployed.routerAdmin);
        console.log("PerpsPublicLens:", address(deployed.publicLens));
        console.log("SettlementMonitorLens:", address(deployed.settlementMonitorLens));
        console.log("SettlementMonitorLensSidecar:", address(deployed.settlementMonitorLensSidecar));
        console.log("EmergencyPauseCoordinator:", address(deployed.emergencyPauseCoordinator));
        console.log("Emergency guardian:", deployed.emergencyPauseCoordinator.guardian());
        console.log("Risk-off order cutoff:", deployed.emergencyPauseCoordinator.ROUTER_ADMIN().riskOffOrderCutoff());
        console.log(
            "LP epoch settlement paused:", deployed.emergencyPauseCoordinator.HOUSE_POOL().lpEpochSettlementPaused()
        );
        console.log("Initial deployer owner:", deployed.engineAdmin.owner());
    }

}
