// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {DeployPerpsArbitrumOne} from "../../script/DeployPerpsArbitrumOne.s.sol";
import {MockPyth} from "../mocks/MockPyth.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";

/// @dev Minimal pure-metadata stub etched at canonical Arbitrum One USDG for local-EVM size checks.
contract LocalArbitrumOneUsdgStub is ERC20 {

    constructor() ERC20("", "") {}

    function name() public pure override returns (string memory) {
        return "Global Dollar";
    }

    function symbol() public pure override returns (string memory) {
        return "USDG";
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(
        address to,
        uint256 amount
    ) external {
        _mint(to, amount);
    }

}

/// @dev Reuses the Arbitrum One release's actual constructor configuration instead of duplicating values.
contract PerpsArbitrumOneReleaseSizeDeployment is DeployPerpsArbitrumOne {

    function engineArguments(
        address settlementToken,
        address clearinghouse
    ) external pure returns (bytes memory) {
        return abi.encode(settlementToken, clearinghouse, CAP_PRICE, _riskParams(), FROZEN_CLOSE_SPREAD_BPS);
    }

    function oracleArguments(
        address engine,
        address housePool
    ) external pure returns (bytes memory) {
        return abi.encode(engine, housePool, PYTH, _pythFeedIds(), _quantities(), _basePrices(), _inversions());
    }

    function terminalNavArguments(
        address engine
    ) external pure returns (bytes memory) {
        return abi.encode(engine, uint256(CAP_PRICE));
    }

}

/// @notice Local-EVM Arbitrum One deployment evidence only. Never invoke as a broadcast script or on a remote fork.
/// @dev `export-perps-release.py --network arbitrum-one` consumes the RELEASE_SIZE JSON log for all 30 deployed contracts.
contract PerpsArbitrumOneReleaseDeploymentSizeTest is Test {

    string internal constant DEPLOY_SCRIPT = "DeployPerpsArbitrumOne.s.sol:";
    address internal constant RELEASE_USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address internal constant RELEASE_PYTH = 0xff1a0f4744e8582DF1aE09D5611b887B6a12925C;
    uint256 internal constant LOCAL_DEPLOYER_KEY = 0xA11CE;
    address internal constant LOCAL_TREASURY = address(0x7EA50001);

    struct CreationRecord {
        bytes32 inputHash;
        bytes32 runtimeHash;
        uint256 inputLength;
        bool measured;
    }

    mapping(address => CreationRecord) internal creations;
    uint256 internal measuredCount;

    function test_AllArbitrumOneReleaseContractsFitFullDeploymentLimits() public {
        vm.chainId(42_161);
        MockPyth pyth = new MockPyth();
        vm.etch(RELEASE_PYTH, address(pyth).code);
        LocalArbitrumOneUsdgStub usdg = new LocalArbitrumOneUsdgStub();
        vm.etch(RELEASE_USDG, address(usdg).code);
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(LOCAL_DEPLOYER_KEY));
        vm.setEnv("PERPS_TREASURY", vm.toString(LOCAL_TREASURY));

        PerpsArbitrumOneReleaseSizeDeployment deployment = new PerpsArbitrumOneReleaseSizeDeployment();
        vm.startStateDiffRecording();
        DeployPerpsArbitrumOne.DeployedContracts memory d = deployment.run();
        VmSafe.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        uint256 creationCount;
        for (uint256 i; i < accesses.length; ++i) {
            if (accesses[i].kind != VmSafe.AccountAccessKind.Create) {
                continue;
            }
            assertFalse(accesses[i].reverted, "local release CREATE must succeed");
            creations[accesses[i].account] = CreationRecord({
                inputHash: sha256(accesses[i].data),
                runtimeHash: sha256(accesses[i].deployedCode),
                inputLength: accesses[i].data.length,
                measured: false
            });
            ++creationCount;
        }
        address owner = vm.addr(LOCAL_DEPLOYER_KEY);

        assertEq(d.settlementToken, RELEASE_USDG, "settlementToken must be canonical Arbitrum One USDG");
        assertEq(d.engine.protocolTreasury(), LOCAL_TREASURY, "Engine treasury must be set at deploy time");
        assertEq(
            d.juniorVault.maintenanceFeeRecipient(), LOCAL_TREASURY, "JuniorVault must snapshot production treasury"
        );

        _measure(
            "marginClearinghouse",
            "MarginClearinghouse.sol:MarginClearinghouse",
            address(d.clearinghouse),
            abi.encode(d.settlementToken)
        );
        _measure(
            "cfdEngine",
            string.concat(DEPLOY_SCRIPT, "ArbitrumOneReleaseEngine"),
            address(d.engine),
            deployment.engineArguments(d.settlementToken, address(d.clearinghouse))
        );
        _measure(
            "cfdEnginePlanningReader",
            "CfdEnginePlanningReader.sol:CfdEnginePlanningReader",
            address(d.engine.planningReader()),
            ""
        );
        _measure(
            "terminalNavBookV2",
            "TerminalNavBookV2.sol:TerminalNavBookV2",
            address(d.terminalNavBook),
            deployment.terminalNavArguments(address(d.engine))
        );
        _measure("cfdEnginePlanner", "CfdEnginePlanner.sol:CfdEnginePlanner", address(d.planner), "");
        _measure(
            "cfdEngineSettlementSidecar",
            "CfdEngineSettlementSidecar.sol:CfdEngineSettlementSidecar",
            address(d.settlementSidecar),
            abi.encode(address(d.engine))
        );
        _measure(
            "cfdEngineAdmin",
            "CfdEngineAdmin.sol:CfdEngineAdmin",
            address(d.engineAdmin),
            abi.encode(address(d.engine), owner)
        );
        _measure(
            "housePoolRedemptionMathSidecar",
            "HousePoolRedemptionMathSidecar.sol:HousePoolRedemptionMathSidecar",
            address(d.housePoolRedemptionMathSidecar),
            ""
        );
        _measure(
            "housePool",
            string.concat(DEPLOY_SCRIPT, "ArbitrumOneReleaseHousePool"),
            address(d.housePool),
            abi.encode(d.settlementToken, address(d.engine), address(d.housePoolRedemptionMathSidecar))
        );
        _measure(
            "cfdEngineProtocolLens",
            "CfdEngineProtocolLens.sol:CfdEngineProtocolLens",
            address(d.housePool.ENGINE_PROTOCOL_LENS()),
            abi.encode(address(d.engine))
        );
        _measure(
            "seniorVault",
            "TrancheVault.sol:TrancheVault",
            address(d.seniorVault),
            abi.encode(
                d.settlementToken,
                address(d.housePool),
                true,
                d.seniorVault.name(),
                d.seniorVault.symbol(),
                d.seniorVault.maintenanceFeeAprBps(),
                d.seniorVault.maintenanceFeeRecipient()
            )
        );
        _measure(
            "juniorVault",
            "TrancheVault.sol:TrancheVault",
            address(d.juniorVault),
            abi.encode(
                d.settlementToken,
                address(d.housePool),
                false,
                d.juniorVault.name(),
                d.juniorVault.symbol(),
                d.juniorVault.maintenanceFeeAprBps(),
                d.juniorVault.maintenanceFeeRecipient()
            )
        );
        _measure(
            "cfdEngineAccountLens",
            "CfdEngineAccountLens.sol:CfdEngineAccountLens",
            address(d.accountLens),
            abi.encode(address(d.engine))
        );
        _measure(
            "cfdEngineLens", "CfdEngineLens.sol:CfdEngineLens", address(d.engineLens), abi.encode(address(d.engine))
        );
        _measure(
            "cfdEngineOpenQuoter",
            "CfdEngineOpenQuoter.sol:CfdEngineOpenQuoter",
            vm.computeCreateAddress(address(d.engineLens), 1),
            ""
        );
        _measure(
            "cfdOrderAdmissionValidator",
            "CfdOrderAdmissionValidator.sol:CfdOrderAdmissionValidator",
            vm.computeCreateAddress(address(d.engineLens), 2),
            abi.encode(address(d.engine))
        );
        _measure(
            "cfdOrderPolicyEvaluator",
            "CfdOrderPolicyEvaluator.sol:CfdOrderPolicyEvaluator",
            address(d.orderPolicyEvaluator),
            ""
        );
        _measure("cfdClosePreview", "CfdClosePreview.sol:CfdClosePreview", address(d.closePreview), "");
        _measure(
            "orderRouterExecutionSidecar",
            "OrderRouterExecutionSidecar.sol:OrderRouterExecutionSidecar",
            address(d.orderExecutionSidecar),
            ""
        );
        _measure(
            "orderRecoverySidecar",
            "OrderRecoverySidecar.sol:OrderRecoverySidecar",
            d.orderExecutionSidecar.recoverySidecar(),
            ""
        );
        _measure(
            "pletherOracle",
            string.concat(DEPLOY_SCRIPT, "ArbitrumOneReleaseOracle"),
            d.pletherOracle,
            deployment.oracleArguments(address(d.engine), address(d.housePool))
        );
        _measure(
            "orderRouterLiquidationBatchSidecar",
            "OrderRouterLiquidationBatchSidecar.sol:OrderRouterLiquidationBatchSidecar",
            address(d.liquidationBatchSidecar),
            abi.encode(address(d.router))
        );
        _measure(
            "orderLifecycleBook",
            "OrderLifecycleBook.sol:OrderLifecycleBook",
            address(d.lifecycleBook),
            abi.encode(address(d.router), address(d.engine), address(d.clearinghouse), address(d.housePool))
        );
        _measure(
            "orderRouter",
            string.concat(DEPLOY_SCRIPT, "ArbitrumOneReleaseRouter"),
            address(d.router),
            abi.encode(
                address(d.engine),
                address(d.engineLens),
                address(d.housePool),
                d.pletherOracle,
                address(d.liquidationBatchSidecar),
                address(d.orderPolicyEvaluator),
                address(d.orderExecutionSidecar),
                address(d.lifecycleBook)
            )
        );
        _measure(
            "orderRouterAdmin",
            "OrderRouterAdmin.sol:OrderRouterAdmin",
            d.routerAdmin,
            abi.encode(address(d.router), owner)
        );
        _measure(
            "positionProtectionBook",
            "PositionProtectionBook.sol:PositionProtectionBook",
            d.positionProtectionBook,
            abi.encode(address(d.router), address(d.engine))
        );
        _measure(
            "perpsPublicLens",
            "PerpsPublicLens.sol:PerpsPublicLens",
            address(d.publicLens),
            abi.encode(address(d.accountLens), address(d.engine), address(d.router), address(d.housePool))
        );
        _measure(
            "settlementMonitorLens",
            "SettlementMonitorLens.sol:SettlementMonitorLens",
            address(d.settlementMonitorLens),
            abi.encode(address(d.router))
        );
        _measure(
            "settlementMonitorLensSidecar",
            "SettlementMonitorLensSidecar.sol:SettlementMonitorLensSidecar",
            address(d.settlementMonitorLensSidecar),
            abi.encode(address(d.router))
        );
        _measure(
            "emergencyPauseCoordinator",
            "EmergencyPauseCoordinator.sol:EmergencyPauseCoordinator",
            address(d.emergencyPauseCoordinator),
            abi.encode(d.routerAdmin, address(d.housePool), owner)
        );
        assertFalse(d.housePool.isTradingActive(), "local size fixture must remain inactive");
        assertEq(measuredCount, 30, "Arbitrum One release must deploy exactly 30 Plether contracts");
        assertEq(measuredCount, creationCount, "every actual CREATE, including embedded contracts, must be measured");
    }

    function _measure(
        string memory key,
        string memory artifact,
        address deployed,
        bytes memory arguments
    ) internal {
        bytes memory creationCode = vm.getCode(artifact);
        bytes memory creationInput = bytes.concat(creationCode, arguments);
        bytes memory runtime = deployed.code;
        CreationRecord storage actual = creations[deployed];
        assertFalse(actual.measured, string.concat(key, ": duplicate CREATE measurement"));
        assertEq(actual.inputLength, creationInput.length, string.concat(key, ": actual CREATE input length mismatch"));
        assertEq(actual.inputHash, sha256(creationInput), string.concat(key, ": actual constructor input differs"));
        assertEq(actual.runtimeHash, sha256(runtime), string.concat(key, ": actual deployed runtime differs"));
        actual.measured = true;
        ++measuredCount;
        assertGt(runtime.length, 0, string.concat(key, ": missing deployed runtime"));
        assertLe(runtime.length, 24_576, string.concat(key, ": runtime exceeds EIP-170"));
        assertLe(creationInput.length, 49_152, string.concat(key, ": full creation input exceeds EIP-3860"));

        vm.serializeString(key, "contractKey", key);
        vm.serializeString(key, "artifact", artifact);
        vm.serializeAddress(key, "localAddress", deployed);
        vm.serializeBytes(key, "constructorArguments", arguments);
        vm.serializeUint(key, "runtimeBytes", runtime.length);
        vm.serializeUint(key, "creationCodeBytes", creationCode.length);
        vm.serializeUint(key, "creationInputBytes", creationInput.length);
        vm.serializeBytes32(key, "creationInputSha256", sha256(creationInput));
        string memory result = vm.serializeBytes32(key, "runtimeSha256", sha256(runtime));
        emit log(string.concat("RELEASE_SIZE ", result));
    }

}
