// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {GiggleFactory} from "./GiggleFactory.sol";
import {GiggleVault} from "./GiggleVault.sol";
import {IGiggleToken, IGiggleTreasury} from "./interfaces/IGiggle.sol";

/// @notice What GiggleLocker and GiggleTogether share: making vaults and moving things out of them.
abstract contract VaultHub is ReentrancyGuard {
    GiggleFactory public immutable factory;
    IGiggleTreasury public immutable treasury;
    address public immutable vaultCode;

    error TransferFailed();

    constructor(GiggleFactory factory_) {
        factory = factory_;
        treasury = IGiggleTreasury(factory_.treasury());
        vaultCode = address(new GiggleVault(factory_.treasury()));
    }

    function _sendToken(GiggleVault vault, address token, address to, uint256 amount) internal {
        bytes memory result = vault.run(token, 0, abi.encodeCall(IERC20.transfer, (to, amount)));
        // Some tokens return nothing instead of true.
        if (result.length > 0 && !abi.decode(result, (bool))) revert TransferFailed();
    }

    function _sendBnb(GiggleVault vault, address to, uint256 amount) internal {
        vault.run(to, amount, "");
    }

    /// @dev Moves the vault's holder rewards from the treasury into the vault. Returns what arrived.
    /// @param asset Zero for BNB, or the coin's payout asset.
    function _collectRewards(GiggleVault vault, address token, address asset) internal returns (uint256 received) {
        if (IGiggleToken(token).claimable(address(vault)) == 0) return 0;
        uint256 before = _balance(asset, address(vault));
        vault.run(
            address(treasury),
            0,
            abi.encodeCall(IGiggleTreasury.claimRewards, (token, asset != address(0), 1))
        );
        received = _balance(asset, address(vault)) - before;
    }

    function _balance(address asset, address who) private view returns (uint256) {
        return asset == address(0) ? who.balance : IERC20(asset).balanceOf(who);
    }
}
