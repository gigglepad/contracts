// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base, MockAsset, MockMiddle} from "./Base.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

/// @dev What a creator can choose at launch, and paying with other assets.
contract OptionsTest is Base {
    MockAsset asset;
    uint256 constant FAR = type(uint256).max;

    function setUp() public override {
        super.setUp();
        asset = new MockAsset();
        approveAsset(address(asset), abi.encodePacked(payout.WETH9(), uint24(500), address(asset)));
        asset.mint(alice, 1_000 ether);
        vm.prank(alice);
        asset.approve(address(router), type(uint256).max);
    }

    // ---------------------------------------------------------------- bonding curve

    function _curve() private returns (GiggleToken t) {
        GiggleFactory.LaunchParams memory p = params(2, 10_000, 0, 0);
        p.curve = true;
        t = launchWith(p);
    }

    function _outside(GiggleToken t, bool isBuy, int256 amount) private returns (bool ok) {
        vm.startPrank(alice);
        t.approve(address(swapper), type(uint256).max);
        (ok,) = address(swapper).call{value: isBuy ? uint256(-amount) : 0}(
            abi.encodeCall(
                PoolSwapTest.swap,
                (
                    key(t),
                    IPoolManager.SwapParams(isBuy, amount, isBuy ? 4_295_128_740 : _max()),
                    PoolSwapTest.TestSettings(false, false),
                    ""
                )
            )
        );
        vm.stopPrank();
    }

    function _max() private pure returns (uint160) {
        return 1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341;
    }

    function test_curveCoinTradesOnlyHereUntilItGraduates() public {
        GiggleToken t = _curve();
        buy(t, alice, 1 ether);
        assertFalse(_outside(t, true, -1 ether), "no outside buys");
        assertFalse(_outside(t, false, -1e18), "no outside sells");
        sell(t, alice, t.balanceOf(alice) / 2); // but always sellable here

        buy(t, bob, 40 ether); // past the mark
        (,,, bool graduated, bool curve) = hook.pools(address(t));
        assertTrue(graduated && curve);
        assertTrue(_outside(t, true, -1 ether), "open to everyone");
        assertTrue(_outside(t, false, -1e18));
        // It stays open, even if the price falls back.
        sell(t, bob, t.balanceOf(bob));
        assertTrue(_outside(t, true, -0.1 ether));
    }

    function test_curveCoinStillRunsItsBuybacks() public {
        GiggleFactory.LaunchParams memory p = params(5, 0, 0, 5_000);
        p.curve = true;
        GiggleToken t = launchWith(p);
        uint256 supply = t.totalSupply();
        buy(t, alice, 5 ether);
        assertLt(t.totalSupply(), supply, "bought back and burned while on the curve");
    }

    function test_firstBuyWorksOnACurve() public {
        GiggleFactory.LaunchParams memory p = params(2, 10_000, 0, 0);
        p.curve = true;
        vm.prank(creator);
        GiggleToken t = GiggleToken(factory.launch{value: 0.105 ether}(p));
        assertGt(t.balanceOf(creator), 0);
    }

    // ---------------------------------------------------------------- fees

    function test_differentFeesEachWay() public {
        GiggleFactory.LaunchParams memory p = params(0, 10_000, 0, 0);
        p.sellFeePercent = 10;
        GiggleToken t = launchWith(p);
        uint256 got = buy(t, alice, 1 ether);
        assertEq(treasury.totalOwed(), 0, "buying is free");
        uint256 out = sell(t, alice, got);
        assertApproxEqRel(out, 0.9 ether, 1e12, "selling costs 10%");
        assertApproxEqRel(address(treasury).balance + pm.balanceOf(address(treasury), 0) + feeTo.balance
            + address(academy).balance - 0.001 ether, 0.1 ether, 1e12);
    }

    // ---------------------------------------------------------------- minimum to earn

    function test_smallHoldersDoNotEarn() public {
        GiggleFactory.LaunchParams memory p = params(5, 0, 10_000, 0);
        p.minHolding = 10_000_000e18;
        GiggleToken t = launchWith(p);
        buy(t, alice, 1 ether);
        buy(t, bob, 0.001 ether);
        assertLt(t.balanceOf(bob), 10_000_000e18);
        assertEq(t.eligibleSupply(), t.balanceOf(alice));
        buy(t, creator, 1 ether);
        assertEq(t.claimable(bob), 0);
        uint256 earned = t.claimable(alice);
        assertGt(earned, 0);

        // Falling under the minimum stops earning, but what was earned stays.
        uint256 all = t.balanceOf(alice);
        vm.prank(alice);
        t.transfer(bob, all - 1e18);
        assertEq(t.claimable(alice), earned);
        assertEq(t.eligibleSupply(), t.balanceOf(bob) + t.balanceOf(creator));
        buy(t, creator, 1 ether);
        assertEq(t.claimable(alice), earned);
        assertGt(t.claimable(bob), 0, "bob is above the minimum now");
        vm.prank(alice);
        treasury.claimRewards(address(t), false, 0);

        // Sending to yourself changes nothing.
        uint256 before = t.eligibleSupply();
        uint256 mine = t.balanceOf(bob);
        vm.prank(bob);
        t.transfer(bob, mine);
        assertEq(t.eligibleSupply(), before);
        assertGe(assets(), treasury.totalOwed());
    }

    /// @dev While nobody holds the minimum, rewards must not pile up for whoever gets there first.
    function test_firstToQualifyGetsNoPile() public {
        GiggleFactory.LaunchParams memory p = params(10, 0, 10_000, 0);
        p.minHolding = 10_000_000e18;
        GiggleToken t = launchWith(p);
        for (uint256 r; r < 5; ++r) {
            for (uint256 i; i < 60; ++i) {
                address w = address(uint160(0xA000 + i));
                vm.deal(w, 10 ether);
                buy(t, w, 0.08 ether);
                if (r < 4) sell(t, w, t.balanceOf(w));
            }
        }
        assertEq(t.eligibleSupply(), 0);
        uint256 before = alice.balance;
        buy(t, alice, 0.6 ether);
        buy(t, alice, 0.0001 ether);
        vm.prank(alice);
        treasury.claimRewards(address(t), false, 0);
        sell(t, alice, t.balanceOf(alice));
        assertLt(alice.balance, before, "arriving first does not pay");
    }

    function test_earningsCanGoToAnotherWalletFromTheStart() public {
        GiggleFactory.LaunchParams memory p = params(5, 10_000, 0, 0);
        p.earner = bob;
        GiggleToken t = launchWith(p);
        buy(t, alice, 1 ether);
        vm.prank(creator);
        vm.expectRevert();
        treasury.claimCreator(address(t), false, 0);
        uint256 before = bob.balance;
        vm.prank(bob);
        treasury.claimCreator(address(t), false, 0);
        assertEq(bob.balance - before, 0.035 ether);
    }

    // ---------------------------------------------------------------- paying with other assets

    function test_buyWithAndSellForAnAsset() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        uint256 quoted = router.quote(address(t), true, 1 ether);
        vm.startPrank(alice);
        uint256 got = router.buyWith(address(asset), 2 ether, address(t), alice, quoted, FAR);
        assertEq(got, quoted, "2 of the asset is 1 BNB");
        assertEq(t.balanceOf(alice), got);
        assertEq(asset.balanceOf(alice), 998 ether);
        assertEq(treasury.creatorOwed(address(t)), 0.014 ether, "the fee is in BNB");

        quoted = router.quote(address(t), false, got);
        t.approve(address(router), got);
        vm.expectRevert("Too little received");
        router.sellFor(address(asset), address(t), got, alice, quoted * 2 + 1, FAR);
        uint256 paid = router.sellFor(address(asset), address(t), got, bob, quoted * 2, FAR);
        vm.stopPrank();
        assertEq(paid, quoted * 2);
        assertEq(asset.balanceOf(bob), paid);
        _routerIsEmpty(t);
    }

    function test_payingWithAssetsIsGuarded() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        buy(t, alice, 1 ether);
        vm.startPrank(alice);
        t.approve(address(router), type(uint256).max);
        vm.expectRevert(GiggleRouter.UnknownAsset.selector);
        router.buyWith(address(0x77), 1, address(t), alice, 0, FAR);
        vm.expectRevert(GiggleRouter.UnknownAsset.selector);
        router.sellFor(address(0x77), address(t), 1e18, alice, 1, FAR);
        vm.expectRevert(GiggleRouter.TooLittleReceived.selector);
        router.buyWith(address(asset), 2 ether, address(t), alice, type(uint128).max, FAR);
        vm.expectRevert(GiggleRouter.NothingToTrade.selector);
        router.buyWith(address(asset), 0, address(t), alice, 0, FAR);
        vm.expectRevert(GiggleRouter.NothingToTrade.selector);
        router.sellFor(address(asset), address(t), 1e18, alice, 0, FAR);
        vm.expectRevert(GiggleRouter.NothingToTrade.selector);
        router.buyWith(address(asset), 1 ether, address(t), address(0), 0, FAR);
        vm.expectRevert(GiggleRouter.Expired.selector);
        router.buyWith(address(asset), 1 ether, address(t), alice, 0, 1);

        payout.leaveUnfilled(1, MockMiddle(address(0)));
        vm.expectRevert(GiggleRouter.PartialSwap.selector);
        router.sellFor(address(asset), address(t), 1e18, alice, 1, FAR);
        payout.leaveUnfilled(0, MockMiddle(address(0)));
        payout.leaveAssetUnfilled(1);
        vm.expectRevert(GiggleRouter.PartialSwap.selector);
        router.buyWith(address(asset), 2 ether, address(t), alice, 0, FAR);
        payout.leaveAssetUnfilled(0);
        // A stray wei left in the router by a stranger blocks nobody.
        asset.transfer(address(router), 1);
        router.buyWith(address(asset), 2 ether, address(t), alice, 0, FAR);
        vm.stopPrank();
        vm.expectRevert();
        payable(address(router)).transfer(1);
    }

    function testFuzz_quoteMatchesTheTrade(uint8 fee, uint256 size, bool isBuy, bool curve) public {
        GiggleFactory.LaunchParams memory p = params(uint8(bound(fee, 1, 10)), 10_000, 0, 0);
        p.curve = curve;
        GiggleToken t = launchWith(p);
        buy(t, alice, 3 ether);
        if (isBuy) {
            size = bound(size, 1e6, 50 ether);
            uint256 quoted = router.quote(address(t), true, size);
            assertEq(buy(t, alice, size), quoted);
        } else {
            size = bound(size, 1e12, t.balanceOf(alice));
            uint256 quoted = router.quote(address(t), false, size);
            assertEq(sell(t, alice, size), quoted);
        }
        _routerIsEmpty(t);
    }

    function test_quotesLeaveNoTrace() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        uint256 owed = treasury.totalOwed();
        router.quote(address(t), true, 100 ether);
        assertEq(treasury.totalOwed(), owed);
        (,,, bool graduated,) = hook.pools(address(t));
        assertFalse(graduated);
        vm.expectRevert(); // nothing in the pool to sell into
        router.quote(address(t), false, 1e18);
    }

    function _routerIsEmpty(GiggleToken t) private view {
        assertEq(address(router).balance, 0);
        assertEq(t.balanceOf(address(router)), 0);
        assertEq(asset.balanceOf(address(router)), 0);
        assertEq(IERC20(payout.WETH9()).balanceOf(address(router)), 0);
    }
}
