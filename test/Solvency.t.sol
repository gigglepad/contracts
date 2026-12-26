// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base} from "./Base.t.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";

/// @dev Random buyers, sellers, transfers, claims, owner changes and syncs across three tokens.
contract SolvencyTest is Base {
    GiggleToken[] internal tokens;
    address[] internal users;
    uint256 public trades;

    function setUp() public override {
        super.setUp();
        tokens.push(launch(5, 10_000, 0, 0));
        // One with every kind of share, a minimum holding, and different fees each way
        GiggleFactory.LaunchParams memory p = params(3, 1_000, 5_000, 2_000);
        (p.sellFeePercent, p.minHolding) = (10, 5_000_000e18);
        tokens.push(launchWith(p));
        tokens.push(launch(1, 0, 10_000, 0));
        for (uint160 i = 1; i <= 5; ++i) {
            address u = address(uint160(0xA11CE000) + i);
            users.push(u);
            vm.deal(u, 100_000 ether);
        }
        targetContract(address(this));
        bytes4[] memory s = new bytes4[](9);
        s[0] = this.actBuy.selector;
        s[1] = this.actSell.selector;
        s[2] = this.actTransfer.selector;
        s[3] = this.actClaim.selector;
        s[4] = this.actSync.selector;
        s[5] = this.actOwner.selector;
        s[6] = this.actClaimCreator.selector;
        s[7] = this.actClaimMany.selector;
        s[8] = this.actPayNow.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: s}));
    }

    function actBuy(uint256 t, uint256 u, uint256 amt, bool viaRouter) external {
        amt = bound(amt, 1, 60 ether);
        GiggleToken k = tokens[t % 3];
        address who = users[u % 5];
        if (viaRouter) buy(k, who, amt);
        else rawSwap(k, who, true, -int256(amt), amt);
        ++trades;
    }

    function actSell(uint256 t, uint256 u, uint256 part, bool viaRouter) external {
        GiggleToken k = tokens[t % 3];
        address who = users[u % 5];
        uint256 amt = k.balanceOf(who) * bound(part, 1, 100) / 100;
        if (amt == 0) return;
        if (viaRouter) sell(k, who, amt);
        else rawSwap(k, who, false, -int256(amt), 0);
        ++trades;
    }

    function actTransfer(uint256 t, uint256 a, uint256 b, uint256 part) external {
        GiggleToken k = tokens[t % 3];
        address from = users[a % 5];
        uint256 amt = k.balanceOf(from) * bound(part, 0, 100) / 100;
        vm.prank(from);
        k.transfer(users[b % 5], amt);
    }

    function actClaim(uint256 t, uint256 u) external {
        GiggleToken k = tokens[t % 3];
        address who = users[u % 5];
        uint256 due = k.claimable(who);
        if (due == 0) return;
        uint256 before = who.balance;
        vm.prank(who);
        treasury.claimRewards(address(k), false, 0);
        require(who.balance - before == due, "claim paid wrong amount");
    }

    function actClaimCreator(uint256 t) external {
        address k = address(tokens[t % 3]);
        if (treasury.creatorOwed(k) == 0) return;
        vm.prank(creator);
        treasury.claimCreator(k, false, 0);
    }

    function actClaimMany(uint256 u, bool alsoCreator) external {
        address who = alsoCreator ? creator : users[u % 5];
        address[] memory all = new address[](3);
        uint256 due;
        for (uint256 i; i < 3; ++i) {
            all[i] = address(tokens[i]);
            due += tokens[i].claimable(who) + (alsoCreator ? treasury.creatorOwed(all[i]) : 0);
        }
        if (due == 0) return;
        uint256 before = who.balance;
        vm.prank(who);
        treasury.claimMany(alsoCreator ? all : new address[](0), all, address(0), 0);
        require(who.balance - before == due, "claimMany paid wrong amount");
    }

    function actPayNow(uint256 t) external {
        treasury.payNow(address(tokens[t % 3]));
        assertEq(treasury.donationPending(address(tokens[t % 3])), 0);
        assertEq(treasury.ownerPending(), 0);
    }

    function actSync(uint256 t) external {
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        treasury.sync(address(tokens[t % 3]));
    }

    function actOwner(uint16 a, uint16 b, bool platform) external {
        vm.startPrank(owner);
        if (platform && treasury.platformToken() == address(0)) treasury.setPlatformToken(address(tokens[0]));
        else treasury.setDefaultShare(100 + a % 9_901, 100 + b % 9_901);
        vm.stopPrank();
    }

    /// @dev Every BNB owed to anyone is really there, and the parts add up to the total.
    function invariant_treasuryIsSolvent() public view {
        assertGe(assets(), treasury.totalOwed(), "treasury short of BNB");
        uint256 parts = treasury.ownerPending() + treasury.liquidityPending(address(0)) + treasury.holdersReserve()
            + treasury.burnPending(address(0));
        for (uint256 i; i < 3; ++i) {
            GiggleToken k = tokens[i];
            parts += treasury.creatorOwed(address(k)) + treasury.burnPending(address(k)) + treasury.liquidityPending(address(k))
                + treasury.donationPending(address(k));
            for (uint256 j; j < 5; ++j) {
                parts += k.claimable(users[j]);
            }
        }
        assertLe(parts, treasury.totalOwed(), "more promised than recorded");
        assertApproxEqAbs(parts, treasury.totalOwed(), 1e6, "BNB unaccounted for");
    }

    function invariant_supplyAddsUp() public view {
        for (uint256 i; i < 3; ++i) {
            GiggleToken k = tokens[i];
            uint256 held;
            uint256 earning;
            for (uint256 j; j < 5; ++j) {
                held += k.balanceOf(users[j]);
                uint256 b = k.balanceOf(users[j]);
                earning += b >= k.minHolding() ? b : 0;
            }
            assertEq(k.eligibleSupply(), earning);
            assertEq(k.totalSupply(), held + k.balanceOf(address(pm)));
        }
    }

    function invariant_noBnbStuckInRouterOrFactory() public view {
        assertEq(address(router).balance + address(factory).balance + address(hook).balance, 0);
    }
}
