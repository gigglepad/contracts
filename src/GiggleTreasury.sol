// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint96} from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {GigglePool} from "./libraries/GigglePool.sol";
import {PancakePath} from "./libraries/PancakePath.sol";
import {
    IGiggleDonations,
    IGiggleFactory,
    IGiggleHook,
    IGiggleToken,
    IGiggleTreasury,
    IPancakeV3Router
} from "./interfaces/IGiggle.sol";

/// @title GiggleTreasury
/// @notice Splits every trading fee and pays it out. Each fee is divided between the creator's side
/// (creator, holders, burn, liquidity) and the platform (owner, GigglePad token holders, Giggle Academy, liquidity,
/// buyback and burn).
/// @dev The owner can change how future fees are split. The owner cannot take fees already credited to
/// someone else, change a token's total fee, or touch liquidity.
contract GiggleTreasury is IGiggleTreasury, IUnlockCallback, Ownable2Step, ReentrancyGuard {
    using StateLibrary for IPoolManager;
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    uint256 private constant BPS = 10_000;
    /// @dev Buybacks and liquidity top-ups wait until at least this much is available.
    uint256 public constant MIN_MARKET_ACTION = 0.002 ether;
    /// @notice Time between buybacks or top-ups for one token. With the size limit, trading around one of them
    /// always loses money. Someone who holds through many can still gain, at the risk of the price falling.
    uint256 public constant MARKET_INTERVAL = 5 minutes;
    /// @notice Donations and the owner's share are sent once this much is waiting, so no trade pays gas to
    /// move dust. Anyone can call `payNow` to send less.
    uint256 public constant MIN_PAYOUT = 0.0005 ether;
    /// @notice The least the platform share can be.
    uint256 public constant MIN_SHARE = 100;
    /// @notice The most that GigglePad token holders can get of the platform share. With more, someone who holds
    /// nearly all of the token could profit from trading with themselves.
    uint256 public constant MAX_HOLDERS_SPLIT = 3_000;
    /// @dev Enough for a multisig wallet to receive BNB, too little for a recipient to waste traders' gas.
    uint256 private constant RECIPIENT_GAS = 100_000;

    /// @notice Platform share of fees, in basis points, before and after graduation.
    struct Share {
        uint16 beforeGraduation;
        uint16 afterGraduation;
        bool isSet;
    }

    /// @notice How the platform share is divided, in basis points. Must total 10,000.
    struct Split {
        uint16 owner;
        uint16 holders;
        uint16 donation;
        uint16 liquidity;
        uint16 burn;
    }

    IPoolManager public immutable poolManager;
    IGiggleDonations public immutable donations;
    IPancakeV3Router public immutable payoutRouter;

    address public hook;
    address public factory;
    /// @notice The GigglePad token. Zero until the owner sets it, once.
    address public platformToken;
    address public feeRecipient;

    Share public defaultShare = Share({beforeGraduation: 3_000, afterGraduation: 3_000, isSet: true});
    Split public split = Split({owner: 5_000, holders: 2_000, donation: 1_000, liquidity: 1_000, burn: 1_000});
    mapping(address token => Share) public tokenShare;
    mapping(address token => TokenConfig) private _config;
    /// @notice PancakeSwap V3 route from WBNB for each approved payout asset.
    mapping(address asset => bytes) public payoutPath;

    // Balances owed. All amounts are in BNB.
    mapping(address token => uint256) public creatorOwed;
    /// @notice Waiting to buy back and burn. Address zero holds the platform's part until its token exists.
    mapping(address token => uint256) public burnPending;
    mapping(address token => uint256) public donationPending;
    /// @notice Waiting to deepen a coin's locked pool. Address zero holds the platform's part until its token exists.
    mapping(address token => uint256) public liquidityPending;
    uint256 public ownerPending;
    /// @notice GigglePad token holders' share from before the token existed. Released gradually.
    uint256 public holdersReserve;
    /// @notice Everything owed to anyone. Always covered by this contract's BNB plus its PoolManager claims.
    uint256 public totalOwed;

    /// @notice When a token last had a buyback or liquidity top-up.
    mapping(address token => uint256) public lastMarketAction;

    event Initialized(address hook, address factory);
    event TokenRegistered(address indexed token, TokenConfig config);
    event FeeSplit(
        address indexed token,
        uint256 creator,
        uint256 holders,
        uint256 burn,
        uint256 liquidity,
        uint256 platform
    );
    event CreatorPaid(address indexed token, address indexed creator, uint256 bnbAmount, address asset, uint256 paid);
    event CreatorChanged(address indexed token, address indexed from, address indexed to);
    event RewardPaid(address indexed token, address indexed holder, uint256 bnbAmount, address asset, uint256 paid);
    event OwnerPaid(address indexed recipient, uint256 amount);
    event LaunchFeeKept(address indexed token, uint256 amount);
    event BoughtAndBurned(address indexed token, uint256 bnbAmount, uint256 tokensBurned);
    event LiquidityLocked(address indexed token, uint256 bnbAmount, uint128 liquidity);
    event DefaultShareChanged(uint16 beforeGraduation, uint16 afterGraduation);
    event TokenShareChanged(address indexed token, uint16 beforeGraduation, uint16 afterGraduation, bool isSet);
    event SplitChanged(Split split);
    event PlatformTokenSet(address indexed token);
    event FeeRecipientChanged(address indexed recipient);
    event PayoutAssetChanged(address indexed asset, bytes path);

    error AlreadySet();
    error OnlyHook();
    error OnlyFactory();
    error OnlyCreator();
    error OnlyPoolManager();
    error UnknownToken();
    error WrongAsset();
    error InvalidShare();
    error InvalidPath();
    error InvalidAddress();
    error NothingToClaim();
    error MinimumRequired();
    error PartialSwap();
    error PaymentFailed();
    error CannotRenounce();

    constructor(
        IPoolManager poolManager_,
        IGiggleDonations donations_,
        IPancakeV3Router payoutRouter_,
        address owner_,
        address feeRecipient_
    ) Ownable(owner_) {
        if (feeRecipient_ == address(0)) revert InvalidAddress();
        poolManager = poolManager_;
        donations = donations_;
        payoutRouter = payoutRouter_;
        feeRecipient = feeRecipient_;
    }

    /// @dev BNB only arrives from the PoolManager. Fees are never sent here directly.
    receive() external payable {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
    }

    /// @notice One-time wiring, done by the deploy script.
    function initialize(address hook_, address factory_) external onlyOwner {
        if (hook != address(0)) revert AlreadySet();
        if (hook_ == address(0) || factory_ == address(0)) revert InvalidAddress();
        hook = hook_;
        factory = factory_;
        emit Initialized(hook_, factory_);
    }

    // ------------------------------------------------------------ fee intake

    function register(address token, TokenConfig calldata config) external {
        if (msg.sender != factory) revert OnlyFactory();
        checkEarner(token, config.creator);
        _config[token] = config;
        emit TokenRegistered(token, config);
    }

    /// @notice Credits one trade's fee. Called by the hook during the swap, so it only does bookkeeping.
    function record(address token, uint256 amount, bool graduated) external {
        if (msg.sender != hook) revert OnlyHook();
        TokenConfig storage config = _config[token];
        totalOwed += amount;

        uint256 platform = (amount * platformShareOf(token, graduated)) / BPS;
        uint256 rest = amount - platform;
        uint256 toHolders = (rest * config.holdersBps) / BPS;
        uint256 toBurn = (rest * config.burnBps) / BPS;
        uint256 toLiquidity = (rest * config.liquidityBps) / BPS;
        if (toHolders > 0 && !IGiggleToken(token).hasEarners()) {
            // Nobody can earn this yet. Saving it up would hand the pile to whoever qualifies first, so it
            // buys back and burns the coin instead, which helps every holder.
            toBurn += toHolders;
            toHolders = 0;
        }
        uint256 toCreator = rest - toHolders - toBurn - toLiquidity;

        if (toCreator > 0) creatorOwed[token] += toCreator;
        if (toBurn > 0) burnPending[token] += toBurn;
        if (toLiquidity > 0) liquidityPending[token] += toLiquidity;
        if (toHolders > 0) IGiggleToken(token).notifyReward(toHolders);
        if (platform > 0) _recordPlatform(token, platform);

        emit FeeSplit(token, toCreator, toHolders, toBurn, toLiquidity, platform);
    }

    function _recordPlatform(address token, uint256 amount) private {
        Split memory s = split;
        address giggle = platformToken;
        uint256 toHolders = (amount * s.holders) / BPS;
        uint256 toDonation = (amount * s.donation) / BPS;
        uint256 toLiquidity = (amount * s.liquidity) / BPS;
        uint256 toBurn = (amount * s.burn) / BPS;

        donationPending[token] += toDonation;
        liquidityPending[giggle] += toLiquidity;
        burnPending[giggle] += toBurn;
        ownerPending += amount - toHolders - toDonation - toLiquidity - toBurn;

        if (toHolders == 0) return;
        if (giggle == address(0) || !IGiggleToken(giggle).hasEarners()) {
            holdersReserve += toHolders;
        } else {
            // Release the reserve in step with new fees, so nobody can buy in just to catch a lump sum.
            uint256 release = holdersReserve < toHolders ? holdersReserve : toHolders;
            holdersReserve -= release;
            IGiggleToken(giggle).notifyReward(toHolders + release);
        }
    }

    /// @notice Takes GigglePad's half of a launch fee. All of it is for the treasury wallet: it is not shared
    /// out like a trading fee. It is sent on at once, or waits as `ownerPending` if the wallet can't take it.
    function keepLaunchFee(address token) external payable nonReentrant {
        if (msg.sender != factory) revert OnlyFactory();
        uint256 amount = msg.value;
        if (amount == 0) return;
        emit LaunchFeeKept(token, amount);
        address to = feeRecipient;
        bool ok;
        assembly ("memory-safe") {
            ok := call(RECIPIENT_GAS, to, amount, 0, 0, 0, 0)
        }
        if (ok) {
            emit OwnerPaid(to, amount);
        } else {
            // A misconfigured recipient must not block launches.
            ownerPending += amount;
            totalOwed += amount;
        }
    }

    // --------------------------------------------------------------- payouts

    /// @notice Pushes out everything automatic for `token` that is worth its gas: the donation, the owner's
    /// share, and its buyback and burn. Anyone can call it. The GigglePad router calls it after every trade.
    function sync(address token) external nonReentrant {
        _sync(token, MIN_PAYOUT);
    }

    /// @notice Like `sync`, but also sends amounts below `MIN_PAYOUT`. The caller pays the gas for it.
    function payNow(address token) external nonReentrant {
        _sync(token, 1);
    }

    function _sync(address token, uint256 minimum) private {
        if (_config[token].creator == address(0)) revert UnknownToken();
        uint256 donation = donationPending[token];
        uint256 owed = ownerPending;
        if (donation < minimum) donation = 0;
        if (owed < minimum) owed = 0;

        // Most trades stop here: nothing is due, so nothing more is spent.
        bool act = _marketActionDue(token);
        if (!act && donation == 0 && owed == 0) return;

        if (act || address(this).balance < donation + owed) poolManager.unlock(abi.encode(token));

        uint256 bought = act ? IERC20(token).balanceOf(address(this)) : 0;
        if (bought > 0) IGiggleToken(token).burn(bought);

        if (donation > 0) {
            donationPending[token] = 0;
            totalOwed -= donation;
            donations.donate{value: donation}(token, IGiggleDonations.Kind.Trade);
        }

        if (owed > 0) {
            // Subtracted, not zeroed: a donation just above may have led to a trade that added to it.
            ownerPending -= owed;
            totalOwed -= owed;
            address to = feeRecipient;
            bool ok;
            assembly ("memory-safe") {
                ok := call(RECIPIENT_GAS, to, owed, 0, 0, 0, 0)
            }
            if (ok) {
                emit OwnerPaid(to, owed);
            } else {
                // A misconfigured recipient must not block donations or burns.
                ownerPending += owed;
                totalOwed += owed;
            }
        }
    }

    /// @notice Pays the creator of `token`.
    /// @param inAsset True to receive the payout asset chosen at launch, false for BNB.
    /// @param minOut Smallest asset amount to accept. Ignored for BNB.
    function claimCreator(address token, bool inAsset, uint256 minOut) external nonReentrant {
        TokenConfig storage config = _config[token];
        if (msg.sender != config.creator) revert OnlyCreator();
        uint256 amount = creatorOwed[token];
        if (amount == 0) revert NothingToClaim();
        creatorOwed[token] = 0;
        address asset = inAsset ? config.payoutAsset : address(0);
        uint256 paid = _pay(msg.sender, amount, asset, minOut);
        emit CreatorPaid(token, msg.sender, amount, asset, paid);
    }

    /// @notice Pays the caller's holder rewards for `token`.
    function claimRewards(address token, bool inAsset, uint256 minOut) external nonReentrant {
        TokenConfig storage config = _config[token];
        if (config.creator == address(0)) revert UnknownToken();
        uint256 amount = IGiggleToken(token).consumeRewards(msg.sender);
        if (amount == 0) revert NothingToClaim();
        address asset = inAsset ? config.payoutAsset : address(0);
        uint256 paid = _pay(msg.sender, amount, asset, minOut);
        emit RewardPaid(token, msg.sender, amount, asset, paid);
    }

    /// @notice Claims many coins at once: one transaction and one payment, or one swap, instead of one each.
    /// @param asCreator Coins the caller earns creator fees from.
    /// @param asHolder Coins the caller earns holder rewards from.
    /// @param asset Zero for BNB, or the payout asset that every listed coin offers.
    /// @param minOut Smallest total asset amount to accept. Ignored for BNB.
    function claimMany(address[] calldata asCreator, address[] calldata asHolder, address asset, uint256 minOut)
        external
        nonReentrant
    {
        uint256 creators = asCreator.length;
        uint256[] memory amounts = new uint256[](creators + asHolder.length);
        uint256 total;
        for (uint256 i; i < amounts.length; ++i) {
            address token = i < creators ? asCreator[i] : asHolder[i - creators];
            TokenConfig storage config = _config[token];
            if (config.creator == address(0)) revert UnknownToken();
            if (asset != address(0) && config.payoutAsset != asset) revert WrongAsset();
            if (i < creators) {
                if (msg.sender != config.creator) revert OnlyCreator();
                amounts[i] = creatorOwed[token];
                creatorOwed[token] = 0;
            } else {
                amounts[i] = IGiggleToken(token).consumeRewards(msg.sender);
            }
            total += amounts[i];
        }
        if (total == 0) revert NothingToClaim();
        uint256 paid = _pay(msg.sender, total, asset, minOut);
        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] == 0) continue;
            uint256 part = FullMath.mulDiv(paid, amounts[i], total);
            if (i < creators) emit CreatorPaid(asCreator[i], msg.sender, amounts[i], asset, part);
            else emit RewardPaid(asHolder[i - creators], msg.sender, amounts[i], asset, part);
        }
    }

    /// @notice Gives a coin's creator earnings to another wallet, for good. Unclaimed earnings go with them.
    function giveCreator(address token, address to) external {
        TokenConfig storage config = _config[token];
        if (msg.sender != config.creator) revert OnlyCreator();
        checkEarner(token, to);
        config.creator = to;
        emit CreatorChanged(token, msg.sender, to);
    }

    /// @notice Reverts for addresses that can never claim, so nothing sent to them is stuck for good.
    function checkEarner(address token, address to) public view {
        if (
            to == address(0) || to == address(this) || to == address(donations) || to == hook || to == factory
                || to == address(poolManager) || to == token || to == address(IGiggleFactory(factory).router())
        ) revert InvalidAddress();
    }

    function _pay(address to, uint256 amount, address asset, uint256 minOut) private returns (uint256 paid) {
        totalOwed -= amount;
        if (address(this).balance < amount) poolManager.unlock(abi.encode(address(0)));
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert PaymentFailed();
            return amount;
        }
        if (minOut == 0) revert MinimumRequired();
        bytes memory path = payoutPath[asset];
        if (path.length == 0) revert InvalidPath();
        bytes32 before = PancakePath.holdings(address(payoutRouter), path);
        paid = payoutRouter.exactInput{value: amount}(
            IPancakeV3Router.ExactInputParams({
                path: path,
                recipient: to,
                deadline: block.timestamp,
                amountIn: amount,
                amountOutMinimum: minOut
            })
        );
        if (PancakePath.holdings(address(payoutRouter), path) != before) revert PartialSwap();
    }

    // -------------------------------------------------------- market actions

    /// @dev Address zero means "only collect BNB". Otherwise also buy back, and deepen the coin's pool.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        address token = abi.decode(data, (address));

        uint256 claims = poolManager.balanceOf(address(this), 0);
        if (claims > 0) {
            poolManager.burn(address(this), 0, claims);
            poolManager.take(CurrencyLibrary.ADDRESS_ZERO, address(this), claims);
        }
        // One action per token every five minutes, each too small to be worth sandwiching (see `_marketCap`).
        if (token != address(0) && _marketActionDue(token)) {
            // The larger of the two goes first. Never both at once: each moves the price up a little.
            bool acted = liquidityPending[token] > burnPending[token]
                ? _deepen(token) || _buyback(token)
                : _buyback(token) || _deepen(token);
            if (acted) lastMarketAction[token] = block.timestamp;
        }
        return "";
    }

    function _marketActionDue(address token) private view returns (bool) {
        if (block.timestamp < lastMarketAction[token] + MARKET_INTERVAL) return false;
        return burnPending[token] >= MIN_MARKET_ACTION || liquidityPending[token] >= MIN_MARKET_ACTION;
    }

    /// @dev A trader who surrounds a purchase of size B with a buy and a sell gains at most about 2B/R per
    /// BNB traded and pays the buy fee plus the sell fee, where R is the pool's virtual BNB reserve. B is
    /// therefore kept at a quarter of (half those two fees) x R, and only one purchase runs per interval.
    /// The trader may be the token's creator or a holder and get part of the fee back, so only the part
    /// nobody can get back (the platform's, the burn's and the liquidity's) counts as the fee here.
    function _marketCap(address token, uint160 sqrtPriceX96, uint128 liquidity) private view returns (uint256) {
        uint256 virtualBnb = FullMath.mulDiv(liquidity, FixedPoint96.Q96, sqrtPriceX96);
        uint256 share = Math.min(platformShareOf(token, false), platformShareOf(token, true));
        TokenConfig storage config = _config[token];
        // Holders can get their part twice while `holdersReserve` lasts. The rest is a safety margin.
        uint256 lost = share * (BPS - 3 * uint256(split.holders))
            + (BPS - share) * (uint256(config.burnBps) + config.liquidityBps);
        return FullMath.mulDiv(virtualBnb, IGiggleHook(hook).roundTripFeeBps(token) * lost, BPS ** 3) / 8;
    }

    function _buyback(address token) private returns (bool) {
        uint256 amount = burnPending[token];
        if (amount < MIN_MARKET_ACTION) return false;
        PoolKey memory key = GigglePool.key(token, hook);
        (uint160 sqrtPriceX96, uint128 liquidity) = _poolState(key);
        uint256 cap = _marketCap(token, sqrtPriceX96, liquidity);
        if (amount > cap) amount = cap;
        if (amount == 0) return false;

        uint256 tokens = _buy(key, amount);
        burnPending[token] -= amount;
        totalOwed -= amount;
        emit BoughtAndBurned(token, amount, tokens);
        return true;
    }

    /// @dev Adds a coin's liquidity share to its locked range, for good.
    function _deepen(address token) private returns (bool) {
        uint256 amount = liquidityPending[token];
        if (amount < MIN_MARKET_ACTION) return false;
        PoolKey memory key = GigglePool.key(token, hook);
        (uint160 sqrtPriceX96, uint128 poolLiquidity) = _poolState(key);
        uint256 cap = _marketCap(token, sqrtPriceX96, poolLiquidity);
        if (amount > cap) amount = cap;
        if (amount == 0) return false;

        // Part of the BNB buys tokens. For this range the exact part is amount / (2 - sqrt(P / Pstart)).
        uint160 sqrtStart = TickMath.getSqrtPriceAtTick(IGiggleHook(hook).startTickOf(token));
        uint256 ratio = sqrtPriceX96 >= sqrtStart
            ? FixedPoint96.Q96
            : FullMath.mulDiv(sqrtPriceX96, FixedPoint96.Q96, sqrtStart);
        uint256 toSwap = FullMath.mulDiv(amount, FixedPoint96.Q96, 2 * FixedPoint96.Q96 - ratio);
        uint256 tokens = _buy(key, toSwap);

        (sqrtPriceX96,) = _poolState(key);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96, TickMath.getSqrtPriceAtTick(GigglePool.MIN_TICK), sqrtStart, amount - toSwap, tokens
        );
        uint256 spent = toSwap;
        if (liquidity > 0) {
            (BalanceDelta delta,) = poolManager.modifyLiquidity(
                key,
                IPoolManager.ModifyLiquidityParams({
                    tickLower: GigglePool.MIN_TICK,
                    tickUpper: IGiggleHook(hook).startTickOf(token),
                    liquidityDelta: uint256(liquidity).toInt256(),
                    salt: 0
                }),
                ""
            );
            // Amounts can be positive if someone donated to the pool; then there is nothing to pay.
            if (delta.amount0() < 0) {
                uint256 bnb = uint256(uint128(-delta.amount0()));
                poolManager.sync(CurrencyLibrary.ADDRESS_ZERO);
                poolManager.settle{value: bnb}();
                spent += bnb;
            } else if (delta.amount0() > 0) {
                // Leave it in the pool manager as a claim; it is unallocated surplus.
                poolManager.mint(address(this), 0, uint256(uint128(delta.amount0())));
            }
            Currency currency = Currency.wrap(token);
            if (delta.amount1() < 0) {
                poolManager.sync(currency);
                IERC20(token).safeTransfer(address(poolManager), uint256(uint128(-delta.amount1())));
                poolManager.settle();
            } else if (delta.amount1() > 0) {
                poolManager.take(currency, address(this), uint256(uint128(delta.amount1())));
            }
        }
        liquidityPending[token] -= spent;
        totalOwed -= spent;
        emit LiquidityLocked(token, spent, liquidity);
        return true;
    }

    /// @dev Buys with an exact amount of BNB. The hook charges no fee on treasury trades.
    function _buy(PoolKey memory key, uint256 bnbAmount) private returns (uint256 tokens) {
        BalanceDelta delta = poolManager.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: true,
                amountSpecified: -bnbAmount.toInt256(),
                sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            ""
        );
        poolManager.sync(CurrencyLibrary.ADDRESS_ZERO);
        poolManager.settle{value: uint256(uint128(-delta.amount0()))}();
        tokens = uint256(uint128(delta.amount1()));
        poolManager.take(key.currency1, address(this), tokens);
    }

    /// @dev Before the first buy the price sits on the edge of the range and active liquidity reads zero,
    /// which makes the cap zero, so no market action runs on an untraded pool.
    function _poolState(PoolKey memory key)
        private
        view
        returns (uint160 sqrtPriceX96, uint128 liquidity)
    {
        (sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        liquidity = poolManager.getLiquidity(key.toId());
    }

    // ----------------------------------------------------------------- owner

    /// @notice Sets the platform share for every token without its own setting. Applies to future trades.
    function setDefaultShare(uint16 beforeGraduation, uint16 afterGraduation) external onlyOwner {
        _checkShare(beforeGraduation, afterGraduation);
        defaultShare = Share(beforeGraduation, afterGraduation, true);
        emit DefaultShareChanged(beforeGraduation, afterGraduation);
    }

    /// @notice Sets the platform share for one token, or returns it to the default with `isSet` false.
    function setTokenShare(address token, uint16 beforeGraduation, uint16 afterGraduation, bool isSet)
        external
        onlyOwner
    {
        if (_config[token].creator == address(0)) revert UnknownToken();
        if (isSet) _checkShare(beforeGraduation, afterGraduation);
        tokenShare[token] = Share(beforeGraduation, afterGraduation, isSet);
        emit TokenShareChanged(token, beforeGraduation, afterGraduation, isSet);
    }

    /// @dev Never zero: on a coin whose creator gets every fee back, trading around a buyback would cost nothing.
    function _checkShare(uint16 beforeGraduation, uint16 afterGraduation) private pure {
        if (
            beforeGraduation < MIN_SHARE || beforeGraduation > BPS || afterGraduation < MIN_SHARE
                || afterGraduation > BPS
        ) revert InvalidShare();
    }

    function setSplit(Split calldata newSplit) external onlyOwner {
        uint256 total = uint256(newSplit.owner) + newSplit.holders + newSplit.donation + newSplit.liquidity
            + newSplit.burn;
        if (total != BPS || newSplit.holders > MAX_HOLDERS_SPLIT) revert InvalidShare();
        split = newSplit;
        emit SplitChanged(newSplit);
    }

    /// @notice Names the GigglePad token, once. Its whole fee then uses the platform split.
    function setPlatformToken(address token) external onlyOwner {
        if (platformToken != address(0)) revert AlreadySet();
        if (_config[token].creator == address(0)) revert UnknownToken();
        platformToken = token;
        burnPending[token] += burnPending[address(0)];
        burnPending[address(0)] = 0;
        liquidityPending[token] += liquidityPending[address(0)];
        liquidityPending[address(0)] = 0;
        tokenShare[token] = Share(uint16(BPS), uint16(BPS), true);
        emit PlatformTokenSet(token);
        emit TokenShareChanged(token, uint16(BPS), uint16(BPS), true);
    }

    /// @dev Without an owner, the shares waiting for the GigglePad token could be stuck for good.
    function renounceOwnership() public pure override {
        revert CannotRenounce();
    }

    function setFeeRecipient(address recipient) external onlyOwner {
        if (recipient == address(0)) revert InvalidAddress();
        feeRecipient = recipient;
        emit FeeRecipientChanged(recipient);
    }

    /// @notice Approves assets that people can be paid in and can pay with, or removes one with an empty path.
    /// @param paths PancakeSwap V3 routes, each starting at WBNB and ending at its asset.
    function setPayoutAssets(address[] calldata assets, bytes[] calldata paths) external onlyOwner {
        if (assets.length != paths.length) revert InvalidPath();
        address wbnb = payoutRouter.WETH9();
        for (uint256 i; i < assets.length; ++i) {
            bytes memory path = paths[i];
            if (path.length > 0) {
                if (path.length < 43 || (path.length - 20) % 23 != 0) revert InvalidPath();
                if (PancakePath.tokenAt(path, 0) != wbnb) revert InvalidPath();
                if (PancakePath.tokenAt(path, path.length - 20) != assets[i]) revert InvalidPath();
            }
            payoutPath[assets[i]] = path;
            emit PayoutAssetChanged(assets[i], path);
        }
    }

    // ----------------------------------------------------------------- views

    function configOf(address token) external view returns (TokenConfig memory) {
        return _config[token];
    }

    function platformShareOf(address token, bool graduated) public view returns (uint256) {
        Share memory share = tokenShare[token];
        if (!share.isSet) share = defaultShare;
        return graduated ? share.afterGraduation : share.beforeGraduation;
    }

    function isPayoutAsset(address asset) external view returns (bool) {
        return payoutPath[asset].length > 0;
    }
}
