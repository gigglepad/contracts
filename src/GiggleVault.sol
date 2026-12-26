// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title GiggleVault
/// @notice A small box that holds the coins of one lock, or the BNB and coins of one group launch.
/// Holder rewards go to whichever address holds the coins, so giving every lock and every group its own
/// address keeps each one's rewards apart, and they can always be passed on to the right people.
/// @dev Used through minimal clones. It obeys only the contract that made it, which has no owner.
contract GiggleVault {
    address public immutable hub;
    address public immutable treasury;

    error OnlyHub();
    error NotAccepted();

    constructor(address treasury_) {
        hub = msg.sender;
        treasury = treasury_;
    }

    /// @dev BNB only arrives from group members, through the hub, or as holder rewards.
    receive() external payable {
        if (msg.sender != hub && msg.sender != treasury) revert NotAccepted();
    }

    function run(address target, uint256 value, bytes calldata data) external returns (bytes memory result) {
        if (msg.sender != hub) revert OnlyHub();
        bool ok;
        (ok, result) = target.call{value: value}(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }
    }
}
