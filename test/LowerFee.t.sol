// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {TogetherBase} from "./Together.t.sol";

/// @dev A creator that buys, lets the buyback push the price up, cuts the selling fee and sells, all at once.
contract SlyCreator {
    receive() external payable {}

    function go(GiggleRouter r, GiggleHook h, address t, uint8 buyFee, uint8 sellFee) external payable {
        uint256 got = r.buy{value: msg.value}(t, address(this), 0, block.timestamp);
        h.lowerFee(t, buyFee, sellFee);
        GiggleToken(t).approve(address(r), got);
        r.sell(t, got, address(this), 0, block.timestamp);
    }
}

/// @notice A coin's creator can lower its fee after launch. Nobody can raise it, and the split never changes.
contract LowerFeeTest is TogetherBase {
    bytes32 constant FEE_SPLIT = keccak256("FeeSplit(address,uint256,uint256,uint256,uint256,uint256)");

    function _lower(GiggleToken t, uint8 buyFee, uint8 sellFee) private {
        vm.prank(creator);
        hook.lowerFee(address(t), buyFee, sellFee);
    }

    function _fees(GiggleToken t) private view returns (uint256 buyFee, uint256 sellFee) {
        (uint16 b, uint16 s,,,) = hook.pools(address(t));
        return (b, s);
    }

    /// @dev What each part got from one buy: creator, holders, burn, liquidity, platform.
    function _split(GiggleToken t, uint256 bnb) private returns (uint256[5] memory parts) {
        vm.recordLogs();
        buy(t, bob, bnb);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == FEE_SPLIT) return abi.decode(logs[i].data, (uint256[5]));
        }
        revert("no fee");
    }

    // ------------------------------------------------------------ what it does

    /// @dev The example it was asked for: 10% shared 50/25/25, lowered to 5%.
    function test_everyPartShrinksInStep() public {
        GiggleToken t = launch(10, 5_000, 2_500, 2_500);
        buy(t, alice, 1 ether); // somebody holds enough to earn
        uint256[5] memory before = _split(t, 1 ether);
        bytes32 config = keccak256(abi.encode(treasury.configOf(address(t))));

        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        _lower(t, 5, 5);
        uint256[5] memory later = _split(t, 1 ether);
        for (uint256 i; i < 5; ++i) {
            assertApproxEqAbs(later[i] * 2, before[i], 10, "half the fee, half of every part");
        }
        assertEq(before[0], 0.035 ether, "creator: half of 70% of 10%");
        assertEq(later[0], 0.0175 ether);
        assertEq(later[1], 0.00875 ether);
        assertEq(later[2], 0.00875 ether);
        assertEq(keccak256(abi.encode(treasury.configOf(address(t)))), config, "the split is untouched");
    }

    function test_tradersPayTheNewFeeInEveryKindOfTrade() public {
        GiggleFactory.LaunchParams memory p = params(10, 10_000, 0, 0);
        GiggleToken t = launchWith(p);
        buy(t, alice, 1 ether);
        _lower(t, 4, 2);
        uint256 a = treasury.creatorOwed(address(t));
        buy(t, alice, 1 ether);
        uint256 b = treasury.creatorOwed(address(t));
        assertEq(b - a, 0.028 ether, "70% of 4%");
        // Selling for an exact amount of BNB, through a router that isn't ours: the fee is charged on top.
        rawSwap(t, alice, false, 0.98 ether, 0);
        assertApproxEqAbs(treasury.creatorOwed(address(t)) - b, 0.014 ether, 2, "70% of 2%");
        a = treasury.creatorOwed(address(t));
        uint256 out = sell(t, alice, t.balanceOf(alice) / 4);
        assertApproxEqAbs(treasury.creatorOwed(address(t)) - a, (out * 2 * 7) / (98 * 10), 10, "exact coins in");
    }

    function test_oneSideAloneAndStepByStep() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        vm.expectEmit(address(hook));
        emit GiggleHook.FeeLowered(address(t), 500, 300);
        _lower(t, 5, 3);
        _lower(t, 1, 3);
        _lower(t, 0, 1);
        (uint256 b, uint256 s) = _fees(t);
        assertEq(b, 0);
        assertEq(s, 100);
        buy(t, alice, 1 ether);
        assertEq(treasury.creatorOwed(address(t)), 0, "buying is free now");
    }

    function test_earnedFeesStay() public {
        GiggleToken t = launch(10, 10_000, 0, 0);
        buy(t, alice, 1 ether);
        uint256 owed = treasury.creatorOwed(address(t));
        _lower(t, 1, 1);
        assertEq(treasury.creatorOwed(address(t)), owed);
        uint256 had = creator.balance;
        vm.prank(creator);
        treasury.claimCreator(address(t), false, 0);
        assertEq(creator.balance - had, owed);
    }

    function test_buybacksGoOnWithALowerFee() public {
        GiggleToken t = launch(10, 0, 0, 10_000);
        buy(t, alice, 5 ether);
        buy(t, alice, 5 ether); // too soon for the next buyback, so this one's part waits
        uint256 waiting = treasury.burnPending(address(t));
        assertGt(waiting, 0.1 ether);
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        _lower(t, 0, 1); // the smallest fee there can be
        for (uint256 i; i < 300 && treasury.burnPending(address(t)) >= 0.002 ether; ++i) {
            vm.warp(vm.getBlockTimestamp() + 5 minutes);
            treasury.sync(address(t));
        }
        assertLt(treasury.burnPending(address(t)), 0.002 ether, "nothing gets stuck");
        assertGe(assets(), treasury.totalOwed());
    }

    // ------------------------------------------------------------ what it refuses

    function test_neverUp() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        uint8[2][5] memory bad = [[6, 5], [5, 6], [4, 6], [6, 4], [255, 255]];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(GiggleHook.FeeOnlyGoesDown.selector);
            _lower(t, bad[i][0], bad[i][1]);
        }
        vm.expectRevert(GiggleHook.FeeOnlyGoesDown.selector);
        _lower(t, 5, 5); // no change
        _lower(t, 2, 2);
        vm.expectRevert(GiggleHook.FeeOnlyGoesDown.selector);
        _lower(t, 3, 2); // not even back to where it was
    }

    function test_neverToNothing() public {
        GiggleToken t = launch(1, 10_000, 0, 0);
        vm.expectRevert(GiggleHook.FeeNeeded.selector);
        _lower(t, 0, 0);
    }

    function testFuzz_onlyEverDown(uint8[2][6] calldata tries) public {
        GiggleToken t = launch(10, 10_000, 0, 0);
        for (uint256 i; i < tries.length; ++i) {
            (uint256 b, uint256 s) = _fees(t);
            vm.prank(creator);
            (bool ok,) = address(hook).call(abi.encodeCall(hook.lowerFee, (address(t), tries[i][0] % 14, tries[i][1] % 14)));
            (uint256 b2, uint256 s2) = _fees(t);
            assertTrue(b2 <= b && s2 <= s && b2 + s2 > 0);
            assertEq(ok, b2 + s2 < b + s, "it changes exactly when it succeeds");
        }
    }

    // ------------------------------------------------------------ who may

    function test_onlyTheCreator() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        address[5] memory others = [alice, owner, feeTo, address(factory), address(treasury)];
        for (uint256 i; i < others.length; ++i) {
            vm.prank(others[i]);
            vm.expectRevert(GiggleHook.OnlyCreator.selector);
            hook.lowerFee(address(t), 1, 1);
        }
        vm.prank(creator);
        vm.expectRevert(GiggleHook.OnlyCreator.selector);
        hook.lowerFee(address(0xbeef), 0, 0); // not a GigglePad coin
    }

    function test_creatorWithoutAShareCanToo() public {
        GiggleToken t = launch(5, 0, 5_000, 5_000);
        _lower(t, 1, 1);
        (uint256 b,) = _fees(t);
        assertEq(b, 100);
    }

    function test_theRightMovesWithTheEarnings() public {
        GiggleToken t = launch(5, 10_000, 0, 0);
        vm.prank(creator);
        treasury.giveCreator(address(t), alice);
        vm.expectRevert(GiggleHook.OnlyCreator.selector);
        _lower(t, 1, 1);
        vm.prank(alice);
        hook.lowerFee(address(t), 1, 1);
    }

    function test_theGigglePadTokenToo() public {
        GiggleToken g = launch(5, 10_000, 0, 0);
        vm.prank(owner);
        treasury.setPlatformToken(address(g));
        vm.prank(owner);
        vm.expectRevert(GiggleHook.OnlyCreator.selector);
        hook.lowerFee(address(g), 1, 1);
        _lower(g, 3, 3);
        assertEq(_split(g, 1 ether)[4], 0.03 ether, "all of the lower fee follows the platform split");
    }

    function test_whoeverOpenedAGroupCan() public {
        uint256 id = open(groupParams(5, 10_000, 0, 0), 2 ether, 2 ether);
        vm.prank(alice);
        GiggleToken t = GiggleToken(together.joinAndLaunch{value: 2 ether}(id));
        vm.prank(alice);
        vm.expectRevert(GiggleHook.OnlyCreator.selector);
        hook.lowerFee(address(t), 1, 1);
        _lower(t, 2, 2);
        (uint256 b,) = _fees(t);
        assertEq(b, 200);
    }

    function test_onACurveAndAfterGraduation() public {
        GiggleFactory.LaunchParams memory p = params(5, 10_000, 0, 0);
        p.curve = true;
        GiggleToken t = launchWith(p);
        _lower(t, 4, 4);
        buy(t, alice, 40 ether);
        (,, int24 startTick, bool graduated, bool curve) = hook.pools(address(t));
        assertTrue(graduated && curve);
        _lower(t, 3, 3);
        (,, int24 startTick2, bool graduated2, bool curve2) = hook.pools(address(t));
        assertTrue(graduated2 && curve2 && startTick == startTick2, "nothing else changes");
    }

    // ------------------------------------------------------------ timing it around a buyback

    function _ready(uint8 buyFee, uint8 sellFee, address earner) private returns (GiggleToken t) {
        GiggleFactory.LaunchParams memory p = params(buyFee, 0, 0, 10_000);
        (p.sellFeePercent, p.earner) = (sellFee, earner);
        t = launchWith(p);
        sell(t, alice, buy(t, alice, 10 ether) / 2);
        vm.warp(vm.getBlockTimestamp() + 5 minutes);
        assertGt(treasury.burnPending(address(t)), 0.05 ether, "a buyback is due");
    }

    /// @dev This made 0.005 BNB for the creator before the check was added.
    function test_noCutInTheSameMomentAsABuyback() public {
        SlyCreator sly = new SlyCreator();
        GiggleToken t = _ready(0, 10, address(sly));
        vm.expectRevert(GiggleHook.BuybackJustRan.selector);
        sly.go{value: 0.5 ether}(router, hook, address(t), 0, 1);
    }

    function test_aBuybackHoldsItUpForOnlyAMinute() public {
        GiggleToken t = _ready(5, 5, creator);
        treasury.sync(address(t));
        vm.warp(vm.getBlockTimestamp() + 59);
        vm.expectRevert(GiggleHook.BuybackJustRan.selector);
        _lower(t, 2, 2);
        vm.warp(vm.getBlockTimestamp() + 1);
        _lower(t, 2, 2);
    }

    /// @dev Cutting first makes the next buyback smaller too, so that order never pays.
    function test_cuttingBeforeABuybackDoesNotPay() public {
        for (uint256 size = 0.5 ether; size <= 64 ether; size *= 2) {
            uint256 snap = vm.snapshotState();
            GiggleToken t = _ready(0, 10, creator);
            uint256 had = creator.balance;
            rawSwap(t, creator, true, -int256(size), size); // sets nothing off
            _lower(t, 0, 1);
            treasury.sync(address(t));
            sell(t, creator, t.balanceOf(creator));
            assertLt(creator.balance, had);
            vm.revertToState(snap);
        }
    }

    /// @dev What is left for a creator who holds for a minute with their own money, if nobody else sells meanwhile:
    /// about 1% of it at best, once, for giving up most of their fee for good.
    function test_holdingForAMinuteBringsLittle() public {
        for (uint256 size = 0.25 ether; size <= 64 ether; size *= 2) {
            uint256 snap = vm.snapshotState();
            GiggleToken t = _ready(0, 10, creator);
            uint256 had = creator.balance;
            uint256 got = buy(t, creator, size);
            vm.warp(vm.getBlockTimestamp() + 1 minutes);
            _lower(t, 0, 1);
            sell(t, creator, got);
            assertLt(creator.balance, had + (size * 11) / 1000);
            vm.revertToState(snap);
        }
    }
}
