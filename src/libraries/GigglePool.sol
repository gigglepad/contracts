// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";

/// @notice Settings shared by every GigglePad pool.
library GigglePool {
    /// @dev Zero pool fee: the hook takes the GigglePad fee in BNB instead.
    uint24 internal constant LP_FEE = 0;
    int24 internal constant TICK_SPACING = 60;
    int24 internal constant MIN_TICK = -887_220;
    /// @dev ln(13.8) / ln(1.0001) = 26,248 ticks, a 13.8x price rise. Launch $5k, graduate $69k.
    int24 internal constant GRADUATION_TICKS = 26_248;

    function key(address token, address hook) internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: CurrencyLibrary.ADDRESS_ZERO,
            currency1: Currency.wrap(token),
            fee: LP_FEE,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(hook)
        });
    }
}
