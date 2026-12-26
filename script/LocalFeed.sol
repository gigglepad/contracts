// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Local test chains only. A copied chain's Chainlink price stops updating, which would stop
/// launches after an hour, so this repeats the copied price with a fresh time.
contract LocalFeed {
    int256 public immutable answer;

    constructor(int256 answer_) {
        answer = answer_;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}
