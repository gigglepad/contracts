// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";
import {IGiggleFactory, IGiggleToken} from "./interfaces/IGiggle.sol";

/// @title GiggleToken
/// @notice Fixed-supply token with no transfer tax, no owner and no mint function. It also tracks each
/// holder's share of BNB rewards; the BNB itself is held by GiggleTreasury.
contract GiggleToken is ERC20, ERC20Permit, IGiggleToken {
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000e18;

    uint256 private constant PRECISION = 2 ** 128;
    /// @dev Rewards start once 1% of the supply is held by wallets that earn. Until then they buy back and burn.
    /// Otherwise someone with a few cents of a new coin would get all the rewards of the next big buy. It also
    /// keeps `rewardPerToken` far from overflow.
    uint256 private constant MIN_ELIGIBLE = 10_000_000e18;
    /// @dev Transient slot: net tokens that left the PoolManager in this transaction.
    uint256 private constant NET_OUT_SLOT = uint256(keccak256("gigglepad.token.netOut"));
    /// @dev Transient slot: 1 from the coin's creation until its first buy, and never after the launch transaction.
    uint256 private constant FIRST_BUY_SLOT = uint256(keccak256("gigglepad.token.firstBuy"));

    address public immutable factory;
    address public immutable poolManager;
    address public immutable hook;
    address public immutable treasury;

    /// @notice Wallets holding less than this earn no holder rewards. Zero means everyone earns.
    uint256 public immutable minHolding;

    /// @notice Nobody can buy from the pool once it would leave their wallet with more than this. Zero for no limit.
    /// It never changes. The one exception is the creator's first buy, inside the launch transaction, which has no
    /// limit. It does not limit selling, or sending coins between wallets, so nobody can get stuck.
    uint256 public immutable maxWallet;

    string public metadataURI;

    /// @notice Supply held by wallets that earn rewards. Leaves out the pool, GigglePad's contracts and
    /// wallets below `minHolding`.
    uint256 public eligibleSupply;
    uint256 public rewardPerToken;
    mapping(address account => uint256) private _rewardPaid;
    mapping(address account => uint256) private _rewardOwed;

    event RewardAdded(uint256 amount);
    event RewardConsumed(address indexed account, uint256 amount);

    error OnlyTreasury();
    error OverMaxWallet();

    constructor()
        ERC20(IGiggleFactory(msg.sender).pendingName(), IGiggleFactory(msg.sender).pendingSymbol())
        ERC20Permit(IGiggleFactory(msg.sender).pendingName())
    {
        IGiggleFactory f = IGiggleFactory(msg.sender);
        factory = msg.sender;
        poolManager = f.poolManager();
        hook = f.hook();
        treasury = f.treasury();
        metadataURI = f.pendingMetadataURI();
        minHolding = f.pendingMinHolding();
        maxWallet = f.pendingMaxWallet();
        _mint(f.hook(), TOTAL_SUPPLY);
        _setFirstBuy(1);
    }

    /// @notice Permanently removes tokens from the total supply.
    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    /// @notice BNB rewards `account` can claim through GiggleTreasury.
    function claimable(address account) public view returns (uint256) {
        if (isExcluded(account)) return 0;
        return _rewardOwed[account]
            + (earningBalance(account) * (rewardPerToken - _rewardPaid[account])) / PRECISION;
    }

    /// @notice The part of `account`'s balance that earns rewards: all of it, or nothing.
    function earningBalance(address account) public view returns (uint256) {
        uint256 balance = balanceOf(account);
        return balance < minHolding || isExcluded(account) ? 0 : balance;
    }

    /// @notice The pool and GigglePad contracts do not earn holder rewards.
    function isExcluded(address account) public view returns (bool) {
        return account == poolManager || account == hook || account == treasury || account == factory
            || account == address(0) || account == address(0xdead) || account == address(this);
    }

    /// @notice Whether a reward can go to holders right now. If not, the treasury uses it to buy back and burn.
    /// @dev The PoolManager lends its tokens for free within a transaction. A borrower could look like the largest
    /// holder for a moment, so holders earn nothing while tokens are out.
    function hasEarners() public view returns (bool) {
        return eligibleSupply >= MIN_ELIGIBLE && _netOut() <= 0;
    }

    function notifyReward(uint256 amount) external {
        if (msg.sender != treasury) revert OnlyTreasury();
        emit RewardAdded(amount);
        // The treasury asks `hasEarners` first, in the same call.
        rewardPerToken += (amount * PRECISION) / eligibleSupply;
    }

    function consumeRewards(address account) external returns (uint256 amount) {
        if (msg.sender != treasury) revert OnlyTreasury();
        if (isExcluded(account)) return 0;
        _accrue(account);
        amount = _rewardOwed[account];
        _rewardOwed[account] = 0;
        emit RewardConsumed(account, amount);
    }

    function _accrue(address account) private {
        _rewardOwed[account] = claimable(account);
        _rewardPaid[account] = rewardPerToken;
    }

    function _netOut() private view returns (int256 net) {
        uint256 slot = NET_OUT_SLOT;
        assembly ("memory-safe") {
            net := tload(slot)
        }
    }

    function _setNetOut(int256 net) private {
        uint256 slot = NET_OUT_SLOT;
        assembly ("memory-safe") {
            tstore(slot, net)
        }
    }

    function _isFirstBuy() private view returns (bool yes) {
        uint256 slot = FIRST_BUY_SLOT;
        assembly ("memory-safe") {
            yes := tload(slot)
        }
    }

    function _setFirstBuy(uint256 value) private {
        uint256 slot = FIRST_BUY_SLOT;
        assembly ("memory-safe") {
            tstore(slot, value)
        }
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == poolManager) _setNetOut(_netOut() + int256(value));
        if (to == poolManager) _setNetOut(_netOut() - int256(value));

        bool fromEarns = !isExcluded(from);
        bool toEarns = !isExcluded(to);
        // Settle rewards on the old balances before they change.
        if (fromEarns) _accrue(from);
        if (toEarns) _accrue(to);
        uint256 earning = eligibleSupply;
        if (fromEarns) earning -= earningBalance(from);
        if (toEarns && to != from) earning -= earningBalance(to);

        super._update(from, to, value);

        // Everything bought leaves the PoolManager before it reaches a wallet, whichever app or bot was used.
        if (maxWallet > 0 && from == poolManager && toEarns) {
            // The factory makes the creator's first buy right after creating the coin, before it calls anyone else.
            if (_isFirstBuy()) _setFirstBuy(0);
            else if (balanceOf(to) > maxWallet) revert OverMaxWallet();
        }

        if (fromEarns) earning += earningBalance(from);
        if (toEarns && to != from) earning += earningBalance(to);
        eligibleSupply = earning;
    }
}
