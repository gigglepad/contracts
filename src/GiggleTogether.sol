// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {GiggleFactory} from "./GiggleFactory.sol";
import {GiggleVault} from "./GiggleVault.sol";
import {VaultHub} from "./VaultHub.sol";
import {IGiggleToken} from "./interfaces/IGiggle.sol";

/// @title GiggleTogether
/// @notice Launches a coin as a group. People put BNB in. Once the target is full the coin launches, all of
/// that BNB makes the first buy in one go, and everyone gets coins at the same price. Until the launch,
/// everyone can take all of their BNB back, whatever else happens. Only in the first hour after a group fills
/// up must they wait, so that nobody can stop a launch by leaving at the last second.
/// @dev No owner and no fee of its own. A member's BNB has only two ways out of the group's vault: back to that
/// member, or into the coin's first buy. That buy pays the coin's normal trading fee, like any other.
///
/// The first buy moves the price above what the group paid on average, so whoever could sell first would be paid
/// by the others. That is why the coins come free slowly, at the same pace for everyone, and why a group is small
/// next to the pool. Taking and selling in the launch transaction gets nothing.
contract GiggleTogether is VaultHub {
    uint256 public constant MIN_TARGET = 0.05 ether;
    /// @notice Keeps the group's own buy from moving the price too far above what it paid.
    uint256 public constant MAX_TARGET = 5 ether;
    /// @notice A launch is refused if it would give the group more than half of the supply. That can only happen
    /// when the pool would open far too cheap, so a false price feed can't be used against members.
    uint256 public constant MAX_COINS = 500_000_000e18;
    /// @notice Smallest amount to join with, unless less than this is needed to fill the group.
    uint256 public constant MIN_JOIN = 0.001 ether;
    uint256 public constant MIN_TIME = 1 hours;
    uint256 public constant MAX_TIME = 30 days;
    /// @notice A full group can still launch this long after its deadline. After that, only refunds are left.
    uint256 public constant EXTRA_TIME = 3 days;
    /// @notice The first time a group fills up, nobody can leave for this long. It gives everyone time to launch it.
    /// It happens only once, so nobody can be kept in by filling the group again and again.
    uint256 public constant FULL_HOLD = 1 hours;
    /// @notice Shortest and longest time over which the coins may come free after the launch.
    uint256 public constant MIN_RELEASE = 1 days;
    uint256 public constant MAX_RELEASE = 365 days;
    /// @notice A launch is refused if the starting price moved by more than about 1.5 times since the group opened.
    int24 public constant MAX_TICK_MOVE = 4_000;
    uint256 private constant PRECISION = 2 ** 128;

    struct Group {
        address creator;
        uint64 deadline;
        /// @dev When it first became full, and when the coin launched.
        uint64 fullAt;
        uint64 launchedAt;
        /// @dev Seconds over which the coins come free, counted from the launch.
        uint64 release;
        /// @dev Where the pool would have opened when the group was made.
        int24 startTick;
        bool launched;
        bool closed;
        GiggleVault vault;
        /// @dev Where the coin will be, known from the start.
        address coin;
        uint128 target;
        uint128 maxEach;
        /// @dev BNB from members. Fixed once the coin has launched.
        uint128 raised;
        /// @dev The creator's own BNB for the launch fee.
        uint128 launchFee;
        /// @dev Coins bought for the group, and how many are still waiting to be taken.
        uint256 coins;
        uint256 coinsLeft;
        /// @dev Holder rewards so far for each coin in the vault.
        uint256 rewardPerCoin;
    }

    struct Member {
        /// @dev BNB put in. Zero again after leaving.
        uint256 paid;
        /// @dev Coins already taken out.
        uint256 taken;
        /// @dev The group's `rewardPerCoin` up to which this member was paid.
        uint256 rewardPaid;
    }

    Group[] private _groups;
    mapping(uint256 id => GiggleFactory.LaunchParams) private _params;
    mapping(uint256 id => mapping(address member => Member)) private _members;

    event Created(
        uint256 indexed id,
        address indexed creator,
        address indexed coin,
        address vault,
        GiggleFactory.LaunchParams params,
        uint256 target,
        uint256 maxEach,
        uint64 deadline,
        uint64 release
    );
    event Joined(uint256 indexed id, address indexed member, uint256 amount, uint256 raised);
    event Left(uint256 indexed id, address indexed member, uint256 amount, uint256 raised);
    event GroupLaunched(uint256 indexed id, address indexed coin, uint256 bnbAmount, uint256 coins);
    event Taken(uint256 indexed id, address indexed member, uint256 coins, uint256 rewards);
    event Closed(uint256 indexed id);
    event LaunchFeeReturned(uint256 indexed id, uint256 amount);

    error WrongLaunchFee();
    error BadTarget();
    error BadDeadline();
    error BadRelease();
    error BadEarner();
    error BadRecipient();
    error NotOpen();
    error GroupFull();
    error TooSmall();
    error OverLimit();
    error NothingPaidIn();
    error AlreadyLaunched();
    error NotLaunched();
    error NotFull();
    error FullForNow();
    error NothingFree();
    error PriceMoved();
    error TooManyCoins();
    error TooLate();
    error LaunchFeeRose();
    error OnlyCreator();

    constructor(GiggleFactory factory_) VaultHub(factory_) {}

    // ---------------------------------------------------------------- create

    /// @notice The vault a creator's group will use. The coin's salt must begin with this address, because the
    /// vault is what launches the coin. That also means nobody else can use the salt.
    function vaultOf(address creator, uint256 nonce) public view returns (address) {
        return Clones.predictDeterministicAddress(vaultCode, _vaultSalt(creator, nonce));
    }

    /// @notice Opens a group. Send exactly the launch fee, which comes back if the coin never launches.
    /// @param p The coin. `earner` becomes the caller if it is empty. `minTokensOut` is not used.
    /// @param release Seconds over which everyone's coins come free after the launch.
    /// @param nonce Any number the caller has not used before.
    function create(
        GiggleFactory.LaunchParams calldata p,
        uint128 target,
        uint128 maxEach,
        uint64 deadline,
        uint64 release,
        uint256 nonce
    ) external payable nonReentrant returns (uint256 id) {
        if (msg.value != factory.launchFee()) revert WrongLaunchFee();
        if (target < MIN_TARGET || target > MAX_TARGET || maxEach < MIN_JOIN || maxEach > target) revert BadTarget();
        if (deadline < block.timestamp + MIN_TIME || deadline > block.timestamp + MAX_TIME) revert BadDeadline();
        if (release < MIN_RELEASE || release > MAX_RELEASE) revert BadRelease();

        GiggleVault vault = GiggleVault(payable(Clones.cloneDeterministic(vaultCode, _vaultSalt(msg.sender, nonce))));
        // A coin that the factory would refuse must not collect money first.
        address coin = factory.checkLaunch(address(vault), p);
        address earner = p.earner == address(0) ? msg.sender : p.earner;
        if (earner == address(vault) || earner == address(this)) revert BadEarner();
        treasury.checkEarner(coin, earner);

        id = _groups.length;
        Group storage g = _groups.push();
        g.creator = msg.sender;
        g.deadline = deadline;
        g.release = release;
        g.startTick = factory.currentStartTick();
        g.vault = vault;
        g.coin = coin;
        g.target = target;
        g.maxEach = maxEach;
        g.launchFee = uint128(msg.value);
        _params[id] = p;
        _params[id].earner = earner;
        _params[id].minTokensOut = 0;
        _toVault(vault, msg.value);
        emit Created(id, msg.sender, coin, address(vault), _params[id], target, maxEach, deadline, release);
    }

    // ------------------------------------------------------------ join, leave

    /// @notice Puts BNB in. Anything above what the group still needs comes straight back.
    function join(uint256 id) external payable nonReentrant {
        _join(id);
    }

    /// @notice Puts in the last BNB and launches the coin in the same transaction.
    function joinAndLaunch(uint256 id) external payable nonReentrant returns (address coin) {
        _join(id);
        return _launch(id);
    }

    function _join(uint256 id) private {
        Group storage g = _groups[id];
        if (g.launched) revert AlreadyLaunched();
        if (g.closed || block.timestamp >= g.deadline) revert NotOpen();
        uint256 room = g.target - g.raised;
        if (room == 0) revert GroupFull();
        uint256 amount = msg.value < room ? msg.value : room;
        if (amount < MIN_JOIN && amount < room) revert TooSmall();
        uint256 paid = _members[id][msg.sender].paid + amount;
        if (paid > g.maxEach) revert OverLimit();

        _members[id][msg.sender].paid = paid;
        g.raised += uint128(amount);
        if (amount == room && g.fullAt == 0) g.fullAt = uint64(block.timestamp);
        emit Joined(id, msg.sender, amount, g.raised);
        _toVault(g.vault, amount);
        if (msg.value > amount) {
            (bool ok,) = msg.sender.call{value: msg.value - amount}("");
            if (!ok) revert TransferFailed();
        }
    }

    /// @notice Gives all of the caller's BNB back, to an address they choose. Works until the coin launches, except
    /// in the hour after the group first fills up. Nothing else can stop it, and there is no time limit.
    function leave(uint256 id, address to) external nonReentrant returns (uint256 amount) {
        Group storage g = _groups[id];
        if (to == address(0)) revert BadRecipient();
        if (g.launched) revert AlreadyLaunched();
        if (!g.closed && g.raised == g.target && block.timestamp < g.fullAt + FULL_HOLD) revert FullForNow();
        amount = _members[id][msg.sender].paid;
        if (amount == 0) revert NothingPaidIn();
        _members[id][msg.sender].paid = 0;
        g.raised -= uint128(amount);
        emit Left(id, msg.sender, amount, g.raised);
        _sendBnb(g.vault, to, amount);
    }

    // ---------------------------------------------------------------- launch

    /// @notice Launches a full group's coin. Anyone can call it.
    function launch(uint256 id) external nonReentrant returns (address coin) {
        return _launch(id);
    }

    function _launch(uint256 id) private returns (address coin) {
        Group storage g = _groups[id];
        if (g.launched) revert AlreadyLaunched();
        if (g.closed) revert NotOpen();
        if (g.raised != g.target) revert NotFull();
        if (block.timestamp > g.deadline + EXTRA_TIME) revert TooLate();
        // Members' BNB must never pay for the launch fee, even if the owner raises it.
        uint256 fee = factory.launchFee();
        if (fee > g.launchFee) revert LaunchFeeRose();
        int24 moved = factory.currentStartTick() - g.startTick;
        if (moved > MAX_TICK_MOVE || moved < -MAX_TICK_MOVE) revert PriceMoved();

        g.launched = true;
        g.launchedAt = uint64(block.timestamp);
        g.launchFee -= uint128(fee);
        coin = g.coin;
        GiggleVault vault = g.vault;
        vault.run(address(factory), fee + g.raised, abi.encodeCall(GiggleFactory.launch, (_params[id])));
        uint256 coins = IERC20(coin).balanceOf(address(vault));
        if (coins > MAX_COINS) revert TooManyCoins();
        g.coins = coins;
        g.coinsLeft = coins;
        emit GroupLaunched(id, coin, g.raised, coins);
    }

    /// @notice Sends the caller's coins that have come free, and the holder rewards of all their coins so far, to an
    /// address they choose. Can be called as often as they like.
    function take(uint256 id, address to) external nonReentrant returns (uint256 coins, uint256 rewards) {
        Group storage g = _groups[id];
        Member storage m = _members[id][msg.sender];
        if (to == address(0)) revert BadRecipient();
        if (!g.launched) revert NotLaunched();
        if (m.paid == 0) revert NothingPaidIn();

        // Coins in the vault all earn the same. Coins that were taken out no longer earn here.
        uint256 collected = g.coinsLeft == 0 ? 0 : _collectRewards(g.vault, g.coin, address(0));
        if (collected > 0) g.rewardPerCoin += (collected * PRECISION) / g.coinsLeft;
        (coins, rewards) = _due(g, m, g.rewardPerCoin);
        if (coins == 0 && rewards == 0) revert NothingFree();
        m.rewardPaid = g.rewardPerCoin;
        m.taken += coins;
        g.coinsLeft -= coins;

        emit Taken(id, msg.sender, coins, rewards);
        if (coins > 0) _sendToken(g.vault, g.coin, to, coins);
        if (rewards > 0) _sendBnb(g.vault, to, rewards);
    }

    /// @dev Coins that are free and not yet taken, and rewards not yet paid.
    function _due(Group storage g, Member storage m, uint256 rewardPerCoin)
        private
        view
        returns (uint256 coins, uint256 rewards)
    {
        uint256 share = (g.coins * m.paid) / g.raised;
        uint256 passed = block.timestamp - g.launchedAt;
        uint256 free = passed >= g.release ? share : (share * passed) / g.release;
        coins = free - m.taken;
        rewards = ((share - m.taken) * (rewardPerCoin - m.rewardPaid)) / PRECISION;
    }

    /// @notice Creator only. Ends a group that has not launched, and returns the creator's launch fee. Members'
    /// BNB is not touched: each takes their own back with `leave`. After a launch it only returns what the
    /// launch fee did not use.
    function close(uint256 id) external nonReentrant {
        Group storage g = _groups[id];
        if (msg.sender != g.creator) revert OnlyCreator();
        if (!g.launched && !g.closed) {
            g.closed = true;
            emit Closed(id);
        }
        uint256 amount = g.launchFee;
        if (amount == 0) return;
        g.launchFee = 0;
        emit LaunchFeeReturned(id, amount);
        _sendBnb(g.vault, msg.sender, amount);
    }

    // ----------------------------------------------------------------- views

    function groupCount() external view returns (uint256) {
        return _groups.length;
    }

    function getGroup(uint256 id) external view returns (Group memory) {
        return _groups[id];
    }

    function paramsOf(uint256 id) external view returns (GiggleFactory.LaunchParams memory) {
        return _params[id];
    }

    function memberOf(uint256 id, address member) external view returns (Member memory) {
        return _members[id][member];
    }

    /// @notice What `take` would give `member` right now, and how many of their coins are still to come free.
    function waitingFor(uint256 id, address member)
        external
        view
        returns (uint256 coins, uint256 rewards, uint256 later)
    {
        Group storage g = _groups[id];
        Member storage m = _members[id][member];
        if (!g.launched || m.paid == 0) return (0, 0, 0);
        uint256 perCoin = g.rewardPerCoin;
        if (g.coinsLeft > 0) {
            perCoin += (IGiggleToken(g.coin).claimable(address(g.vault)) * PRECISION) / g.coinsLeft;
        }
        (coins, rewards) = _due(g, m, perCoin);
        later = (g.coins * m.paid) / g.raised - m.taken - coins;
    }

    function _vaultSalt(address creator, uint256 nonce) private pure returns (bytes32) {
        return keccak256(abi.encode(creator, nonce));
    }

    function _toVault(GiggleVault vault, uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = address(vault).call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
