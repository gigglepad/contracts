// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Academy, Base, MockMiddle} from "./Base.t.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IGiggleTreasury} from "../src/interfaces/IGiggle.sol";

/// @dev Buys a coin with BNB it already has, the moment it is paid.
contract BuyingWallet {
    GiggleRouter private router;
    address private token;
    uint256 private amount;

    function arm(GiggleRouter router_, address token_, uint256 amount_) external {
        (router, token, amount) = (router_, token_, amount_);
    }

    receive() external payable {
        uint256 spend = amount;
        if (spend == 0) return;
        amount = 0;
        router.buy{value: spend}(token, address(this), 0, block.timestamp);
    }
}

contract FeesTest is Base {
    using StateLibrary for IPoolManager;

    /// @dev The treasury wallet's half of one launch fee, which it gets at launch.
    uint256 constant KEPT = 0.0005 ether;

    // ----------------------------------------------- the fee is exact on all four trade types

    function testFuzz_feeOnEveryTradeType(uint8 feePercent, uint256 amount) public {
        feePercent = uint8(bound(feePercent, 1, 10));
        amount = bound(amount, 1e12, 50 ether);
        GiggleToken t = launch(feePercent, 10_000, 0, 0);
        uint256 bps = uint256(feePercent) * 100;

        // 1. Buy with an exact amount of BNB
        uint256 before = assets();
        uint256 spent = alice.balance;
        rawSwap(t, alice, true, -int256(amount), amount);
        assertEq(spent - alice.balance, amount, "pays exactly the BNB asked");
        assertEq(assets() - before, amount * bps / 10_000, "buy exact in");

        // 2. Sell an exact amount of tokens
        uint256 half = t.balanceOf(alice) / 2;
        before = assets();
        uint256 got = alice.balance;
        rawSwap(t, alice, false, -int256(half), 0);
        got = alice.balance - got;
        uint256 fee = assets() - before;
        assertApproxEqAbs(fee, (got + fee) * bps / 10_000, 1, "sell exact in");

        // 3. Buy an exact amount of tokens
        before = assets();
        spent = alice.balance;
        rawSwap(t, alice, true, int256(half), 5_000 ether);
        spent -= alice.balance;
        fee = assets() - before;
        assertApproxEqAbs(fee, spent * bps / 10_000, 1, "buy exact out");

        // 4. Sell for an exact amount of BNB
        uint256 want = amount / 4;
        before = assets();
        got = alice.balance;
        rawSwap(t, alice, false, int256(want), 0);
        assertEq(alice.balance - got, want, "receives exactly the BNB asked");
        fee = assets() - before;
        assertApproxEqAbs(fee, (want + fee) * bps / 10_000, 1, "sell exact out");
    }

    /// @dev With a tight price limit only part of the BNB would be swapped, but the fee was taken on all of it.
    function test_partialFillWithFixedBnbReverts() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        buy(t, alice, 1 ether);
        (uint160 price,,,) = pm.getSlot0(key(t).toId());
        IPoolManager.SwapParams memory p = IPoolManager.SwapParams({
            zeroForOne: true, amountSpecified: -10 ether, sqrtPriceLimitX96: price - price / 1_000
        });
        PoolSwapTest.TestSettings memory settings =
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        PoolKey memory k = key(t);
        vm.deal(address(this), 20 ether);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.afterSwap.selector,
                abi.encodeWithSelector(GiggleHook.NotEnoughLiquidity.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        swapper.swap{value: 10 ether}(k, p, settings, "");
    }

    // ------------------------------------------------------------------------------ split

    function test_splitMatchesThePlan() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        rawSwap(t, alice, true, -100 ether, 100 ether); // fee 2 BNB, before graduation
        assertEq(treasury.creatorOwed(address(t)), 1.4 ether, "creator 70%");
        assertEq(treasury.ownerPending(), 0.3 ether, "you 50% of platform");
        assertEq(treasury.holdersReserve(), 0.12 ether, "GigglePad holders 20%");
        assertEq(treasury.donationPending(address(t)), 0.06 ether, "Giggle Academy 10%");
        assertEq(treasury.liquidityPending(address(0)), 0.06 ether, "liquidity 10%");
        assertEq(treasury.burnPending(address(0)), 0.06 ether, "buyback and burn 10%");
        assertEq(treasury.totalOwed(), 2 ether);
    }

    function test_graduatesTheMomentItReachesTheMark() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        buy(t, alice, 28 ether);
        assertFalse(_graduated(t));
        uint256 raised = 28 ether;
        while (!_graduated(t)) {
            assertLt(marketCapUsd(t), 69_100);
            buy(t, alice, 0.1 ether);
            raised += 0.1 ether;
        }
        assertApproxEqRel(marketCapUsd(t), 69_000, 0.01e18);
        assertApproxEqRel(raised * 98 / 100, 29.4 ether, 0.02e18, "about 29.4 BNB raised after fees");
    }

    function test_shareIsTheSameAfterGraduation() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        rawSwap(t, alice, true, -40 ether, 40 ether);
        assertEq(treasury.creatorOwed(address(t)), 0.56 ether, "creator 70% before graduation");
        assertTrue(_graduated(t));

        rawSwap(t, alice, true, -10 ether, 10 ether);
        assertEq(treasury.creatorOwed(address(t)), 0.56 ether + 0.14 ether, "creator 70% after graduation");

        sell(t, alice, t.balanceOf(alice));
        assertTrue(_graduated(t), "graduation is permanent");
    }

    function test_ownerCanSetAnotherShareForGraduates() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        vm.prank(owner);
        treasury.setDefaultShare(3_000, 2_000);
        rawSwap(t, alice, true, -40 ether, 40 ether);
        assertEq(treasury.creatorOwed(address(t)), 0.56 ether, "the trade that graduates it still pays creator 70%");
        rawSwap(t, alice, true, -10 ether, 10 ether);
        assertEq(treasury.creatorOwed(address(t)), 0.56 ether + 0.16 ether, "creator 80% from the next trade");
    }

    function _graduated(GiggleToken t) private view returns (bool graduated) {
        (,,, graduated,) = hook.pools(address(t));
    }

    function test_ownerCanChangeTheShareAnytime() public {
        GiggleToken a = launch(5, 10_000, 0, 0);
        GiggleToken b = launch(5, 10_000, 0, 0);
        vm.startPrank(owner);
        treasury.setDefaultShare(10_000, 100);
        treasury.setTokenShare(address(b), 100, 100, true);
        vm.stopPrank();
        rawSwap(a, alice, true, -1 ether, 1 ether);
        rawSwap(b, alice, true, -1 ether, 1 ether);
        assertEq(treasury.creatorOwed(address(a)), 0);
        assertEq(treasury.creatorOwed(address(b)), 0.0495 ether);
        vm.prank(owner);
        treasury.setTokenShare(address(b), 0, 0, false);
        assertEq(treasury.platformShareOf(address(b), false), 10_000);
    }

    function test_shareChangeDoesNotTouchEarnedFees() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        rawSwap(t, alice, true, -1 ether, 1 ether);
        uint256 owed = treasury.creatorOwed(address(t));
        vm.prank(owner);
        treasury.setDefaultShare(10_000, 10_000);
        assertEq(treasury.creatorOwed(address(t)), owed);
        uint256 before = creator.balance;
        vm.prank(creator);
        treasury.claimCreator(address(t), false, 0);
        assertEq(creator.balance - before, owed);
    }

    function test_ownerFunctionsAreGuarded() public {
        GiggleToken t = launch(1, 10_000, 0, 0);
        vm.startPrank(alice);
        vm.expectRevert();
        treasury.setDefaultShare(1, 1);
        vm.expectRevert();
        treasury.setTokenShare(address(t), 1, 1, true);
        vm.expectRevert();
        treasury.setSplit(GiggleTreasury.Split(10_000, 0, 0, 0, 0));
        vm.expectRevert();
        treasury.setPlatformToken(address(t));
        vm.expectRevert();
        treasury.setPayoutAssets(_one(address(1)), _path(""));
        vm.expectRevert();
        treasury.setFeeRecipient(alice);
        vm.expectRevert();
        factory.setLaunchFee(0);
        vm.expectRevert(GiggleTreasury.OnlyHook.selector);
        treasury.record(address(t), 1, false);
        IGiggleTreasury.TokenConfig memory config = treasury.configOf(address(t));
        vm.expectRevert(GiggleTreasury.OnlyFactory.selector);
        treasury.register(address(t), config);
        vm.expectRevert(GiggleToken.OnlyTreasury.selector);
        t.notifyReward(1);
        vm.stopPrank();
        vm.prank(owner);
        vm.expectRevert(GiggleTreasury.InvalidShare.selector);
        treasury.setSplit(GiggleTreasury.Split(5_000, 0, 0, 0, 0));
    }

    // --------------------------------------------------------------------------- payouts

    function test_routerTradeDonatesInSameTransaction() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        uint256 before = address(academy).balance;
        buy(t, alice, 1 ether);
        assertEq(address(academy).balance - before, 0.0006 ether, "1 BNB x 2% x 30% x 10%");
        assertEq(feeTo.balance - KEPT, 0.003 ether, "1 BNB x 2% x 30% x 50%");
    }

    function test_outsideTradesAreCollectedBySync() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        uint256 before = address(academy).balance;
        rawSwap(t, alice, true, -1 ether, 1 ether);
        assertEq(address(academy).balance, before);
        vm.prank(bob); // anyone
        treasury.sync(address(t));
        assertEq(address(academy).balance - before, 0.0006 ether);
    }

    function test_brokenAcademyWalletNeverBlocksTrades() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        academy.setBroken(true);
        buy(t, alice, 1 ether);
        assertEq(address(donations).balance, 0.0006 ether, "held for the Academy");
        academy.setBroken(false);
        uint256 before = address(academy).balance;
        donations.flush();
        assertEq(address(academy).balance - before, 0.0006 ether);
        assertEq(donations.totalReceived(), donations.totalForwarded());
    }

    function test_directDonationsAreTracked() public {
        vm.prank(alice);
        (bool ok,) = address(donations).call{value: 2 ether}("");
        assertTrue(ok);
        assertEq(address(academy).balance, 2 ether);
        // A 2,300-gas transfer cannot forward, so it is held and counted by flush.
        vm.prank(alice);
        payable(address(donations)).transfer(1 ether);
        assertEq(address(donations).balance, 1 ether);
        donations.flush();
        assertEq(address(academy).balance, 3 ether);
        assertEq(donations.totalReceived(), 3 ether);
        assertEq(donations.donationCount(), 2);
    }

    function test_holderRewardsAreProportional() public {
        GiggleToken t = launch(5, 0, 10_000, 0);
        buy(t, alice, 1 ether);
        uint256 half = t.balanceOf(alice) / 4;
        vm.prank(alice);
        t.transfer(bob, half); // bob holds 1/4, alice 3/4
        uint256 a0 = t.claimable(alice);
        uint256 b0 = t.claimable(bob);
        rawSwap(t, creator, true, -10 ether, 10 ether); // 0.5 fee, 0.35 to holders
        uint256 a = t.claimable(alice) - a0;
        uint256 b = t.claimable(bob) - b0;
        assertApproxEqRel(a, b * 3, 1e12);
        // The first buy happened with no holders, so its share went to buying back and burning instead.
        assertApproxEqAbs(a + b, 0.35 ether, 10);
        assertLt(t.totalSupply(), t.TOTAL_SUPPLY() - 1e18);
        assertEq(t.claimable(creator), 0, "a buyer earns nothing from their own purchase");

        uint256 before = alice.balance;
        uint256 due = t.claimable(alice);
        vm.prank(alice);
        treasury.claimRewards(address(t), false, 0);
        assertEq(alice.balance - before, due);
        assertEq(t.claimable(alice), 0);
        vm.prank(alice);
        vm.expectRevert(GiggleTreasury.NothingToClaim.selector);
        treasury.claimRewards(address(t), false, 0);
    }

    function test_transfersKeepRewardsWithEarner() public {
        GiggleToken t = launch(5, 0, 10_000, 0);
        buy(t, alice, 1 ether);
        buy(t, bob, 5 ether);
        uint256 due = t.claimable(alice);
        assertGt(due, 0);
        uint256 all = t.balanceOf(alice);
        vm.prank(alice);
        t.transfer(creator, all);
        assertEq(t.claimable(alice), due);
        assertEq(t.claimable(creator), 0);
        vm.prank(creator);
        t.transfer(creator, all / 2);
        assertEq(t.claimable(creator), 0);
        assertEq(t.eligibleSupply(), t.balanceOf(creator) + t.balanceOf(bob) + t.balanceOf(alice));
    }

    function test_onlyCreatorClaims() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        buy(t, alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(GiggleTreasury.OnlyCreator.selector);
        treasury.claimCreator(address(t), false, 0);
    }

    function test_stockPayouts() public {
        address stock = makeAddr("stock");
        MockMiddle middle = new MockMiddle();
        bytes memory path =
            abi.encodePacked(payout.WETH9(), uint24(500), address(middle), uint24(100), stock);
        vm.startPrank(owner);
        vm.expectRevert(GiggleTreasury.InvalidPath.selector);
        treasury.setPayoutAssets(_one(address(0x77)), _path(path));
        vm.expectRevert(GiggleTreasury.InvalidPath.selector);
        treasury.setPayoutAssets(_one(stock), _path(abi.encodePacked(stock, uint24(500), stock)));
        treasury.setPayoutAssets(_one(stock), _path(path));
        vm.stopPrank();

        GiggleFactory.LaunchParams memory p = params(5, 5_000, 5_000, 0);
        p.payoutAsset = stock;
        vm.prank(creator);
        GiggleToken t = GiggleToken(factory.launch{value: 0.001 ether}(p));
        skip(4 minutes);
        buy(t, alice, 1 ether);
        buy(t, bob, 1 ether);
        uint256 due = treasury.creatorOwed(address(t));
        vm.startPrank(creator);
        vm.expectRevert(GiggleTreasury.MinimumRequired.selector);
        treasury.claimCreator(address(t), true, 0);
        vm.expectRevert();
        treasury.claimCreator(address(t), true, due * 3);
        treasury.claimCreator(address(t), true, due * 2);
        vm.stopPrank();
        assertEq(payout.received(creator), due * 2);

        uint256 reward = t.claimable(alice);
        vm.prank(alice);
        treasury.claimRewards(address(t), true, reward);
        assertEq(payout.received(alice), reward * 2);

        // Removing the asset never traps money: BNB still works.
        buy(t, bob, 1 ether);
        vm.prank(owner);
        treasury.setPayoutAssets(_one(stock), _path(""));
        vm.startPrank(creator);
        vm.expectRevert(GiggleTreasury.InvalidPath.selector);
        treasury.claimCreator(address(t), true, 1);
        treasury.claimCreator(address(t), false, 0);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- gas: no dust, one claim for many coins

    function test_smallTradesDoNotPayForPayouts() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        uint256 before = address(academy).balance;
        // 5% of 0.02 BNB is 0.001 BNB: far too little for anyone to be paid yet.
        vm.prank(alice);
        router.buy{value: 0.02 ether}(address(t), alice, 0, vm.getBlockTimestamp());
        assertEq(address(academy).balance, before, "nothing sent");
        assertEq(feeTo.balance - KEPT, 0);
        assertEq(treasury.donationPending(address(t)), 0.00003 ether, "still counted");
        // Once it adds up, everything waiting is sent together.
        buy(t, alice, 0.4 ether);
        assertEq(address(academy).balance - before, 0.00063 ether);
        assertEq(treasury.donationPending(address(t)), 0);
        assertEq(feeTo.balance - KEPT, 0.00315 ether);
    }

    function test_anyoneCanSendSmallAmounts() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        buy(t, alice, 0.02 ether);
        uint256 before = address(academy).balance;
        vm.prank(bob);
        treasury.payNow(address(t));
        assertEq(address(academy).balance - before, 0.00003 ether);
        assertEq(feeTo.balance - KEPT, 0.00015 ether);
        vm.expectRevert(GiggleTreasury.UnknownToken.selector);
        treasury.payNow(address(0x1234));
    }

    function test_claimManyPaysTheSameAsOneByOne() public {
        GiggleToken a = launch(5, 5_000, 5_000, 0);
        GiggleToken b = launch(3, 5_000, 5_000, 0);
        buy(a, alice, 1 ether);
        buy(b, alice, 2 ether);
        buy(a, bob, 1 ether);
        buy(b, bob, 2 ether);
        address[] memory both = new address[](2);
        (both[0], both[1]) = (address(a), address(b));
        address[] memory none = new address[](0);

        uint256 due = a.claimable(alice) + b.claimable(alice);
        assertGt(due, 0);
        uint256 before = alice.balance;
        vm.prank(alice);
        treasury.claimMany(none, both, address(0), 0);
        assertEq(alice.balance - before, due);
        assertEq(a.claimable(alice) + b.claimable(alice), 0);

        due = treasury.creatorOwed(address(a)) + treasury.creatorOwed(address(b));
        before = creator.balance;
        vm.startPrank(creator);
        treasury.claimMany(both, none, address(0), 0);
        assertEq(creator.balance - before, due);
        vm.expectRevert(GiggleTreasury.NothingToClaim.selector);
        treasury.claimMany(both, both, address(0), 0);
        vm.stopPrank();
        assertGe(assets(), treasury.totalOwed());
    }

    function test_claimManyGuards() public {
        GiggleToken a = launch(5, 5_000, 5_000, 0);
        buy(a, alice, 1 ether);
        buy(a, alice, 1 ether);
        address[] memory one = new address[](1);
        one[0] = address(a);
        address[] memory twice = new address[](2);
        (twice[0], twice[1]) = (address(a), address(a));
        address[] memory none = new address[](0);

        vm.startPrank(alice);
        vm.expectRevert(GiggleTreasury.OnlyCreator.selector);
        treasury.claimMany(one, none, address(0), 0);
        vm.expectRevert(GiggleTreasury.WrongAsset.selector);
        treasury.claimMany(none, one, address(0x55), 1);
        // Listing a coin twice pays it once.
        uint256 due = a.claimable(alice);
        uint256 before = alice.balance;
        treasury.claimMany(none, twice, address(0), 0);
        assertEq(alice.balance - before, due);
        one[0] = address(0x1234);
        vm.expectRevert(GiggleTreasury.UnknownToken.selector);
        treasury.claimMany(none, one, address(0), 0);
        vm.stopPrank();
    }

    function test_claimManyInStockIsOneSwap() public {
        address stock = makeAddr("stock");
        bytes memory path = abi.encodePacked(payout.WETH9(), uint24(500), stock);
        approveAsset(stock, path);
        address[] memory coins = new address[](2);
        for (uint256 i; i < 2; ++i) {
            GiggleFactory.LaunchParams memory p = params(5, 10_000, 0, 0);
            p.payoutAsset = stock;
            vm.prank(creator);
            coins[i] = factory.launch{value: 0.001 ether}(p);
            buy(GiggleToken(coins[i]), alice, 1 ether);
        }
        uint256 due = treasury.creatorOwed(coins[0]) + treasury.creatorOwed(coins[1]);
        vm.startPrank(creator);
        vm.expectRevert(GiggleTreasury.MinimumRequired.selector);
        treasury.claimMany(coins, new address[](0), stock, 0);
        treasury.claimMany(coins, new address[](0), stock, due * 2);
        vm.stopPrank();
        assertEq(payout.received(creator), due * 2);
    }

    function test_stockPayoutMustBeFilledCompletely() public {
        address stock = makeAddr("stock");
        MockMiddle middle = new MockMiddle();
        bytes memory path = abi.encodePacked(payout.WETH9(), uint24(100), address(middle), uint24(500), stock);
        approveAsset(stock, path);
        GiggleFactory.LaunchParams memory p = params(5, 10_000, 0, 0);
        p.payoutAsset = stock;
        vm.prank(creator);
        address t = factory.launch{value: 0.001 ether}(p);
        buy(GiggleToken(t), alice, 1 ether);
        uint256 due = treasury.creatorOwed(t);

        vm.startPrank(creator);
        payout.leaveUnfilled(1, MockMiddle(address(0)));
        vm.expectRevert(GiggleTreasury.PartialSwap.selector);
        treasury.claimCreator(t, true, 1);
        payout.leaveUnfilled(0, middle);
        vm.expectRevert(GiggleTreasury.PartialSwap.selector);
        treasury.claimCreator(t, true, 1);
        assertEq(treasury.creatorOwed(t), due, "nothing lost");
        treasury.claimCreator(t, false, 0); // BNB always works
        vm.stopPrank();
    }

    function test_earningsCannotGoWhereNobodyCanClaim() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        address[8] memory dead = [
            address(0), address(treasury), address(donations), address(hook), address(factory), address(pm),
            address(router), address(t)
        ];
        for (uint256 i; i < dead.length; ++i) {
            vm.prank(creator);
            vm.expectRevert(GiggleTreasury.InvalidAddress.selector);
            treasury.giveCreator(address(t), dead[i]);
        }
    }

    /// @dev If the Academy's wallet tried to trade while being paid, it would run out of its gas. The donation then
    /// waits for another try, and nobody else's part is touched.
    function test_aDonationWalletCannotTradeWhileBeingPaid() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        BuyingWallet w = new BuyingWallet();
        vm.etch(address(academy), address(w).code);
        vm.deal(address(academy), 1_000 ether);
        BuyingWallet(payable(address(academy))).arm(router, address(t), 100 ether);
        rawSwap(t, alice, true, -10 ether, 10 ether);
        treasury.sync(address(t));
        assertEq(feeTo.balance + treasury.ownerPending(), 0.075 ether + KEPT, "15% of the fee, and half the launch fee");
        assertEq(address(donations).balance, 0.015 ether, "the donation waits");
        assertEq(donations.totalReceived() - donations.totalForwarded(), 0.015 ether);
        vm.etch(address(academy), address(new Academy()).code);
        academy.setBroken(false);
        uint256 had = address(academy).balance;
        donations.flush();
        assertEq(address(academy).balance - had, 0.015 ether, "and arrives on the next try");
        uint256 parts = treasury.ownerPending() + treasury.liquidityPending(address(0)) + treasury.holdersReserve()
            + treasury.burnPending(address(0)) + treasury.creatorOwed(address(t))
            + treasury.donationPending(address(t));
        assertEq(parts, treasury.totalOwed());
    }

    function test_creatorCanGiveEarningsAway() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        buy(t, alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(GiggleTreasury.OnlyCreator.selector);
        treasury.giveCreator(address(t), alice);
        vm.startPrank(creator);
        vm.expectRevert(GiggleTreasury.InvalidAddress.selector);
        treasury.giveCreator(address(t), address(0));
        treasury.giveCreator(address(t), bob);
        vm.expectRevert(GiggleTreasury.OnlyCreator.selector);
        treasury.claimCreator(address(t), false, 0);
        vm.stopPrank();
        uint256 due = treasury.creatorOwed(address(t));
        uint256 before = bob.balance;
        vm.prank(bob);
        treasury.claimCreator(address(t), false, 0);
        assertEq(bob.balance - before, due);
        buy(t, alice, 1 ether);
        assertGt(treasury.creatorOwed(address(t)), 0, "later fees belong to the new wallet");
    }

    // --------------------------------------------------------------- permit and router guards

    function test_sellWithPermit() public {
        (address signer, uint256 pk) = makeAddrAndKey("signer");
        vm.deal(signer, 10 ether);
        GiggleToken t = launch(1, 10_000, 0, 0);
        uint256 amount = buy(t, signer, 1 ether);
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                t.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        keccak256(
                            "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                        ),
                        signer,
                        address(router),
                        amount,
                        0,
                        block.timestamp
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        uint256 before = signer.balance;
        vm.prank(signer);
        uint256 out = router.sellWithPermit(address(t), amount, signer, 0, block.timestamp, v, r, s);
        assertEq(signer.balance - before, out);
        assertApproxEqRel(out, 0.9801 ether, 0.0001e18, "a round trip costs two 1% fees");
    }

    function test_routerGuards() public {
        GiggleToken t = launch(1, 10_000, 0, 0);
        vm.startPrank(alice);
        vm.expectRevert();
        router.buy{value: 1 ether}(address(t), alice, 0, block.timestamp - 1);
        vm.expectRevert();
        router.buy{value: 1 ether}(address(t), alice, 1e27, block.timestamp);
        vm.expectRevert();
        router.buy(address(t), alice, 0, block.timestamp);
        vm.stopPrank();
    }
}
