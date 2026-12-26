// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Base, MockAsset} from "./Base.t.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleLocker} from "../src/GiggleLocker.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {GiggleVault} from "../src/GiggleVault.sol";

/// @dev A lock's recipient that calls back in while it is being paid.
contract GreedyRecipient {
    GiggleLocker immutable locker;
    uint256[] ids;
    bool public tried;
    bool public gotIn;

    constructor(GiggleLocker l) {
        locker = l;
    }

    function claim(uint256 id) external {
        ids = [id];
        locker.claimRewards(ids, address(0), 0);
    }

    receive() external payable {
        if (tried) return;
        tried = true;
        try locker.claimRewards(ids, address(0), 0) {
            gotIn = true;
        } catch {}
        try locker.withdraw(ids[0]) {
            gotIn = true;
        } catch {}
    }
}

abstract contract LockerBase is Base {
    GiggleLocker locker;

    function setUp() public virtual override {
        super.setUp();
        locker = new GiggleLocker(factory);
    }

    function _now() internal view returns (uint64) {
        return uint64(vm.getBlockTimestamp());
    }

    function lockFor(GiggleToken t, address from, address to, uint256 amount, uint64 start, uint64 end)
        internal
        returns (uint256 id)
    {
        vm.startPrank(from);
        t.approve(address(locker), amount);
        id = locker.lock(address(t), to, amount, start, end);
        vm.stopPrank();
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory list) {
        list = new uint256[](1);
        list[0] = a;
    }

    function _ids(uint256 a, uint256 b) internal pure returns (uint256[] memory list) {
        list = new uint256[](2);
        (list[0], list[1]) = (a, b);
    }
}

contract LockerTest is LockerBase {
    GiggleToken t;

    function setUp() public override {
        super.setUp();
        t = launch(5, 5_000, 5_000, 0);
        buy(t, alice, 2 ether);
    }

    // -------------------------------------------------------------- time

    function test_untilADate() public {
        uint256 amount = t.balanceOf(alice);
        uint64 end = _now() + 30 days;
        uint256 id = lockFor(t, alice, bob, amount, end, end);
        assertEq(t.balanceOf(address(locker.getLock(id).vault)), amount);
        assertEq(t.balanceOf(address(locker)), 0);

        vm.warp(end - 1);
        vm.prank(bob);
        vm.expectRevert(GiggleLocker.NothingUnlocked.selector);
        locker.withdraw(id);

        vm.warp(end);
        vm.prank(bob);
        locker.withdraw(id);
        assertEq(t.balanceOf(bob), amount);
        vm.prank(bob);
        vm.expectRevert(GiggleLocker.NothingUnlocked.selector);
        locker.withdraw(id);
    }

    function test_bitByBit() public {
        uint64 start = _now() + 10 days;
        uint256 id = lockFor(t, alice, alice, 1_000e18, start, start + 100 days);
        vm.warp(start);
        assertEq(locker.freed(id), 0);
        vm.warp(start + 25 days);
        assertEq(locker.freed(id), 250e18);
        vm.prank(alice);
        assertEq(locker.withdraw(id), 250e18);
        vm.warp(start + 60 days);
        vm.prank(alice);
        assertEq(locker.withdraw(id), 350e18);
        vm.warp(start + 1_000 days);
        vm.prank(alice);
        assertEq(locker.withdraw(id), 400e18);
        assertEq(t.balanceOf(address(locker.getLock(id).vault)), 0);
    }

    function testFuzz_bitByBitNeverGivesTooMuch(uint256 amount, uint64 wait, uint64 length, uint64[6] memory steps) public {
        amount = bound(amount, 1, t.balanceOf(alice));
        wait = uint64(bound(wait, 0, 1_000 days));
        length = uint64(bound(length, 1, 2_000 days));
        uint64 start = _now() + wait;
        uint256 before = t.balanceOf(alice);
        uint256 id = lockFor(t, alice, alice, amount, start, start + length);
        uint256 out;
        for (uint256 i; i < 6; ++i) {
            vm.warp(vm.getBlockTimestamp() + steps[i] % 700 days);
            uint256 freed = locker.freed(id);
            if (freed > out) {
                vm.prank(alice);
                out += locker.withdraw(id);
            }
            assertEq(out, freed);
            uint256 passed = vm.getBlockTimestamp() < start ? 0 : vm.getBlockTimestamp() - start;
            if (passed < length) assertLe(out * length, amount * passed);
        }
        vm.warp(start + length);
        if (out < amount) {
            vm.prank(alice);
            locker.withdraw(id);
        }
        assertEq(t.balanceOf(alice), before);
    }

    function test_aStartInThePastMeansNow() public {
        uint256 id = lockFor(t, alice, alice, 1e18, 0, _now() + 10);
        assertEq(locker.getLock(id).start, _now());
        assertEq(locker.freed(id), 0);
    }

    function test_badTimes() public {
        uint64 n = _now();
        vm.startPrank(alice);
        t.approve(address(locker), type(uint256).max);
        uint64[2][5] memory bad =
            [[uint64(0), 0], [n, n], [n + 10, n + 9], [n, n + 3_650 days + 1], [n, type(uint64).max]];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(GiggleLocker.BadTimes.selector);
            locker.lock(address(t), alice, 1e18, bad[i][0], bad[i][1]);
        }
        locker.lock(address(t), alice, 1e18, n + 3_650 days, n + 3_650 days);
        vm.stopPrank();
    }

    // --------------------------------------------------------------- who

    function test_nobodyElseCanTakeAnything() public {
        uint64 end = _now() + 1 days;
        uint256 id = lockFor(t, alice, bob, 1_000e18, end, end);
        buy(t, alice, 1 ether);
        vm.warp(end);
        address[4] memory others = [alice, creator, owner, address(this)];
        for (uint256 i; i < others.length; ++i) {
            vm.startPrank(others[i]);
            vm.expectRevert(GiggleLocker.OnlyRecipient.selector);
            locker.withdraw(id);
            vm.expectRevert(GiggleLocker.OnlyRecipient.selector);
            locker.claimRewards(_ids(id), address(0), 0);
            GiggleVault vault = locker.getLock(id).vault;
            vm.expectRevert(GiggleVault.OnlyHub.selector);
            vault.run(address(t), 0, abi.encodeCall(t.transfer, (others[i], 1)));
            vm.stopPrank();
        }
    }

    function test_onlyGigglePadCoins() public {
        MockAsset fake = new MockAsset();
        fake.mint(alice, 1e18);
        vm.startPrank(alice);
        fake.approve(address(locker), 1e18);
        vm.expectRevert(GiggleLocker.NotGigglePadCoin.selector);
        locker.lock(address(fake), alice, 1e18, 0, _now() + 1 days);
        vm.expectRevert(GiggleLocker.NothingToLock.selector);
        locker.lock(address(t), alice, 0, 0, _now() + 1 days);
        vm.stopPrank();
    }

    function test_recipientsThatCouldNeverTakeItOut() public {
        vm.startPrank(alice);
        t.approve(address(locker), type(uint256).max);
        address[8] memory bad = [
            address(0), address(treasury), address(hook), address(factory), address(router), address(pm), address(t),
            address(donations)
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.expectRevert(GiggleTreasury.InvalidAddress.selector);
            locker.lock(address(t), bad[i], 1e18, 0, _now() + 1 days);
        }
        vm.expectRevert(GiggleLocker.BadRecipient.selector);
        locker.lock(address(t), address(locker), 1e18, 0, _now() + 1 days);
        vm.expectRevert(GiggleLocker.BadRecipient.selector);
        locker.lock(address(t), address(0xdead), 1e18, 0, _now() + 1 days);
        vm.stopPrank();
    }

    function test_withoutAllowanceNothingIsMade() public {
        vm.prank(alice);
        vm.expectRevert();
        locker.lock(address(t), alice, 1e18, 0, _now() + 1 days);
        assertEq(locker.lockCount(), 0);
    }

    function test_withPermit() public {
        (address who, uint256 key) = makeAddrAndKey("signer");
        vm.prank(alice);
        t.transfer(who, 5e18);
        uint256 deadline = _now() + 1 hours;
        bytes32 digest = keccak256(
            abi.encodePacked(
                "\x19\x01",
                t.DOMAIN_SEPARATOR(),
                keccak256(
                    abi.encode(
                        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                        who,
                        address(locker),
                        5e18,
                        0,
                        deadline
                    )
                )
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        // Someone else submitting the permit first must not block it.
        t.permit(who, address(locker), 5e18, deadline, v, r, s);
        vm.prank(who);
        uint256 id = locker.lockWithPermit(address(t), bob, 5e18, 0, _now() + 1 days, deadline, v, r, s);
        assertEq(locker.getLock(id).recipient, bob);
        assertEq(locker.getLock(id).lockedBy, who);
        assertEq(t.balanceOf(who), 0);
    }

    // ----------------------------------------------------------- rewards

    function test_lockedCoinsEarnExactlyWhatFreeCoinsEarn() public {
        uint256 half = t.balanceOf(alice) / 2;
        vm.prank(alice);
        t.transfer(bob, half);
        uint256 id = lockFor(t, bob, bob, half, 0, _now() + 365 days);
        address vault = address(locker.getLock(id).vault);
        assertEq(t.claimable(vault), 0, "starts from zero");
        assertEq(t.claimable(alice), 0, "and so does everyone, before the first trade with holders");
        uint256 aliceHeld = t.balanceOf(alice);
        address carol = makeAddr("carol");
        vm.deal(carol, 100 ether);
        buy(t, carol, 3 ether);

        uint256 due = t.claimable(vault);
        assertGt(due, 0);
        assertApproxEqAbs(due * aliceHeld / half, t.claimable(alice), 2);
        uint256 before = bob.balance;
        vm.prank(bob);
        assertEq(locker.claimRewards(_ids(id), address(0), 0), due);
        assertEq(bob.balance - before, due);
        assertEq(vault.balance, 0);
        vm.prank(bob);
        vm.expectRevert(GiggleLocker.NoRewards.selector);
        locker.claimRewards(_ids(id), address(0), 0);
    }

    function test_rewardsStillThereAfterEverythingIsTakenOut() public {
        uint64 end = _now() + 1 days;
        uint256 id = lockFor(t, alice, bob, t.balanceOf(alice), end, end);
        buy(t, creator, 3 ether);
        vm.warp(end);
        vm.startPrank(bob);
        locker.withdraw(id);
        uint256 due = t.claimable(address(locker.getLock(id).vault));
        assertGt(due, 0);
        assertEq(locker.claimRewards(_ids(id), address(0), 0), due);
        vm.stopPrank();
    }

    function test_manyLocksAtOnceAndRepeatsPayOnce() public {
        uint256 part = t.balanceOf(alice) / 2;
        uint256 a = lockFor(t, alice, bob, part, 0, _now() + 9 days);
        uint256 b = lockFor(t, alice, bob, part, 0, _now() + 9 days);
        buy(t, creator, 3 ether);
        uint256 due = t.claimable(address(locker.getLock(a).vault)) + t.claimable(address(locker.getLock(b).vault));
        uint256[] memory list = new uint256[](4);
        (list[0], list[1], list[2], list[3]) = (a, b, a, b);
        uint256 before = bob.balance;
        vm.prank(bob);
        locker.claimRewards(list, address(0), 0);
        assertEq(bob.balance - before, due);
    }

    function test_oneForeignLockStopsTheWholeClaim() public {
        uint256 a = lockFor(t, alice, bob, 1e24, 0, _now() + 9 days);
        uint256 b = lockFor(t, alice, alice, 1e24, 0, _now() + 9 days);
        buy(t, creator, 3 ether);
        vm.prank(bob);
        vm.expectRevert(GiggleLocker.OnlyRecipient.selector);
        locker.claimRewards(_ids(a, b), address(0), 0);
    }

    function test_paidInStock() public {
        MockAsset stock = new MockAsset();
        approveAsset(address(stock), abi.encodePacked(payout.WETH9(), uint24(500), address(stock)));
        GiggleFactory.LaunchParams memory p = params(5, 0, 10_000, 0);
        p.payoutAsset = address(stock);
        GiggleToken s = launchWith(p);
        buy(s, alice, 2 ether);
        uint256 id = lockFor(s, alice, bob, s.balanceOf(alice), 0, _now() + 9 days);
        uint256 other = lockFor(t, alice, bob, 1e24, 0, _now() + 9 days);
        buy(s, creator, 3 ether);
        uint256 due = s.claimable(address(locker.getLock(id).vault));
        vm.startPrank(bob);
        vm.expectRevert(GiggleLocker.RewardTooSmall.selector);
        locker.claimRewards(_ids(id), address(stock), 0);
        vm.expectRevert(GiggleLocker.RewardTooSmall.selector);
        locker.claimRewards(_ids(id), address(stock), due * 2 + 1);
        vm.expectRevert(GiggleLocker.WrongRewardAsset.selector);
        locker.claimRewards(_ids(id, other), address(stock), 1);
        locker.claimRewards(_ids(id), address(stock), due * 2);
        vm.stopPrank();
        assertEq(stock.balanceOf(bob), due * 2);
        assertEq(stock.balanceOf(address(locker.getLock(id).vault)), 0);
    }

    function test_aLockBelowTheMinimumEarnsNothing() public {
        GiggleFactory.LaunchParams memory p = params(5, 0, 10_000, 0);
        p.minHolding = 1_000_000e18;
        GiggleToken m = launchWith(p);
        buy(m, alice, 2 ether);
        uint256 small = lockFor(m, alice, bob, 999_999e18, 0, _now() + 9 days);
        uint256 big = lockFor(m, alice, bob, 1_000_000e18, 0, _now() + 9 days);
        buy(m, creator, 1 ether);
        assertEq(m.claimable(address(locker.getLock(small).vault)), 0);
        assertGt(m.claimable(address(locker.getLock(big).vault)), 0);
    }

    function test_reentrancy() public {
        GreedyRecipient greedy = new GreedyRecipient(locker);
        uint64 end = _now() + 1;
        uint256 id = lockFor(t, alice, address(greedy), 1e25, end, end);
        buy(t, creator, 3 ether);
        vm.warp(end);
        uint256 due = t.claimable(address(locker.getLock(id).vault));
        greedy.claim(id);
        assertTrue(greedy.tried());
        assertFalse(greedy.gotIn());
        assertEq(address(greedy).balance, due);
    }

    function test_vaultRefusesStrayBnb() public {
        uint256 id = lockFor(t, alice, bob, 1e18, 0, _now() + 9 days);
        address vault = address(locker.getLock(id).vault);
        vm.prank(alice);
        (bool ok,) = vault.call{value: 1 ether}("");
        assertFalse(ok);
        vm.prank(alice);
        (ok,) = address(locker).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function test_extraCoinsSentToALockChangeNothing() public {
        uint64 end = _now() + 1 days;
        uint256 id = lockFor(t, alice, bob, 1e18, end, end);
        address vault = address(locker.getLock(id).vault);
        vm.prank(alice);
        t.transfer(vault, 5e18);
        vm.warp(end);
        vm.prank(bob);
        assertEq(locker.withdraw(id), 1e18);
    }
}

/// @dev Random locks, withdrawals, reward claims and trades. Every lock can always be paid in full.
contract LockerInvariants is LockerBase {
    GiggleToken t;
    address[3] who;
    mapping(uint256 => uint256) out;

    function setUp() public override {
        super.setUp();
        t = launch(5, 2_000, 6_000, 1_000);
        who = [alice, bob, creator];
        for (uint256 i; i < 3; ++i) buy(t, who[i], 1 ether);
        targetContract(address(this));
        bytes4[] memory s = new bytes4[](5);
        s[0] = this.actLock.selector;
        s[1] = this.actWithdraw.selector;
        s[2] = this.actClaim.selector;
        s[3] = this.actTrade.selector;
        s[4] = this.actWait.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: s}));
    }

    function actLock(uint256 a, uint256 b, uint256 amount, uint256 wait, uint256 length) external {
        address from = who[a % 3];
        uint256 has = t.balanceOf(from);
        if (has == 0) return;
        uint64 start = _now() + uint64(wait % 5 days);
        lockFor(t, from, who[b % 3], bound(amount, 1, has), start, start + uint64(length % 20 days) + 1);
    }

    function actWithdraw(uint256 id) external {
        uint256 n = locker.lockCount();
        if (n == 0) return;
        id %= n;
        if (locker.freed(id) == out[id]) return;
        vm.prank(locker.getLock(id).recipient);
        out[id] += locker.withdraw(id);
    }

    function actClaim(uint256 id) external {
        uint256 n = locker.lockCount();
        if (n == 0) return;
        id %= n;
        GiggleLocker.Lock memory l = locker.getLock(id);
        uint256 due = t.claimable(address(l.vault));
        if (due == 0) return;
        uint256 before = l.recipient.balance;
        vm.prank(l.recipient);
        locker.claimRewards(_ids(id), address(0), 0);
        require(l.recipient.balance - before == due, "wrong rewards");
    }

    function actTrade(uint256 a, uint256 amount, bool isBuy) external {
        address w = who[a % 3];
        if (isBuy) buy(t, w, bound(amount, 1e12, 5 ether));
        else if (t.balanceOf(w) > 0) sell(t, w, bound(amount, 1, t.balanceOf(w)));
    }

    function actWait(uint256 time) external {
        vm.warp(vm.getBlockTimestamp() + time % 4 days);
    }

    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_everyLockIsCovered() public view {
        for (uint256 id; id < locker.lockCount(); ++id) {
            GiggleLocker.Lock memory l = locker.getLock(id);
            assertEq(t.balanceOf(address(l.vault)), l.amount - l.withdrawn);
            assertEq(l.withdrawn, out[id]);
            assertLe(l.withdrawn, locker.freed(id));
            assertEq(address(l.vault).balance, 0);
        }
        assertEq(t.balanceOf(address(locker)), 0);
        assertEq(address(locker).balance, 0);
        assertGe(assets(), treasury.totalOwed());
    }
}
