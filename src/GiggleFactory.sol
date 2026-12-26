// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {GigglePool} from "./libraries/GigglePool.sol";
import {GiggleToken} from "./GiggleToken.sol";
import {
    IAggregatorV3,
    IGiggleDonations,
    IGiggleFactory,
    IGiggleHook,
    IGiggleRouter,
    IGiggleTreasury
} from "./interfaces/IGiggle.sol";

/// @title GiggleFactory
/// @notice Launches a token in one transaction: creates it, opens its Uniswap V4 pool with all of the
/// supply locked inside, and sends half of the launch fee to Giggle Academy.
contract GiggleFactory is IGiggleFactory, Ownable2Step, ReentrancyGuard {
    /// @notice Every token address ends in 91991e, which reads as "giggle".
    uint24 public constant SUFFIX = 0x91991e;
    uint256 public constant START_MARKET_CAP_USD = 5_000;
    uint256 public constant MAX_PRICE_AGE = 1 hours;
    /// @notice BNB prices outside this range, in dollars, are taken for a broken or false feed and stop launches.
    uint256 public constant MIN_BNB_USD = 20;
    uint256 public constant MAX_BNB_USD = 25_000;
    /// @notice The owner can never ask for more than this to launch a coin.
    uint256 public constant MAX_LAUNCH_FEE = 0.05 ether;
    uint256 private constant SUPPLY_TOKENS = 1_000_000_000;
    uint256 private constant BPS = 10_000;
    uint8 public constant MAX_FEE_PERCENT = 10;
    uint256 public constant MAX_MIN_HOLDING = 10_000_000e18;
    /// @notice A coin launched before launches are open, so GigglePad's own token, sells at most this much of itself
    /// to one wallet: 3.5% of the supply. It is fixed in the coin for good. Only the first buy, made by `launch`
    /// itself, is free of it. Coins launched later have no limit.
    uint256 public constant FIRST_COIN_MAX_WALLET = 35_000_000e18;

    struct LaunchParams {
        string name;
        string symbol;
        string metadataURI;
        /// @dev Trading fees in whole percent, 0 to 10 each and not both 0.
        uint8 buyFeePercent;
        uint8 sellFeePercent;
        /// @dev How the creator's side is divided, in basis points. Must total 10,000.
        uint16 creatorBps;
        uint16 holdersBps;
        uint16 burnBps;
        uint16 liquidityBps;
        /// @dev Wallet that gets the creator's part, or zero for the caller.
        address earner;
        /// @dev Approved asset for payouts, or zero for BNB.
        address payoutAsset;
        /// @dev Tokens a wallet must hold to earn holder rewards. At most 1% of the supply.
        uint256 minHolding;
        /// @dev True to trade only on GigglePad until the coin graduates, false to be open to every app at once.
        bool curve;
        /// @dev Salt whose first 20 bytes are the caller's address, so nobody can take the launch address.
        bytes32 salt;
        /// @dev Minimum tokens from the optional first buy.
        uint256 minTokensOut;
    }

    address public immutable poolManager;
    address public immutable treasury;
    IGiggleDonations public immutable donations;

    address public hook;
    IGiggleRouter public router;
    IAggregatorV3 public priceFeed;
    /// @notice Paid on every launch. Half goes to Giggle Academy and half to GigglePad's treasury wallet.
    uint256 public launchFee = 0.001 ether;

    /// @notice False until the owner opens launches, so GigglePad's own token can be the first coin.
    /// Once true it stays true: there is no function that sets it back.
    bool public launchesOpen;
    /// @notice Besides the owner, the one wallet that can launch before launches are open. Zero for none.
    address public firstLauncher;

    string public pendingName;
    string public pendingSymbol;
    string public pendingMetadataURI;
    uint256 public pendingMinHolding;

    address[] public allTokens;
    mapping(address token => bool) public isGiggleToken;

    event Launched(address indexed token, address indexed creator, LaunchParams params, int24 startTick);
    event Initialized(address hook, address router);
    event LaunchFeeChanged(uint256 launchFee);
    event PriceFeedChanged(address priceFeed);
    event LaunchesOpened();
    event FirstLauncherChanged(address indexed launcher);

    error AlreadySet();
    error InvalidAddress();
    error InvalidText();
    error InvalidFee();
    error LaunchFeeTooHigh();
    error CannotRenounce();
    error InvalidSplit();
    error InvalidAsset();
    error InvalidMinHolding();
    error LaunchesClosed();
    error SaltNotYours();
    error WrongSuffix();
    error LaunchFeeRequired();
    error BadPrice();
    error FirstBuyMissing();

    constructor(
        address poolManager_,
        address treasury_,
        IGiggleDonations donations_,
        IAggregatorV3 priceFeed_,
        address owner_
    ) Ownable(owner_) {
        poolManager = poolManager_;
        treasury = treasury_;
        donations = donations_;
        priceFeed = priceFeed_;
    }

    /// @notice One-time wiring, done by the deploy script.
    function initialize(address hook_, IGiggleRouter router_) external onlyOwner {
        if (hook != address(0)) revert AlreadySet();
        if (hook_ == address(0) || address(router_) == address(0)) revert InvalidAddress();
        hook = hook_;
        router = router_;
        emit Initialized(hook_, address(router_));
    }

    /// @notice Launches a token. Send `launchFee`, plus any BNB to spend on the first buy.
    function launch(LaunchParams calldata p) external payable nonReentrant returns (address token) {
        if (msg.value < launchFee) revert LaunchFeeRequired();
        _check(msg.sender, p);

        int24 startTick = currentStartTick();

        pendingName = p.name;
        pendingSymbol = p.symbol;
        pendingMetadataURI = p.metadataURI;
        pendingMinHolding = p.minHolding;
        token = address(new GiggleToken{salt: p.salt}());
        delete pendingName;
        delete pendingSymbol;
        delete pendingMetadataURI;
        delete pendingMinHolding;
        _checkSuffix(token);

        isGiggleToken[token] = true;
        allTokens.push(token);
        IGiggleTreasury(treasury).register(
            token,
            IGiggleTreasury.TokenConfig({
                creator: p.earner == address(0) ? msg.sender : p.earner,
                creatorBps: p.creatorBps,
                holdersBps: p.holdersBps,
                burnBps: p.burnBps,
                liquidityBps: p.liquidityBps,
                payoutAsset: p.payoutAsset
            })
        );
        emit Launched(token, msg.sender, p, startTick);
        IGiggleHook(hook).launch(
            token, uint16(p.buyFeePercent) * 100, uint16(p.sellFeePercent) * 100, p.curve, startTick
        );

        // The first buy comes before the fee is paid out, so nobody is called while the new pool is untouched.
        uint256 fee = launchFee;
        if (msg.value > fee) {
            router.buy{value: msg.value - fee}(token, msg.sender, p.minTokensOut, block.timestamp);
        } else if (p.minTokensOut > 0) {
            revert FirstBuyMissing(); // the launch fee rose and used up the BNB meant for the first buy
        }
        if (fee > 0) {
            // Half each. An odd wei goes to Giggle Academy.
            uint256 kept = fee / 2;
            donations.donate{value: fee - kept}(token, IGiggleDonations.Kind.Launch);
            if (kept > 0) IGiggleTreasury(treasury).keepLaunchFee{value: kept}(token);
        }
    }

    /// @notice Reverts if `launcher` could not launch `p`. Returns the address the coin would get.
    /// @dev GiggleTogether calls this before a group may collect any BNB.
    function checkLaunch(address launcher, LaunchParams calldata p) external view returns (address token) {
        _check(launcher, p);
        bytes32 codeHash = keccak256(type(GiggleToken).creationCode);
        token = address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", address(this), p.salt, codeHash)))));
        _checkSuffix(token);
    }

    function _check(address launcher, LaunchParams calldata p) private view {
        // Group launches come through here too, before a group may collect any BNB.
        if (!launchesOpen && launcher != owner() && launcher != firstLauncher) revert LaunchesClosed();
        if (address(bytes20(p.salt)) != launcher) revert SaltNotYours();
        if (
            bytes(p.name).length == 0 || bytes(p.name).length > 48 || bytes(p.symbol).length == 0
                || bytes(p.symbol).length > 16 || bytes(p.metadataURI).length > 256
        ) revert InvalidText();
        if (
            p.buyFeePercent > MAX_FEE_PERCENT || p.sellFeePercent > MAX_FEE_PERCENT
                || p.buyFeePercent + p.sellFeePercent == 0
        ) revert InvalidFee();
        if (uint256(p.creatorBps) + p.holdersBps + p.burnBps + p.liquidityBps != BPS) revert InvalidSplit();
        if (p.minHolding > MAX_MIN_HOLDING) revert InvalidMinHolding();
        if (p.payoutAsset != address(0) && !IGiggleTreasury(treasury).isPayoutAsset(p.payoutAsset)) {
            revert InvalidAsset();
        }
    }

    /// @notice Pool tick for a $5,000 market cap at the current BNB price, to the nearest 0.6%.
    function currentStartTick() public view returns (int24) {
        (, int256 answer,, uint256 updatedAt,) = priceFeed.latestRoundData();
        if (answer <= 0 || updatedAt + MAX_PRICE_AGE < block.timestamp) revert BadPrice();
        uint256 dollar = 10 ** priceFeed.decimals();
        if (uint256(answer) < MIN_BNB_USD * dollar || uint256(answer) > MAX_BNB_USD * dollar) revert BadPrice();
        // tokens per BNB = supply x (USD per BNB) / market cap
        uint256 ratioX128 = FullMath.mulDiv(
            SUPPLY_TOKENS * uint256(answer), 2 ** 128, START_MARKET_CAP_USD * dollar
        );
        // sqrt(ratio x 2^128) x 2^32 = sqrt(ratio) x 2^96
        int24 tick = TickMath.getTickAtSqrtPrice(uint160(Math.sqrt(ratioX128) << 32));
        int24 spacing = GigglePool.TICK_SPACING;
        // The ratio is always far above 1, so the tick is positive and this rounds to nearest.
        if (tick <= 0) revert BadPrice();
        return ((tick + spacing / 2) / spacing) * spacing;
    }

    /// @notice The limit a coin gets if it launches now. Zero for none. Read by the coin's constructor.
    function pendingMaxWallet() external view returns (uint256) {
        return launchesOpen ? 0 : FIRST_COIN_MAX_WALLET;
    }

    /// @dev Virtual only so unit tests can skip the 16-million-attempt search.
    function _checkSuffix(address token) internal pure virtual {
        if (uint24(uint160(token)) != SUFFIX) revert WrongSuffix();
    }

    /// @notice Hash used to search for salts. It is the same for every token.
    function tokenInitCodeHash() external pure returns (bytes32) {
        return keccak256(type(GiggleToken).creationCode);
    }

    function tokenCount() external view returns (uint256) {
        return allTokens.length;
    }

    /// @notice Lets everyone launch, for good.
    function openLaunches() external onlyOwner {
        if (launchesOpen) revert AlreadySet();
        launchesOpen = true;
        emit LaunchesOpened();
    }

    /// @notice Picks the wallet that launches GigglePad's own token. It only matters while launches are closed.
    function setFirstLauncher(address launcher) external onlyOwner {
        firstLauncher = launcher;
        emit FirstLauncherChanged(launcher);
    }

    function setLaunchFee(uint256 newFee) external onlyOwner {
        if (newFee > MAX_LAUNCH_FEE) revert LaunchFeeTooHigh();
        launchFee = newFee;
        emit LaunchFeeChanged(newFee);
    }

    /// @dev Without an owner, launches could stay closed for good. Hand the ownership over instead.
    function renounceOwnership() public pure override {
        revert CannotRenounce();
    }

    function setPriceFeed(IAggregatorV3 newFeed) external onlyOwner {
        if (address(newFeed) == address(0)) revert InvalidAddress();
        priceFeed = newFeed;
        emit PriceFeedChanged(address(newFeed));
    }
}
