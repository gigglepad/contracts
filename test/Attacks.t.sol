// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base, GiggleFactory} from "./Base.t.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GigglePool} from "../src/libraries/GigglePool.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @dev Borrows tokens straight from the PoolManager, trades while it looks like the largest holder,
/// returns them, then claims rewards. All in one transaction.
contract Bot {
    struct Op {
        address token;
        uint256 buy;
        uint256 sell;
        bool roundTrip;
        bool borrow;
    }

    IPoolManager immutable pm;
    GiggleTreasury immutable treasury;
    address immutable hook;

    constructor(IPoolManager p, GiggleTreasury t, address h) {
        (pm, treasury, hook) = (p, t, h);
    }

    receive() external payable {}

    function launch(GiggleFactory f, GiggleFactory.LaunchParams memory p) external returns (GiggleToken) {
        p.salt = bytes32(bytes20(address(this)));
        return GiggleToken(f.launch{value: 0.001 ether}(p));
    }

    function trade(Op memory o) public {
        pm.unlock(abi.encode(o));
        if (GiggleToken(o.token).claimable(address(this)) > 0) treasury.claimRewards(o.token, false, 0);
    }

    function sandwich(address t, uint256 size, bool borrow, bool isCreator) external {
        trade(Op(t, size, 0, false, borrow));
        treasury.sync(t);
        trade(Op(t, 0, GiggleToken(t).balanceOf(address(this)), false, borrow));
        if (isCreator) treasury.claimCreator(t, false, 0);
    }

    function claimCreator(address t) external {
        treasury.claimCreator(t, false, 0);
    }

    function _swap(address t, bool isBuy, uint256 amount) private returns (BalanceDelta) {
        uint160 limit = isBuy ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        return pm.swap(GigglePool.key(t, hook), IPoolManager.SwapParams(isBuy, -int256(amount), limit), "");
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        Op memory o = abi.decode(data, (Op));
        Currency token = Currency.wrap(o.token);
        uint256 loan;
        if (o.borrow) {
            loan = GiggleToken(o.token).balanceOf(address(pm));
            pm.take(token, address(this), loan);
        }
        int256 bnb;
        int256 tokens;
        if (o.buy > 0) {
            BalanceDelta d = _swap(o.token, true, o.buy);
            (bnb, tokens) = (d.amount0(), d.amount1());
        }
        if (o.roundTrip) o.sell = uint256(tokens);
        if (o.sell > 0) {
            BalanceDelta d = _swap(o.token, false, o.sell);
            bnb += d.amount0();
            tokens += d.amount1();
        }
        tokens -= int256(loan);
        if (tokens > 0) pm.take(token, address(this), uint256(tokens));
        if (tokens < 0) {
            pm.sync(token);
            GiggleToken(o.token).transfer(address(pm), uint256(-tokens));
            pm.settle();
        }
        pm.sync(CurrencyLibrary.ADDRESS_ZERO);
        if (bnb < 0) pm.settle{value: uint256(-bnb)}();
        if (bnb > 0) pm.take(CurrencyLibrary.ADDRESS_ZERO, address(this), uint256(bnb));
        return "";
    }
}

contract Bundler {
    function bundle(IPoolManager pm, address router, address t) external payable returns (bool ok) {
        pm.sync(Currency.wrap(t));
        (ok,) = router.call{value: msg.value}(
            abi.encodeWithSignature("buy(address,address,uint256,uint256)", t, msg.sender, 0, block.timestamp)
        );
    }
}

contract GasBurner {
    receive() external payable {
        while (true) {}
    }
}

/// @notice Attacks found by the security review. Each one worked once and must keep failing.
contract AttacksTest is Base {
    uint256 constant FUNDS = 10_000 ether;

    function _bot() private returns (Bot b) {
        b = new Bot(pm, treasury, address(hook));
        vm.deal(address(b), FUNDS);
    }

    function test_borrowedSupplyEarnsNoRewards() public {
        GiggleToken t = launch(5, 0, 10_000, 0);
        buy(t, alice, 5 ether);
        buy(t, bob, 1 ether);
        uint256 before = t.claimable(alice) + t.claimable(bob);
        uint256 burning = treasury.burnPending(address(t));
        Bot b = _bot();
        b.trade(Bot.Op(address(t), 10 ether, 0, false, true));
        assertEq(address(b).balance, FUNDS - 10 ether, "no fee refund");
        assertEq(t.claimable(alice) + t.claimable(bob), before, "holders don't earn while tokens are borrowed");
        assertGe(treasury.burnPending(address(t)) - burning, 0.35 ether, "it buys back and burns instead");

        rawSwap(t, bob, true, -0.01 ether, 0.01 ether);
        uint256 all = t.claimable(alice) + t.claimable(bob) + t.claimable(address(b));
        assertApproxEqAbs(all - before, 0.00035 ether, 1e6, "the next trade pays its own rewards and nothing more");
    }

    function test_borrowerCannotTakeRewards() public {
        GiggleToken t = launch(5, 0, 10_000, 0);
        buy(t, alice, 5 ether);
        Bot c = _bot();
        c.trade(Bot.Op(address(t), 0.01 ether, 0, true, true));
        assertLt(address(c).balance, FUNDS);
        assertEq(t.claimable(address(c)), 0);
    }

    function test_borrowerCannotDrainHoldersReserve() public {
        vm.prank(owner);
        treasury.setSplit(GiggleTreasury.Split(7_000, 3_000, 0, 0, 0));
        GiggleToken other = launch(5, 10_000, 0, 0);
        for (uint256 i; i < 10; ++i) {
            rawSwap(other, bob, true, -50 ether, 50 ether);
            rawSwap(other, bob, false, -int256(other.balanceOf(bob)), 0);
        }
        GiggleToken g = launch(5, 10_000, 0, 0);
        vm.prank(owner);
        treasury.setPlatformToken(address(g));
        buy(g, alice, 1 ether);
        rawSwap(g, alice, true, -0.01 ether, 0.01 ether);
        uint256 before = g.claimable(alice) + treasury.holdersReserve();
        Bot b = _bot();
        for (uint256 i; i < 10; ++i) {
            b.trade(Bot.Op(address(g), 5 ether, 0, true, true));
        }
        assertLt(address(b).balance, FUNDS);
        assertGt(g.claimable(alice) + treasury.holdersReserve(), before);
    }

    /// @dev The buyer syncs as often as possible for `blocks` blocks after building up a large backlog.
    function test_waitingThroughBuybacksDoesNotPay() public {
        for (uint8 fee = 1; fee <= 5; fee += 2) {
            GiggleToken t = launch(fee, 0, 0, 10_000);
            rawSwap(t, bob, true, -10 ether, 10 ether);
            for (uint256 v; v < 20; ++v) {
                BalanceDelta d = rawSwap(t, bob, true, -5 ether, 5 ether);
                rawSwap(t, bob, false, -int256(d.amount1()), 0);
            }
            uint256 before = alice.balance;
            rawSwap(t, alice, true, -5 ether, 5 ether);
            for (uint256 i; i < 60; ++i) {
                treasury.sync(address(t));
                vm.warp(vm.getBlockTimestamp() + 1);
            }
            rawSwap(t, alice, false, -int256(t.balanceOf(alice)), 0);
            assertLt(alice.balance, before);
        }
    }

    /// @dev The creator gets part of the fee back. Even with no platform share, it must not pay.
    function testFuzz_creatorCannotSandwichOwnBuyback(uint16 share, uint16 burn, uint256 size) public {
        share = uint16(bound(share, 100, 10_000));
        burn = uint16(bound(burn, 100, 10_000));
        size = bound(size, 0.1 ether, 100 ether);
        Bot b = _bot();
        GiggleToken t = b.launch(factory, params(5, 10_000 - burn, 0, burn));
        vm.prank(owner);
        treasury.setTokenShare(address(t), share, share, true);
        for (uint256 i; i < 6; ++i) {
            rawSwap(t, bob, true, -50 ether, 50 ether);
            rawSwap(t, bob, false, -int256(t.balanceOf(bob)), 0);
        }
        rawSwap(t, bob, true, -25 ether, 25 ether);
        if (treasury.creatorOwed(address(t)) > 0) b.claimCreator(address(t));
        uint256 before = address(b).balance;
        b.sandwich(address(t), size, false, share < 10_000 && burn < 10_000);
        assertLt(address(b).balance, before);
    }

    /// @dev Graduation is instant, so buying and selling in one transaction reaches it. That costs the full fee twice.
    function test_forcedGraduationCostsTheFees() public {
        GiggleToken t = launch(1, 10_000, 0, 0);
        buy(t, alice, 0.1 ether);
        Bot b = _bot();
        uint256 before = address(b).balance;
        b.trade(Bot.Op(address(t), 40 ether, 0, true, false));
        (,,, bool graduated,) = hook.pools(address(t));
        assertTrue(graduated);
        assertGt(before - address(b).balance, 0.78 ether);
    }

    function test_launchFeeRiseCannotEatTheFirstBuy() public {
        GiggleFactory.LaunchParams memory p = params(1, 10_000, 0, 0);
        p.minTokensOut = 1;
        vm.prank(owner);
        factory.setLaunchFee(0.05 ether);
        vm.expectRevert(GiggleFactory.FirstBuyMissing.selector);
        vm.prank(creator);
        factory.launch{value: 0.05 ether}(p);
    }

    function test_leftoverSyncDoesNotBlockABuy() public {
        GiggleToken t = launch(1, 0, 0, 10_000);
        assertTrue(new Bundler().bundle{value: 1 ether}(pm, address(router), address(t)));
    }

    function test_badFeeRecipientDoesNotDelayDonations() public {
        GiggleToken t = launch(5, 2_500, 2_500, 5_000);
        address burner = address(new GasBurner());
        vm.prank(owner);
        treasury.setFeeRecipient(burner);
        vm.prank(alice);
        router.buy{value: 1 ether, gas: 1_000_000}(address(t), alice, 0, block.timestamp);
        assertEq(treasury.donationPending(address(t)), 0);
        assertGt(treasury.ownerPending(), 0, "kept for a working recipient");
    }

    function test_emptySaleCannotMoveThePrice() public {
        GiggleToken t = launch(1, 10_000, 0, 0);
        vm.prank(address(pm));
        t.transfer(alice, 1e18);
        vm.startPrank(alice);
        t.approve(address(router), 1e18);
        vm.expectRevert(); // Uniswap wraps the hook's NotEnoughLiquidity error
        router.sell(address(t), 1e18, alice, 0, block.timestamp);
    }
}
