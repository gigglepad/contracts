// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Helpers for PancakeSwap V3 routes: 20-byte tokens with a 3-byte pool fee between each two.
library PancakePath {
    uint256 private constant STEP = 23;

    /// @dev PancakeSwap's router keeps what a pool could not fill, and anyone may take it from there. Compare
    /// this before and after a swap: any change means part of the money was left behind.
    /// Covers the router's BNB and its balance of every token between the first and the last.
    function holdings(address router, bytes memory path) internal view returns (bytes32 h) {
        h = bytes32(router.balance);
        for (uint256 i = STEP; i + 20 < path.length; i += STEP) {
            h = keccak256(abi.encode(h, IERC20(tokenAt(path, i)).balanceOf(router)));
        }
    }

    /// @dev The same route in the other direction.
    function reversed(bytes memory path) internal pure returns (bytes memory out) {
        uint256 hops = (path.length - 20) / STEP;
        out = abi.encodePacked(tokenAt(path, hops * STEP));
        for (uint256 i = hops; i > 0; --i) {
            uint256 at = (i - 1) * STEP;
            out = abi.encodePacked(out, feeAt(path, at + 20), tokenAt(path, at));
        }
    }

    function tokenAt(bytes memory path, uint256 at) internal pure returns (address token) {
        assembly ("memory-safe") {
            token := shr(96, mload(add(add(path, 32), at)))
        }
    }

    function feeAt(bytes memory path, uint256 at) internal pure returns (uint24 fee) {
        assembly ("memory-safe") {
            fee := shr(232, mload(add(add(path, 32), at)))
        }
    }
}
