// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {GigglePool} from "./libraries/GigglePool.sol";
import {PancakePath} from "./libraries/PancakePath.sol";
import {IGiggleRouter, IGiggleTreasury, IPancakeV3Router, IWrappedBNB} from "./interfaces/IGiggle.sol";

/// @title GiggleRouter
/// @notice Buys and sells GigglePad tokens, then sends any donation that is due in the same transaction.
/// People can also pay with, or be paid in, any asset the treasury has approved. It is swapped on PancakeSwap
/// in the same transaction, so every pool and every fee stays in BNB.
/// @dev Holds nothing between calls and has no owner.
contract GiggleRouter is IGiggleRouter, IUnlockCallback, ReentrancyGuard {
    using BalanceDeltaLibrary for BalanceDelta;
    using SafeCast for uint256;
    using SafeERC20 for IERC20;

    IPoolManager public immutable poolManager;
    address public immutable hook;
    IGiggleTreasury public immutable treasury;
    IPancakeV3Router public immutable swaps;
    address public immutable wbnb;

    error Expired();
    error TooLittleReceived();
    error OnlyPoolManager();
    error NothingToTrade();
    error UnknownAsset();
    error PartialSwap();
    error MoreGasNeeded();
    /// @dev Carries a quote out of a swap that is then undone.
    error Quoted(uint256 amountOut);

    constructor(IPoolManager poolManager_, address hook_, IGiggleTreasury treasury_) {
        poolManager = poolManager_;
        hook = hook_;
        treasury = treasury_;
        swaps = treasury_.payoutRouter();
        wbnb = swaps.WETH9();
    }

    /// @dev BNB only arrives from a pool, or from unwrapping.
    receive() external payable {
        if (msg.sender != address(poolManager) && msg.sender != wbnb) revert NothingToTrade();
    }

    /// @notice Spends all BNB sent on `token`.
    function buy(address token, address recipient, uint256 minTokensOut, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 tokensOut)
    {
        if (block.timestamp > deadline) revert Expired();
        if (msg.value == 0 || recipient == address(0)) revert NothingToTrade();
        tokensOut = _trade(token, true, msg.value, msg.sender, recipient, minTokensOut);
    }

    /// @notice Sells `amount` of `token` for BNB. Needs an allowance.
    function sell(address token, uint256 amount, address recipient, uint256 minBnbOut, uint256 deadline)
        public
        nonReentrant
        returns (uint256 bnbOut)
    {
        if (block.timestamp > deadline) revert Expired();
        if (amount == 0 || recipient == address(0)) revert NothingToTrade();
        bnbOut = _trade(token, false, amount, msg.sender, recipient, minBnbOut);
    }

    /// @notice Sells with a signed approval, so no separate approve transaction is needed.
    function sellWithPermit(
        address token,
        uint256 amount,
        address recipient,
        uint256 minBnbOut,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external returns (uint256 bnbOut) {
        // If someone submits the permit first, the allowance is already in place.
        try IERC20Permit(token).permit(msg.sender, address(this), amount, deadline, v, r, s) {} catch {}
        return sell(token, amount, recipient, minBnbOut, deadline);
    }

    /// @notice Spends `amountIn` of an approved asset on `token`. Needs an allowance.
    /// @param minTokensOut Covers both steps: the swap to BNB and the purchase.
    function buyWith(
        address asset,
        uint256 amountIn,
        address token,
        address recipient,
        uint256 minTokensOut,
        uint256 deadline
    ) external nonReentrant returns (uint256 tokensOut) {
        if (block.timestamp > deadline) revert Expired();
        if (amountIn == 0 || recipient == address(0)) revert NothingToTrade();
        bytes memory path = PancakePath.reversed(_pathOf(asset));
        uint256 held = IERC20(asset).balanceOf(address(this));
        IERC20(asset).safeTransferFrom(msg.sender, address(this), amountIn);
        IERC20(asset).forceApprove(address(swaps), amountIn);
        uint256 bnb = _swap(path, address(this), amountIn, 1, 0);
        // An unfilled first pool leaves the asset here instead of in PancakeSwap's router.
        if (IERC20(asset).balanceOf(address(this)) != held) revert PartialSwap();
        IWrappedBNB(wbnb).withdraw(bnb);
        tokensOut = _trade(token, true, bnb, address(this), recipient, minTokensOut);
    }

    /// @notice Sells `amount` of `token` and pays out in an approved asset. Needs an allowance.
    function sellFor(
        address asset,
        address token,
        uint256 amount,
        address recipient,
        uint256 minAssetOut,
        uint256 deadline
    ) public nonReentrant returns (uint256 assetOut) {
        if (block.timestamp > deadline) revert Expired();
        if (amount == 0 || minAssetOut == 0 || recipient == address(0)) revert NothingToTrade();
        bytes memory path = _pathOf(asset);
        uint256 bnb = _trade(token, false, amount, msg.sender, address(this), 0);
        assetOut = _swap(path, recipient, bnb, minAssetOut, bnb);
    }

    /// @notice Like `sellFor`, with a signed approval instead of an approve transaction.
    function sellForWithPermit(
        address asset,
        address token,
        uint256 amount,
        address recipient,
        uint256 minAssetOut,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external returns (uint256 assetOut) {
        try IERC20Permit(token).permit(msg.sender, address(this), amount, deadline, v, r, s) {} catch {}
        return sellFor(asset, token, amount, recipient, minAssetOut, deadline);
    }

    /// @notice What a trade would pay out right now, after the fee. Works for coins still on their curve.
    /// @dev Meant for an off-chain call: it makes the trade, then undoes it.
    function quote(address token, bool isBuy, uint256 amount) external nonReentrant returns (uint256 amountOut) {
        try poolManager.unlock(abi.encode(token, isBuy, amount, address(0), address(0))) {}
        catch (bytes memory reason) {
            if (reason.length == 36 && bytes4(reason) == Quoted.selector) {
                assembly ("memory-safe") {
                    amountOut := mload(add(reason, 36))
                }
            } else {
                assembly ("memory-safe") {
                    revert(add(reason, 32), mload(reason))
                }
            }
        }
    }

    function _pathOf(address asset) private view returns (bytes memory path) {
        path = treasury.payoutPath(asset);
        if (path.length == 0) revert UnknownAsset();
    }

    function _swap(bytes memory path, address to, uint256 amountIn, uint256 minOut, uint256 value)
        private
        returns (uint256 out)
    {
        bytes32 before = PancakePath.holdings(address(swaps), path);
        out = swaps.exactInput{value: value}(
            IPancakeV3Router.ExactInputParams({
                path: path,
                recipient: to,
                deadline: block.timestamp,
                amountIn: amountIn,
                amountOutMinimum: minOut
            })
        );
        if (PancakePath.holdings(address(swaps), path) != before) revert PartialSwap();
    }

    function _trade(address token, bool isBuy, uint256 amount, address payer, address recipient, uint256 minOut)
        private
        returns (uint256 out)
    {
        out = abi.decode(poolManager.unlock(abi.encode(token, isBuy, amount, payer, recipient)), (uint256));
        if (out < minOut) revert TooLittleReceived();
        // Send the donation and other automatic payouts now. A trade never fails because of them, but it must bring
        // enough gas to try. Otherwise a wallet's lowest gas estimate would skip them without anyone noticing.
        uint256 gas = gasleft();
        try treasury.sync(token) {} catch {
            if (gasleft() < gas / 10) revert MoreGasNeeded();
        }
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        (address token, bool isBuy, uint256 amount, address payer, address recipient) =
            abi.decode(data, (address, bool, uint256, address, address));

        BalanceDelta delta = poolManager.swap(
            GigglePool.key(token, hook),
            IPoolManager.SwapParams({
                zeroForOne: isBuy,
                amountSpecified: -amount.toInt256(),
                sqrtPriceLimitX96: isBuy ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );

        if (recipient == address(0)) revert Quoted(uint256(uint128(isBuy ? delta.amount1() : delta.amount0())));

        uint256 out;
        if (isBuy) {
            // Clears any currency an earlier call in the same transaction left waiting for settlement.
            poolManager.sync(CurrencyLibrary.ADDRESS_ZERO);
            poolManager.settle{value: amount}();
            out = uint256(uint128(delta.amount1()));
            poolManager.take(Currency.wrap(token), recipient, out);
        } else {
            poolManager.sync(Currency.wrap(token));
            IERC20(token).safeTransferFrom(payer, address(poolManager), uint256(uint128(-delta.amount1())));
            poolManager.settle();
            out = uint256(uint128(delta.amount0()));
            poolManager.take(CurrencyLibrary.ADDRESS_ZERO, recipient, out);
        }
        return abi.encode(out);
    }
}
