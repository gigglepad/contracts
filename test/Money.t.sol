// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Base} from "./Base.t.sol";
import {Bot} from "./Attacks.t.sol";

/// @dev Buys and sells in one transaction, like an arbitrage bot.
contract RoundTrip {
    receive() external payable {}

    function go(GiggleRouter r, address t) external payable {
        uint256 got = r.buy{value: msg.value}(t, address(this), 0, block.timestamp);
        GiggleToken(t).approve(address(r), got);
        r.sell(t, got, msg.sender, 0, block.timestamp);
    }
}

contract GasBurningAcademy {
    receive() external payable {
        while (true) {}
    }
}

/// @dev A bot that also takes its rewards from the GigglePad token.
contract RichBot is Bot {
    GiggleTreasury immutable bank;

    constructor(IPoolManager p, GiggleTreasury t, address h) Bot(p, t, h) {
        bank = t;
    }

    function take(address token) external {
        if (GiggleToken(token).claimable(address(this)) > 0) bank.claimRewards(token, false, 0);
    }
}

/// @notice The five weak spots proven by the money review on 26 December 2026. Each test fails on the old code.
contract MoneyTest is Base {
    address mallory = makeAddr("mallory");

    function setUp() public override {
        super.setUp();
        vm.deal(mallory, 1_000 ether);
    }

    function test_aFewCentsOfANewCoinDoNotCatchTheNextRewards() public {
        GiggleToken t = launch(10, 0, 10_000, 0);
        buy(t, mallory, 0.00002 ether);
        buy(t, bob, 5 ether);
        assertEq(t.claimable(mallory), 0);
        assertGt(treasury.burnPending(address(t)), 0.25 ether, "it buys back and burns instead");
        assertLt(t.totalSupply(), t.TOTAL_SUPPLY());
        buy(t, alice, 1 ether);
        assertGt(t.claimable(bob), 0.069 ether, "from 1% of the supply on, holders earn");
    }

    function test_aFewCentsOfTheGigglePadTokenDoNotCatchOtherCoinsFees() public {
        GiggleToken g = launch(5, 10_000, 0, 0);
        vm.prank(owner);
        treasury.setPlatformToken(address(g));
        buy(g, mallory, 0.00002 ether);
        buy(launch(10, 10_000, 0, 0), bob, 10 ether);
        assertEq(g.claimable(mallory), 0);
        assertGt(treasury.holdersReserve(), 0.05 ether, "it waits for real holders");
    }

    function _lump(uint256 size, uint256 trip) private returns (int256 gain) {
        uint256 snap = vm.snapshotState();
        GiggleToken t = launch(5, 0, 10_000, 0);
        buy(t, alice, 2 ether);
        RoundTrip r = new RoundTrip();
        vm.prank(bob);
        r.go{value: trip}(router, address(t));
        Bot b = new Bot(pm, treasury, address(hook));
        vm.deal(address(b), 1_000 ether);
        b.trade(Bot.Op(address(t), size, 0, false, true)); // borrows while it buys
        rawSwap(t, creator, true, -0.0001 ether, 0.0001 ether);
        b.trade(Bot.Op(address(t), 0, t.balanceOf(address(b)), false, false));
        gain = int256(address(b).balance) - 1_000 ether;
        vm.revertToState(snap);
    }

    function test_rewardsNeverPileUpToBeCaught() public {
        for (uint256 trip = 1 ether; trip <= 125 ether; trip *= 5) {
            for (uint256 size = 0.25 ether; size <= 4 ether; size *= 2) {
                assertLt(_lump(size, trip), 0);
            }
        }
    }

    /// @dev The creator of a coin holds nearly all GigglePad tokens, while the reserve pays its holders double.
    function _sandwich(uint16 holders, uint256 size, bool pile) private returns (int256 gain) {
        uint256 snap = vm.snapshotState();
        GiggleToken g = launch(5, 10_000, 0, 0);
        GiggleToken filler = launch(10, 10_000, 0, 0);
        for (uint256 i; i < 30; ++i) {
            rawSwap(filler, bob, true, -300 ether, 300 ether);
            rawSwap(filler, bob, false, -int256(filler.balanceOf(bob)), 0);
        }
        vm.startPrank(owner);
        treasury.setPlatformToken(address(g));
        treasury.setSplit(GiggleTreasury.Split(8_000 - holders, holders, 0, 1_000, 1_000));
        vm.stopPrank();
        RichBot b = new RichBot(pm, treasury, address(hook));
        vm.deal(address(b), 100_000 ether);
        b.trade(Bot.Op(address(g), 60 ether, 0, false, false));
        GiggleToken t = b.launch(factory, params(5, 9_700, 0, 300));
        for (uint256 i; i < 10; ++i) {
            rawSwap(t, bob, true, -100 ether, 100 ether);
            rawSwap(t, bob, false, -int256(t.balanceOf(bob)), 0);
        }
        rawSwap(t, bob, true, -20 ether, 20 ether);
        if (pile) {
            // Same-transaction round trips add to the reserve and to the burn.
            RoundTrip r = new RoundTrip();
            for (uint256 i; i < 5; ++i) {
                vm.prank(bob);
                r.go{value: 300 ether}(router, address(g));
            }
        }
        vm.prank(owner);
        treasury.setTokenShare(address(t), 10_000, 10_000, true);
        b.claimCreator(address(t));
        b.take(address(g));
        assertGt(treasury.holdersReserve(), 5 ether);
        uint256 before = address(b).balance;
        b.sandwich(address(t), size, false, false);
        assertEq(treasury.lastMarketAction(address(t)), vm.getBlockTimestamp(), "a buyback ran in between");
        b.take(address(g));
        gain = int256(address(b).balance) - int256(before);
        vm.revertToState(snap);
    }

    function test_theReserveNeverMakesASandwichPay() public {
        for (uint256 size = 0.05 ether; size < 60 ether; size *= 6) {
            assertLt(_sandwich(2_000, size, false), 0);
            assertLt(_sandwich(3_000, size, false), 0);
            assertLt(_sandwich(2_000, size, true), 0);
            assertLt(_sandwich(3_000, size, true), 0);
        }
    }

    function _tryBuy(GiggleToken t, uint256 gas) private returns (bool ok) {
        vm.prank(alice);
        (ok,) = address(router).call{value: 0.1 ether, gas: gas}(
            abi.encodeCall(router.buy, (address(t), alice, 0, vm.getBlockTimestamp()))
        );
    }

    /// @dev Wallets look for the least gas that works. That must be enough for the donation and the buyback too.
    function test_theLeastGasThatWorksAlsoPaysTheDonation() public {
        GiggleToken t = launch(5, 5_000, 0, 5_000);
        buy(t, alice, 1 ether);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        rawSwap(t, bob, true, -5 ether, 5 ether);
        (uint256 low, uint256 high) = (21_000, 3_000_000);
        while (high - low > 500) {
            uint256 mid = (low + high) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _tryBuy(t, mid);
            vm.revertToState(snap);
            if (ok) high = mid;
            else low = mid;
        }
        uint256 donated = donations.totalForwarded();
        assertTrue(_tryBuy(t, high));
        assertGt(donations.totalForwarded(), donated);
        assertEq(treasury.lastMarketAction(address(t)), vm.getBlockTimestamp());
    }

    function test_aGasBurningDonationWalletStopsNothing() public {
        GiggleToken t = launch(5, 5_000, 0, 5_000);
        vm.etch(address(academy), address(new GasBurningAcademy()).code);
        rawSwap(t, bob, true, -5 ether, 5 ether);
        assertTrue(_tryBuy(t, 1_000_000));
        assertGt(address(donations).balance, 0, "held for another try");
        launch(5, 5_000, 0, 5_000);
    }

    /// @dev With no platform share a creator would get every fee back, and could trade around buybacks for free.
    function test_thePlatformShareIsNeverZero() public {
        GiggleToken t = launch(5, 0, 10_000, 0);
        vm.startPrank(owner);
        vm.expectRevert(GiggleTreasury.InvalidShare.selector);
        treasury.setDefaultShare(99, 3_000);
        vm.expectRevert(GiggleTreasury.InvalidShare.selector);
        treasury.setDefaultShare(3_000, 99);
        vm.expectRevert(GiggleTreasury.InvalidShare.selector);
        treasury.setTokenShare(address(t), 0, 3_000, true);
        treasury.setTokenShare(address(t), 100, 100, true);
        treasury.setTokenShare(address(t), 0, 0, false); // back to the default
        treasury.setTokenShare(address(t), 100, 100, true);
        vm.stopPrank();
        buy(t, alice, 5 ether); // nobody earns yet, so this is burn money
        uint256 waiting = treasury.burnPending(address(t));
        for (uint256 i; i < 50; ++i) {
            vm.warp(vm.getBlockTimestamp() + 5 minutes);
            treasury.sync(address(t));
        }
        assertLt(treasury.burnPending(address(t)), waiting, "it keeps moving, slowly");
    }

    /// @dev A creator who is nearly the only holder trades around every buyback for an hour, at the lowest share.
    function test_theLowestShareDoesNotMakeSandwichesPay() public {
        GiggleToken t0 = launch(5, 10_000, 0, 0);
        assertTrue(address(t0) != address(0));
        for (uint256 size = 0.5 ether; size <= 32 ether; size *= 4) {
            uint256 snap = vm.snapshotState();
            Bot b = new Bot(pm, treasury, address(hook));
            vm.deal(address(b), 1_000 ether);
            GiggleToken t = b.launch(factory, params(10, 5_000, 5_000, 0));
            vm.prank(owner);
            treasury.setTokenShare(address(t), 100, 100, true);
            rawSwap(t, bob, true, -50 ether, 50 ether); // nobody earns yet: this becomes burn money
            rawSwap(t, bob, false, -int256(t.balanceOf(bob)), 0);
            b.trade(Bot.Op(address(t), 20 ether, 0, false, false));
            b.claimCreator(address(t));
            assertGt(treasury.burnPending(address(t)), 1 ether);
            uint256 before = address(b).balance;
            uint256 held = t.balanceOf(address(b));
            for (uint256 i; i < 12; ++i) {
                vm.warp(vm.getBlockTimestamp() + 5 minutes);
                b.trade(Bot.Op(address(t), size, 0, false, false));
                treasury.sync(address(t));
                b.trade(Bot.Op(address(t), 0, t.balanceOf(address(b)) - held, false, false));
                b.claimCreator(address(t));
            }
            assertLt(address(b).balance, before);
            vm.revertToState(snap);
        }
    }

    /// @dev Between "too little gas" and "everything is paid" there must be no gas amount that skips payouts quietly.
    function test_noGasAmountSkipsPayoutsQuietly() public {
        GiggleToken t = launch(5, 5_000, 0, 5_000);
        buy(t, alice, 1 ether);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        rawSwap(t, bob, true, -5 ether, 5 ether);
        uint256 donated = donations.totalForwarded();
        uint256 worked;
        for (uint256 gas = 150_000; gas < 700_000; gas += 4_000) {
            uint256 snap = vm.snapshotState();
            if (_tryBuy(t, gas)) {
                ++worked;
                assertGt(donations.totalForwarded(), donated, "donation skipped");
                assertEq(treasury.lastMarketAction(address(t)), vm.getBlockTimestamp(), "buyback skipped");
            }
            vm.revertToState(snap);
        }
        assertGt(worked, 50);
    }
}
