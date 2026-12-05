// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {BootstrapPerpsArbitrumOne} from "../../script/BootstrapPerpsArbitrumOne.s.sol";
import {DeployPerpsArbitrumOne} from "../../script/DeployPerpsArbitrumOne.s.sol";
import {VerifyPerpsArbitrumOne} from "../../script/VerifyPerpsArbitrumOne.s.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {CfdTypes} from "@plether/perps/CfdTypes.sol";
import {EmergencyPauseCoordinator} from "@plether/perps/EmergencyPauseCoordinator.sol";
import {MarginClearinghouse} from "@plether/perps/MarginClearinghouse.sol";
import {OrderRouter} from "@plether/perps/OrderRouter.sol";
import {OrderRouterAdmin} from "@plether/perps/OrderRouterAdmin.sol";
import {OrderV3Types} from "@plether/perps/OrderV3Types.sol";
import {PletherOracle} from "@plether/perps/PletherOracle.sol";
import {ICfdEngineTypes} from "@plether/perps/interfaces/ICfdEngineTypes.sol";
import {ICfdOrderPolicyEvaluator} from "@plether/perps/interfaces/ICfdOrderPolicyEvaluator.sol";
import {IOrderRouterErrors} from "@plether/perps/interfaces/IOrderRouterErrors.sol";
import {IPositionProtectionActions} from "@plether/perps/interfaces/IPositionProtectionActions.sol";
import {IPositionProtectionViews} from "@plether/perps/interfaces/IPositionProtectionViews.sol";
import {PositionProtectionTypes} from "@plether/perps/interfaces/PositionProtectionTypes.sol";
import {ArbitrumForkSupport} from "@plether/test-utils/ArbitrumForkSupport.sol";
import {Test} from "forge-std/Test.sol";

interface IPaxosUsdgEip3009 is IERC20Metadata {

    event AuthorizationAlreadyUsed(address indexed authorizer, bytes32 indexed nonce);

    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function RECEIVE_WITH_AUTHORIZATION_TYPEHASH() external view returns (bytes32);
    function authorizationState(
        address authorizer,
        bytes32 nonce
    ) external view returns (bool);
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;

}

interface IArbitrumAcrossMulticallHandler {

    struct Call {
        address target;
        bytes callData;
        uint256 value;
    }

    struct Replacement {
        address token;
        uint256 offset;
    }

    struct Instructions {
        Call[] calls;
        address fallbackRecipient;
    }

    function handleV3AcrossMessage(
        address token,
        uint256 amount,
        address relayer,
        bytes calldata message
    ) external;
    function makeCallWithBalance(
        address target,
        bytes calldata callData,
        uint256 value,
        Replacement[] calldata replacement
    ) external;

}

interface IArbitrumAcrossEventEmitter {

    function emitData(
        bytes calldata data
    ) external;

}

/// @notice End-to-end Arbitrum One (chainId 42161) fork suite exercising the production mainnet scripts, canonical
///         Paxos USDG (including EIP-3009 and Across MulticallHandler funding), live Arbitrum One Pyth verification,
///         5 bps open slippage band, LP epoch settlement, position protection trigger/retry/close, frozen-window
///         exits, and degraded-mode unblocks.
contract PerpsArbitrumOneForkTest is Test {

    address internal constant USDG = 0x004B506865409877C9fA29bfb1ebA929984B9bbC;
    address internal constant PYTH = 0xff1a0f4744e8582DF1aE09D5611b887B6a12925C;
    address internal constant ACROSS_MULTICALL_HANDLER = 0x0F7Ae28dE1C8532170AD4ee566B5801485c13a0E;
    address internal constant ACROSS_EVENT_EMITTER = 0xBF75133b48b0a42AB9374027902E83C5E2949034;
    bytes32 internal constant ACROSS_HANDLER_CODE_HASH =
        0x2a70f9d1b1c80cc0430bbffe16283cf067d915bee05f9812715cd94ad082b76a;

    uint256 internal constant DEPLOYER_KEY = 0xA11CE;
    uint256 internal constant EIP3009_OWNER_KEY = 0xB0B001;
    address internal constant MULTISIG_OWNER = address(0x5AFE0001);
    address internal constant PROTOCOL_TREASURY = address(0x7EA50001);
    address internal constant GUARDIAN = address(0xBEEF0001);
    address internal constant SENIOR_SEED_RECEIVER = address(0x5151);
    address internal constant JUNIOR_SEED_RECEIVER = address(0x7171);
    address internal constant TRADER = address(0x11110001);
    address internal constant FLAT_TRADER = address(0x11110002);
    address internal constant LP_USER = address(0x22220001);
    address internal constant KEEPER = address(0x33330001);
    address internal constant RELAYER = address(0x44440001);

    uint256 internal constant POSITION_SIZE = 20_000e18; // ~$19.5k notional (> $1,000 min open notional)

    DeployPerpsArbitrumOne.DeployedContracts internal d;
    address internal deployer;

    bytes[] internal pythTick1Data;
    uint64 internal pythTick1Time;
    bytes[] internal pythBeforeData;
    uint64 internal pythBeforeTime;
    bytes[] internal pythAfterData;
    uint64 internal pythAfterTime;
    bytes[] internal pythFriOpenData;
    uint64 internal pythFriOpenTime;
    uint256 internal epochStart;

    function setUp() public {
        string memory rpcUrl = vm.envOr("ARB_ONE_RPC_URL", string("https://arb1.arbitrum.io/rpc"));
        vm.createSelectFork(rpcUrl);
        ArbitrumForkSupport.install();
        assertEq(block.chainid, 42_161, "must fork Arbitrum One");
        assertGt(USDG.code.length, 0, "canonical USDG missing");
        assertGt(PYTH.code.length, 0, "canonical Arbitrum One Pyth missing");
        assertEq(ACROSS_MULTICALL_HANDLER.codehash, ACROSS_HANDLER_CODE_HASH, "Across MulticallHandler code mismatch");

        _loadSignedPythBaskets();

        deployer = vm.addr(DEPLOYER_KEY);
        vm.deal(deployer, 10 ether);
        vm.deal(KEEPER, 10 ether);
        vm.deal(address(this), 10 ether);

        // Warp to Tuesday Sep 22 2026 just before pythTick1Time so all three signed 6-feed baskets are chronologically
        // ordered live weekday ticks, and deploy the full production Arbitrum One stack.
        vm.warp(pythTick1Time - 10);
        d = _deployBootstrapAndHandoff();
    }

    function testFork_ArbitrumOne_DeployBootstrapSafeHandoffAndVerifyAllPhases() public view {
        assertEq(d.settlementToken, USDG);
        assertEq(d.engine.protocolTreasury(), PROTOCOL_TREASURY);
        assertEq(d.juniorVault.maintenanceFeeRecipient(), PROTOCOL_TREASURY);
        assertEq(d.engine.minOpenSlippageToleranceBps(), 5);
        assertEq(d.engine.fadMaxStaleness(), 5 days);
        assertEq(d.engine.fadRunwaySeconds(), 10 minutes);
        assertEq(d.housePool.maxSeniorExposureAssets(), 40_000_000e6);
        assertEq(d.housePool.maxSeniorShareBps(), 8000);
        assertEq(d.router.minOpenNotionalAssets(), 1000e6);
        assertEq(d.router.maxExecutionWindowSeconds(), 30);
        assertEq(d.router.pletherOracle().minOrderSettlementDelay(), 2);
        assertEq(d.router.pletherOracle().basketMaxConfidenceRatioBps(), 25);
        assertEq(d.router.pletherOracle().adverseConfidenceMultiplierBps(), 2500);

        // Verify all six Ownable2Step contracts are owned by MULTISIG_OWNER with zero pending owner.
        assertEq(d.clearinghouse.owner(), MULTISIG_OWNER);
        assertEq(d.clearinghouse.pendingOwner(), address(0));
        assertEq(d.engine.owner(), MULTISIG_OWNER);
        assertEq(d.engine.pendingOwner(), address(0));
        assertEq(d.engineAdmin.owner(), MULTISIG_OWNER);
        assertEq(d.engineAdmin.pendingOwner(), address(0));
        assertEq(d.housePool.owner(), MULTISIG_OWNER);
        assertEq(d.housePool.pendingOwner(), address(0));
        assertEq(OrderRouterAdmin(d.routerAdmin).owner(), MULTISIG_OWNER);
        assertEq(OrderRouterAdmin(d.routerAdmin).pendingOwner(), address(0));
        assertEq(d.emergencyPauseCoordinator.owner(), MULTISIG_OWNER);
        assertEq(d.emergencyPauseCoordinator.pendingOwner(), address(0));
        assertEq(d.emergencyPauseCoordinator.guardian(), GUARDIAN);
        assertTrue(d.housePool.isTradingActive());
    }

    function testFork_ArbitrumOne_RealUsdgEip3009AndAcrossBridgeFunding() public {
        // --- Part 1: Real Paxos USDG EIP-3009 receiveWithAuthorization -> depositMargin ---
        address ownerEoa = vm.addr(EIP3009_OWNER_KEY);
        address smartAccount = address(0xAA000001);
        uint256 eip3009Amount = 5000e6;
        deal(USDG, ownerEoa, eip3009Amount);

        IPaxosUsdgEip3009 usdg = IPaxosUsdgEip3009(USDG);
        bytes32 nonce = keccak256("plether-arb-one-eip3009-deposit-1");
        uint256 validAfter = block.timestamp - 1;
        uint256 validBefore = block.timestamp + 600;
        bytes32 structHash = keccak256(
            abi.encode(
                usdg.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
                ownerEoa,
                smartAccount,
                eip3009Amount,
                validAfter,
                validBefore,
                nonce
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", usdg.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(EIP3009_OWNER_KEY, digest);

        assertFalse(usdg.authorizationState(ownerEoa, nonce));
        vm.startPrank(smartAccount);
        usdg.receiveWithAuthorization(ownerEoa, smartAccount, eip3009Amount, validAfter, validBefore, nonce, v, r, s);
        usdg.approve(address(d.clearinghouse), eip3009Amount);
        d.clearinghouse.depositMargin(eip3009Amount);
        vm.stopPrank();

        assertTrue(usdg.authorizationState(ownerEoa, nonce), "EIP-3009 nonce must be marked used");
        assertEq(usdg.balanceOf(ownerEoa), 0, "owner EOA USDG transferred");
        assertEq(usdg.balanceOf(smartAccount), 0, "smart account forwarded USDG to clearinghouse");
        assertEq(d.clearinghouse.balanceAssets(smartAccount), eip3009Amount, "clearinghouse credited smart account");

        // Canonical Paxos USDG is idempotent on replayed EIP-3009 authorizations: it emits AuthorizationAlreadyUsed
        // without reverting and performs no second transfer even if ownerEoa holds more USDG.
        deal(USDG, ownerEoa, eip3009Amount);
        vm.expectEmit(true, true, false, false, USDG);
        emit IPaxosUsdgEip3009.AuthorizationAlreadyUsed(ownerEoa, nonce);
        vm.prank(smartAccount);
        usdg.receiveWithAuthorization(ownerEoa, smartAccount, eip3009Amount, validAfter, validBefore, nonce, v, r, s);
        assertEq(usdg.balanceOf(ownerEoa), eip3009Amount, "replayed EIP-3009 must not transfer again");
        assertEq(usdg.balanceOf(smartAccount), 0, "smart account received no duplicate USDG");

        // --- Part 2: Real Arbitrum One Across MulticallHandler -> clearinghouse.depositFor ---
        address bridgeBeneficiary = address(0xBB000001);
        address fallbackRecipient = address(0xBB000002);
        uint256 bridgeAmount = 2500e6;
        deal(USDG, ACROSS_MULTICALL_HANDLER, bridgeAmount);

        IArbitrumAcrossMulticallHandler.Call[] memory calls = new IArbitrumAcrossMulticallHandler.Call[](4);
        calls[0] = _acrossDynamicCall(USDG, abi.encodeCall(IERC20.approve, (address(d.clearinghouse), 0)));
        calls[1] = _acrossDynamicCall(
            address(d.clearinghouse), abi.encodeCall(MarginClearinghouse.depositFor, (bridgeBeneficiary, 0))
        );
        calls[2] = IArbitrumAcrossMulticallHandler.Call({
            target: USDG, callData: abi.encodeCall(IERC20.approve, (address(d.clearinghouse), 0)), value: 0
        });
        calls[3] = IArbitrumAcrossMulticallHandler.Call({
            target: ACROSS_EVENT_EMITTER,
            callData: abi.encodeCall(
                IArbitrumAcrossEventEmitter.emitData, (abi.encodePacked(keccak256("arb-one-bridge-quote-1")))
            ),
            value: 0
        });
        bytes memory instructions = abi.encode(
            IArbitrumAcrossMulticallHandler.Instructions({calls: calls, fallbackRecipient: fallbackRecipient})
        );

        vm.prank(RELAYER);
        IArbitrumAcrossMulticallHandler(ACROSS_MULTICALL_HANDLER)
            .handleV3AcrossMessage(USDG, bridgeAmount, RELAYER, instructions);

        assertEq(d.clearinghouse.balanceAssets(bridgeBeneficiary), bridgeAmount, "Across funded beneficiary");
        assertEq(usdg.balanceOf(ACROSS_MULTICALL_HANDLER), 0, "Across handler retained no USDG");
        assertEq(usdg.allowance(ACROSS_MULTICALL_HANDLER, address(d.clearinghouse)), 0, "Across allowance cleared");
        assertEq(usdg.balanceOf(fallbackRecipient), 0, "fallback unused on success");

        // Failing final call rolls back clearinghouse credit and sends real USDG to fallbackRecipient.
        uint256 failAmount = 1000e6;
        deal(USDG, ACROSS_MULTICALL_HANDLER, failAmount);
        IArbitrumAcrossMulticallHandler.Call[] memory failingCalls = new IArbitrumAcrossMulticallHandler.Call[](5);
        for (uint256 i; i < 4; ++i) {
            failingCalls[i] = calls[i];
        }
        failingCalls[4] =
            IArbitrumAcrossMulticallHandler.Call({target: address(d.clearinghouse), callData: hex"deadbeef", value: 0});
        bytes memory failingInstructions = abi.encode(
            IArbitrumAcrossMulticallHandler.Instructions({calls: failingCalls, fallbackRecipient: fallbackRecipient})
        );

        vm.prank(RELAYER);
        IArbitrumAcrossMulticallHandler(ACROSS_MULTICALL_HANDLER)
            .handleV3AcrossMessage(USDG, failAmount, RELAYER, failingInstructions);

        assertEq(
            d.clearinghouse.balanceAssets(bridgeBeneficiary), bridgeAmount, "failed Across batch rolled back credit"
        );
        assertEq(usdg.balanceOf(fallbackRecipient), failAmount, "fallback received real USDG on rollback");
        assertEq(usdg.balanceOf(ACROSS_MULTICALL_HANDLER), 0, "Across handler drained on fallback");
    }

    function testFork_ArbitrumOne_FiveBpsSlippageBandTradingCloseBoundsAndLpEpoch() public {
        // Fund Junior LP with 500k real Paxos USDG and settle it on the next hourly epoch (strictly forward in time).
        uint256 lpInitial = 500_000e6;
        _settleJuniorDeposit(LP_USER, lpInitial);
        assertGe(d.housePool.juniorPrincipal(), lpInitial);

        // Fund TRADER with 5,000 real Paxos USDG.
        uint256 traderDeposit = 5000e6;
        _fundTraderUsdg(TRADER, traderDeposit);

        // Queue a second Junior LP deposit before the 5-minute cutoff for epochStart (1790143200).
        uint256 lpExtra = 25_000e6;
        vm.warp(epochStart - 6 minutes);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 totalUsdgBefore = _trackedUsdg(TRADER, LP_USER);
        deal(USDG, LP_USER, lpExtra);
        vm.startPrank(LP_USER);
        IERC20(USDG).approve(address(d.juniorVault), lpExtra);
        uint256 reqId = d.juniorVault.requestDeposit(lpExtra, LP_USER, LP_USER);
        vm.stopPrank();
        assertEq(d.housePool.lpEpochStart(reqId), epochStart, "request targets epochStart");

        // Verify 5 bps minOpenSlippageToleranceBps rejects tight targetPrice on LONG open.
        uint256 cachedMark = d.engine.lastMarkPrice();
        uint256 requiredLowBound = (cachedMark * (10_000 - 5)) / 10_000;
        vm.warp(pythBeforeTime - 2); // commitTime + 2s minOrderSettlementDelay == pythBeforeTime (> prevPublishTime)
        vm.roll(vm.getBlockNumber() + 1);
        OrderV3Types.OrderRequest memory tightOpen = _openRequest(
            keccak256("arb-one-tight-open"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, requiredLowBound + 1
        );
        vm.prank(TRADER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ICfdOrderPolicyEvaluator.CfdOrderPolicyEvaluator__SlippageToleranceTooTight.selector,
                requiredLowBound + 1,
                requiredLowBound
            )
        );
        d.router.commitOrder(tightOpen);

        // Confirm the exact 5 bps boundary IS accepted by commitOrder, then revert snapshot and open with a 15 bps
        // band so the overnight 9.1 bps move between tick1 (97.667) and `before` (97.578) executes cleanly.
        OrderV3Types.OrderRequest memory boundaryOpen = _openRequest(
            keccak256("arb-one-5bps-boundary"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, requiredLowBound
        );
        uint256 snap = vm.snapshotState();
        vm.prank(TRADER);
        uint64 boundaryId = d.router.commitOrder(boundaryOpen);
        assertGt(boundaryId, 0, "exact 5 bps boundary accepted");
        assertTrue(vm.revertToState(snap));

        uint256 executionTarget = (cachedMark * (10_000 - 15)) / 10_000;
        OrderV3Types.OrderRequest memory validOpen =
            _openRequest(keccak256("arb-one-valid-open"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, executionTarget);
        vm.prank(TRADER);
        uint64 openId = d.router.commitOrder(validOpen);

        vm.warp(pythBeforeTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 execFee = d.router.pletherOracle().getOrderExecutionFee(pythBeforeData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory openRes = d.router.executeOrder{value: execFee}(openId, pythBeforeData);
        assertEq(uint256(openRes.status), uint256(OrderV3Types.LifecycleStatus.Executed), "LONG open executed");

        // Verify PR #176: close rejects nonzero minPostPositionEquityAssets and finite maxPostLeverageBps.
        OrderV3Types.OrderRequest memory badCloseEquity =
            _closeRequest(keccak256("arb-one-bad-close-eq"), CfdTypes.Side.LONG, POSITION_SIZE, type(uint32).max);
        badCloseEquity.bounds.minPostPositionEquityAssets = 1;
        vm.prank(TRADER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
        d.router.commitOrder(badCloseEquity);

        OrderV3Types.OrderRequest memory badCloseLev =
            _closeRequest(keccak256("arb-one-bad-close-lev"), CfdTypes.Side.LONG, POSITION_SIZE, type(uint32).max);
        badCloseLev.bounds.maxPostLeverageBps = type(uint32).max - 1;
        vm.prank(TRADER);
        vm.expectRevert(IOrderRouterErrors.OrderRouter__ClosePositionBoundsUnsupported.selector);
        d.router.commitOrder(badCloseLev);

        // Settle the queued LP epoch using real signed Pyth basket `after` (publishTime > epochStart).
        vm.warp(pythAfterTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 settleFee = d.router.pletherOracle().getUpdateFee(pythAfterData);
        vm.prank(KEEPER);
        d.router.settleLpEpoch{value: settleFee}(pythAfterData);

        // Verify PR #175: live PoolReconcile sets lastPoolReconcilePublishTime floor to pythAfterTime.
        assertEq(
            PletherOracle(d.pletherOracle).lastPoolReconcilePublishTime(),
            pythAfterTime,
            "PoolReconcile floor updated to afterTime"
        );
        assertEq(d.juniorVault.claimableDepositRequest(reqId, LP_USER), lpExtra, "Junior deposit settled");

        vm.prank(LP_USER);
        uint256 mintedShares = d.juniorVault.claimDeposit(reqId, lpExtra, LP_USER, LP_USER);
        assertGt(mintedShares, 0, "LP claimed Junior shares");
        assertEq(_trackedUsdg(TRADER, LP_USER), totalUsdgBefore + lpExtra, "real USDG conserved across LP epoch");
    }

    function testFork_ArbitrumOne_PositionProtectionTriggerRetryAndCloseWithRealPyth() public {
        _settleJuniorDeposit(LP_USER, 500_000e6);
        _fundTraderUsdg(TRADER, 5000e6);

        // Open LONG at pythBeforeTime (Wed Sep 23 2026 05:59:56 UTC, neutral mark ~97_578_223).
        vm.warp(pythBeforeTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 validTarget = (d.engine.lastMarkPrice() * (10_000 - 10)) / 10_000;
        OrderV3Types.OrderRequest memory protOpen =
            _openRequest(keccak256("arb-one-prot-open"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, validTarget);
        vm.prank(TRADER);
        uint64 openId = d.router.commitOrder(protOpen);
        vm.warp(pythBeforeTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 fee1 = d.router.pletherOracle().getOrderExecutionFee(pythBeforeData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory openRes = d.router.executeOrder{value: fee1}(openId, pythBeforeData);
        assertEq(uint256(openRes.status), uint256(OrderV3Types.LifecycleStatus.Executed));

        // Arm take-profit at 97_577_500 (for inverse-quoted LONG, TP triggers when markPrice <= trigger;
        // `before` is ~97_578_223 > 97_577_500, and `after` is ~97_577_193 <= 97_577_500).
        IPositionProtectionActions protectionActions = IPositionProtectionActions(d.positionProtectionBook);
        IPositionProtectionViews protectionViews = IPositionProtectionViews(d.positionProtectionBook);
        PositionProtectionTypes.PositionProtectionParams memory params = PositionProtectionTypes.PositionProtectionParams({
            takeProfitTriggerPrice: 97_577_500,
            stopLossTriggerPrice: 0,
            closeLimits: PositionProtectionTypes.CloseFinancialLimits({
                maxExecutionNotionalAssets: type(uint256).max,
                maxGrossAccountDebitAssets: type(uint256).max,
                maxActionChargeAssets: type(uint256).max,
                maxExplicitFeesAssets: type(uint256).max
            })
        });
        vm.prank(TRADER);
        uint64 protectionId = protectionActions.createPositionProtection(params);
        assertEq(
            uint256(protectionViews.getPositionProtection(protectionId).status),
            uint256(PositionProtectionTypes.PositionProtectionStatus.Armed)
        );

        // Trigger take-profit on real signed Pyth basket `after` (97_577_193 <= 97_577_500) at a later L2 block.
        vm.warp(pythAfterTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 triggerFee = d.router.pletherOracle().getUpdateFee(pythAfterData);
        uint256 keeperBalanceBefore = d.clearinghouse.balanceAssets(KEEPER);
        vm.prank(KEEPER);
        uint64 attempt1Id = protectionActions.triggerPositionProtection{value: triggerFee}(protectionId, pythAfterData);

        PositionProtectionTypes.PositionProtectionView memory viewAfterTrigger =
            protectionViews.getPositionProtection(protectionId);
        assertEq(
            uint256(viewAfterTrigger.status),
            uint256(PositionProtectionTypes.PositionProtectionStatus.Triggered),
            "protection triggered"
        );
        assertEq(
            uint256(viewAfterTrigger.triggeredLeg),
            uint256(PositionProtectionTypes.PositionProtectionTriggerLeg.TakeProfit)
        );
        assertEq(
            d.clearinghouse.balanceAssets(KEEPER) - keeperBalanceBefore, 250_000, "trigger keeper paid 0.25 USDG bounty"
        );

        // Let attempt 1 expire past its 30s execution window, expire it -> protection becomes Latched.
        vm.warp(pythAfterTime + 31);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(KEEPER);
        d.router.expireOrder(attempt1Id);
        assertEq(
            uint256(protectionViews.getPositionProtection(protectionId).status),
            uint256(PositionProtectionTypes.PositionProtectionStatus.Latched),
            "expired attempt relatches protection"
        );

        // Permissionlessly retry close at pythFriOpenTime - 2 (strictly forward, exact unique tick match),
        // then execute the retried close on real signed Pyth basket `friday-opening` (pythFriOpenTime).
        vm.warp(pythFriOpenTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(KEEPER);
        uint64 attempt2Id = protectionActions.retryPositionProtectionClose(protectionId);
        assertEq(
            uint256(protectionViews.getPositionProtection(protectionId).status),
            uint256(PositionProtectionTypes.PositionProtectionStatus.Triggered)
        );

        vm.warp(pythFriOpenTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 closeFee = d.router.pletherOracle().getOrderExecutionFee(pythFriOpenData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory closeRes =
            d.router.executeOrder{value: closeFee}(attempt2Id, pythFriOpenData);
        assertEq(uint256(closeRes.status), uint256(OrderV3Types.LifecycleStatus.Executed), "retried close executed");
        assertEq(
            uint256(protectionViews.getPositionProtection(protectionId).status),
            uint256(PositionProtectionTypes.PositionProtectionStatus.Executed)
        );
        (uint256 sizeAfter,,,,,,) = d.engine.positions(TRADER);
        assertEq(sizeAfter, 0, "protected position fully closed");

        // Trader withdraws remaining real USDG back to wallet.
        uint256 freeUsdg = d.clearinghouse.balanceAssets(TRADER);
        assertGt(freeUsdg, 0);
        vm.prank(TRADER);
        d.clearinghouse.withdrawMargin(freeUsdg);
        assertEq(IERC20(USDG).balanceOf(TRADER), freeUsdg, "trader received real USDG");
    }

    function testFork_ArbitrumOne_FrozenWeekendCloseWithFiveDayStaleness() public {
        _settleJuniorDeposit(LP_USER, 500_000e6);
        _fundTraderUsdg(TRADER, 5000e6);

        // Open LONG at pythBeforeTime (Wed Sep 23 2026 05:59:56 UTC).
        vm.warp(pythBeforeTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 validTarget = (d.engine.lastMarkPrice() * (10_000 - 10)) / 10_000;
        OrderV3Types.OrderRequest memory frozenOpen =
            _openRequest(keccak256("arb-one-frozen-open"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, validTarget);
        vm.prank(TRADER);
        uint64 openId = d.router.commitOrder(frozenOpen);
        vm.warp(pythBeforeTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 openFee = d.router.pletherOracle().getOrderExecutionFee(pythBeforeData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory openRes = d.router.executeOrder{value: openFee}(openId, pythBeforeData);
        assertEq(uint256(openRes.status), uint256(OrderV3Types.LifecycleStatus.Executed));

        // Warp to Saturday Sep 26 2026 22:00 UTC (~3.67 days after pythBeforeTime: > old 3-day limit, < new 5-day
        // fadMaxStaleness from PR #178, and inside the recurring weekend freeze).
        uint256 saturdayNight = 1_790_460_000; // 2026-09-26 22:00:00 UTC (Saturday)
        vm.warp(saturdayNight);
        vm.roll(vm.getBlockNumber() + 1);
        assertTrue(d.engine.isOracleFrozen(), "Saturday must be oracle-frozen");
        assertGt(saturdayNight - d.engine.lastMarkTime(), 3 days, "exercises >3d frozen age allowed by 5d staleness");
        assertLt(saturdayNight - d.engine.lastMarkTime(), d.engine.fadMaxStaleness());

        // Commit and execute voluntary frozen close with zero Pyth fee and 50 bps frozen spread.
        bytes[] memory emptyData = new bytes[](0);
        assertEq(d.router.pletherOracle().getOrderExecutionFee(emptyData), 0, "frozen close requires zero Pyth fee");
        OrderV3Types.OrderRequest memory frozenClose =
            _closeRequest(keccak256("arb-one-frozen-close"), CfdTypes.Side.LONG, POSITION_SIZE, type(uint32).max);
        frozenClose.bounds.allowedExecutionModes = 4; // Frozen mode
        vm.prank(TRADER);
        uint64 closeId = d.router.commitOrder(frozenClose);

        vm.warp(saturdayNight + 1);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory closeRes = d.router.executeOrder(closeId, emptyData);
        assertEq(uint256(closeRes.status), uint256(OrderV3Types.LifecycleStatus.Executed), "frozen close executed");
        (uint256 sizeAfter,,,,,,) = d.engine.positions(TRADER);
        assertEq(sizeAfter, 0, "position closed during weekend freeze");

        uint256 withdrawable = d.clearinghouse.balanceAssets(TRADER);
        assertGt(withdrawable, 0);
        vm.prank(TRADER);
        d.clearinghouse.withdrawMargin(withdrawable);
        assertEq(IERC20(USDG).balanceOf(TRADER), withdrawable, "trader withdrew real USDG after frozen close");
    }

    function testFork_ArbitrumOne_DegradedModeUnblocksLpCancelAndHealthyFreeCashWithdrawal() public {
        // Seed modest Junior liquidity (50k USDG), open a large LONG (~$19.5k liability), and fund a healthy flat
        // trader plus a queued LP deposit.
        _settleJuniorDeposit(LP_USER, 50_000e6);
        _fundTraderUsdg(TRADER, 5000e6);
        _fundTraderUsdg(FLAT_TRADER, 3000e6);

        // Queue a new Junior LP deposit before the 5-minute cutoff for epochStart (1790143200).
        address cancelingLp = address(0x22220002);
        uint256 cancelDeposit = 10_000e6;
        vm.warp(epochStart - 6 minutes);
        vm.roll(vm.getBlockNumber() + 1);
        deal(USDG, cancelingLp, cancelDeposit);
        vm.startPrank(cancelingLp);
        IERC20(USDG).approve(address(d.juniorVault), cancelDeposit);
        uint256 depositEpoch = d.juniorVault.requestDeposit(cancelDeposit, cancelingLp, cancelingLp);
        vm.stopPrank();
        assertEq(d.housePool.lpEpochStart(depositEpoch), epochStart, "deposit targets epochStart");

        vm.warp(pythBeforeTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 validTarget = (d.engine.lastMarkPrice() * (10_000 - 10)) / 10_000;
        OrderV3Types.OrderRequest memory degOpen =
            _openRequest(keccak256("arb-one-deg-open"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, validTarget);
        vm.prank(TRADER);
        uint64 openId = d.router.commitOrder(degOpen);
        vm.warp(pythBeforeTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 openFee = d.router.pletherOracle().getOrderExecutionFee(pythBeforeData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory openRes = d.router.executeOrder{value: openFee}(openId, pythBeforeData);
        assertEq(uint256(openRes.status), uint256(OrderV3Types.LifecycleStatus.Executed));

        // Simulate severe pool reserve loss via real USDG transfer out of HousePool so effectiveAssets < maxLiability,
        // then execute a real partial close on signed Pyth `after` so CfdEngine organically latches degradedMode.
        uint256 poolBalance = IERC20(USDG).balanceOf(address(d.housePool));
        uint256 keepAssets = 5000e6;
        vm.prank(address(d.housePool));
        require(IERC20(USDG).transfer(address(0xDEAD), poolBalance - keepAssets), "drain transfer failed");
        assertEq(IERC20(USDG).balanceOf(address(d.housePool)), keepAssets);

        vm.warp(pythAfterTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        OrderV3Types.OrderRequest memory partialClose =
            _closeRequest(keccak256("arb-one-deg-partial-close"), CfdTypes.Side.LONG, 2000e18, type(uint32).max);
        partialClose.bounds.maxPostPositionSize = POSITION_SIZE - 2000e18;
        vm.prank(TRADER);
        uint64 partialCloseId = d.router.commitOrder(partialClose);

        vm.warp(pythAfterTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 closeFee = d.router.pletherOracle().getOrderExecutionFee(pythAfterData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory closeRes =
            d.router.executeOrder{value: closeFee}(partialCloseId, pythAfterData);
        assertEq(uint256(closeRes.status), uint256(OrderV3Types.LifecycleStatus.Executed), "partial close executed");
        assertTrue(d.engine.degradedMode(), "engine organically latched degraded mode");

        // PR #177: Past epochStart (when cancellation is normally locked), degraded mode unblocks cancelPendingDeposit
        // and returns real Paxos USDG.
        assertGe(d.juniorVault.currentLpEpoch(), depositEpoch, "epoch boundary reached");
        vm.prank(cancelingLp);
        uint256 canceled = d.juniorVault.cancelPendingDeposit(depositEpoch, cancelingLp, cancelingLp);
        assertEq(canceled, cancelDeposit, "LP canceled full queued deposit in degraded mode");
        assertEq(IERC20(USDG).balanceOf(cancelingLp), cancelDeposit, "LP recovered real USDG");

        // PR #177: Healthy flat trader free-cash withdrawal remains unblocked in degraded mode.
        vm.prank(FLAT_TRADER);
        d.clearinghouse.withdrawMargin(3000e6);
        assertEq(IERC20(USDG).balanceOf(FLAT_TRADER), 3000e6, "healthy flat trader withdrew real USDG in degraded mode");

        // Safe recovery: clearing degraded mode fails while insolvent, and only the Safe owner can recapitalize.
        vm.prank(MULTISIG_OWNER);
        vm.expectRevert(ICfdEngineTypes.CfdEngine__StillInsolvent.selector);
        d.engine.clearDegradedMode();

        vm.prank(TRADER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, TRADER));
        d.engine.recapitalizePool(1e6);

        // Safe recapitalizes the pool with 50k real Paxos USDG, then explicitly clears degraded mode.
        uint256 recapAmount = 50_000e6;
        deal(USDG, MULTISIG_OWNER, recapAmount);
        vm.startPrank(MULTISIG_OWNER);
        IERC20(USDG).approve(address(d.engine), recapAmount);
        d.engine.recapitalizePool(recapAmount);
        vm.stopPrank();
        assertEq(
            d.housePool.pendingRecapitalizationAssets(), recapAmount, "recapitalization queued for claimant routing"
        );
        assertTrue(d.engine.degradedMode(), "recapitalization alone must not auto-clear degraded mode");

        vm.prank(MULTISIG_OWNER);
        d.engine.clearDegradedMode();
        assertFalse(d.engine.degradedMode(), "Safe cleared degraded mode after recapitalization");

        // Re-deposit FLAT_TRADER's real USDG and execute a fresh LONG open on real signed Pyth `friday-opening` to
        // prove normal trading is restored after recovery.
        vm.startPrank(FLAT_TRADER);
        IERC20(USDG).approve(address(d.clearinghouse), 3000e6);
        d.clearinghouse.depositMargin(3000e6);
        vm.stopPrank();

        vm.warp(pythFriOpenTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 recoveryTarget = (d.engine.lastMarkPrice() * (10_000 - 300)) / 10_000;
        OrderV3Types.OrderRequest memory recoveryOpen =
            _openRequest(keccak256("arb-one-recap-open"), CfdTypes.Side.LONG, 2000e18, 500e6, recoveryTarget);
        vm.prank(FLAT_TRADER);
        uint64 recoveryOpenId = d.router.commitOrder(recoveryOpen);

        vm.warp(pythFriOpenTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 recoveryFee = d.router.pletherOracle().getOrderExecutionFee(pythFriOpenData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory recoveryRes =
            d.router.executeOrder{value: recoveryFee}(recoveryOpenId, pythFriOpenData);
        assertEq(
            uint256(recoveryRes.status), uint256(OrderV3Types.LifecycleStatus.Executed), "post-recap open executed"
        );
    }

    function testFork_ArbitrumOne_GuardianFullContainmentRiskOffCloseAndSafeUnpause() public {
        _settleJuniorDeposit(LP_USER, 500_000e6);
        _fundTraderUsdg(TRADER, 5000e6);
        _fundTraderUsdg(FLAT_TRADER, 5000e6);

        // Open LONG for TRADER on real signed Pyth `before`.
        vm.warp(pythBeforeTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 validTarget = (d.engine.lastMarkPrice() * (10_000 - 15)) / 10_000;
        OrderV3Types.OrderRequest memory openReq =
            _openRequest(keccak256("arb-one-pause-open"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, validTarget);
        vm.prank(TRADER);
        uint64 openId = d.router.commitOrder(openReq);

        vm.warp(pythBeforeTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 openFee = d.router.pletherOracle().getOrderExecutionFee(pythBeforeData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory openRes = d.router.executeOrder{value: openFee}(openId, pythBeforeData);
        assertEq(uint256(openRes.status), uint256(OrderV3Types.LifecycleStatus.Executed));

        // Non-guardian cannot trigger emergency containment.
        bytes32 reasonHash = keccak256("incident-arb-one-drill");
        bytes32 evidenceHash = keccak256("evidence-arb-one-drill");
        vm.prank(TRADER);
        vm.expectRevert(EmergencyPauseCoordinator.EmergencyPauseCoordinator__UnauthorizedGuardian.selector);
        d.emergencyPauseCoordinator.triggerFullContainment(reasonHash, evidenceHash);

        // Guardian triggers full containment: pauses router risk-on, housePool, and LP epoch settlement atomically.
        vm.prank(GUARDIAN);
        uint64 cutoff = d.emergencyPauseCoordinator.triggerFullContainment(reasonHash, evidenceHash);
        assertEq(cutoff, openId, "riskOffOrderCutoff captures last committed order id");
        assertTrue(OrderRouterAdmin(d.routerAdmin).paused(), "router paused");
        assertTrue(d.housePool.paused(), "housePool paused");
        assertTrue(d.housePool.lpEpochSettlementPaused(), "LP epoch settlement paused");

        // While paused: new opens revert, and guardian cannot self-unpause.
        OrderV3Types.OrderRequest memory blockedOpen =
            _openRequest(keccak256("arb-one-paused-open"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, validTarget);
        vm.prank(FLAT_TRADER);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        d.router.commitOrder(blockedOpen);

        vm.prank(GUARDIAN);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, GUARDIAN));
        OrderRouterAdmin(d.routerAdmin).unpause();

        vm.prank(GUARDIAN);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, GUARDIAN));
        d.housePool.unpause();

        // While paused: existing traders can still commit & execute risk-off closes on real signed Pyth `after` and
        // withdraw real Paxos USDG.
        vm.warp(pythAfterTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        OrderV3Types.OrderRequest memory riskOffClose =
            _closeRequest(keccak256("arb-one-pause-close"), CfdTypes.Side.LONG, POSITION_SIZE, type(uint32).max);
        vm.prank(TRADER);
        uint64 closeId = d.router.commitOrder(riskOffClose);

        vm.warp(pythAfterTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 closeFee = d.router.pletherOracle().getOrderExecutionFee(pythAfterData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory closeRes = d.router.executeOrder{value: closeFee}(closeId, pythAfterData);
        assertEq(uint256(closeRes.status), uint256(OrderV3Types.LifecycleStatus.Executed), "risk-off close executed");
        (uint256 sizeAfter,,,,,,) = d.engine.positions(TRADER);
        assertEq(sizeAfter, 0, "trader exited position while paused");

        uint256 traderFree = d.clearinghouse.balanceAssets(TRADER);
        assertGt(traderFree, 0);
        vm.prank(TRADER);
        d.clearinghouse.withdrawMargin(traderFree);
        assertEq(IERC20(USDG).balanceOf(TRADER), traderFree, "trader withdrew real USDG while paused");

        // Safe multisig unpauses all three gates.
        vm.startPrank(MULTISIG_OWNER);
        OrderRouterAdmin(d.routerAdmin).unpause();
        d.housePool.unpause();
        d.housePool.unpauseLpEpochSettlement();
        vm.stopPrank();
        assertFalse(OrderRouterAdmin(d.routerAdmin).paused(), "router unpaused");
        assertFalse(d.housePool.paused(), "housePool unpaused");
        assertFalse(d.housePool.lpEpochSettlementPaused(), "LP epoch settlement unpaused");

        // After Safe unpause, fresh risk-increasing opens execute cleanly on real signed Pyth `friday-opening`.
        vm.warp(pythFriOpenTime - 2);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 postUnpauseTarget = (d.engine.lastMarkPrice() * (10_000 - 300)) / 10_000;
        OrderV3Types.OrderRequest memory resumedOpen = _openRequest(
            keccak256("arb-one-resumed-open"), CfdTypes.Side.LONG, POSITION_SIZE, 2000e6, postUnpauseTarget
        );
        vm.prank(FLAT_TRADER);
        uint64 resumedId = d.router.commitOrder(resumedOpen);

        vm.warp(pythFriOpenTime);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 resumedFee = d.router.pletherOracle().getOrderExecutionFee(pythFriOpenData);
        vm.prank(KEEPER);
        OrderV3Types.ExecutionResult memory resumedRes =
            d.router.executeOrder{value: resumedFee}(resumedId, pythFriOpenData);
        assertEq(
            uint256(resumedRes.status), uint256(OrderV3Types.LifecycleStatus.Executed), "post-unpause open executed"
        );
    }

    // --- Internal helpers ---

    function _deployBootstrapAndHandoff() internal returns (DeployPerpsArbitrumOne.DeployedContracts memory deployed) {
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("PERPS_TREASURY", vm.toString(PROTOCOL_TREASURY));

        DeployPerpsArbitrumOne deployScript = new DeployPerpsArbitrumOne();
        deployed = deployScript.run();

        _configureVerifierEnv(deployed);
        VerifyPerpsArbitrumOne verifier = new VerifyPerpsArbitrumOne();
        vm.setEnv("VERIFY_PHASE", "deployed");
        verifier.run();

        // Fund deployer with real Paxos USDG for the 1 USDG Junior + 1 USDG Senior permanent seeds.
        deal(USDG, deployer, 2e6);
        vm.setEnv("SENIOR_SEED_ASSETS", "1000000");
        vm.setEnv("JUNIOR_SEED_ASSETS", "1000000");
        vm.setEnv("SENIOR_SEED_RECEIVER", vm.toString(SENIOR_SEED_RECEIVER));
        vm.setEnv("JUNIOR_SEED_RECEIVER", vm.toString(JUNIOR_SEED_RECEIVER));
        vm.setEnv("ACTIVATE_TRADING", "false");
        vm.setEnv("TRANSFER_OWNERSHIP", "false");

        BootstrapPerpsArbitrumOne bootstrap = new BootstrapPerpsArbitrumOne();
        bootstrap.run();
        assertEq(IERC20(USDG).balanceOf(deployer), 0, "deployer spent 2 real USDG for permanent seeds");

        vm.setEnv("VERIFY_PHASE", "seeded");
        verifier.run();

        // Activate trading using real signed 6-feed Pyth basket #1 and initiate 6-contract Ownable2Step handoff.
        vm.warp(pythTick1Time);
        vm.roll(vm.getBlockNumber() + 1);
        vm.setEnv("PYTH_UPDATE_DATA", vm.toString(abi.encode(pythTick1Data)));
        vm.setEnv("ACTIVATE_TRADING", "true");
        vm.setEnv("TRANSFER_OWNERSHIP", "true");
        bootstrap.run();

        vm.setEnv("VERIFY_PHASE", "handoff_pending");
        verifier.run();

        // Safe multisig accepts ownership on all six Ownable2Step contracts.
        vm.startPrank(MULTISIG_OWNER);
        Ownable2Step(address(deployed.clearinghouse)).acceptOwnership();
        Ownable2Step(address(deployed.engine)).acceptOwnership();
        Ownable2Step(address(deployed.engineAdmin)).acceptOwnership();
        Ownable2Step(address(deployed.housePool)).acceptOwnership();
        Ownable2Step(deployed.routerAdmin).acceptOwnership();
        Ownable2Step(address(deployed.emergencyPauseCoordinator)).acceptOwnership();
        vm.stopPrank();

        vm.setEnv("VERIFY_PHASE", "active");
        verifier.run();
    }

    function _loadSignedPythBaskets() internal {
        string memory tick1Json = vm.readFile("test/fixtures/oracle-sync/arbitrum-sepolia.json");
        pythTick1Data = abi.decode(vm.parseJson(tick1Json, ".updateData"), (bytes[]));
        pythTick1Time = uint64(vm.parseJsonUintArray(tick1Json, ".publishTimes")[0]);

        string memory epochJson = vm.readFile("test/fixtures/oracle-sync/pool-epoch-sep23.json");
        epochStart = vm.parseJsonUint(epochJson, ".epochStart");
        pythBeforeData = abi.decode(vm.parseJson(epochJson, ".updates.before.updateData"), (bytes[]));
        pythBeforeTime = uint64(vm.parseJsonUintArray(epochJson, ".updates.before.publishTimes")[0]);
        pythAfterData = abi.decode(vm.parseJson(epochJson, ".updates.after.updateData"), (bytes[]));
        pythAfterTime = uint64(vm.parseJsonUintArray(epochJson, ".updates.after.publishTimes")[0]);

        string memory friOpenJson = vm.readFile("test/fixtures/oracle-sync/friday-opening.json");
        pythFriOpenData = abi.decode(vm.parseJson(friOpenJson, ".updateData"), (bytes[]));
        pythFriOpenTime = uint64(vm.parseJsonUintArray(friOpenJson, ".publishTimes")[0]);
    }

    function _settleJuniorDeposit(
        address lp,
        uint256 amount
    ) internal {
        deal(USDG, lp, amount);
        vm.startPrank(lp);
        IERC20(USDG).approve(address(d.juniorVault), amount);
        uint256 reqId = d.juniorVault.requestDeposit(amount, lp, lp);
        vm.stopPrank();

        uint256 targetEpochStart = d.housePool.lpEpochStart(reqId);
        // Settle cleanly with cached mark when flat (no open positions yet), strictly advancing time.
        vm.warp(targetEpochStart + 1);
        vm.roll(vm.getBlockNumber() + 1);
        d.housePool.settleLpEpoch(d.engine.lastMarkPrice(), d.engine.lastMarkTime());
        vm.prank(lp);
        d.juniorVault.claimDeposit(reqId, amount, lp, lp);
    }

    function _fundTraderUsdg(
        address trader,
        uint256 amount
    ) internal {
        deal(USDG, trader, amount);
        vm.startPrank(trader);
        IERC20(USDG).approve(address(d.clearinghouse), amount);
        d.clearinghouse.depositMargin(amount);
        vm.stopPrank();
    }

    function _openRequest(
        bytes32 clientOrderId,
        CfdTypes.Side side,
        uint256 sizeDelta,
        uint256 marginDelta,
        uint256 targetPrice
    ) internal view returns (OrderV3Types.OrderRequest memory) {
        return OrderV3Types.OrderRequest({
            clientOrderId: clientOrderId,
            side: side,
            sizeDelta: sizeDelta,
            marginDelta: marginDelta,
            targetPrice: targetPrice,
            isClose: false,
            bounds: OrderV3Types.ExecutionBounds({
                submitBy: uint64(vm.getBlockTimestamp()),
                executionWindowSeconds: uint32(d.router.maxExecutionWindowSeconds()),
                allowedExecutionModes: 1,
                expectedConfigHash: d.lifecycleBook.currentExecutionConfigHash(),
                maxExecutionBountyAssets: 250_000,
                maxExecutionNotionalAssets: 50_000e6,
                maxGrossAccountDebitAssets: marginDelta + 500e6,
                maxActionChargeAssets: 500e6,
                maxExplicitFeesAssets: 500e6,
                maxPostPositionSize: sizeDelta,
                minPostSettlementBalanceAssets: 0,
                minPostPositionEquityAssets: 0,
                maxPostLeverageBps: 200_000
            })
        });
    }

    function _closeRequest(
        bytes32 clientOrderId,
        CfdTypes.Side side,
        uint256 sizeDelta,
        uint256 targetPrice
    ) internal view returns (OrderV3Types.OrderRequest memory) {
        return OrderV3Types.OrderRequest({
            clientOrderId: clientOrderId,
            side: side,
            sizeDelta: sizeDelta,
            marginDelta: 0,
            targetPrice: targetPrice,
            isClose: true,
            bounds: OrderV3Types.ExecutionBounds({
                submitBy: uint64(vm.getBlockTimestamp()),
                executionWindowSeconds: uint32(d.router.maxExecutionWindowSeconds()),
                allowedExecutionModes: 1,
                expectedConfigHash: d.lifecycleBook.currentExecutionConfigHash(),
                maxExecutionBountyAssets: 0,
                maxExecutionNotionalAssets: 50_000e6,
                maxGrossAccountDebitAssets: type(uint256).max,
                maxActionChargeAssets: type(uint256).max,
                maxExplicitFeesAssets: type(uint256).max,
                maxPostPositionSize: 0,
                minPostSettlementBalanceAssets: 0,
                minPostPositionEquityAssets: 0,
                maxPostLeverageBps: type(uint32).max
            })
        });
    }

    function _acrossDynamicCall(
        address target,
        bytes memory callData
    ) internal pure returns (IArbitrumAcrossMulticallHandler.Call memory) {
        IArbitrumAcrossMulticallHandler.Replacement[] memory replacements =
            new IArbitrumAcrossMulticallHandler.Replacement[](1);
        replacements[0] = IArbitrumAcrossMulticallHandler.Replacement({token: USDG, offset: 36});
        return IArbitrumAcrossMulticallHandler.Call({
            target: ACROSS_MULTICALL_HANDLER,
            callData: abi.encodeCall(
                IArbitrumAcrossMulticallHandler.makeCallWithBalance, (target, callData, 0, replacements)
            ),
            value: 0
        });
    }

    function _trackedUsdg(
        address trader,
        address lp
    ) internal view returns (uint256) {
        return IERC20(USDG).balanceOf(address(d.housePool)) + IERC20(USDG).balanceOf(address(d.juniorVault))
            + IERC20(USDG).balanceOf(address(d.seniorVault)) + IERC20(USDG).balanceOf(address(d.clearinghouse))
            + IERC20(USDG).balanceOf(trader) + IERC20(USDG).balanceOf(lp);
    }

    function _configureVerifierEnv(
        DeployPerpsArbitrumOne.DeployedContracts memory deployed
    ) internal {
        vm.setEnv("PERPS_DEPLOYER", vm.toString(deployer));
        vm.setEnv("PERPS_OWNER", vm.toString(MULTISIG_OWNER));
        vm.setEnv("PERPS_TREASURY", vm.toString(PROTOCOL_TREASURY));
        vm.setEnv("PERPS_GUARDIAN", vm.toString(GUARDIAN));
        vm.setEnv("PERPS_SETTLEMENT_TOKEN", vm.toString(deployed.settlementToken));
        vm.setEnv("PERPS_CLEARINGHOUSE", vm.toString(address(deployed.clearinghouse)));
        vm.setEnv("PERPS_ENGINE", vm.toString(address(deployed.engine)));
        vm.setEnv("PERPS_TERMINAL_NAV_BOOK", vm.toString(address(deployed.terminalNavBook)));
        vm.setEnv("PERPS_ENGINE_PLANNER", vm.toString(address(deployed.planner)));
        vm.setEnv("PERPS_ENGINE_SETTLEMENT_SIDECAR", vm.toString(address(deployed.settlementSidecar)));
        vm.setEnv("PERPS_ENGINE_ADMIN", vm.toString(address(deployed.engineAdmin)));
        vm.setEnv(
            "PERPS_HOUSE_POOL_REDEMPTION_MATH_SIDECAR", vm.toString(address(deployed.housePoolRedemptionMathSidecar))
        );
        vm.setEnv("PERPS_HOUSE_POOL", vm.toString(address(deployed.housePool)));
        vm.setEnv("PERPS_SENIOR_VAULT", vm.toString(address(deployed.seniorVault)));
        vm.setEnv("PERPS_JUNIOR_VAULT", vm.toString(address(deployed.juniorVault)));
        vm.setEnv("PERPS_ACCOUNT_LENS", vm.toString(address(deployed.accountLens)));
        vm.setEnv("PERPS_ENGINE_LENS", vm.toString(address(deployed.engineLens)));
        vm.setEnv("PERPS_ORDER_POLICY_EVALUATOR", vm.toString(address(deployed.orderPolicyEvaluator)));
        vm.setEnv("PERPS_CLOSE_PREVIEW", vm.toString(address(deployed.closePreview)));
        vm.setEnv("PERPS_ORDER_EXECUTION_SIDECAR", vm.toString(address(deployed.orderExecutionSidecar)));
        vm.setEnv("PERPS_ORDER_RECOVERY_SIDECAR", vm.toString(deployed.orderExecutionSidecar.recoverySidecar()));
        vm.setEnv("PERPS_ORDER_ROUTER", vm.toString(address(deployed.router)));
        vm.setEnv("PERPS_LIQUIDATION_BATCH_SIDECAR", vm.toString(address(deployed.liquidationBatchSidecar)));
        vm.setEnv("PERPS_ORDER_LIFECYCLE_BOOK", vm.toString(address(deployed.lifecycleBook)));
        vm.setEnv("PERPS_POSITION_PROTECTION_BOOK", vm.toString(deployed.positionProtectionBook));
        vm.setEnv("PERPS_ORACLE", vm.toString(deployed.pletherOracle));
        vm.setEnv("PERPS_ORDER_ROUTER_ADMIN", vm.toString(deployed.routerAdmin));
        vm.setEnv("PERPS_PUBLIC_LENS", vm.toString(address(deployed.publicLens)));
        vm.setEnv("PERPS_SETTLEMENT_MONITOR_LENS", vm.toString(address(deployed.settlementMonitorLens)));
        vm.setEnv("PERPS_SETTLEMENT_MONITOR_SIDECAR", vm.toString(address(deployed.settlementMonitorLensSidecar)));
        vm.setEnv("PERPS_EMERGENCY_COORDINATOR", vm.toString(address(deployed.emergencyPauseCoordinator)));
    }

}
