// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {GiggleDonations} from "../src/GiggleDonations.sol";
import {GiggleFactory} from "../src/GiggleFactory.sol";
import {GiggleHook} from "../src/GiggleHook.sol";
import {GiggleLocker} from "../src/GiggleLocker.sol";
import {GiggleRouter} from "../src/GiggleRouter.sol";
import {GiggleTogether} from "../src/GiggleTogether.sol";
import {GiggleTreasury} from "../src/GiggleTreasury.sol";
import {IAggregatorV3, IPancakeV3Router} from "../src/interfaces/IGiggle.sol";

/// @notice Deploys and wires GigglePad on BNB Smart Chain, then hands ownership to `OWNER`.
/// @dev Set OWNER (ideally a Safe multisig) and FEE_RECIPIENT. The new owner must call `acceptOwnership`
/// on the factory and the treasury.
contract Deploy is Script {
    address constant ACADEMY = 0xC7f501D25Ea088aeFCa8B4b3ebD936aAe12bF4A4;
    address constant POOL_MANAGER = 0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF;
    address constant BNB_USD_FEED = 0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE;
    address constant PANCAKE_V3_ROUTER = 0x1b81D678ffb9C0263b24A97847620C99d213eB14;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955;

    struct Deployed {
        GiggleDonations donations;
        GiggleTreasury treasury;
        GiggleFactory factory;
        GiggleHook hook;
        GiggleRouter router;
        GiggleLocker locker;
        GiggleTogether together;
    }

    function run() external returns (Deployed memory d) {
        require(block.chainid == 56 || block.chainid == 31337, "BNB Smart Chain or a local copy only");
        address owner = vm.envAddress("OWNER");
        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        require(owner != address(0) && feeRecipient != address(0), "OWNER and FEE_RECIPIENT must be real wallets");
        uint256 startBlock = block.number;
        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();
        d = deploy(deployer, feeRecipient);
        if (owner != deployer) {
            d.treasury.transferOwnership(owner);
            d.factory.transferOwnership(owner);
        }
        vm.stopBroadcast();
        _save(d, startBlock);
    }

    /// @dev Also used by the fork tests, so what is tested is what is deployed.
    function deploy(address deployer, address feeRecipient) public returns (Deployed memory d) {
        IPoolManager pm = IPoolManager(POOL_MANAGER);
        d.donations = new GiggleDonations(ACADEMY);
        d.treasury = new GiggleTreasury(pm, d.donations, IPancakeV3Router(PANCAKE_V3_ROUTER), deployer, feeRecipient);
        d.factory = new GiggleFactory(
            POOL_MANAGER, address(d.treasury), d.donations, IAggregatorV3(BNB_USD_FEED), deployer
        );
        bytes memory args = abi.encode(pm, address(d.factory), address(d.treasury));
        (address expected, bytes32 salt) = findHookSalt(args);
        d.hook = new GiggleHook{salt: salt}(pm, address(d.factory), address(d.treasury));
        require(address(d.hook) == expected, "hook address mismatch");
        d.router = new GiggleRouter(pm, address(d.hook), d.treasury);
        d.treasury.initialize(address(d.hook), address(d.factory));
        d.factory.initialize(address(d.hook), d.router);
        (address[] memory list, bytes[] memory paths) = assets();
        d.treasury.setPayoutAssets(list, paths);
        d.locker = new GiggleLocker(d.factory);
        d.together = new GiggleTogether(d.factory);
    }

    /// @notice What people can be paid in and pay with. All had deep PancakeSwap V3 pools on 25 December 2026.
    /// @dev The routes are fixed here. Run the ForkTest before deploying: it swaps through every one of them.
    function assets() public pure returns (address[] memory list, bytes[] memory paths) {
        list = new address[](21);
        paths = new bytes[](21);
        uint256 n;
        // One swap from BNB
        n = _direct(list, paths, n, USDT, 500);
        n = _direct(list, paths, n, 0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c, 500); // BTCB
        n = _direct(list, paths, n, 0x2170Ed0880ac9A755fd29B2688956BD959F933F8, 500); // ETH
        n = _direct(list, paths, n, 0x570A5D26f7765Ecb712C0924E4De545B89fD43dF, 500); // SOL
        n = _direct(list, paths, n, 0x0E09FaBB73Bd3Ade0a17ECC321fD13a19e81cE82, 2_500); // CAKE
        n = _direct(list, paths, n, 0x1D2F0da169ceB9fC7B3144628dB156f3F6c60dBE, 2_500); // XRP
        n = _direct(list, paths, n, 0x1Ba42e5193dfA8B03D15dd1B86a3113bbBEF8Eeb, 2_500); // ZEC
        n = _direct(list, paths, n, 0xbe9D156892E55e7154BcD3cB0FEA677F9D3103E1, 2_500); // SPCXB, SpaceX
        n = _direct(list, paths, n, 0x205812CdBed920aFf76C6580abD681a46D11efc7, 500); // QQQB, Nasdaq 100 fund
        // Through USDT
        n = _viaUsdt(list, paths, n, 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d, 100); // USDC
        n = _viaUsdt(list, paths, n, 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d, 100); // USD1
        n = _viaUsdt(list, paths, n, 0x5b1910eAaD6450E50f816082Aa078C41F10C292f, 2_500); // TSLAB, Tesla
        n = _viaUsdt(list, paths, n, 0x02Fca66C1D1aFB4E2A7884261eB00F63598a7436, 2_500); // NVDAB, Nvidia
        n = _viaUsdt(list, paths, n, 0x431a3BEE82E2ca41e49895CbECE5bB0F76A89b7A, 2_500); // AAPLB, Apple
        n = _viaUsdt(list, paths, n, 0x3F53De71c126BdaBAe20f9cD64848d317f6C3238, 2_500); // GOOGLB, Alphabet
        n = _viaUsdt(list, paths, n, 0x4eF9d3062c7F6ebA4AAE4990c5036598C6eff4ec, 2_500); // BABAB, Alibaba
        n = _viaUsdt(list, paths, n, 0x8A01DA0a917d6478fe45779D31f512f304e38129, 2_500); // POPMARTB, Pop Mart
        n = _viaUsdt(list, paths, n, 0x80f3D493EBCe97e343c53D29a137942416B4ffC0, 2_500); // CRCLB, Circle
        n = _viaUsdt(list, paths, n, 0xE87afb3076AeB0f9B14E368DE8145ae6a2826A14, 2_500); // MSTRB, Strategy
        n = _viaUsdt(list, paths, n, 0xe614E2fc6C787035FF51f452e8E826Bfd32D5283, 2_500); // INTCB, Intel
        n = _viaUsdt(list, paths, n, 0x7138b48df7D98D7e3cc221BfE7192D0a178182D8, 100); // SPYB, S&P 500 fund
        assert(n == list.length);
    }

    function _direct(address[] memory list, bytes[] memory paths, uint256 n, address asset, uint24 fee)
        private
        pure
        returns (uint256)
    {
        (list[n], paths[n]) = (asset, abi.encodePacked(WBNB, fee, asset));
        return n + 1;
    }

    function _viaUsdt(address[] memory list, bytes[] memory paths, uint256 n, address asset, uint24 fee)
        private
        pure
        returns (uint256)
    {
        (list[n], paths[n]) = (asset, abi.encodePacked(WBNB, uint24(100), USDT, fee, asset));
        return n + 1;
    }

    /// @dev Uniswap V4 reads a hook's permissions from the last 14 bits of its address.
    function findHookSalt(bytes memory args) public view returns (address at, bytes32 salt) {
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
                | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        bytes32 codeHash = keccak256(abi.encodePacked(type(GiggleHook).creationCode, args));
        for (uint256 i; i < 500_000; ++i) {
            salt = bytes32(i);
            at = vm.computeCreate2Address(salt, codeHash, create2Deployer());
            if (uint160(at) & Hooks.ALL_HOOK_MASK == flags && at.code.length == 0) return (at, salt);
        }
        revert("no hook salt found");
    }

    /// @dev Forge routes `new{salt}` through this factory while broadcasting.
    function create2Deployer() public view virtual returns (address) {
        return CREATE2_FACTORY;
    }

    function _save(Deployed memory d, uint256 startBlock) private {
        string memory j = "deployment";
        vm.serializeUint(j, "chainId", block.chainid);
        vm.serializeUint(j, "startBlock", startBlock);
        vm.serializeAddress(j, "donations", address(d.donations));
        vm.serializeAddress(j, "treasury", address(d.treasury));
        vm.serializeAddress(j, "factory", address(d.factory));
        vm.serializeAddress(j, "hook", address(d.hook));
        vm.serializeAddress(j, "locker", address(d.locker));
        vm.serializeAddress(j, "together", address(d.together));
        vm.serializeAddress(j, "vaultCode", d.together.vaultCode());
        vm.serializeBytes32(j, "tokenInitCodeHash", d.factory.tokenInitCodeHash());
        string memory out = vm.serializeAddress(j, "router", address(d.router));
        vm.writeJson(out, vm.envOr("DEPLOYMENT_FILE", string("./deployments/bsc.json")));
        console2.log("GigglePad deployed. Factory:", address(d.factory));
    }
}
