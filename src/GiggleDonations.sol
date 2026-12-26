// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IGiggleDonations} from "./interfaces/IGiggle.sol";

/// @title GiggleDonations
/// @notice The one address every GigglePad donation passes through. It forwards BNB to Giggle Academy's
/// wallet in the same transaction and keeps public totals, so anyone can track what was sent.
/// @dev No owner and no withdraw function: BNB here can only ever go to `academyWallet`.
contract GiggleDonations is IGiggleDonations {
    /// @dev Below this, a plain `transfer()` could not afford the forward, so the BNB waits for `flush`.
    uint256 private constant MIN_FORWARD_GAS = 60_000;

    /// @dev Plenty for any wallet to receive BNB, too little for a broken one to use up a trader's gas.
    uint256 private constant FORWARD_GAS = 200_000;

    address public immutable academyWallet;

    /// @notice All BNB received, including anything still waiting to be forwarded.
    uint256 public totalReceived;
    /// @notice BNB that has reached Giggle Academy's wallet.
    uint256 public totalForwarded;
    uint256 public donationCount;
    mapping(address token => uint256 amount) public donatedByToken;

    event Donation(address indexed token, address indexed from, Kind indexed kind, uint256 amount);
    event Forwarded(uint256 amount, uint256 totalForwarded);
    event ForwardFailed(uint256 amount);

    error ZeroAddress();

    constructor(address academyWallet_) {
        if (academyWallet_ == address(0)) revert ZeroAddress();
        academyWallet = academyWallet_;
    }

    /// @notice Anyone may donate by sending BNB straight to this address.
    receive() external payable {
        if (gasleft() < MIN_FORWARD_GAS) return; // counted when `flush` runs
        _book(address(0), Kind.Direct, msg.value);
        _forward(FORWARD_GAS);
    }

    function donate(address token, Kind kind) external payable {
        _book(token, kind, msg.value);
        _forward(FORWARD_GAS);
    }

    /// @notice Retry forwarding. Callable by anyone.
    function flush() external {
        uint256 expected = totalReceived - totalForwarded;
        // BNB that arrived without enough gas to be booked is recorded now.
        if (address(this).balance > expected) {
            _book(address(0), Kind.Direct, address(this).balance - expected);
        }
        _forward(gasleft()); // whoever calls this pays for all the gas the wallet wants
    }

    function _book(address token, Kind kind, uint256 amount) private {
        if (amount == 0) return;
        totalReceived += amount;
        ++donationCount;
        if (token != address(0)) donatedByToken[token] += amount;
        emit Donation(token, msg.sender, kind, amount);
    }

    /// @dev Never reverts: a problem at the receiving wallet must not block launches or trades.
    function _forward(uint256 gas) private {
        uint256 amount = totalReceived - totalForwarded;
        if (amount == 0) return;
        totalForwarded += amount;
        (bool ok,) = academyWallet.call{value: amount, gas: gas}("");
        if (ok) {
            emit Forwarded(amount, totalForwarded);
        } else {
            totalForwarded -= amount;
            emit ForwardFailed(amount);
        }
    }
}
