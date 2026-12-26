// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base, TestFactory} from "./Base.t.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GigglePool} from "../src/libraries/GigglePool.sol";
import {IAggregatorV3} from "../src/interfaces/IGiggle.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

contract LaunchTest is Base {
    function test_launchPutsWholeSupplyInLockedPool() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        assertEq(t.name(), "Test Coin");
        assertEq(t.symbol(), "TEST");
        assertEq(t.metadataURI(), "ipfs://test");
        assertApproxEqAbs(t.balanceOf(address(pm)), 1e27, 1e9, "all supply in the pool");
        assertEq(t.balanceOf(address(pm)), t.totalSupply(), "nothing held anywhere else");
        assertEq(t.balanceOf(creator), 0);
        assertTrue(factory.isGiggleToken(address(t)));
    }

    function test_startsAtFiveThousandDollars() public {
        uint256[4] memory prices = [uint256(150e8), 462e8, 1_000e8, 5_000e8];
        for (uint256 i; i < 4; ++i) {
            feed.set(int256(prices[i]), block.timestamp);
            int24 tick = factory.currentStartTick();
            assertEq(tick % 60, 0);
            // market cap = supply x bnbPrice / (1.0001 ^ tick)
            uint256 sqrtP = uint256(TickMathLike.sqrt(tick));
            uint256 tokensPerBnb = (sqrtP * sqrtP) >> 192;
            uint256 cap = 1e9 * prices[i] / 1e8 / tokensPerBnb;
            assertApproxEqRel(cap, 5_000, 0.005e18);
        }
    }

    function test_launchFeeIsSharedHalfAndHalfInSameTransaction() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        assertEq(address(academy).balance, 0.0005 ether, "half to Giggle Academy");
        assertEq(donations.totalForwarded(), 0.0005 ether);
        assertEq(donations.donatedByToken(address(t)), 0.0005 ether);
        assertEq(donations.donationCount(), 1);
        assertEq(feeTo.balance, 0.0005 ether, "half to the treasury wallet");
        assertEq(treasury.ownerPending(), 0, "none of it waits");
        assertEq(treasury.totalOwed(), 0, "none of it is shared out");
        assertEq(address(factory).balance, 0);
    }

    function test_anOddLaunchFeeGivesTheSpareWeiToTheAcademy() public {
        vm.prank(owner);
        factory.setLaunchFee(0.001 ether + 1);
        GiggleFactory.LaunchParams memory p = params(2, 10_000, 0, 0);
        vm.prank(creator);
        factory.launch{value: 0.001 ether + 1}(p);
        assertEq(address(academy).balance, 0.0005 ether + 1);
        assertEq(feeTo.balance, 0.0005 ether);
    }

    function test_aTreasuryWalletThatCannotBePaidDoesNotBlockLaunches() public {
        vm.prank(owner);
        treasury.setFeeRecipient(address(pm)); // takes no plain BNB
        GiggleToken t = launch(2, 10_000, 0, 0);
        assertEq(address(academy).balance, 0.0005 ether);
        assertEq(treasury.ownerPending(), 0.0005 ether, "kept for a working wallet");
        assertEq(treasury.totalOwed(), 0.0005 ether);
        assertEq(address(treasury).balance, 0.0005 ether);
        vm.prank(owner);
        treasury.setFeeRecipient(feeTo);
        treasury.payNow(address(t));
        assertEq(feeTo.balance, 0.0005 ether);
        assertEq(treasury.ownerPending(), 0);
    }

    function test_onlyTheFactoryCanHandOverALaunchFee() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(GiggleTreasury.OnlyFactory.selector);
        treasury.keepLaunchFee{value: 0.1 ether}(address(0));
    }

    function test_firstBuyInLaunchTransaction() public {
        GiggleFactory.LaunchParams memory p = params(3, 10_000, 0, 0);
        vm.prank(creator);
        GiggleToken t = GiggleToken(factory.launch{value: 0.105 ether}(p));
        assertGt(t.balanceOf(creator), 0);
        assertEq(address(factory).balance, 0);
        assertEq(address(router).balance, 0);
    }

    function test_firstBuyRespectsMinimum() public {
        GiggleFactory.LaunchParams memory p = params(3, 10_000, 0, 0);
        p.minTokensOut = 1e27;
        vm.prank(creator);
        vm.expectRevert(GiggleRouter.TooLittleReceived.selector);
        factory.launch{value: 0.101 ether}(p);
    }

    function test_rejectsBadInput() public {
        GiggleFactory.LaunchParams memory p = params(0, 10_000, 0, 0);
        _expect(p, 0.001 ether, GiggleFactory.InvalidFee.selector);
        p = params(11, 10_000, 0, 0);
        _expect(p, 0.001 ether, GiggleFactory.InvalidFee.selector);
        p = params(1, 5_000, 0, 0);
        p.liquidityBps = 0;
        _expect(p, 0.001 ether, GiggleFactory.InvalidSplit.selector);
        p = params(1, 10_000, 0, 0);
        _expect(p, 0.0009 ether, GiggleFactory.LaunchFeeRequired.selector);
        p.payoutAsset = address(0x1234);
        _expect(p, 0.001 ether, GiggleFactory.InvalidAsset.selector);
        p = params(1, 10_000, 0, 0);
        p.minHolding = 10_000_001e18;
        _expect(p, 0.001 ether, GiggleFactory.InvalidMinHolding.selector);
        p = params(1, 10_000, 0, 0);
        p.earner = address(donations);
        _expect(p, 0.001 ether, GiggleTreasury.InvalidAddress.selector);
        p = params(1, 10_000, 0, 0);
        p.name = "";
        _expect(p, 0.001 ether, GiggleFactory.InvalidText.selector);
        p = params(1, 10_000, 0, 0);
        p.salt = bytes32(bytes20(alice));
        _expect(p, 0.001 ether, GiggleFactory.SaltNotYours.selector);
    }

    function test_productionFactoryEnforcesSuffix() public {
        GiggleFactory real = new GiggleFactory(
            address(pm), address(treasury), donations, IAggregatorV3(address(feed)), address(this)
        );
        real.initialize(address(hook), router);
        vm.deal(address(this), 1 ether);
        GiggleFactory.LaunchParams memory p = params(1, 10_000, 0, 0);
        p.salt = bytes32(bytes20(address(this)));
        vm.expectRevert(GiggleFactory.WrongSuffix.selector);
        real.launch{value: 0.001 ether}(p);
    }

    function test_staleOrBadPriceStopsLaunches() public {
        feed.set(462e8, block.timestamp - 2 hours);
        vm.expectRevert(GiggleFactory.BadPrice.selector);
        factory.currentStartTick();
        feed.set(0, block.timestamp);
        vm.expectRevert(GiggleFactory.BadPrice.selector);
        factory.currentStartTick();
    }

    function test_liquidityCannotBeRemovedOrAdded() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        buy(t, alice, 1 ether);
        PoolKey memory k = key(t);
        IPoolManager.ModifyLiquidityParams memory m = IPoolManager.ModifyLiquidityParams({
            tickLower: GigglePool.MIN_TICK,
            tickUpper: hook.startTickOf(address(t)),
            liquidityDelta: -1,
            salt: 0
        });
        vm.expectRevert();
        modifier_.modifyLiquidity(k, m, "");
        m.liquidityDelta = 1e18;
        vm.deal(address(this), 10 ether);
        vm.expectRevert();
        modifier_.modifyLiquidity{value: 1 ether}(k, m, "");
    }

    function test_onlyFactoryOpensPools() public {
        PoolKey memory k = GigglePool.key(address(0x91991e), address(hook));
        vm.expectRevert();
        pm.initialize(k, 1 << 96);
        vm.expectRevert(GiggleHook.OnlyFactory.selector);
        hook.launch(address(0x91991e), 100, 100, false, 60);
    }

    function test_noWalletLimitAtLaunch() public {
        GiggleFactory.LaunchParams memory p = params(1, 10_000, 0, 0);
        vm.prank(creator);
        GiggleToken t = GiggleToken(factory.launch{value: 5.005 ether}(p));
        assertGt(t.balanceOf(creator), t.TOTAL_SUPPLY() / 4, "first buy can be any size");
        buy(t, alice, 10 ether);
        assertGt(t.balanceOf(alice), t.TOTAL_SUPPLY() / 4);
    }

    function _expect(GiggleFactory.LaunchParams memory p, uint256 value, bytes4 err) private {
        vm.prank(creator);
        vm.expectRevert(err);
        factory.launch{value: value}(p);
    }
}

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

library TickMathLike {
    function sqrt(int24 tick) internal pure returns (uint160) {
        return TickMath.getSqrtPriceAtTick(tick);
    }
}
