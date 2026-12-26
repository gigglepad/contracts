// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base} from "./Base.t.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {GigglePool} from "../src/libraries/GigglePool.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

contract MarketTest is Base {
    using StateLibrary for IPoolManager;

    function test_buybackBurnsSupply() public {
        GiggleToken t = launch(5, 0, 0, 10_000);
        rawSwap(t, alice, true, -20 ether, 20 ether); // 0.7 BNB waits for buyback
        uint256 pending = treasury.burnPending(address(t));
        assertEq(pending, 0.7 ether);
        uint256 supply = t.totalSupply();
        treasury.sync(address(t));
        uint256 spent = pending - treasury.burnPending(address(t));
        assertGt(spent, 0);
        assertLt(spent, pending, "capped");
        assertLt(t.totalSupply(), supply);
        assertEq(t.balanceOf(address(treasury)), 0);

        // Only one buyback every five minutes
        uint256 left = treasury.burnPending(address(t));
        treasury.sync(address(t));
        assertEq(treasury.burnPending(address(t)), left);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        treasury.sync(address(t));
        assertLt(treasury.burnPending(address(t)), left);
    }

    /// @dev Attacker buys, triggers the buyback, and sells, all at once. It must never pay.
    function testFuzz_sandwichingBuybackLosesMoney(uint8 fee, uint256 size, uint256 depth) public {
        fee = uint8(bound(fee, 1, 10));
        GiggleToken t = launch(fee, 0, 0, 10_000);
        _churn(t, bound(depth, 5 ether, 200 ether));
        size = bound(size, 0.001 ether, 500 ether);
        uint256 before = alice.balance;
        rawSwap(t, alice, true, -int256(size), size);
        treasury.sync(address(t));
        rawSwap(t, alice, false, -int256(t.balanceOf(alice)), 0);
        assertLt(alice.balance, before);
    }

    /// @dev The same with different fees each way, and a mix of buybacks and liquidity.
    function testFuzz_sandwichingMixedCoinsLosesMoney(
        uint8 buyFee,
        uint8 sellFee,
        uint16 burn,
        uint256 size,
        uint256 depth
    ) public {
        GiggleFactory.LaunchParams memory p = params(1, 0, 0, 0);
        p.buyFeePercent = uint8(bound(buyFee, 0, 10));
        p.sellFeePercent = uint8(bound(sellFee, p.buyFeePercent == 0 ? 1 : 0, 10));
        p.burnBps = uint16(bound(burn, 0, 10_000));
        p.liquidityBps = 10_000 - p.burnBps;
        GiggleToken t = launchWith(p);
        _churn(t, bound(depth, 5 ether, 200 ether));
        size = bound(size, 0.001 ether, 500 ether);
        uint256 before = alice.balance;
        rawSwap(t, alice, true, -int256(size), size);
        treasury.sync(address(t));
        rawSwap(t, alice, false, -int256(t.balanceOf(alice)), 0);
        assertLt(alice.balance, before);
    }

    function test_onlyOneActionEachInterval() public {
        GiggleToken t = launch(5, 0, 0, 5_000);
        _churn(t, 20 ether);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        for (uint256 i; i < 6; ++i) {
            uint256 burn = treasury.burnPending(address(t));
            uint256 liquidity = treasury.liquidityPending(address(t));
            treasury.sync(address(t));
            bool burned = treasury.burnPending(address(t)) < burn;
            bool deepened = treasury.liquidityPending(address(t)) < liquidity;
            assertTrue(burned != deepened, "one, never both");
            assertEq(deepened, liquidity > burn, "the larger one");
            vm.warp(vm.getBlockTimestamp() + 5 minutes);
        }
    }

    function test_coinsCanDeepenTheirOwnPool() public {
        GiggleToken t = launch(4, 2_000, 0, 3_000); // the other half goes to liquidity
        rawSwap(t, alice, true, -10 ether, 10 ether);
        // 0.4 BNB fee, 0.28 for the coin's side
        assertEq(treasury.liquidityPending(address(t)), 0.14 ether);
        assertEq(treasury.burnPending(address(t)), 0.084 ether);
        assertEq(treasury.creatorOwed(address(t)), 0.056 ether);
        uint128 before = pm.getLiquidity(key(t).toId());
        for (uint256 i; i < 60; ++i) {
            vm.warp(vm.getBlockTimestamp() + 5 minutes);
            treasury.sync(address(t));
        }
        assertGt(pm.getLiquidity(key(t).toId()), before, "deeper for good");
        assertLt(treasury.liquidityPending(address(t)), treasury.MIN_MARKET_ACTION());
        assertEq(t.balanceOf(address(treasury)), 0);
        assertGe(assets(), treasury.totalOwed());
        assertEq(treasury.liquidityPending(address(0)), 0.012 ether, "GigglePad's own part still waits");
    }

    function testFuzz_sandwichingPlatformTokenLosesMoney(uint256 size, uint256 depth) public {
        GiggleToken g = _platform();
        _churn(g, bound(depth, 5 ether, 200 ether));
        size = bound(size, 0.001 ether, 500 ether);
        uint256 before = alice.balance;
        rawSwap(g, alice, true, -int256(size), size);
        treasury.sync(address(g));
        rawSwap(g, alice, false, -int256(g.balanceOf(alice)), 0);
        uint256 rewards = g.claimable(alice);
        assertLt(alice.balance + rewards, before);
    }

    function test_platformTokenSharesOutItsWholeFee() public {
        GiggleToken other = launch(2, 10_000, 0, 0);
        rawSwap(other, bob, true, -10 ether, 10 ether);
        uint256 reserved = treasury.burnPending(address(0));
        assertGt(reserved, 0);

        GiggleToken g = _platform();
        assertEq(treasury.burnPending(address(0)), 0);
        assertEq(treasury.burnPending(address(g)), reserved);
        assertEq(treasury.platformShareOf(address(g), false), 10_000);

        uint256 ownerBefore = treasury.ownerPending();
        uint256 creatorBefore = treasury.creatorOwed(address(g));
        rawSwap(g, alice, true, -1 ether, 1 ether);
        assertEq(treasury.ownerPending() - ownerBefore, 0.025 ether, "50% of the 5% fee");
        assertEq(treasury.donationPending(address(g)), 0.005 ether, "10% of the 5% fee");
        assertEq(treasury.creatorOwed(address(g)), creatorBefore, "no creator part");

        // Fees on other tokens pay GigglePad token holders, topped up 1:1 from the reserve.
        uint256 before = g.claimable(alice);
        uint256 reserve = treasury.holdersReserve();
        assertGt(reserve, 0);
        rawSwap(other, bob, true, -1 ether, 1 ether); // 0.02 fee, 0.006 platform, 0.0012 holders
        assertGt(g.claimable(alice) - before, 0.0012 ether);
        assertLe(treasury.holdersReserve(), reserve - 0.0012 ether + 1);
        vm.expectRevert(GiggleTreasury.AlreadySet.selector);
        vm.prank(owner);
        treasury.setPlatformToken(address(other));
    }

    function test_liquidityShareDeepensThePool() public {
        GiggleToken g = _platform();
        rawSwap(g, alice, true, -20 ether, 20 ether);
        uint128 before = pm.getLiquidity(key(g).toId());
        uint256 pending = treasury.liquidityPending(address(g));
        assertEq(pending, 0.1 ether);
        treasury.sync(address(g)); // the buyback, equally large, goes first
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        treasury.sync(address(g));
        uint128 afterLiq = pm.getLiquidity(key(g).toId());
        uint256 spent = pending - treasury.liquidityPending(address(g));
        assertGt(afterLiq, before, "deeper");
        assertGt(spent, 0);
        assertEq(g.balanceOf(address(treasury)), 0, "leftover tokens are burned");
        // The split between buying and pairing is right if nearly all of it is used.
        uint256 cap = (uint256(before) << 96) / _sqrtP(g) * 500 / 10_000 / 4 * 8 / 10;
        assertApproxEqRel(spent, cap < pending ? cap : pending, 0.02e18);

        for (uint256 i; i < 80; ++i) {
            vm.warp(vm.getBlockTimestamp() + 5 minutes);
            treasury.sync(address(g));
        }
        assertLt(treasury.liquidityPending(address(g)), treasury.MIN_MARKET_ACTION() * 2, "drains over time");
    }

    function test_everyoneCanSellEverything() public {
        GiggleToken t = launch(3, 3_000, 4_000, 3_000);
        buy(t, alice, 30 ether);
        buy(t, bob, 100 ether);
        sell(t, alice, t.balanceOf(alice));
        sell(t, bob, t.balanceOf(bob));
        assertEq(t.eligibleSupply(), 0);
        buy(t, alice, 1 ether); // still tradable afterwards
        assertGt(t.balanceOf(alice), 0);
    }

    /// @dev Heavy trading with no sync, so far more BNB waits for buyback than one buyback may spend.
    function _churn(GiggleToken t, uint256 size) private {
        for (uint256 i; i < 12; ++i) {
            rawSwap(t, bob, true, -int256(size), size);
            rawSwap(t, bob, false, -int256(t.balanceOf(bob)), 0);
        }
        rawSwap(t, bob, true, -int256(size / 10), size / 10);
    }

    function _platform() private returns (GiggleToken g) {
        g = launch(5, 10_000, 0, 0);
        vm.prank(owner);
        treasury.setPlatformToken(address(g));
    }

    function _sqrtP(GiggleToken t) private view returns (uint256 s) {
        (uint160 p,,,) = pm.getSlot0(key(t).toId());
        s = p;
    }
}
