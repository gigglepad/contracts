// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {IAggregatorV3, IPancakeV3Router} from "../src/interfaces/IGiggle.sol";
import {Base, TestFactory} from "./Base.t.sol";

/// @dev Launches with a first buy, then buys again in the same transaction.
contract TwoBuys {
    function go(GiggleFactory f, GiggleRouter r, GiggleFactory.LaunchParams memory p, uint256 again)
        external
        returns (address t)
    {
        t = f.launch{value: 1 ether}(p);
        if (again > 0) r.buy{value: again}(t, address(this), 0, block.timestamp);
    }
}

/// @notice GigglePad's own token sells at most 3.5% of its supply to one wallet, apart from the creator's first buy.
/// Later coins have no limit.
contract MaxWalletTest is Base {
    uint256 constant MOST = 35_000_000e18;
    GiggleToken giggle;

    function setUp() public override {
        super.setUp();
        treasury = new GiggleTreasury(pm, donations, IPancakeV3Router(address(payout)), owner, feeTo);
        factory = new TestFactory(address(pm), address(treasury), donations, IAggregatorV3(address(feed)), owner);
        address hookAt = address(uint160(0x8188 << 144) | HOOK_FLAGS);
        deployCodeTo("GiggleHook.sol:GiggleHook", abi.encode(pm, address(factory), address(treasury)), hookAt);
        hook = GiggleHook(hookAt);
        router = new GiggleRouter(pm, address(hook), treasury);
        vm.startPrank(owner);
        treasury.initialize(address(hook), address(factory));
        factory.initialize(address(hook), router);
        factory.setFirstLauncher(creator);
        vm.stopPrank();
        giggle = launch(2, 5_000, 0, 5_000);
    }

    function _overLimit(GiggleToken t, address who, uint256 bnb) private {
        vm.prank(who);
        vm.expectRevert();
        router.buy{value: bnb}(address(t), who, 0, vm.getBlockTimestamp());
    }

    function test_theLimitIs3Point5PercentOfTheSupply() public view {
        assertEq(giggle.maxWallet(), MOST);
        assertEq(giggle.maxWallet() * 1000, giggle.TOTAL_SUPPLY() * 35);
    }

    function test_canBuyExactlyTheLimitAndNotOneWeiMore() public {
        rawSwap(giggle, alice, true, int256(MOST), 5 ether);
        assertEq(giggle.balanceOf(alice), MOST);
        vm.expectRevert();
        this.rawBuy(alice, 1);
        assertEq(giggle.balanceOf(alice), MOST);
        this.rawBuy(bob, MOST); // another wallet still can
    }

    function rawBuy(address who, uint256 coins) external {
        rawSwap(giggle, who, true, int256(coins), 5 ether);
    }

    function test_manySmallBuysCountTogether() public {
        uint256 n;
        while (giggle.balanceOf(alice) + 4_500_000e18 < MOST) {
            buy(giggle, alice, 0.04 ether);
            assertLt(++n, 30);
        }
        assertGt(n, 5);
        _overLimit(giggle, alice, 0.4 ether);
        assertLe(giggle.balanceOf(alice), MOST);
    }

    function test_theErrorNamesTheLimit() public {
        vm.prank(alice);
        try router.buy{value: 2 ether}(address(giggle), alice, 0, vm.getBlockTimestamp()) {
            revert("bought");
        } catch (bytes memory reason) {
            bytes4 want = GiggleToken.OverMaxWallet.selector;
            bool found;
            for (uint256 i; i + 4 <= reason.length; ++i) {
                if (
                    reason[i] == want[0] && reason[i + 1] == want[1] && reason[i + 2] == want[2]
                        && reason[i + 3] == want[3]
                ) found = true;
            }
            assertTrue(found);
        }
    }

    function test_theCreatorsFirstBuyHasNoLimitButTheNextOneDoes() public {
        for (uint256 i; i < 2; ++i) {
            GiggleFactory.LaunchParams memory p = params(2, 10_000, 0, 0);
            p.curve = i == 1;
            vm.prank(creator);
            GiggleToken t = GiggleToken(factory.launch{value: 3 ether}(p));
            assertGt(t.balanceOf(creator), 200_000_000e18);
            _overLimit(t, creator, 0.001 ether);
            _overLimit(t, alice, 1 ether);
            sell(t, creator, t.balanceOf(creator)); // the creator can sell all of it
            buy(t, creator, 0.3 ether); // and then buys like anyone else
            _overLimit(t, creator, 1 ether);
        }
    }

    /// @dev Without a first buy, nobody inherits the exception.
    function test_noFirstBuyLeavesNoExceptionBehind() public {
        GiggleToken t = launch(2, 10_000, 0, 0);
        _overLimit(t, creator, 1 ether);
        _overLimit(t, alice, 1 ether);
    }

    /// @dev Even inside the launch transaction only one buy is free.
    function test_aSecondBuyInTheLaunchTransactionIsLimited() public {
        TwoBuys two = new TwoBuys();
        vm.deal(address(two), 10 ether);
        vm.prank(owner);
        factory.setFirstLauncher(address(two));
        GiggleFactory.LaunchParams memory p = params(2, 10_000, 0, 0);
        p.salt = bytes32(bytes20(address(two)));
        vm.expectRevert();
        two.go(factory, router, p, 1 ether);
        GiggleToken t = GiggleToken(two.go(factory, router, p, 0));
        assertGt(t.balanceOf(address(two)), MOST);
    }

    function test_curveCoinIsLimitedToo() public {
        GiggleFactory.LaunchParams memory p = params(2, 10_000, 0, 0);
        p.curve = true;
        GiggleToken t = launchWith(p);
        buy(t, alice, 0.3 ether);
        _overLimit(t, alice, 0.3 ether);
    }

    function test_theRecipientCountsNotWhoeverPays() public {
        vm.prank(bob);
        vm.expectRevert();
        router.buy{value: 1 ether}(address(giggle), alice, 0, vm.getBlockTimestamp());
    }

    function test_buyingForAFullWalletFails() public {
        rawSwap(giggle, alice, true, int256(MOST), 5 ether);
        vm.prank(bob);
        vm.expectRevert();
        router.buy{value: 0.01 ether}(address(giggle), alice, 0, vm.getBlockTimestamp());
    }

    function test_sellingAndSendingAreNeverBlocked() public {
        rawSwap(giggle, alice, true, int256(MOST), 5 ether);
        rawSwap(giggle, bob, true, int256(MOST), 5 ether);
        vm.prank(alice);
        giggle.transfer(bob, MOST); // sending is free, so an exchange or a locker can hold any amount
        assertEq(giggle.balanceOf(bob), 2 * MOST);
        _overLimit(giggle, bob, 0.01 ether); // but that wallet can't buy more
        sell(giggle, bob, 2 * MOST);
        assertEq(giggle.balanceOf(bob), 0);
        buy(giggle, bob, 0.3 ether); // and after selling it can buy again
    }

    function test_buybacksKeepWorking() public {
        uint256 supply = giggle.totalSupply();
        for (uint160 i = 1; i < 60; ++i) {
            address who = address(uint160(0xB0B000) + i);
            vm.deal(who, 1 ether);
            buy(giggle, who, 0.3 ether);
            vm.warp(vm.getBlockTimestamp() + 10 minutes);
        }
        treasury.sync(address(giggle));
        assertLt(giggle.totalSupply(), supply, "fees bought back and burned");
    }

    function test_coinsLaunchedAfterOpeningHaveNoLimit() public {
        vm.prank(owner);
        factory.openLaunches();
        assertEq(factory.pendingMaxWallet(), 0);
        GiggleToken t = launch(2, 10_000, 0, 0);
        assertEq(t.maxWallet(), 0);
        buy(t, alice, 5 ether);
        assertGt(t.balanceOf(alice), 250_000_000e18);
        // Opening launches takes nothing away from GigglePad's token.
        assertEq(giggle.maxWallet(), MOST);
        _overLimit(giggle, alice, 5 ether);
    }

    function testFuzz_nobodyEverBuysPastTheLimit(uint96[6] memory amounts) public {
        for (uint256 i; i < 6; ++i) {
            uint256 bnb = bound(amounts[i], 1e12, 1 ether);
            vm.prank(alice);
            try router.buy{value: bnb}(address(giggle), alice, 0, vm.getBlockTimestamp()) {} catch {}
            assertLe(giggle.balanceOf(alice), MOST);
        }
    }
}
