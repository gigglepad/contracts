// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Read by GiggleToken's constructor. Passing the values this way keeps the token's init code
/// constant, so vanity addresses can be searched for before the name and ticker are known.
interface IGiggleFactory {
    function pendingName() external view returns (string memory);
    function pendingSymbol() external view returns (string memory);
    function pendingMetadataURI() external view returns (string memory);
    function pendingMinHolding() external view returns (uint256);
    function pendingMaxWallet() external view returns (uint256);
    function poolManager() external view returns (address);
    function hook() external view returns (address);
    function treasury() external view returns (address);
    function router() external view returns (IGiggleRouter);
}

interface IGiggleToken {
    function notifyReward(uint256 amount) external;
    function consumeRewards(address account) external returns (uint256 amount);
    function claimable(address account) external view returns (uint256);
    /// @notice False while too little is held by wallets that earn for a reward to be shared out.
    function hasEarners() external view returns (bool);
    function burn(uint256 amount) external;
}

interface IGiggleHook {
    function launch(address token, uint16 buyFeeBps, uint16 sellFeeBps, bool curve, int24 startTick) external;
    /// @notice The fee on buying and selling again, added together.
    function roundTripFeeBps(address token) external view returns (uint256);
    function startTickOf(address token) external view returns (int24);
}

interface IGiggleTreasury {
    struct TokenConfig {
        address creator;
        uint16 creatorBps;
        uint16 holdersBps;
        uint16 burnBps;
        uint16 liquidityBps;
        address payoutAsset;
    }

    function register(address token, TokenConfig calldata config) external;
    function keepLaunchFee(address token) external payable;
    function record(address token, uint256 amount, bool graduated) external;
    function sync(address token) external;
    function isPayoutAsset(address asset) external view returns (bool);
    function payoutPath(address asset) external view returns (bytes memory);
    function payoutRouter() external view returns (IPancakeV3Router);
    function claimRewards(address token, bool inAsset, uint256 minOut) external;
    function configOf(address token) external view returns (TokenConfig memory);
    function checkEarner(address token, address to) external view;
    function lastMarketAction(address token) external view returns (uint256);
}

interface IGiggleDonations {
    enum Kind {
        Direct,
        Launch,
        Trade
    }

    function donate(address token, Kind kind) external payable;
}

interface IGiggleRouter {
    function buy(address token, address recipient, uint256 minTokensOut, uint256 deadline)
        external
        payable
        returns (uint256 tokensOut);
}

interface IAggregatorV3 {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

interface IWrappedBNB {
    function withdraw(uint256 amount) external;
}

/// @notice PancakeSwap V3 SwapRouter, used to swap between BNB and the approved assets.
interface IPancakeV3Router {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
    function WETH9() external view returns (address);
}
