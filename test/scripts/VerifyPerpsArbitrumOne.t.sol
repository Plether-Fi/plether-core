// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BootstrapPerpsArbitrumOne} from "../../script/BootstrapPerpsArbitrumOne.s.sol";
import {DeployPerpsArbitrumOne} from "../../script/DeployPerpsArbitrumOne.s.sol";
import {VerifyPerpsArbitrumOne} from "../../script/VerifyPerpsArbitrumOne.s.sol";
import {MockPyth} from "../mocks/MockPyth.sol";
import {LocalArbitrumOneUsdgStub} from "./PerpsArbitrumOneReleaseDeploymentSize.t.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {OrderRouterAdmin} from "@plether/perps/OrderRouterAdmin.sol";
import {Test} from "forge-std/Test.sol";

contract DeployPerpsArbitrumOneHarness is DeployPerpsArbitrumOne {

    function validateDeployerInputs(
        address deployer,
        address protocolTreasury
    ) external pure {
        _validateDeployerInputs(deployer, protocolTreasury);
    }

}

contract VerifyPerpsArbitrumOneTest is Test {

    address internal constant RELEASE_USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address internal constant RELEASE_PYTH = 0xff1a0f4744e8582DF1aE09D5611b887B6a12925C;
    uint256 internal constant DEPLOYER_KEY = 0xA11CE;
    address internal constant MULTISIG_OWNER = address(0x5AFE0001);
    address internal constant PROTOCOL_TREASURY = address(0x7EA50001);
    address internal constant GUARDIAN = address(0xBEEF0001);

    function test_DeployRejectsWrongChainOrInvalidTreasury() public {
        vm.chainId(421_614);
        DeployPerpsArbitrumOneHarness deployScript = new DeployPerpsArbitrumOneHarness();
        vm.expectRevert(bytes("Expected Arbitrum One chain id 42161"));
        deployScript.run();

        address deployer = vm.addr(DEPLOYER_KEY);
        vm.expectRevert(bytes("PERPS_TREASURY is zero"));
        deployScript.validateDeployerInputs(deployer, address(0));

        vm.expectRevert(bytes("PERPS_TREASURY must not be deployer"));
        deployScript.validateDeployerInputs(deployer, deployer);
    }

    function test_VerifiesArbitrumOneLifecycleThroughMultisigOwnershipHandoff() public {
        vm.chainId(42_161);
        address deployer = vm.addr(DEPLOYER_KEY);

        MockPyth pyth = new MockPyth();
        vm.etch(RELEASE_PYTH, address(pyth).code);
        LocalArbitrumOneUsdgStub usdgStub = new LocalArbitrumOneUsdgStub();
        vm.etch(RELEASE_USDG, address(usdgStub).code);

        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("PERPS_TREASURY", vm.toString(PROTOCOL_TREASURY));

        DeployPerpsArbitrumOne deployScript = new DeployPerpsArbitrumOne();
        DeployPerpsArbitrumOne.DeployedContracts memory deployed = deployScript.run();

        assertEq(deployed.settlementToken, RELEASE_USDG);
        assertEq(deployed.engine.protocolTreasury(), PROTOCOL_TREASURY);
        assertEq(deployed.juniorVault.maintenanceFeeRecipient(), PROTOCOL_TREASURY);
        assertEq(deployed.engine.minOpenSlippageToleranceBps(), 5);
        assertEq(deployed.emergencyPauseCoordinator.guardian(), address(0));

        _configureVerifierEnv(deployed, deployer);
        vm.setEnv("VERIFY_PHASE", "deployed");

        VerifyPerpsArbitrumOne verifier = new VerifyPerpsArbitrumOne();
        verifier.run();

        // Deployed phase rejects wrong settlement token address or wrong slippage tolerance.
        _setAddress("PERPS_SETTLEMENT_TOKEN", address(0x1234));
        vm.expectRevert(bytes("Settlement token must be Arbitrum One USDG"));
        verifier.run();
        _setAddress("PERPS_SETTLEMENT_TOKEN", RELEASE_USDG);

        vm.mockCall(
            address(deployed.engine), abi.encodeWithSignature("minOpenSlippageToleranceBps()"), abi.encode(uint256(25))
        );
        vm.expectRevert(bytes("Minimum open slippage tolerance mismatch"));
        verifier.run();
        vm.clearMockedCalls();

        // Bootstrap fails closed if deployer lacks real USDG balance for seeding.
        _setAddress("SENIOR_SEED_RECEIVER", address(0x5151));
        _setAddress("JUNIOR_SEED_RECEIVER", address(0x7171));
        vm.setEnv("SENIOR_SEED_ASSETS", "1000000");
        vm.setEnv("JUNIOR_SEED_ASSETS", "1000000");
        vm.setEnv("ACTIVATE_TRADING", "false");
        vm.setEnv("TRANSFER_OWNERSHIP", "false");

        BootstrapPerpsArbitrumOne bootstrap = new BootstrapPerpsArbitrumOne();
        vm.expectRevert(bytes("Insufficient USDG balance for seeding"));
        bootstrap.run();

        // Fund deployer with exact 2 USDG and run seed + guardian bootstrap.
        LocalArbitrumOneUsdgStub(RELEASE_USDG).mint(deployer, 2e6);
        bootstrap.run();

        assertEq(LocalArbitrumOneUsdgStub(RELEASE_USDG).balanceOf(deployer), 0);
        assertEq(deployed.housePool.seniorPrincipal(), 1e6);
        assertEq(deployed.housePool.juniorPrincipal(), 1e6);
        assertEq(deployed.emergencyPauseCoordinator.guardian(), GUARDIAN);
        assertFalse(deployed.housePool.isTradingActive());

        vm.setEnv("VERIFY_PHASE", "seeded");
        verifier.run();

        // Seeded rerun is idempotent and spends no additional USDG.
        bootstrap.run();
        assertEq(deployed.housePool.seniorPrincipal(), 1e6);
        assertEq(deployed.housePool.juniorPrincipal(), 1e6);

        // Activate trading and initiate Ownable2Step handoff across all 6 ownable contracts.
        bytes[] memory updateData = new bytes[](1);
        updateData[0] = abi.encode(uint256(1e8));
        vm.setEnv("PYTH_UPDATE_DATA", vm.toString(abi.encode(updateData)));
        vm.setEnv("ACTIVATE_TRADING", "true");
        vm.setEnv("TRANSFER_OWNERSHIP", "true");
        bootstrap.run();

        assertTrue(deployed.housePool.isTradingActive());

        // Pending handoff passes `handoff_pending` and MUST fail `active` until Safe accepts all 6 contracts.
        vm.setEnv("VERIFY_PHASE", "handoff_pending");
        verifier.run();

        vm.setEnv("VERIFY_PHASE", "active");
        vm.expectRevert(bytes("Clearinghouse owner mismatch"));
        verifier.run();

        // Safe multisig accepts ownership on all six Ownable2Step contracts.
        vm.startPrank(MULTISIG_OWNER);
        Ownable2Step(address(deployed.clearinghouse)).acceptOwnership();
        Ownable2Step(address(deployed.engine)).acceptOwnership();
        Ownable2Step(address(deployed.engineAdmin)).acceptOwnership();
        Ownable2Step(address(deployed.housePool)).acceptOwnership();
        Ownable2Step(deployed.routerAdmin).acceptOwnership();
        // Verify partial acceptance still fails `active` while Coordinator remains pending.
        vm.stopPrank();

        vm.expectRevert(bytes("Coordinator owner mismatch"));
        verifier.run();

        vm.prank(MULTISIG_OWNER);
        Ownable2Step(address(deployed.emergencyPauseCoordinator)).acceptOwnership();

        // Now all 6 Ownable2Step contracts are owned by MULTISIG_OWNER with zero pending owner.
        assertEq(deployed.clearinghouse.owner(), MULTISIG_OWNER);
        assertEq(deployed.engine.owner(), MULTISIG_OWNER);
        assertEq(deployed.engineAdmin.owner(), MULTISIG_OWNER);
        assertEq(deployed.housePool.owner(), MULTISIG_OWNER);
        assertEq(OrderRouterAdmin(deployed.routerAdmin).owner(), MULTISIG_OWNER);
        assertEq(deployed.emergencyPauseCoordinator.owner(), MULTISIG_OWNER);

        verifier.run();
    }

    function _configureVerifierEnv(
        DeployPerpsArbitrumOne.DeployedContracts memory deployed,
        address deployer
    ) internal {
        _setAddress("PERPS_DEPLOYER", deployer);
        _setAddress("PERPS_OWNER", MULTISIG_OWNER);
        _setAddress("PERPS_TREASURY", PROTOCOL_TREASURY);
        _setAddress("PERPS_GUARDIAN", GUARDIAN);
        _setAddress("PERPS_SETTLEMENT_TOKEN", deployed.settlementToken);
        _setAddress("PERPS_CLEARINGHOUSE", address(deployed.clearinghouse));
        _setAddress("PERPS_ENGINE", address(deployed.engine));
        _setAddress("PERPS_TERMINAL_NAV_BOOK", address(deployed.terminalNavBook));
        _setAddress("PERPS_ENGINE_PLANNER", address(deployed.planner));
        _setAddress("PERPS_ENGINE_SETTLEMENT_SIDECAR", address(deployed.settlementSidecar));
        _setAddress("PERPS_ENGINE_ADMIN", address(deployed.engineAdmin));
        _setAddress("PERPS_HOUSE_POOL_REDEMPTION_MATH_SIDECAR", address(deployed.housePoolRedemptionMathSidecar));
        _setAddress("PERPS_HOUSE_POOL", address(deployed.housePool));
        _setAddress("PERPS_SENIOR_VAULT", address(deployed.seniorVault));
        _setAddress("PERPS_JUNIOR_VAULT", address(deployed.juniorVault));
        _setAddress("PERPS_ACCOUNT_LENS", address(deployed.accountLens));
        _setAddress("PERPS_ENGINE_LENS", address(deployed.engineLens));
        _setAddress("PERPS_ORDER_POLICY_EVALUATOR", address(deployed.orderPolicyEvaluator));
        _setAddress("PERPS_CLOSE_PREVIEW", address(deployed.closePreview));
        _setAddress("PERPS_ORDER_EXECUTION_SIDECAR", address(deployed.orderExecutionSidecar));
        _setAddress("PERPS_ORDER_RECOVERY_SIDECAR", deployed.orderExecutionSidecar.recoverySidecar());
        _setAddress("PERPS_ORDER_ROUTER", address(deployed.router));
        _setAddress("PERPS_LIQUIDATION_BATCH_SIDECAR", address(deployed.liquidationBatchSidecar));
        _setAddress("PERPS_ORDER_LIFECYCLE_BOOK", address(deployed.lifecycleBook));
        _setAddress("PERPS_POSITION_PROTECTION_BOOK", deployed.positionProtectionBook);
        _setAddress("PERPS_ORACLE", deployed.pletherOracle);
        _setAddress("PERPS_ORDER_ROUTER_ADMIN", deployed.routerAdmin);
        _setAddress("PERPS_PUBLIC_LENS", address(deployed.publicLens));
        _setAddress("PERPS_SETTLEMENT_MONITOR_LENS", address(deployed.settlementMonitorLens));
        _setAddress("PERPS_SETTLEMENT_MONITOR_SIDECAR", address(deployed.settlementMonitorLensSidecar));
        _setAddress("PERPS_EMERGENCY_COORDINATOR", address(deployed.emergencyPauseCoordinator));
    }

    function _setAddress(
        string memory key,
        address value
    ) internal {
        vm.setEnv(key, vm.toString(value));
    }

}
