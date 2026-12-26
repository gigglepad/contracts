// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleToken} from "../src/GiggleToken.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {Base} from "./Base.t.sol";

/// @notice Limits on the owner and the price feed, added after the fifth review on 26 December 2026.
contract LimitsTest is Base {
    function test_launchFeeHasACeiling() public {
        uint256 most = factory.MAX_LAUNCH_FEE();
        vm.startPrank(owner);
        factory.setLaunchFee(most);
        vm.expectRevert(GiggleFactory.LaunchFeeTooHigh.selector);
        factory.setLaunchFee(most + 1);
        vm.stopPrank();
        assertEq(factory.launchFee(), most);
    }

    function test_impossiblePricesStopLaunches() public {
        int256[4] memory wrong = [int256(1), 20e8 - 1, 25_000e8 + 1, 462e14];
        for (uint256 i; i < 4; ++i) {
            feed.set(wrong[i], vm.getBlockTimestamp());
            vm.expectRevert(GiggleFactory.BadPrice.selector);
            factory.currentStartTick();
        }
        feed.set(20e8, vm.getBlockTimestamp());
        factory.currentStartTick();
        feed.set(25_000e8, vm.getBlockTimestamp());
        factory.currentStartTick();
    }

    function test_nobodyCanGiveUpTheOwnership() public {
        vm.startPrank(owner);
        vm.expectRevert(GiggleFactory.CannotRenounce.selector);
        factory.renounceOwnership();
        vm.expectRevert(GiggleTreasury.CannotRenounce.selector);
        treasury.renounceOwnership();
        vm.stopPrank();
        assertEq(factory.owner(), owner);
        assertEq(treasury.owner(), owner);
    }

    function test_holdersShareHasACeiling() public {
        vm.startPrank(owner);
        vm.expectRevert(GiggleTreasury.InvalidShare.selector);
        treasury.setSplit(GiggleTreasury.Split(6_999, 3_001, 0, 0, 0));
        treasury.setSplit(GiggleTreasury.Split(7_000, 3_000, 0, 0, 0));
        vm.stopPrank();
    }

    /// @dev Someone who holds every GigglePad token trades another coin with themselves to empty the reserve.
    function test_washTradingForTheReserveLosesMoneyAtTheHighestShare() public {
        vm.prank(owner);
        treasury.setSplit(GiggleTreasury.Split(7_000, 3_000, 0, 0, 0));
        GiggleToken other = launch(5, 10_000, 0, 0); // Alice is not its creator
        for (uint256 i; i < 10; ++i) {
            buy(other, bob, 20 ether);
            sell(other, bob, other.balanceOf(bob));
        }
        assertGt(treasury.holdersReserve(), 1 ether);
        GiggleToken giggle = launch(5, 10_000, 0, 0);
        vm.prank(owner);
        treasury.setPlatformToken(address(giggle));

        buy(giggle, alice, 1 ether);
        uint256 before = alice.balance;
        for (uint256 i; i < 10; ++i) {
            buy(other, alice, 10 ether);
            sell(other, alice, other.balanceOf(alice));
        }
        vm.prank(alice);
        treasury.claimRewards(address(giggle), false, 0);
        assertLt(alice.balance, before);
    }
}
