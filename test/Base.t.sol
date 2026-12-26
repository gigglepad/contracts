// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {GiggleDonations} from "../src/GiggleDonations.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {GigglePool} from "../src/libraries/GigglePool.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IAggregatorV3, IGiggleDonations, IPancakeV3Router} from "../src/interfaces/IGiggle.sol";

contract TestFactory is GiggleFactory {
    constructor(address pm, address t, IGiggleDonations d, IAggregatorV3 f, address o)
        GiggleFactory(pm, t, d, f, o)
    {}

    function _checkSuffix(address) internal pure override {}
}

contract MockFeed {
    int256 public answer = 462e8;
    uint256 public updatedAt = block.timestamp;

    function set(int256 a, uint256 t) external {
        (answer, updatedAt) = (a, t);
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, updatedAt, updatedAt, 1);
    }
}

/// @dev A token between BNB and a stock on a payout route.
contract MockMiddle {
    mapping(address => uint256) public balanceOf;

    function set(address who, uint256 amount) external {
        balanceOf[who] = amount;
    }
}

contract MockAsset is ERC20("Asset", "ASSET") {
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockWBNB {
    mapping(address => uint256) public balanceOf;

    receive() external payable {}

    function give(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok);
    }
}

/// @dev Pays 2 asset wei per BNB wei, takes 2 asset wei for 1 BNB wei, and enforces the minimum like the real
/// router. Like the real one, it keeps whatever a pool could not fill.
contract MockPayoutRouter {
    address public immutable WETH9 = address(new MockWBNB());
    mapping(address => uint256) public received;
    uint256 public unfilledBnb;
    uint256 public unfilledAsset;
    MockMiddle public unfilledMiddle;

    function leaveUnfilled(uint256 bnb, MockMiddle middle) external {
        (unfilledBnb, unfilledMiddle) = (bnb, middle);
    }

    function leaveAssetUnfilled(uint256 amount) external {
        unfilledAsset = amount;
    }

    function exactInput(IPancakeV3Router.ExactInputParams calldata p) external payable returns (uint256 out) {
        address first = address(bytes20(p.path[:20]));
        address last = address(bytes20(p.path[p.path.length - 20:]));
        if (first == WETH9) {
            require(msg.value == p.amountIn, "value");
            out = p.amountIn * 2;
            received[p.recipient] += out;
            if (last.code.length > 0) MockAsset(last).mint(p.recipient, out);
            payable(address(0xdead)).transfer(msg.value - unfilledBnb);
        } else {
            require(last == WETH9 && msg.value == 0, "route");
            IERC20(first).transferFrom(msg.sender, address(this), p.amountIn - unfilledAsset);
            out = p.amountIn / 2;
            MockWBNB(payable(WETH9)).give(p.recipient, out);
        }
        require(out >= p.amountOutMinimum, "Too little received");
        if (address(unfilledMiddle) != address(0)) unfilledMiddle.set(address(this), 1);
    }
}

contract Academy {
    bool public broken;

    function setBroken(bool b) external {
        broken = b;
    }

    receive() external payable {
        require(!broken, "broken");
    }
}

abstract contract Base is Test {
    using StateLibrary for IPoolManager;

    uint160 constant HOOK_FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
            | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
    );

    IPoolManager pm;
    PoolSwapTest swapper;
    PoolModifyLiquidityTest modifier_;
    GiggleDonations donations;
    GiggleTreasury treasury;
    GiggleFactory factory;
    GiggleHook hook;
    GiggleRouter router;
    MockFeed feed;
    MockPayoutRouter payout;
    Academy academy;

    address owner = makeAddr("owner");
    address feeTo = makeAddr("feeTo");
    address creator = makeAddr("creator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    uint96 nextSalt;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        pm = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        swapper = new PoolSwapTest(pm);
        modifier_ = new PoolModifyLiquidityTest(pm);
        feed = new MockFeed();
        payout = new MockPayoutRouter();
        academy = new Academy();
        donations = new GiggleDonations(address(academy));
        treasury = new GiggleTreasury(pm, donations, IPancakeV3Router(address(payout)), owner, feeTo);
        factory = new TestFactory(address(pm), address(treasury), donations, IAggregatorV3(address(feed)), owner);
        address hookAt = address(uint160(0x6166 << 144) | HOOK_FLAGS);
        deployCodeTo("GiggleHook.sol:GiggleHook", abi.encode(pm, address(factory), address(treasury)), hookAt);
        hook = GiggleHook(hookAt);
        router = new GiggleRouter(pm, address(hook), treasury);
        vm.startPrank(owner);
        treasury.initialize(address(hook), address(factory));
        factory.initialize(address(hook), router);
        factory.openLaunches();
        vm.stopPrank();
        vm.deal(payout.WETH9(), 1_000_000 ether);
        for (uint256 i; i < 3; ++i) {
            address who = [creator, alice, bob][i];
            vm.deal(who, 10_000 ether);
        }
    }

    function params(uint8 fee, uint16 c, uint16 h, uint16 b)
        internal
        returns (GiggleFactory.LaunchParams memory p)
    {
        p = GiggleFactory.LaunchParams({
            name: "Test Coin",
            symbol: "TEST",
            metadataURI: "ipfs://test",
            buyFeePercent: fee,
            sellFeePercent: fee,
            creatorBps: c,
            holdersBps: h,
            burnBps: b,
            liquidityBps: uint16(10_000 - c - h - b),
            earner: address(0),
            payoutAsset: address(0),
            minHolding: 0,
            curve: false,
            salt: bytes32(bytes20(creator)) | bytes32(uint256(nextSalt++)),
            minTokensOut: 0
        });
    }

    function launch(uint8 fee, uint16 c, uint16 h, uint16 b) internal returns (GiggleToken t) {
        t = launchWith(params(fee, c, h, b));
    }

    function launchWith(GiggleFactory.LaunchParams memory p) internal returns (GiggleToken t) {
        vm.prank(creator);
        t = GiggleToken(factory.launch{value: 0.001 ether}(p));
        vm.warp(vm.getBlockTimestamp() + 4 minutes);
        feed.set(462e8, vm.getBlockTimestamp());
    }

    function key(GiggleToken t) internal view returns (PoolKey memory) {
        return GigglePool.key(address(t), address(hook));
    }

    function _one(address a) internal pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }

    function _path(bytes memory p) internal pure returns (bytes[] memory list) {
        list = new bytes[](1);
        list[0] = p;
    }

    function approveAsset(address asset, bytes memory path) internal {
        vm.prank(owner);
        treasury.setPayoutAssets(_one(asset), _path(path));
    }

    function buy(GiggleToken t, address who, uint256 bnb) internal returns (uint256) {
        vm.prank(who);
        return router.buy{value: bnb}(address(t), who, 0, vm.getBlockTimestamp());
    }

    function sell(GiggleToken t, address who, uint256 amount) internal returns (uint256) {
        vm.startPrank(who);
        t.approve(address(router), amount);
        uint256 out = router.sell(address(t), amount, who, 0, vm.getBlockTimestamp());
        vm.stopPrank();
        return out;
    }

    /// @dev Trades through a router that knows nothing about GigglePad, like any wallet or bot would.
    function rawSwap(GiggleToken t, address who, bool isBuy, int256 specified, uint256 value)
        internal
        returns (BalanceDelta)
    {
        vm.startPrank(who);
        t.approve(address(swapper), type(uint256).max);
        BalanceDelta d = swapper.swap{value: value}(
            key(t),
            IPoolManager.SwapParams({
                zeroForOne: isBuy,
                amountSpecified: specified,
                sqrtPriceLimitX96: isBuy ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
        return d;
    }

    function assets() internal view returns (uint256) {
        return address(treasury).balance + pm.balanceOf(address(treasury), 0);
    }

    function marketCapUsd(GiggleToken t) internal view returns (uint256) {
        (uint160 sqrtP,,,) = pm.getSlot0(key(t).toId());
        // price is tokens per BNB; market cap = supply / price x 462
        uint256 tokensPerBnb = (uint256(sqrtP) * uint256(sqrtP)) >> 192;
        return 1e9 * 462 / tokensPerBnb;
    }
}
