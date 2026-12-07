// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.39;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Minimal HousePool surface required by `RevenueStreamer`.
interface IHousePoolRevenueTarget {

    /// @notice Six-decimal settlement token held as pool collateral.
    function settlementToken() external view returns (IERC20);

    /// @notice Pulls settlement token from an authorized donor into canonical pool revenue accounting.
    function donateRevenue(
        uint256 amountAssets
    ) external;

}

/// @title RevenueStreamer
/// @notice Least-authority linear revenue streamer that drips funded settlement token into `HousePool.donateRevenue`.
/// @dev Designed to stream external yield (such as USDG reserve rewards) smoothly into LP NAV without lump-sum
///      deposit sniping or repeated owner multisig signatures. The configured keeper can only release already-vested
///      funds into `HOUSE_POOL` and cannot modify streams, redirect funds, or withdraw assets. Governance retains
///      funding, keeper rotation, unvested cancellation, and non-settlement token rescue authority.
/// @custom:security-contact contact@plether.com
contract RevenueStreamer is Ownable2Step, ReentrancyGuardTransient {

    using SafeERC20 for IERC20;

    /// @notice Minimum stream duration accepted by `fundStream`.
    uint64 public constant MIN_STREAM_DURATION = 1 hours;
    /// @notice Maximum stream duration accepted by `fundStream`.
    uint64 public constant MAX_STREAM_DURATION = 365 days;

    /// @notice Target HousePool receiving dripped revenue.
    IHousePoolRevenueTarget public immutable HOUSE_POOL;
    /// @notice Six-decimal settlement token read from `HOUSE_POOL` at deployment.
    IERC20 public immutable SETTLEMENT_TOKEN;

    /// @notice Operational account authorized to call `drip()` alongside the owner; zero disables keeper dripping.
    address public keeper;
    /// @notice Total settlement token committed to the current active stream window (6 decimals).
    uint256 public streamTotalAssets;
    /// @notice Settlement token already dripped from the current active stream window (6 decimals).
    uint256 public streamDrippedAssets;
    /// @notice Start timestamp of the current active stream window.
    uint64 public streamStartTime;
    /// @notice End timestamp of the current active stream window.
    uint64 public streamEndTime;

    /// @notice A required address parameter was zero.
    error RevenueStreamer__ZeroAddress();
    /// @notice A required contract dependency had no deployed bytecode.
    error RevenueStreamer__TargetHasNoCode(address target);
    /// @notice A caller other than the owner or configured keeper attempted to drip vested revenue.
    error RevenueStreamer__Unauthorized();
    /// @notice A funding or rescue call supplied a zero amount.
    error RevenueStreamer__ZeroAmount();
    /// @notice A stream duration fell outside `[MIN_STREAM_DURATION, MAX_STREAM_DURATION]`.
    error RevenueStreamer__InvalidDuration(uint64 duration);
    /// @notice A settlement-token transfer delivered a different amount than requested.
    error RevenueStreamer__UnexpectedTransferAmount(uint256 expected, uint256 actual);
    /// @notice No vested revenue is currently available to drip.
    error RevenueStreamer__NothingToDrip();
    /// @notice No unvested stream balance remains to cancel.
    error RevenueStreamer__NoUnvestedAssets();
    /// @notice No unsolicited settlement-token excess exists above the active stream commitment.
    error RevenueStreamer__NoExcessAssets();
    /// @notice Governance attempted to rescue the settlement token through `rescueToken`.
    error RevenueStreamer__CannotRescueSettlementToken();

    /// @notice Emitted when governance updates or disables the keeper role.
    event KeeperUpdated(address indexed previousKeeper, address indexed newKeeper);
    /// @notice Emitted when governance funds or rolls over a linear revenue stream.
    event StreamFunded(
        address indexed funder, uint256 addedAssets, uint256 newStreamTotalAssets, uint64 startTime, uint64 endTime
    );
    /// @notice Emitted when vested revenue is dripped into `HOUSE_POOL`.
    event RevenueDripped(address indexed caller, uint256 amountAssets, uint256 remainingStreamAssets);
    /// @notice Emitted when governance cancels the unvested portion of an active stream.
    event StreamCancelled(address indexed recipient, uint256 returnedUnvestedAssets, uint256 remainingVestedAssets);
    /// @notice Emitted when governance sweeps unsolicited settlement token above the active stream commitment.
    event ExcessSwept(address indexed recipient, uint256 amountAssets);
    /// @notice Emitted when governance rescues an accidentally transferred non-settlement ERC-20 token.
    event TokenRescued(address indexed token, address indexed recipient, uint256 amount);

    /// @notice Creates a non-upgradeable linear revenue streamer permanently bound to one HousePool.
    /// @dev `HOUSE_POOL.setRevenueDistributor(address(this))` must be configured by HousePool governance before
    ///      `drip()` can deliver funds.
    /// @param housePool Deployed HousePool contract receiving dripped revenue.
    /// @param initialOwner Initial governance owner controlling stream funding and keeper rotation.
    constructor(
        address housePool,
        address initialOwner
    ) Ownable(initialOwner) {
        if (housePool == address(0)) {
            revert RevenueStreamer__ZeroAddress();
        }
        if (housePool.code.length == 0) {
            revert RevenueStreamer__TargetHasNoCode(housePool);
        }
        IERC20 token = IHousePoolRevenueTarget(housePool).settlementToken();
        if (address(token) == address(0)) {
            revert RevenueStreamer__ZeroAddress();
        }
        if (address(token).code.length == 0) {
            revert RevenueStreamer__TargetHasNoCode(address(token));
        }

        HOUSE_POOL = IHousePoolRevenueTarget(housePool);
        SETTLEMENT_TOKEN = token;
    }

    /// @notice Ownership cannot be renounced so governance retains stream funding, keeper rotation, and recovery control.
    function renounceOwnership() public view override onlyOwner {
        revert OwnableInvalidOwner(address(0));
    }

    /// @notice Updates or disables the operational keeper allowed to call `drip()`.
    /// @param newKeeper New keeper address, or zero to restrict dripping to the owner.
    function setKeeper(
        address newKeeper
    ) external onlyOwner {
        emit KeeperUpdated(keeper, newKeeper);
        keeper = newKeeper;
    }

    /// @notice Total vested amount of the active stream at the current timestamp (6 decimals).
    function vestedAssets() public view returns (uint256) {
        uint256 total = streamTotalAssets;
        if (total == 0 || block.timestamp <= streamStartTime) {
            return 0;
        }
        if (block.timestamp >= streamEndTime) {
            return total;
        }
        return Math.mulDiv(total, block.timestamp - streamStartTime, streamEndTime - streamStartTime);
    }

    /// @notice Vested settlement token currently ready to be dripped into `HOUSE_POOL` (6 decimals).
    function dripableAssets() public view returns (uint256) {
        uint256 vested = vestedAssets();
        return vested > streamDrippedAssets ? vested - streamDrippedAssets : 0;
    }

    /// @notice Unvested settlement token remaining in the active stream (6 decimals).
    function unvestedAssets() public view returns (uint256) {
        uint256 vested = vestedAssets();
        return streamTotalAssets > vested ? streamTotalAssets - vested : 0;
    }

    /// @notice Total undripped settlement token still committed to `HOUSE_POOL` (vested + unvested, 6 decimals).
    function remainingStreamAssets() public view returns (uint256) {
        return streamTotalAssets > streamDrippedAssets ? streamTotalAssets - streamDrippedAssets : 0;
    }

    /// @notice Unsolicited settlement token held above the active stream commitment (6 decimals).
    function excessAssets() public view returns (uint256) {
        uint256 raw = SETTLEMENT_TOKEN.balanceOf(address(this));
        uint256 committed = remainingStreamAssets();
        return raw > committed ? raw - committed : 0;
    }

    /// @notice Funds a new linear stream or rolls any remaining unvested balance into a new window.
    /// @dev Flushes any already-vested undripped revenue to `HOUSE_POOL` first so earned LP yield is never re-locked.
    /// @param amountAssets Nonzero settlement token amount to pull from the owner (6 decimals).
    /// @param duration Linear streaming duration in seconds within `[MIN_STREAM_DURATION, MAX_STREAM_DURATION]`.
    function fundStream(
        uint256 amountAssets,
        uint64 duration
    ) external onlyOwner nonReentrant {
        if (amountAssets == 0) {
            revert RevenueStreamer__ZeroAmount();
        }
        if (duration < MIN_STREAM_DURATION || duration > MAX_STREAM_DURATION) {
            revert RevenueStreamer__InvalidDuration(duration);
        }

        _dripIfAvailable();
        uint256 carryOverUnvested = remainingStreamAssets();

        uint256 balanceBefore = SETTLEMENT_TOKEN.balanceOf(address(this));
        SETTLEMENT_TOKEN.safeTransferFrom(msg.sender, address(this), amountAssets);
        uint256 balanceAfter = SETTLEMENT_TOKEN.balanceOf(address(this));
        uint256 received = balanceAfter >= balanceBefore ? balanceAfter - balanceBefore : 0;
        if (received != amountAssets) {
            revert RevenueStreamer__UnexpectedTransferAmount(amountAssets, received);
        }

        uint256 newTotal = carryOverUnvested + amountAssets;
        uint64 startTime = uint64(block.timestamp);
        uint64 endTime = startTime + duration;

        streamTotalAssets = newTotal;
        streamDrippedAssets = 0;
        streamStartTime = startTime;
        streamEndTime = endTime;

        emit StreamFunded(msg.sender, amountAssets, newTotal, startTime, endTime);
    }

    /// @notice Releases all currently vested revenue into `HOUSE_POOL.donateRevenue`.
    /// @dev Callable only by the owner or configured keeper to prevent arbitrary traders from triggering on-demand
    ///      pool-cash swings during delayed-order settlement windows.
    /// @return amountAssets Exact settlement token amount dripped into `HOUSE_POOL` (6 decimals).
    function drip() external nonReentrant returns (uint256 amountAssets) {
        if (msg.sender != owner() && msg.sender != keeper) {
            revert RevenueStreamer__Unauthorized();
        }
        amountAssets = _dripIfAvailable();
        if (amountAssets == 0) {
            revert RevenueStreamer__NothingToDrip();
        }
    }

    /// @notice Cancels the unvested remainder of the active stream and returns it to `recipient`.
    /// @dev Never claws back already-vested funds; any vested-but-undripped balance remains earmarked for `HOUSE_POOL`.
    /// @param recipient Nonzero recipient receiving the returned unvested settlement token.
    /// @return returnedAssets Exact unvested settlement token returned to `recipient` (6 decimals).
    function cancelStream(
        address recipient
    ) external onlyOwner nonReentrant returns (uint256 returnedAssets) {
        if (recipient == address(0)) {
            revert RevenueStreamer__ZeroAddress();
        }
        uint256 vested = vestedAssets();
        returnedAssets = streamTotalAssets > vested ? streamTotalAssets - vested : 0;
        if (returnedAssets == 0) {
            revert RevenueStreamer__NoUnvestedAssets();
        }

        if (vested <= streamDrippedAssets) {
            _clearStream();
        } else {
            streamTotalAssets = vested;
            streamEndTime = uint64(block.timestamp);
        }

        SETTLEMENT_TOKEN.safeTransfer(recipient, returnedAssets);
        emit StreamCancelled(recipient, returnedAssets, remainingStreamAssets());
    }

    /// @notice Sweeps unsolicited settlement token held above the active stream commitment.
    /// @param recipient Nonzero recipient receiving the excess settlement token.
    /// @return amountAssets Excess settlement token transferred to `recipient` (6 decimals).
    function sweepExcess(
        address recipient
    ) external onlyOwner nonReentrant returns (uint256 amountAssets) {
        if (recipient == address(0)) {
            revert RevenueStreamer__ZeroAddress();
        }
        amountAssets = excessAssets();
        if (amountAssets == 0) {
            revert RevenueStreamer__NoExcessAssets();
        }
        SETTLEMENT_TOKEN.safeTransfer(recipient, amountAssets);
        emit ExcessSwept(recipient, amountAssets);
    }

    /// @notice Rescues accidentally transferred non-settlement ERC-20 tokens.
    /// @param token Non-settlement ERC-20 token address.
    /// @param recipient Nonzero recipient receiving the rescued tokens.
    /// @param amount Nonzero token amount to transfer.
    function rescueToken(
        address token,
        address recipient,
        uint256 amount
    ) external onlyOwner nonReentrant {
        if (token == address(0) || recipient == address(0)) {
            revert RevenueStreamer__ZeroAddress();
        }
        if (token == address(SETTLEMENT_TOKEN)) {
            revert RevenueStreamer__CannotRescueSettlementToken();
        }
        if (amount == 0) {
            revert RevenueStreamer__ZeroAmount();
        }
        IERC20(token).safeTransfer(recipient, amount);
        emit TokenRescued(token, recipient, amount);
    }

    function _dripIfAvailable() internal returns (uint256 amountAssets) {
        amountAssets = dripableAssets();
        if (amountAssets == 0) {
            return 0;
        }

        uint256 nextDripped = streamDrippedAssets + amountAssets;
        if (nextDripped == streamTotalAssets) {
            _clearStream();
        } else {
            streamDrippedAssets = nextDripped;
        }

        SETTLEMENT_TOKEN.forceApprove(address(HOUSE_POOL), amountAssets);
        HOUSE_POOL.donateRevenue(amountAssets);
        SETTLEMENT_TOKEN.forceApprove(address(HOUSE_POOL), 0);

        emit RevenueDripped(msg.sender, amountAssets, remainingStreamAssets());
    }

    function _clearStream() private {
        streamTotalAssets = 0;
        streamDrippedAssets = 0;
        streamStartTime = 0;
        streamEndTime = 0;
    }

}
