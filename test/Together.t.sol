// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base, MockAsset, TestFactory} from "./Base.t.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTogether} from "../src/GiggleTogether.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {GiggleVault} from "../src/GiggleVault.sol";

/// @dev A member that tries to get more than its share while it is being paid.
contract GreedyMember {
    GiggleTogether immutable together;
    uint256 id;
    bool public refuse;
    uint256 public triedTimes;
    bool public gotIn;

    constructor(GiggleTogether g) payable {
        together = g;
    }

    function join(uint256 id_, uint256 value) external {
        id = id_;
        together.join{value: value}(id_);
    }

    function leave() external {
        together.leave(id, address(this));
    }

    function take() external {
        together.take(id, address(this));
    }

    function setRefuse(bool r) external {
        refuse = r;
    }

    receive() external payable {
        require(!refuse, "refused");
        ++triedTimes;
        if (triedTimes > 3) return;
        bytes[4] memory calls = [
            abi.encodeCall(together.leave, (id, address(this))),
            abi.encodeCall(together.take, (id, address(this))),
            abi.encodeCall(together.launch, (id)),
            abi.encodeCall(together.close, (id))
        ];
        for (uint256 i; i < 4; ++i) {
            (bool ok,) = address(together).call(calls[i]);
            if (ok) gotIn = true;
        }
    }
}

abstract contract TogetherBase is Base {
    GiggleTogether together;
    uint256 nonce;
    uint256 constant FEE = 0.001 ether;
    uint64 constant RELEASE = 7 days;

    function setUp() public virtual override {
        super.setUp();
        together = new GiggleTogether(factory);
    }

    function _now() internal view returns (uint64) {
        return uint64(vm.getBlockTimestamp());
    }

    /// @dev Moves time and keeps the price feed fresh.
    function _wait(uint256 time) internal {
        vm.warp(vm.getBlockTimestamp() + time);
        feed.set(462e8, vm.getBlockTimestamp());
    }

    function groupParams(uint8 fee, uint16 c, uint16 h, uint16 b)
        internal
        returns (GiggleFactory.LaunchParams memory p)
    {
        p = params(fee, c, h, b);
        p.salt = bytes32(bytes20(together.vaultOf(creator, ++nonce))) | bytes32(uint256(nonce));
    }

    function open(GiggleFactory.LaunchParams memory p, uint128 target, uint128 each) internal returns (uint256) {
        uint64 deadline = _now() + 1 days;
        vm.prank(creator);
        return together.create{value: FEE}(p, target, each, deadline, RELEASE, nonce);
    }

    function open(uint128 target, uint128 each) internal returns (uint256) {
        return open(groupParams(2, 10_000, 0, 0), target, each);
    }

    function join(uint256 id, address who, uint256 value) internal {
        vm.prank(who);
        together.join{value: value}(id);
    }

    function coinOf(uint256 id) internal view returns (GiggleToken) {
        return GiggleToken(together.getGroup(id).coin);
    }

    function vaultBnb(uint256 id) internal view returns (uint256) {
        return address(together.getGroup(id).vault).balance;
    }
}

contract TogetherTest is TogetherBase {
    // ------------------------------------------------------------ success

    function test_everyoneGetsTheSamePrice() public {
        uint256 id = open(5 ether, 3 ether);
        join(id, alice, 3 ether);
        join(id, bob, 0.5 ether);
        uint256 academyBefore = address(academy).balance;
        vm.prank(bob);
        address coin = together.joinAndLaunch{value: 1.5 ether}(id);

        GiggleToken t = GiggleToken(coin);
        assertEq(address(coinOf(id)), coin);
        assertTrue(factory.isGiggleToken(coin));
        assertGe(address(academy).balance - academyBefore, FEE, "the launch fee went to the Academy");
        GiggleTogether.Group memory g = together.getGroup(id);
        assertTrue(g.launched);
        assertEq(t.balanceOf(address(g.vault)), g.coins);
        assertEq(address(g.vault).balance, 0, "all of the BNB was used");

        _wait(RELEASE);
        vm.prank(alice);
        together.take(id, alice);
        vm.prank(bob);
        together.take(id, bob);
        assertEq(t.balanceOf(alice), g.coins * 6 / 10);
        assertEq(t.balanceOf(bob), g.coins * 4 / 10);
        assertLe(t.balanceOf(address(g.vault)), 2, "only rounding is left");
        assertEq(treasury.configOf(coin).creator, creator, "the creator earns the fees, not the vault");
    }

    function test_sameCoinsAsOneBigFirstBuy() public {
        GiggleFactory.LaunchParams memory p = params(2, 10_000, 0, 0);
        vm.prank(creator);
        GiggleToken alone = GiggleToken(factory.launch{value: 5 ether + FEE}(p));
        uint256 id = open(5 ether, 5 ether);
        vm.prank(alice);
        together.joinAndLaunch{value: 5 ether}(id);
        assertEq(together.getGroup(id).coins, alone.balanceOf(creator));
    }

    function test_worksOnABondingCurveAndWithAnEarner() public {
        GiggleFactory.LaunchParams memory p = groupParams(2, 10_000, 0, 0);
        (p.curve, p.earner) = (true, bob);
        uint256 id = open(p, 1 ether, 1 ether);
        vm.prank(alice);
        address coin = together.joinAndLaunch{value: 1 ether}(id);
        assertEq(treasury.configOf(coin).creator, bob);
        _wait(1 days);
        vm.prank(alice);
        (uint256 got,) = together.take(id, alice);
        assertGt(got, 0);
    }

    function test_theLargestGroupLaunches() public {
        uint256 id = open(5 ether, 5 ether);
        vm.prank(alice);
        together.joinAndLaunch{value: 5 ether}(id);
        assertLt(together.getGroup(id).coins, 320_000_000e18);
    }

    function test_anyoneCanLaunchAFullGroupEvenShortlyAfterTheDeadline() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 1 ether);
        _wait(1 days + 3 days);
        vm.prank(makeAddr("stranger"));
        together.launch(id);
        assertTrue(together.getGroup(id).launched);
    }

    function test_extraBnbComesStraightBack() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 0.7 ether);
        uint256 before = bob.balance;
        join(id, bob, 5 ether);
        assertEq(before - bob.balance, 0.3 ether);
        assertEq(vaultBnb(id), 1 ether + FEE);
        vm.expectRevert(GiggleTogether.GroupFull.selector);
        join(id, bob, 1 ether);
    }

    // ------------------------------------------------------------ refunds

    function test_leaveAtAnyTimeBeforeTheLaunch() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 0.4 ether);
        join(id, alice, 0.1 ether);
        join(id, bob, 0.5 ether); // full: for an hour it can only launch
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.FullForNow.selector);
        together.leave(id, alice);
        _wait(1 hours);
        uint256 before = alice.balance;
        vm.prank(alice);
        assertEq(together.leave(id, alice), 0.5 ether);
        assertEq(alice.balance - before, 0.5 ether);
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.NothingPaidIn.selector);
        together.leave(id, alice);
        vm.expectRevert(GiggleTogether.NotFull.selector);
        together.launch(id);
        join(id, alice, 0.5 ether); // and back in
        together.launch(id);
        vm.prank(bob);
        vm.expectRevert(GiggleTogether.AlreadyLaunched.selector);
        together.leave(id, bob);
    }

    function test_aFailedGroupGivesEverythingBack() public {
        (uint256 a, uint256 b, uint256 c) = (alice.balance, bob.balance, creator.balance);
        uint256 id = open(5 ether, 2.5 ether);
        join(id, alice, 2.5 ether);
        join(id, bob, 2.499 ether);
        _wait(1 days);
        vm.expectRevert(GiggleTogether.NotOpen.selector);
        join(id, bob, 0.001 ether);
        vm.expectRevert(GiggleTogether.NotFull.selector);
        together.launch(id);
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.NotLaunched.selector);
        together.take(id, alice);
        _wait(3_650 days); // there is no time limit on refunds
        vm.prank(alice);
        together.leave(id, alice);
        vm.prank(bob);
        together.leave(id, bob);
        vm.prank(creator);
        together.close(id);
        assertEq(alice.balance, a);
        assertEq(bob.balance, b);
        assertEq(creator.balance, c);
        assertEq(vaultBnb(id), 0);
    }

    function test_aFullGroupNobodyLaunchedInTimeCanOnlyRefund() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 1 ether);
        _wait(1 days + 3 days + 1);
        vm.expectRevert(GiggleTogether.TooLate.selector);
        together.launch(id);
        vm.prank(alice);
        assertEq(together.leave(id, alice), 1 ether);
    }

    function test_refundsWhenTheLaunchItselfCannotHappen() public {
        uint256 id = open(1 ether, 1 ether);
        // The price feed stops: the last BNB cannot launch, but it can still be put in and taken out.
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.prank(alice);
        vm.expectRevert(GiggleFactory.BadPrice.selector);
        together.joinAndLaunch{value: 1 ether}(id);
        assertEq(vaultBnb(id), FEE);
        join(id, alice, 1 ether);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.prank(alice);
        assertEq(together.leave(id, alice), 1 ether);
    }

    // ------------------------------------------------------- creator, owner

    function test_theCreatorCanOnlyGetTheLaunchFeeBack() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.OnlyCreator.selector);
        together.close(id);
        uint256 before = creator.balance;
        vm.startPrank(creator);
        together.close(id);
        together.close(id); // twice changes nothing
        assertEq(creator.balance - before, FEE);
        vm.expectRevert(GiggleTogether.NothingPaidIn.selector);
        together.leave(id, creator);
        vm.stopPrank();
        vm.expectRevert(GiggleTogether.NotOpen.selector);
        together.launch(id);
        vm.expectRevert(GiggleTogether.NotOpen.selector);
        join(id, bob, 0.5 ether);
        vm.prank(alice);
        assertEq(together.leave(id, alice), 1 ether);
    }

    function test_ownerRaisingTheLaunchFeeCannotTouchMembersBnb() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 1 ether);
        vm.prank(owner);
        factory.setLaunchFee(0.05 ether);
        vm.expectRevert(GiggleTogether.LaunchFeeRose.selector);
        together.launch(id);
        _wait(1 hours);
        vm.prank(alice);
        assertEq(together.leave(id, alice), 1 ether);
    }

    function test_aLowerLaunchFeeGivesTheRestBackToTheCreator() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 1 ether);
        vm.prank(owner);
        factory.setLaunchFee(0.0002 ether);
        together.launch(id);
        assertEq(vaultBnb(id), 0.0008 ether);
        uint256 before = creator.balance;
        vm.prank(creator);
        together.close(id);
        assertEq(creator.balance - before, 0.0008 ether);
        assertFalse(together.getGroup(id).closed);
        _wait(1 days);
        vm.prank(alice);
        together.take(id, alice);
        assertGt(coinOf(id).balanceOf(alice), 0);
    }

    function test_theVaultObeysOnlyItsHub() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 1 ether);
        GiggleVault vault = together.getGroup(id).vault;
        address[3] memory all = [creator, owner, alice];
        for (uint256 i; i < 3; ++i) {
            vm.prank(all[i]);
            vm.expectRevert(GiggleVault.OnlyHub.selector);
            vault.run(all[i], 1 ether, "");
        }
        vm.prank(alice);
        (bool ok,) = address(vault).call{value: 1}("");
        assertFalse(ok);
    }

    // ------------------------------------------------------------- opening

    function test_badGroups() public {
        GiggleFactory.LaunchParams memory p = groupParams(2, 10_000, 0, 0);
        uint64 d = _now() + 1 days;
        vm.startPrank(creator);
        vm.expectRevert(GiggleTogether.WrongLaunchFee.selector);
        together.create{value: FEE - 1}(p, 1 ether, 1 ether, d, RELEASE, nonce);
        vm.expectRevert(GiggleTogether.WrongLaunchFee.selector);
        together.create{value: FEE + 1}(p, 1 ether, 1 ether, d, RELEASE, nonce);
        uint128[2][5] memory bad = [
            [uint128(0.049 ether), 0.01 ether], [uint128(5 ether + 1), 1 ether], [uint128(1 ether), 1 ether + 1],
            [uint128(1 ether), 0.0009 ether], [uint128(1 ether), 0]
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(GiggleTogether.BadTarget.selector);
            together.create{value: FEE}(p, bad[i][0], bad[i][1], d, RELEASE, nonce);
        }
        uint64[3] memory times = [_now() + 1 hours - 1, _now() + 30 days + 1, 0];
        for (uint256 i; i < 3; ++i) {
            vm.expectRevert(GiggleTogether.BadDeadline.selector);
            together.create{value: FEE}(p, 1 ether, 1 ether, times[i], RELEASE, nonce);
        }
        vm.stopPrank();
    }

    function test_coinsTheFactoryWouldRefuseNeverCollectMoney() public {
        GiggleFactory.LaunchParams memory p = groupParams(11, 10_000, 0, 0);
        vm.expectRevert(GiggleFactory.InvalidFee.selector);
        this.openOutside(p);
        p = groupParams(2, 9_999, 0, 0);
        p.liquidityBps = 0;
        vm.expectRevert(GiggleFactory.InvalidSplit.selector);
        this.openOutside(p);
        p = groupParams(2, 10_000, 0, 0);
        p.name = "";
        vm.expectRevert(GiggleFactory.InvalidText.selector);
        this.openOutside(p);
        p = groupParams(2, 10_000, 0, 0);
        p.payoutAsset = address(1);
        vm.expectRevert(GiggleFactory.InvalidAsset.selector);
        this.openOutside(p);
        p = groupParams(2, 10_000, 0, 0);
        p.salt = bytes32(bytes20(creator));
        vm.expectRevert(GiggleFactory.SaltNotYours.selector);
        this.openOutside(p);
        p = groupParams(2, 10_000, 0, 0);
        p.earner = address(treasury);
        vm.expectRevert(GiggleTreasury.InvalidAddress.selector);
        this.openOutside(p);
        p.earner = address(together);
        vm.expectRevert(GiggleTogether.BadEarner.selector);
        this.openOutside(p);
        p.earner = together.vaultOf(creator, nonce);
        vm.expectRevert(GiggleTogether.BadEarner.selector);
        this.openOutside(p);
    }

    function openOutside(GiggleFactory.LaunchParams memory p) external {
        open(p, 1 ether, 1 ether);
    }

    function test_theRealFactoryRefusesAnAddressWithoutTheEnding() public {
        GiggleFactory real = new GiggleFactory(address(pm), address(treasury), donations, factory.priceFeed(), owner);
        vm.prank(owner);
        real.openLaunches();
        vm.expectRevert(GiggleFactory.WrongSuffix.selector);
        real.checkLaunch(creator, params(2, 10_000, 0, 0));
    }

    function test_nobodyCanTakeAGroupsAddress() public {
        GiggleFactory.LaunchParams memory p = groupParams(2, 10_000, 0, 0);
        // Another wallet with the same nonce gets another vault, so the copied salt is refused.
        vm.prank(alice);
        vm.expectRevert(GiggleFactory.SaltNotYours.selector);
        together.create{value: FEE}(p, 1 ether, 1 ether, _now() + 1 days, RELEASE, nonce);
        vm.prank(alice);
        vm.expectRevert(GiggleFactory.SaltNotYours.selector);
        factory.launch{value: FEE}(p);
        open(p, 1 ether, 1 ether);
        vm.prank(creator);
        vm.expectRevert(); // the same nonce twice
        together.create{value: FEE}(p, 1 ether, 1 ether, _now() + 1 days, RELEASE, nonce);
    }

    function test_aMinimumFirstBuyInTheParamsCannotBlockTheLaunch() public {
        GiggleFactory.LaunchParams memory p = groupParams(2, 10_000, 0, 0);
        p.minTokensOut = type(uint256).max;
        uint256 id = open(p, 1 ether, 1 ether);
        vm.prank(alice);
        together.joinAndLaunch{value: 1 ether}(id);
    }

    function test_limits() public {
        uint256 id = open(1 ether, 0.6 ether);
        vm.expectRevert(GiggleTogether.OverLimit.selector);
        join(id, alice, 0.61 ether);
        join(id, alice, 0.5 ether);
        vm.expectRevert(GiggleTogether.OverLimit.selector);
        join(id, alice, 0.11 ether);
        vm.expectRevert(GiggleTogether.TooSmall.selector);
        join(id, bob, 0.0009 ether);
        vm.expectRevert(GiggleTogether.TooSmall.selector);
        join(id, bob, 0);
        join(id, bob, 0.4995 ether);
        join(id, creator, 0.0005 ether); // smaller, but it is all that is missing
        together.launch(id);
        vm.expectRevert(GiggleTogether.AlreadyLaunched.selector);
        together.launch(id);
        vm.expectRevert(GiggleTogether.AlreadyLaunched.selector);
        join(id, alice, 1 ether);
    }

    function test_joinAndLaunchIsAllOrNothing() public {
        uint256 id = open(1 ether, 1 ether);
        uint256 before = alice.balance;
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.NotFull.selector);
        together.joinAndLaunch{value: 0.5 ether}(id);
        assertEq(alice.balance, before);
        assertEq(together.getGroup(id).raised, 0);
    }

    // ------------------------------------------------------------- rewards

    function test_rewardsWhileWaitingAreShared() public {
        uint256 id = open(groupParams(5, 0, 10_000, 0), 4 ether, 3 ether);
        join(id, alice, 3 ether);
        vm.prank(bob);
        together.joinAndLaunch{value: 1 ether}(id);
        GiggleToken t = coinOf(id);
        address vault = address(together.getGroup(id).vault);
        uint256 all = together.getGroup(id).coins;
        address carol = makeAddr("carol");
        vm.deal(carol, 1_000 ether);
        buy(t, carol, 2 ether);
        uint256 first = t.claimable(vault);
        assertGt(first, 0);

        // Halfway: half of the coins, and the rewards of all of them.
        _wait(RELEASE / 2);
        (uint256 coinsSeen, uint256 seen, uint256 later) = together.waitingFor(id, alice);
        uint256 before = alice.balance;
        vm.prank(alice);
        (uint256 coins, uint256 rewards) = together.take(id, alice);
        assertEq(coins, coinsSeen);
        assertEq(rewards, seen);
        assertEq(coins, all * 3 / 8);
        assertEq(later, all * 3 / 4 - coins);
        assertEq(alice.balance - before, rewards);
        assertApproxEqAbs(rewards, first * 3 / 4, 2);

        // From now on Alice earns here for three eighths and Bob for two eighths.
        buy(t, carol, 2 ether);
        uint256 second = t.claimable(vault);
        _wait(RELEASE);
        vm.prank(bob);
        (coins, rewards) = together.take(id, bob);
        assertEq(coins, all / 4);
        assertApproxEqAbs(rewards, first / 4 + second * 2 / 5, 4);
        vm.prank(alice);
        (coins, rewards) = together.take(id, alice);
        assertApproxEqAbs(coins, all * 3 / 8, 2);
        assertApproxEqAbs(rewards, second * 3 / 5, 4);
        assertLe(vaultBnb(id), 8, "only rounding is left");
        assertLe(t.balanceOf(vault), 4);
        vm.prank(bob);
        vm.expectRevert(GiggleTogether.NothingFree.selector);
        together.take(id, bob);
    }

    function test_rewardsCanBeTakenBeforeAnyCoinIsFree() public {
        uint256 id = open(groupParams(5, 0, 10_000, 0), 1 ether, 1 ether);
        vm.prank(alice);
        together.joinAndLaunch{value: 1 ether}(id);
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.NothingFree.selector);
        together.take(id, alice);
        buy(coinOf(id), bob, 1 ether);
        vm.prank(alice);
        (uint256 coins, uint256 rewards) = together.take(id, alice);
        assertEq(coins, 0);
        assertGt(rewards, 0);
    }

    function testFuzz_sharesNeverAddUpToMore(uint256[5] memory paid, uint256[5] memory trades, uint8 fee) public {
        uint128 target = 5 ether;
        uint256 id = open(groupParams(uint8(bound(fee, 1, 10)), 1_000, 8_000, 1_000), target, target);
        address[] memory members = new address[](6);
        uint256 raised;
        for (uint256 i; i < 6; ++i) {
            members[i] = address(uint160(0xBEEF0000 + i));
            vm.deal(members[i], 10 ether);
            uint256 value = i == 5 ? target - raised : bound(paid[i], 0.001 ether, 0.9 ether);
            join(id, members[i], value);
            raised += value;
        }
        together.launch(id);
        GiggleToken t = coinOf(id);
        uint256 total = together.getGroup(id).coins;
        uint256 given;
        for (uint256 i; i < 18; ++i) {
            if (i < 5) buy(t, bob, bound(trades[i], 1e12, 10 ether));
            _wait(i < 12 ? trades[i % 5] % 14 hours : RELEASE);
            (uint256 coins, uint256 rewards,) = together.waitingFor(id, members[i % 6]);
            if (coins + rewards == 0) continue;
            vm.prank(members[i % 6]);
            (coins,) = together.take(id, members[i % 6]);
            given += coins;
        }
        assertLe(given, total);
        assertLe(total - given, 6);
        assertLe(vaultBnb(id), 100);
    }

    // ------------------------------------------------------------- attacks

    function test_reentrancy() public {
        uint256 id = open(groupParams(5, 0, 10_000, 0), 2 ether, 2 ether);
        GreedyMember greedy = new GreedyMember{value: 10 ether}(together);
        greedy.join(id, 1 ether);
        join(id, alice, 0.5 ether);
        greedy.leave();
        assertEq(greedy.triedTimes(), 1);
        assertEq(address(greedy).balance, 10 ether);
        assertEq(vaultBnb(id), 0.5 ether + FEE);
        // The extra coming back is another chance to call in.
        greedy.join(id, 9 ether);
        assertEq(address(greedy).balance, 8.5 ether);
        together.launch(id);
        buy(coinOf(id), bob, 1 ether);
        _wait(1 days);
        greedy.take();
        assertEq(greedy.triedTimes(), 3);
        assertFalse(greedy.gotIn());
        vm.prank(alice);
        together.take(id, alice);
        assertLe(vaultBnb(id), 4);
    }

    function test_aMemberWhoRefusesBnbHurtsOnlyThemself() public {
        uint256 id = open(1 ether, 1 ether);
        GreedyMember stubborn = new GreedyMember{value: 1 ether}(together);
        stubborn.join(id, 0.5 ether);
        join(id, alice, 0.5 ether);
        stubborn.setRefuse(true);
        _wait(1 hours);
        vm.expectRevert(bytes("refused"));
        stubborn.leave();
        vm.prank(alice);
        together.leave(id, alice);
        join(id, alice, 0.5 ether);
        together.launch(id);
        _wait(1 days);
        vm.prank(alice);
        together.take(id, alice);
    }

    function test_groupsNeverShareMoney() public {
        uint256 a = open(1 ether, 1 ether);
        uint256 b = open(2 ether, 2 ether);
        join(a, alice, 1 ether);
        join(b, bob, 1.5 ether);
        together.launch(a);
        assertEq(vaultBnb(b), 1.5 ether + FEE);
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.NothingPaidIn.selector);
        together.leave(b, alice);
        vm.prank(bob);
        assertEq(together.leave(b, bob), 1.5 ether);
    }

    /// @dev Found by an independent review: with the coins handed out at once, one contract could borrow BNB, join
    /// under many names, launch, take and sell, all in one transaction, and be paid by the other members.
    function test_borrowedMoneyCannotBuyLaunchAndSellAtOnce() public {
        uint256 id = open(groupParams(2, 10_000, 0, 0), 5 ether, 0.5 ether);
        for (uint256 i; i < 5; ++i) {
            address m = address(uint160(0xCAFE0000 + i));
            vm.deal(m, 0.5 ether);
            join(id, m, 0.5 ether);
        }
        FlashAttacker thief = new FlashAttacker(together);
        vm.deal(address(this), 2.5 ether);
        vm.expectRevert(GiggleTogether.NothingFree.selector);
        thief.attack{value: 2.5 ether}(id, 5);
    }

    /// @dev Members who sell at the same slow pace as everyone else get nearly the same, whoever goes first.
    function test_sellingFirstAtTheSamePaceIsWorthLittle() public {
        uint256 id = open(groupParams(1, 10_000, 0, 0), 5 ether, 2.5 ether);
        join(id, alice, 2.5 ether);
        vm.prank(bob);
        together.joinAndLaunch{value: 2.5 ether}(id);
        GiggleToken t = coinOf(id);
        uint256 a;
        uint256 b;
        for (uint256 i; i < 14; ++i) {
            _wait(12 hours);
            vm.prank(alice);
            together.take(id, alice);
            a += sell(t, alice, t.balanceOf(alice)); // always just before Bob
            vm.prank(bob);
            together.take(id, bob);
            b += sell(t, bob, t.balanceOf(bob));
        }
        assertLt(a * 100, b * 110, "going first is worth less than 10%");
    }

    /// @dev Found by the same review: a false BNB price would open the pool almost for free.
    function test_priceFeedMovesBeyondTheLimitStopTheLaunch() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 1 ether);
        int256[3] memory wrong = [int256(24_000e8), 462e8 * 2, 462e8 / 2];
        for (uint256 i; i < 3; ++i) {
            feed.set(wrong[i], vm.getBlockTimestamp());
            vm.expectRevert(GiggleTogether.PriceMoved.selector);
            together.launch(id);
        }
        // A real move of a third in either direction is fine.
        feed.set(462e8 * 4 / 3, vm.getBlockTimestamp());
        together.launch(id);
    }

    /// @dev Found by the second review: the false price can already be there when the group opens.
    function test_aFalsePriceFromTheStartGetsNowhere() public {
        feed.set(24_000e8, vm.getBlockTimestamp());
        uint256 id = open(5 ether, 2.5 ether);
        feed.set(462e8, vm.getBlockTimestamp());
        join(id, alice, 2.5 ether);
        join(id, bob, 2.5 ether);
        feed.set(24_000e8, vm.getBlockTimestamp());
        vm.expectRevert(GiggleTogether.TooManyCoins.selector);
        together.launch(id);
        _wait(1 hours);
        vm.prank(alice);
        assertEq(together.leave(id, alice), 2.5 ether);
    }

    /// @dev Found by the second review: refilling the group must not start the hour again.
    function test_nobodyCanBeKeptInByRefilling() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 0.999 ether);
        join(id, bob, 0.001 ether);
        _wait(1 hours);
        vm.prank(bob);
        together.leave(id, bob);
        join(id, bob, 0.001 ether); // full again
        vm.prank(alice);
        assertEq(together.leave(id, alice), 0.999 ether);
    }

    function test_leavingAtTheLastSecondCannotStopAFullGroup() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 0.5 ether);
        join(id, bob, 0.5 ether);
        _wait(1 hours - 1);
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.FullForNow.selector);
        together.leave(id, alice);
        together.launch(id);
    }

    function test_closingLetsEveryoneLeaveAtOnce() public {
        uint256 id = open(1 ether, 1 ether);
        join(id, alice, 0.5 ether);
        join(id, bob, 0.5 ether);
        vm.prank(creator);
        together.close(id); // a closed group can't launch, so nobody has to wait
        vm.prank(alice);
        assertEq(together.leave(id, alice), 0.5 ether);
    }

    function test_membersWithoutAWayToReceiveBnbCanNameAnotherWallet() public {
        uint256 id = open(groupParams(5, 0, 10_000, 0), 1 ether, 1 ether);
        address friend = makeAddr("friend");
        GreedyMember stubborn = new GreedyMember{value: 1 ether}(together);
        stubborn.join(id, 0.5 ether);
        stubborn.setRefuse(true);
        vm.prank(address(stubborn));
        assertEq(together.leave(id, friend), 0.5 ether);
        assertEq(friend.balance, 0.5 ether);
        stubborn.join(id, 0.5 ether);
        join(id, alice, 0.5 ether);
        together.launch(id);
        buy(coinOf(id), bob, 1 ether);
        _wait(1 days);
        vm.prank(address(stubborn));
        together.take(id, friend);
        assertGt(coinOf(id).balanceOf(friend), 0);
        vm.prank(alice);
        vm.expectRevert(GiggleTogether.BadRecipient.selector);
        together.take(id, address(0));
    }

    function test_nobodyIsCalledBeforeTheFirstBuy() public {
        uint256 id = open(5 ether, 5 ether);
        address coin = address(coinOf(id));
        BuyingAcademy code = new BuyingAcademy();
        vm.etch(address(academy), address(code).code);
        vm.deal(address(academy), 20 ether);
        BuyingAcademy(payable(address(academy))).arm(router, coin);
        uint256 alone = 5 ether;
        vm.prank(alice);
        together.joinAndLaunch{value: alone}(id);
        assertGt(together.getGroup(id).coins, GiggleToken(coin).balanceOf(address(0xACAD)), "the group bought first");
    }

    function test_badRelease() public {
        GiggleFactory.LaunchParams memory p = groupParams(2, 10_000, 0, 0);
        uint64[3] memory bad = [uint64(0), 1 days - 1, 365 days + 1];
        for (uint256 i; i < 3; ++i) {
            uint64 d = _now() + 1 days;
            vm.prank(creator);
            vm.expectRevert(GiggleTogether.BadRelease.selector);
            together.create{value: FEE}(p, 1 ether, 1 ether, d, bad[i], nonce);
        }
    }
}

contract FlashMember {
    function join(GiggleTogether g, uint256 id, bool last) external payable {
        if (last) g.joinAndLaunch{value: msg.value}(id);
        else g.join{value: msg.value}(id);
    }

    function take(GiggleTogether g, uint256 id) external {
        g.take(id, address(this));
    }
}

contract FlashAttacker {
    GiggleTogether immutable together;

    constructor(GiggleTogether g) {
        together = g;
    }

    function attack(uint256 id, uint256 names) external payable {
        FlashMember[] memory m = new FlashMember[](names);
        for (uint256 i; i < names; ++i) {
            m[i] = new FlashMember();
            m[i].join{value: msg.value / names}(together, id, i == names - 1);
        }
        for (uint256 i; i < names; ++i) m[i].take(together, id);
    }
}

/// @dev Stands in for an Academy wallet with code that trades when it is paid.
contract BuyingAcademy {
    GiggleRouter router;
    address coin;

    function arm(GiggleRouter r, address c) external {
        (router, coin) = (r, c);
    }

    receive() external payable {
        if (coin == address(0) || coin.code.length == 0) return;
        address c = coin;
        coin = address(0);
        router.buy{value: 5 ether}(c, address(0xACAD), 0, block.timestamp);
    }
}

/// @dev Random groups, members, trades, owner changes and time. Money is always where it should be.
contract TogetherInvariants is TogetherBase {
    address[4] who;
    uint256 constant GROUPS = 3;
    uint256 public launches;

    function setUp() public override {
        super.setUp();
        who = [alice, bob, makeAddr("carol"), makeAddr("dave")];
        vm.deal(who[2], 10_000 ether);
        vm.deal(who[3], 10_000 ether);
        open(groupParams(5, 2_000, 6_000, 1_000), 1 ether, 0.6 ether);
        open(groupParams(10, 0, 10_000, 0), 3 ether, 3 ether);
        GiggleFactory.LaunchParams memory p = groupParams(1, 5_000, 5_000, 0);
        (p.curve, p.minHolding) = (true, 10_000_000e18);
        open(p, 0.05 ether, 0.03 ether);
        targetContract(address(this));
        bytes4[] memory s = new bytes4[](8);
        s[0] = this.actJoin.selector;
        s[1] = this.actLeave.selector;
        s[2] = this.actLaunch.selector;
        s[3] = this.actTake.selector;
        s[4] = this.actTrade.selector;
        s[5] = this.actWait.selector;
        s[6] = this.actOwner.selector;
        s[7] = this.actClose.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: s}));
    }

    /// @dev Joins whenever joining is allowed, often with as much as possible, so that groups really fill up.
    function actJoin(uint256 id, uint256 a, uint256 value, bool most) external {
        id %= GROUPS;
        GiggleTogether.Group memory g = together.getGroup(id);
        if (g.launched || g.closed || block.timestamp >= g.deadline) return;
        uint256 room = g.target - g.raised;
        uint256 left = g.maxEach - together.memberOf(id, who[a % 4]).paid;
        uint256 cap = room < left ? room : left;
        if (cap == 0 || (cap < 0.001 ether && cap < room)) return;
        value = most ? cap : bound(value, cap < 0.001 ether ? cap : 0.001 ether, cap);
        // Sending more than there is room for is fine when it only trims the extra.
        if (value == room) value += a % 1 ether;
        vm.prank(who[a % 4]);
        together.join{value: value}(id);
        assertLe(together.getGroup(id).raised, g.target);
    }

    function test_actionsReallyRun() public {
        this.actJoin(1, 0, 0, true);
        this.actLaunch(1);
        assertEq(launches, 1);
    }

    /// @dev Must always work before a launch: if a refund ever fails, this test fails.
    function actLeave(uint256 id, uint256 a) external {
        id %= GROUPS;
        address w = who[a % 4];
        uint256 paid = together.memberOf(id, w).paid;
        GiggleTogether.Group memory g = together.getGroup(id);
        if (paid == 0 || g.launched) return;
        if (!g.closed && g.raised == g.target && block.timestamp < g.fullAt + 1 hours) return;
        uint256 before = w.balance;
        vm.prank(w);
        together.leave(id, w);
        assertEq(w.balance - before, paid);
    }

    /// @dev Must always work for a full group: if a launch ever gets stuck, this test fails.
    function actLaunch(uint256 id) external {
        id %= GROUPS;
        GiggleTogether.Group memory g = together.getGroup(id);
        if (g.launched || g.closed || g.raised != g.target || factory.launchFee() > g.launchFee) return;
        if (block.timestamp > g.deadline + 3 days) return;
        together.launch(id);
        ++launches;
    }

    function actTake(uint256 id, uint256 a) external {
        id %= GROUPS;
        address w = who[a % 4];
        (uint256 coins, uint256 rewards,) = together.waitingFor(id, w);
        if (coins + rewards == 0) return;
        uint256 before = w.balance;
        uint256 held = coinOf(id).balanceOf(w);
        vm.prank(w);
        together.take(id, w);
        assertEq(coinOf(id).balanceOf(w) - held, coins);
        assertEq(w.balance - before, rewards);
    }

    function actTrade(uint256 id, uint256 a, uint256 value, bool isBuy) external {
        id %= GROUPS;
        if (!together.getGroup(id).launched) return;
        address w = who[a % 4];
        GiggleToken t = coinOf(id);
        if (isBuy) buy(t, w, bound(value, 1e12, 5 ether));
        else if (t.balanceOf(w) > 0) sell(t, w, bound(value, 1, t.balanceOf(w)));
    }

    function actWait(uint256 time) external {
        _wait(time % 6 hours);
    }

    function actOwner(uint256 fee) external {
        vm.prank(owner);
        factory.setLaunchFee(fee % 0.0012 ether);
    }

    function actClose(uint256 id, uint256 rarely) external {
        // Seldom, or every group would be closed before anything happens.
        if (rarely % 97 != 13) return;
        vm.prank(creator);
        together.close(id % GROUPS);
    }

    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_moneyIsWhereItShouldBe() public view {
        assertEq(address(together).balance, 0);
        for (uint256 id; id < GROUPS; ++id) {
            GiggleTogether.Group memory g = together.getGroup(id);
            uint256 paid;
            uint256 coinsDue;
            uint256 rewardsDue;
            for (uint256 i; i < 4; ++i) {
                uint256 p = together.memberOf(id, who[i]).paid;
                assertLe(p, g.maxEach);
                paid += p;
                (uint256 c, uint256 r, uint256 later) = together.waitingFor(id, who[i]);
                coinsDue += c + later;
                rewardsDue += r;
            }
            uint256 held = address(g.vault).balance;
            if (!g.launched) {
                assertEq(paid, g.raised);
                assertEq(held, uint256(g.raised) + g.launchFee, "every BNB put in is still there");
            } else {
                GiggleToken t = GiggleToken(g.coin);
                assertEq(g.raised, g.target);
                assertEq(t.balanceOf(address(g.vault)), g.coinsLeft);
                assertLe(coinsDue, g.coinsLeft);
                assertLe(g.coinsLeft - coinsDue, 4, "coins stuck");
                uint256 there = held + t.claimable(address(g.vault));
                assertGe(there, rewardsDue + g.launchFee, "rewards short");
            }
        }
    }
}
