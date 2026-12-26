# GigglePad contracts

The smart contracts behind [GigglePad](https://gigglepad.fun), a coin launchpad on BNB Smart Chain. Half of every launch fee goes to Giggle Academy, which teaches children for free.

**Launches are open for everyone** at [gigglepad.fun/launch](https://gigglepad.fun/launch), since 26 December 2026. The contract has no way to close them again.

## What a launch does

One transaction:

1. creates the coin, with a fixed supply of 1 billion and an address that ends in `91991e` (read it as *giggle*)
2. opens its Uniswap V4 pool at a market cap of about $5,000, with the whole supply inside
3. locks that liquidity for good: no contract here can take it out
4. sends half of the launch fee to Giggle Academy, in BNB

There are two ways to launch. **Straight to the pool:** open from the first second to any app that supports the pool. **Bonding curve first:** the pool trades only through GigglePad until the coin's price reaches 13.8 times its launch price, about a $69,000 market cap. Then it opens to other apps for good.

## Contracts on BNB Smart Chain

| Contract | What it does | Address |
|---|---|---|
| `GiggleFactory` | Launches coins | [`0x738B5A6Ab6B11965ae287898c673C2359D459C14`](https://bscscan.com/address/0x738B5A6Ab6B11965ae287898c673C2359D459C14) |
| `GiggleHook` | Takes the trading fee in BNB and holds the locked liquidity | [`0x7F672B536f8709CE9AD6E8d058c3A269b1862Acc`](https://bscscan.com/address/0x7F672B536f8709CE9AD6E8d058c3A269b1862Acc) |
| `GiggleTreasury` | Splits the fees and pays them out | [`0x002aF6364eF2262d8e2f7800a2bb95cB2dE09503`](https://bscscan.com/address/0x002aF6364eF2262d8e2f7800a2bb95cB2dE09503) |
| `GiggleRouter` | Buys and sells for people on GigglePad | [`0xCaA76bDc81C4e9d232c5cc64E79424CcbD2b0097`](https://bscscan.com/address/0xCaA76bDc81C4e9d232c5cc64E79424CcbD2b0097) |
| `GiggleDonations` | Passes donations on to Giggle Academy's wallet | [`0x2500311F9a032943B689D388A16c487750aE47D0`](https://bscscan.com/address/0x2500311F9a032943B689D388A16c487750aE47D0) |
| `GiggleLocker` | Locks coins until a date, or releases them bit by bit | [`0xb323aA4221e4D9589F08C45628F214e3Ca1f9Be9`](https://bscscan.com/address/0xb323aA4221e4D9589F08C45628F214e3Ca1f9Be9) |
| `GiggleTogether` | Lets a group launch a coin together | [`0xcC508ed3e9BCDfa4AC0929D978D7Ad6c9B3407FD`](https://bscscan.com/address/0xcC508ed3e9BCDfa4AC0929D978D7Ad6c9B3407FD) |

Every launch also creates a `GiggleToken`, the coin itself. Locks and groups keep their coins in small copies of `GiggleVault`.

## What nobody can do, GigglePad included

- Take a coin's liquidity out of its pool, or create more of a coin
- Raise a coin's trading fee. Only its creator can change it, and only down
- Change how the creator's side of the fee is divided between the creator, holders, burning and liquidity. It is fixed at launch
- Send donated BNB anywhere but the wallet on [Giggle Academy's support page](https://giggleacademy.com/support-us). `GiggleDonations` has no owner, no withdraw function and no way to change that address
- Change the half of each launch fee that goes to Giggle Academy
- End a lock early in `GiggleLocker`
- Close launches again
- Name another coin as GigglePad's own

## What the owner can do

- Change the launch fee, up to 0.05 BNB
- Change GigglePad's share of trading fees, from 1% to 100% of the fee, for future trades
- Change how that share is divided. This includes Giggle Academy's part of trading fees, which can go down to zero. The half of launch fees can't
- Change the BNB price feed, and the list of assets that people can pay with or be paid in
- Change the wallet that receives GigglePad's part

The current numbers are on the [transparency page](https://gigglepad.fun/transparency), read live from the contracts.

## GigglePad's own coin

GigglePad (GPAD) is [`0xe7aFE9b928A564b8af81A453CCa0CAf9ad91991E`](https://bscscan.com/token/0xe7aFE9b928A564b8af81A453CCa0CAf9ad91991E). The treasury contract names it as GigglePad's own coin, and that can't be changed.

After the creator's first buy, which is part of the launch itself, no wallet can buy past 3.5% of the supply. The limit is fixed in the coin. It doesn't limit selling or sending, and one person can use several wallets. Coins launched since launches opened have no limit.

## Build and test

You need [Foundry](https://getfoundry.sh). In a copy of this repository:

```bash
forge install --no-git foundry-rs/forge-std@v1.9.4 OpenZeppelin/openzeppelin-contracts@v5.1.0 Uniswap/v4-core@v4.0.0 Uniswap/v4-periphery@1e1d8e9a8cc18ff82c88754e02f7740e83f11b73
```

```bash
forge build && forge test
```

The first command takes a while, because it also fetches the libraries' own libraries. Build before you test: the tests load built files. All 187 tests should pass. Our tests against a copy of the live chain use a tool that isn't in this repository, so they are not included.

## Before you use this

- These contracts have not been audited by a professional firm. Smart contracts can have mistakes, and mistakes on a blockchain usually can't be reversed.
- Anyone can launch a coin, and we don't check them. Most coins lose most of their value.
- GigglePad is an independent project. It is not affiliated with or endorsed by Giggle Academy, BNB Chain, Uniswap or PancakeSwap.

Found a security problem? Please don't post it in public. Write to [padgiggle@gmail.com](mailto:padgiggle@gmail.com).

[MIT licence](LICENSE)
