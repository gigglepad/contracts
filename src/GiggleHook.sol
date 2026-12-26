// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {
    BeforeSwapDelta,
    BeforeSwapDeltaLibrary,
    toBeforeSwapDelta
} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {GigglePool} from "./libraries/GigglePool.sol";
import {IGiggleFactory, IGiggleHook, IGiggleToken, IGiggleTreasury} from "./interfaces/IGiggle.sol";

/// @title GiggleHook
/// @notice Uniswap V4 hook for every GigglePad pool. It
///  - takes the token's fee, up to 10%, in BNB on every buy and sell,
///  - lets a coin's creator lower that fee after launch, and nobody raise it,
///  - keeps coins launched on a bonding curve inside GigglePad until they graduate,
///  - owns the launch liquidity, which can never be removed, and
///  - marks a token as graduated the moment its price reaches 13.8x the launch price.
/// @dev Pools are always BNB (currency0) / token (currency1), so a buy is `zeroForOne`.
/// There is no owner and no function that removes liquidity.
contract GiggleHook is IHooks, IUnlockCallback, IGiggleHook {
    using StateLibrary for IPoolManager;
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    uint256 private constant BPS = 10_000;
    /// @notice A fee can't be cut this soon after the coin's own buyback. They run at most every five minutes.
    uint256 public constant CUT_DELAY = 1 minutes;

    struct PoolInfo {
        uint16 buyFeeBps;
        uint16 sellFeeBps;
        int24 startTick;
        bool graduated;
        /// @dev Until it graduates, a curve coin trades only through GigglePad's own router.
        bool curve;
    }

    IPoolManager public immutable poolManager;
    address public immutable factory;
    address public immutable treasury;

    mapping(address token => PoolInfo) public pools;

    event PoolLaunched(
        address indexed token,
        PoolId indexed id,
        uint16 buyFeeBps,
        uint16 sellFeeBps,
        bool curve,
        int24 startTick,
        uint128 liquidity
    );
    /// @param origin The wallet that sent the transaction. For display only.
    /// @param bnbAmount Total BNB paid by the buyer, or BNB before fees for a seller.
    event Trade(
        address indexed token,
        address indexed origin,
        bool isBuy,
        uint256 bnbAmount,
        uint256 tokenAmount,
        uint256 fee,
        uint160 sqrtPriceX96
    );
    event Graduated(address indexed token, uint160 sqrtPriceX96);
    /// @notice The coin's creator lowered its fee. These are the new fees.
    event FeeLowered(address indexed token, uint16 buyFeeBps, uint16 sellFeeBps);

    error OnlyPoolManager();
    error OnlyFactory();
    error OnlyTreasury();
    error UseTheFactory();
    error LiquidityIsLocked();
    error NotEnoughLiquidity();
    error OnlyOnGigglePad();
    error OnlyCreator();
    error FeeOnlyGoesDown();
    error FeeNeeded();
    error BuybackJustRan();
    error HookNotUsed();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        _;
    }

    constructor(IPoolManager poolManager_, address factory_, address treasury_) {
        poolManager = poolManager_;
        factory = factory_;
        treasury = treasury_;
        Hooks.validateHookPermissions(IHooks(address(this)), permissions());
    }

    function permissions() public pure returns (Hooks.Permissions memory p) {
        p.beforeInitialize = true;
        p.beforeAddLiquidity = true;
        p.beforeRemoveLiquidity = true;
        p.beforeSwap = true;
        p.afterSwap = true;
        p.beforeSwapReturnDelta = true;
        p.afterSwapReturnDelta = true;
    }

    // ---------------------------------------------------------------- launch

    /// @notice Opens the pool and locks the token's whole supply in it. The hook already holds the supply.
    function launch(address token, uint16 buyFeeBps, uint16 sellFeeBps, bool curve, int24 startTick) external {
        if (msg.sender != factory) revert OnlyFactory();
        pools[token] = PoolInfo(buyFeeBps, sellFeeBps, startTick, false, curve);

        PoolKey memory key = GigglePool.key(token, address(this));
        poolManager.initialize(key, TickMath.getSqrtPriceAtTick(startTick));
        uint128 liquidity = abi.decode(poolManager.unlock(abi.encode(token)), (uint128));

        // Rounding leaves a few wei of the token behind.
        uint256 dust = IERC20(token).balanceOf(address(this));
        if (dust > 0) IGiggleToken(token).burn(dust);

        emit PoolLaunched(token, key.toId(), buyFeeBps, sellFeeBps, curve, startTick, liquidity);
    }

    /// @dev Only reached through `launch`: the PoolManager calls back whoever called `unlock`.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        address token = abi.decode(data, (address));
        int24 startTick = pools[token].startTick;
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(
            TickMath.getSqrtPriceAtTick(GigglePool.MIN_TICK),
            TickMath.getSqrtPriceAtTick(startTick),
            IERC20(token).balanceOf(address(this))
        );
        (BalanceDelta delta,) = poolManager.modifyLiquidity(
            GigglePool.key(token, address(this)),
            IPoolManager.ModifyLiquidityParams({
                tickLower: GigglePool.MIN_TICK,
                tickUpper: startTick,
                liquidityDelta: uint256(liquidity).toInt256(),
                salt: 0
            }),
            ""
        );
        Currency currency = Currency.wrap(token);
        poolManager.sync(currency);
        IERC20(token).safeTransfer(address(poolManager), uint256(uint128(-delta.amount1())));
        poolManager.settle();
        return abi.encode(liquidity);
    }

    // ------------------------------------------------------------------- fee

    /// @notice Lowers a coin's trading fee, for good. Only its creator can, as often as they like. No fee can ever go
    /// up again, and nobody else, GigglePad's owner included, can change it. Right after a buyback it waits a minute.
    /// @dev Only the size of the fee changes. How it is shared out was fixed at launch, so every part shrinks in
    /// step. The creator is the wallet that gets the creator's part, so the right moves with `giveCreator`.
    /// @param buyFeePercent New fee on buying, in whole percent. At most what it is now.
    /// @param sellFeePercent New fee on selling, in whole percent. At most what it is now.
    function lowerFee(address token, uint8 buyFeePercent, uint8 sellFeePercent) external {
        if (msg.sender != IGiggleTreasury(treasury).configOf(token).creator) revert OnlyCreator();
        PoolInfo storage info = pools[token];
        uint16 buyFeeBps = uint16(buyFeePercent) * 100;
        uint16 sellFeeBps = uint16(sellFeePercent) * 100;
        if (
            buyFeeBps > info.buyFeeBps || sellFeeBps > info.sellFeeBps
                || (buyFeeBps == info.buyFeeBps && sellFeeBps == info.sellFeeBps)
        ) revert FeeOnlyGoesDown();
        // As at launch, not both 0. Buybacks are sized by the fee, so without one, BNB waiting for them would be stuck.
        if (buyFeeBps == 0 && sellFeeBps == 0) revert FeeNeeded();
        // A buyback is sized so that trading around it costs more than it brings, at the fee of that moment. Without
        // this, a creator could buy, set one off, cut the fee and sell, all at once and with borrowed money.
        if (block.timestamp < IGiggleTreasury(treasury).lastMarketAction(token) + CUT_DELAY) {
            revert BuybackJustRan();
        }
        info.buyFeeBps = buyFeeBps;
        info.sellFeeBps = sellFeeBps;
        emit FeeLowered(token, buyFeeBps, sellFeeBps);
    }

    // ----------------------------------------------------------------- swaps

    /// @dev Handles the two cases where the trader fixes the BNB side: buy with exact BNB, sell for exact BNB.
    function beforeSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        bytes calldata
    ) external view onlyPoolManager returns (bytes4, BeforeSwapDelta, uint24) {
        if (sender == treasury) return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        PoolInfo storage info = pools[Currency.unwrap(key.currency1)];
        if (info.curve && !info.graduated && sender != address(IGiggleFactory(factory).router())) {
            revert OnlyOnGigglePad();
        }
        if (!_bnbIsSpecified(params)) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        uint256 fee = _feeOnSpecified(params.amountSpecified, _feeBps(info, params.zeroForOne));
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(fee.toInt128(), 0), 0);
    }

    function afterSwap(
        address sender,
        PoolKey calldata key,
        IPoolManager.SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) external onlyPoolManager returns (bytes4, int128) {
        address token = Currency.unwrap(key.currency1);
        PoolInfo storage info = pools[token];
        uint256 poolBnb = _abs(delta.amount0());
        // A sale into a pool with no BNB would trade nothing yet push the price to its limit.
        if (poolBnb == 0 && delta.amount1() == 0) revert NotEnoughLiquidity();
        uint256 fee;
        int128 hookDelta;

        if (sender != treasury) {
            uint256 feeBps = _feeBps(info, params.zeroForOne);
            if (_bnbIsSpecified(params)) {
                // Charged in beforeSwap on the full amount, so the full amount must have been swapped.
                fee = _feeOnSpecified(params.amountSpecified, feeBps);
                if (int256(delta.amount0()) != params.amountSpecified + int256(fee)) revert NotEnoughLiquidity();
            } else {
                fee = params.zeroForOne
                    ? _feeOnTop(poolBnb, feeBps) // buying an exact token amount
                    : (poolBnb * feeBps) / BPS; // selling an exact token amount
                hookDelta = fee.toInt128();
            }
            if (fee > 0) {
                // The fee is held as a BNB claim on the PoolManager until the treasury collects it.
                poolManager.mint(treasury, 0, fee);
                IGiggleTreasury(treasury).record(token, fee, info.graduated);
            }
        }

        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(key.toId());
        emit Trade(
            token,
            tx.origin,
            params.zeroForOne,
            params.zeroForOne ? poolBnb + fee : poolBnb,
            _abs(delta.amount1()),
            fee,
            sqrtPriceX96
        );
        // Runs after the fee is recorded, so the trade that reaches the mark pays the share from before graduation.
        if (!info.graduated && tick <= info.startTick - GigglePool.GRADUATION_TICKS) {
            info.graduated = true;
            emit Graduated(token, sqrtPriceX96);
        }
        return (IHooks.afterSwap.selector, hookDelta);
    }

    function _feeBps(PoolInfo storage info, bool isBuy) private view returns (uint256) {
        return isBuy ? info.buyFeeBps : info.sellFeeBps;
    }

    /// @dev Buys spend currency0 (exact input), sells receive currency0 (exact output).
    function _bnbIsSpecified(IPoolManager.SwapParams calldata params) private pure returns (bool) {
        return params.zeroForOne == (params.amountSpecified < 0);
    }

    function _feeOnSpecified(int256 amountSpecified, uint256 feeBps) private pure returns (uint256) {
        return amountSpecified < 0
            ? (uint256(-amountSpecified) * feeBps) / BPS
            : _feeOnTop(uint256(amountSpecified), feeBps);
    }

    /// @dev Fee such that `fee / (net + fee)` equals the fee rate, rounded up.
    function _feeOnTop(uint256 net, uint256 feeBps) private pure returns (uint256) {
        uint256 divisor = BPS - feeBps;
        return (net * feeBps + divisor - 1) / divisor;
    }

    function _abs(int128 x) private pure returns (uint256) {
        return x < 0 ? uint256(-int256(x)) : uint256(int256(x));
    }

    // ----------------------------------------------------------------- views

    function roundTripFeeBps(address token) external view returns (uint256) {
        return uint256(pools[token].buyFeeBps) + pools[token].sellFeeBps;
    }

    function startTickOf(address token) external view returns (int24) {
        return pools[token].startTick;
    }

    // ------------------------------------------------------- liquidity locks

    /// @dev Uniswap skips these callbacks when the hook itself is the caller, which is how `launch` works.
    function beforeInitialize(address, PoolKey calldata, uint160) external pure returns (bytes4) {
        revert UseTheFactory();
    }

    /// @dev Only the treasury may deepen a pool. It has no way to remove liquidity, and see below.
    function beforeAddLiquidity(
        address sender,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata
    ) external view returns (bytes4) {
        if (sender != treasury) revert OnlyTreasury();
        return IHooks.beforeAddLiquidity.selector;
    }

    function beforeRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        bytes calldata
    ) external pure returns (bytes4) {
        revert LiquidityIsLocked();
    }

    // ------------------------------------------------ callbacks never called

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotUsed();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotUsed();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        IPoolManager.ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotUsed();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotUsed();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotUsed();
    }
}
