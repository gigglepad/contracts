// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {GiggleFactory} from "./GiggleFactory.sol";
import {GiggleVault} from "./GiggleVault.sol";
import {VaultHub} from "./VaultHub.sol";

/// @title GiggleLocker
/// @notice Locks GigglePad coins until a date, or releases them bit by bit, for yourself or someone else.
/// Locked coins keep earning holder rewards, and the person the lock is for can claim them at any time.
/// @dev No owner, no fee, and no way to end a lock early, for anyone.
contract GiggleLocker is VaultHub {
    using SafeERC20 for IERC20;

    /// @dev Stops a mistyped year from locking coins for a lifetime.
    uint256 public constant MAX_TIME = 3_650 days;

    /// @param start When coins begin to come free. Nothing is free before it.
    /// @param end When all of them are free. The same as `start` when they all come free at once.
    struct Lock {
        address token;
        address recipient;
        address lockedBy;
        uint64 start;
        uint64 end;
        GiggleVault vault;
        uint256 amount;
        uint256 withdrawn;
    }

    Lock[] private _locks;

    event Locked(
        uint256 indexed id,
        address indexed token,
        address indexed recipient,
        address lockedBy,
        address vault,
        uint256 amount,
        uint64 start,
        uint64 end
    );
    event Withdrawn(uint256 indexed id, uint256 amount);
    event RewardsPaid(uint256 indexed id, address indexed recipient, address asset, uint256 amount);

    error NotGigglePadCoin();
    error BadRecipient();
    error BadTimes();
    error NothingToLock();
    error OnlyRecipient();
    error NothingUnlocked();
    error NoRewards();
    error WrongRewardAsset();
    error RewardTooSmall();

    constructor(GiggleFactory factory_) VaultHub(factory_) {}

    // ------------------------------------------------------------------ lock

    /// @notice Locks `amount` of `token` for `recipient`. Needs an allowance.
    /// @param start When coins begin to come free. A time in the past means now.
    /// @param end When all of them are free. Equal to `start` to free them all at once.
    function lock(address token, address recipient, uint256 amount, uint64 start, uint64 end)
        public
        nonReentrant
        returns (uint256 id)
    {
        if (!factory.isGiggleToken(token)) revert NotGigglePadCoin();
        if (amount == 0) revert NothingToLock();
        if (recipient == address(this) || recipient == address(0xdead)) revert BadRecipient();
        treasury.checkEarner(token, recipient);
        if (start < block.timestamp) start = uint64(block.timestamp);
        if (end < start || end == block.timestamp || end > block.timestamp + MAX_TIME) revert BadTimes();

        id = _locks.length;
        GiggleVault vault = GiggleVault(payable(Clones.clone(vaultCode)));
        _locks.push(Lock(token, recipient, msg.sender, start, end, vault, amount, 0));
        IERC20(token).safeTransferFrom(msg.sender, address(vault), amount);
        emit Locked(id, token, recipient, msg.sender, address(vault), amount, start, end);
    }

    /// @notice Locks with a signed approval, so no separate approve transaction is needed.
    function lockWithPermit(
        address token,
        address recipient,
        uint256 amount,
        uint64 start,
        uint64 end,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external returns (uint256 id) {
        // If someone submits the permit first, the allowance is already in place.
        try IERC20Permit(token).permit(msg.sender, address(this), amount, deadline, v, r, s) {} catch {}
        return lock(token, recipient, amount, start, end);
    }

    // -------------------------------------------------------------- take out

    /// @notice Sends the recipient every coin that has come free.
    function withdraw(uint256 id) external nonReentrant returns (uint256 amount) {
        Lock storage l = _locks[id];
        if (msg.sender != l.recipient) revert OnlyRecipient();
        amount = _freed(l) - l.withdrawn;
        if (amount == 0) revert NothingUnlocked();
        l.withdrawn += amount;
        _sendToken(l.vault, l.token, msg.sender, amount);
        emit Withdrawn(id, amount);
    }

    /// @notice Pays the caller the holder rewards earned by coins in their locks. Works while they are locked.
    /// @param asset Zero for BNB, or the payout asset that every listed lock's coin offers.
    /// @param minOut Smallest total asset amount to accept. Ignored for BNB.
    function claimRewards(uint256[] calldata ids, address asset, uint256 minOut)
        external
        nonReentrant
        returns (uint256 total)
    {
        for (uint256 i; i < ids.length; ++i) {
            Lock storage l = _locks[ids[i]];
            if (msg.sender != l.recipient) revert OnlyRecipient();
            if (asset != address(0) && treasury.configOf(l.token).payoutAsset != asset) revert WrongRewardAsset();
            uint256 amount = _collectRewards(l.vault, l.token, asset);
            if (amount == 0) continue;
            total += amount;
            if (asset == address(0)) _sendBnb(l.vault, msg.sender, amount);
            else _sendToken(l.vault, asset, msg.sender, amount);
            emit RewardsPaid(ids[i], msg.sender, asset, amount);
        }
        if (total == 0) revert NoRewards();
        if (asset != address(0) && (minOut == 0 || total < minOut)) revert RewardTooSmall();
    }

    // ----------------------------------------------------------------- views

    function lockCount() external view returns (uint256) {
        return _locks.length;
    }

    function getLock(uint256 id) external view returns (Lock memory) {
        return _locks[id];
    }

    /// @notice Coins that have come free so far, including any already taken out.
    function freed(uint256 id) external view returns (uint256) {
        return _freed(_locks[id]);
    }

    function _freed(Lock storage l) private view returns (uint256) {
        if (block.timestamp >= l.end) return l.amount;
        if (block.timestamp <= l.start) return 0;
        return (l.amount * (block.timestamp - l.start)) / (l.end - l.start);
    }
}
