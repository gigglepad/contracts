// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleTogether} from "../src/GiggleTogether.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {IAggregatorV3, IPancakeV3Router} from "../src/interfaces/IGiggle.sol";
import {Base, TestFactory} from "./Base.t.sol";

/// @notice Before launches are open, only GigglePad can launch, so its own token is the first coin.
contract ClosedTest is Base {
    address first = makeAddr("first launcher");

    /// @dev The same as in Base, but left the way the deploy script leaves it: closed.
    function setUp() public override {
        super.setUp();
        treasury = new GiggleTreasury(pm, donations, IPancakeV3Router(address(payout)), owner, feeTo);
        factory = new TestFactory(address(pm), address(treasury), donations, IAggregatorV3(address(feed)), owner);
        address hookAt = address(uint160(0x7177 << 144) | HOOK_FLAGS);
        deployCodeTo("GiggleHook.sol:GiggleHook", abi.encode(pm, address(factory), address(treasury)), hookAt);
        hook = GiggleHook(hookAt);
        router = new GiggleRouter(pm, address(hook), treasury);
        vm.startPrank(owner);
        treasury.initialize(address(hook), address(factory));
        factory.initialize(address(hook), router);
        vm.stopPrank();
        vm.deal(owner, 10 ether);
        vm.deal(first, 10 ether);
    }

    function _paramsFor(address who) private returns (GiggleFactory.LaunchParams memory p) {
        p = params(5, 10_000, 0, 0);
        p.salt = bytes32(bytes20(who)) | bytes32(uint256(nextSalt++));
    }

    function test_startsClosedForEveryoneElse() public {
        assertFalse(factory.launchesOpen());
        GiggleFactory.LaunchParams memory p = _paramsFor(alice);
        vm.prank(alice);
        vm.expectRevert(GiggleFactory.LaunchesClosed.selector);
        factory.launch{value: 1 ether}(p);
        assertEq(factory.tokenCount(), 0);
    }

    function test_theZeroAddressDefaultLetsNobodyIn() public {
        assertEq(factory.firstLauncher(), address(0));
        GiggleFactory.LaunchParams memory p = _paramsFor(alice);
        vm.expectRevert(GiggleFactory.LaunchesClosed.selector);
        factory.checkLaunch(alice, p);
    }

    function test_ownerCanLaunchFirst() public {
        GiggleFactory.LaunchParams memory p = _paramsFor(owner);
        vm.prank(owner);
        address t = factory.launch{value: 0.001 ether}(p);
        assertEq(factory.allTokens(0), t);
        assertFalse(factory.launchesOpen(), "launching does not open it for others");
    }

    function test_theChosenWalletCanLaunchFirst() public {
        vm.prank(owner);
        factory.setFirstLauncher(first);
        GiggleFactory.LaunchParams memory p = _paramsFor(first);
        vm.prank(first);
        address t = factory.launch{value: 0.3 ether}(p); // below the 3.5% that one wallet can buy
        vm.prank(owner);
        treasury.setPlatformToken(t);
        assertEq(treasury.platformToken(), t);

        // Taking the right back works at once.
        vm.prank(owner);
        factory.setFirstLauncher(address(0));
        p = _paramsFor(first);
        vm.prank(first);
        vm.expectRevert(GiggleFactory.LaunchesClosed.selector);
        factory.launch{value: 0.001 ether}(p);
    }

    /// @dev A launcher can't get in by using a salt that belongs to an allowed wallet.
    function test_anAllowedWalletsSaltDoesNotHelp() public {
        GiggleFactory.LaunchParams memory p = _paramsFor(owner);
        vm.prank(alice);
        vm.expectRevert(GiggleFactory.LaunchesClosed.selector);
        factory.launch{value: 0.001 ether}(p);
    }

    /// @dev Not even the owner can open a group early, and a refused group keeps no BNB.
    function test_groupsAreClosedToo() public {
        GiggleTogether together = new GiggleTogether(factory);
        for (uint256 i; i < 2; ++i) {
            address who = [owner, alice][i];
            uint256 before = who.balance;
            uint64 deadline = uint64(vm.getBlockTimestamp() + 1 days);
            GiggleFactory.LaunchParams memory p = _paramsFor(together.vaultOf(who, 0));
            vm.prank(who);
            vm.expectRevert(GiggleFactory.LaunchesClosed.selector);
            together.create{value: 0.001 ether}(p, 3 ether, 1 ether, deadline, 7 days, 0);
            assertEq(who.balance, before);
        }
        assertEq(together.groupCount(), 0);
    }

    function test_openingIsForEveryoneAndForGood() public {
        vm.prank(owner);
        factory.openLaunches();
        assertTrue(factory.launchesOpen());
        launch(2, 10_000, 0, 0);
        vm.prank(owner);
        vm.expectRevert(GiggleFactory.AlreadySet.selector);
        factory.openLaunches();
        launch(2, 10_000, 0, 0);
        assertEq(factory.tokenCount(), 2);
    }

    function test_onlyTheOwnerDecides() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.openLaunches();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        factory.setFirstLauncher(alice);
        vm.stopPrank();
    }
}
