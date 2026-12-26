// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base} from "./Base.t.sol";
import {GiggleToken} from "../src/GiggleToken.sol";

contract TinyTradesTest is Base {
    function test_tinyTrades() public {
        for (uint8 f = 1; f <= 5; ++f) {
            GiggleToken t = launch(f, 3_000, 4_000, 3_000);
            for (uint256 a = 1; a <= 200; a += 33) {
                buy(t, alice, a);
                rawSwap(t, bob, true, -int256(a), a);
            }
            buy(t, alice, 1 ether);
            for (uint256 a = 1; a <= 200; a += 33) {
                buy(t, alice, a);
                sell(t, alice, a);
                rawSwap(t, alice, false, -int256(a), 0);
            }
        }
    }
}
