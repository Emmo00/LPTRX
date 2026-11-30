# LPTRX: Uniswap v4 hook

Implementation of the *LPTRX: An Autonomous Total Return Swap Vault for Uniswap v4* spec (Draft v0.3).

**Status: written without a compiler.** The build sandbox had no `forge`, `solc` or network access, so
nothing here has been compiled, tested or deployed. Expect to fix a few compile errors on the first
`forge build`, and treat the contract as unaudited.

## Layout

| File | Role |
|---|---|
| `src/LPTRXHook.sol` | The hook and the vault: epochs, settlement waterfall, queues, cure ladder, rate curve, keeper tip |
| `src/LPTRXShare.sol` | Per-side share token (Fixed and Return), cure-redemption accumulator |
| `src/libraries/LPTRXMath.sol` | Valuation, lambda, stress ticks, range rule (binary search), rebalance swap sizing |
| `src/libraries/OracleLib.sol` | Tick ring buffer, TWAP, running-sum realized variance |
| `src/interfaces/IRateSource.sol` | Reference-rate adapter for `c_min` |
| `test/LPTRXMath.t.sol` | Tests for the math and the oracle |

## Setup

Dependencies (all official, installed as git submodules): `Uniswap/v4-core`, `Uniswap/v4-periphery`
(`BaseHook`, `LiquidityAmounts`), `Vectorized/solady`, `foundry-rs/forge-std`.

```bash
git init   # skip if already a git repo; forge install needs one
forge install Uniswap/v4-core Uniswap/v4-periphery Vectorized/solady foundry-rs/forge-std
git submodule update --init --recursive
ls lib/v4-periphery/src/utils/BaseHook.sol   # must exist
forge build
forge test
forge build --sizes   # the hook is large: check it is under 24,576 bytes
```

`remappings.txt` must contain exactly:

```
@uniswap/v4-core/=lib/v4-core/
@uniswap/v4-periphery/=lib/v4-periphery/
solady/=lib/solady/src/
forge-std/=lib/forge-std/src/
```

The code assumes a `v4-core` where `SwapParams` and `ModifyLiquidityParams` live in `types/PoolOperation.sol`
(current `v4-periphery` imports them from there too, so keep the two repos at matching versions).

## Deployment

**Linked libraries.** `LPTRXMath` and `OracleLib` have public functions, so they are deployed as separate
contracts and linked into the hook (this is what keeps the hook under the 24,576-byte limit). `forge test` and
`forge script` link them automatically. For a manual deploy, deploy both libraries first and pass them with
`--libraries`. The hook's init code embeds the library addresses, so mine the CREATE2 salt with the linked
init code, not the unlinked artifact.

The hook address must encode its permission bits: `AFTER_INITIALIZE_FLAG | AFTER_SWAP_FLAG`. Mine a CREATE2
salt with `HookMiner`, deploy with a `Config`, then initialize the pool with `hooks = <hook address>` and the
same currencies, fee and tick spacing as the config. `afterInitialize` reverts for any other pool key, so the
hook is bound to one pool. Nothing is startable until Return Side numeraire has been requested; then anyone
calls `settleAndRecenter()` to open epoch 1.

## Flow

1. `requestDeposit(side, assets)` escrows numeraire. `requestRedeem(side, shares)` burns shares.
2. `settleAndRecenter()` (permissionless) runs when the epoch has ended, or early when triggered (cooldown
   applies to early settlement only). Inside one `unlock` it: removes the position, runs the waterfall at the
   TWAP, pays the keeper tip, processes redemptions and deposits, runs the cure ladder, solves the new range,
   does the bounded rebalancing swap, and mints the new position.
3. After a batch settles: `claimDeposit` (mints shares, refunds unfilled), `claimRedeem` (pays numeraire,
   returns unfilled shares), `claimCure` (Fixed Side forced redemptions).

## Deviations from the spec and decisions made on your behalf

Confirmed with you: open pool, numeraire-only deposits, hook as locker, full scope, in-kind rest after
settlement, realized-variance sigma with running sums, rate source with fallback, early-only cooldown,
ERC-7540-style async deposits, pro rata socialization of liquidation slippage, live mark-to-market
collateral check, and range-exit-only TWAP trigger.

1. **No add/remove-liquidity guards.** On an open pool they are redundant by construction (the position is
   keyed to the hook, only the hook can modify it, its own calls bypass its callbacks). Only `afterInitialize`
   and `afterSwap` are enabled.
2. **Fees come from `modifyLiquidity`'s `feesAccrued`** at removal rather than from fee-growth reads. The
   result is the same number, and exact.
3. **Settlement marks to the TWAP using actual holdings:** `W` = holdings valued at the TWAP, net of the tip;
   `A = W - H`; `Phi_R = max(0, W - s_F * H - K)`. This conserves assets exactly and equals the spec's
   `s_R * H + A - K` with `A = F - tip - IL`.
4. **Added immutables the spec leaves implicit:** `keeperDelay` and `blockTime` (for `T_stress`),
   `maxSlippage`, `sigmaSeed`, `sigmaASeed`, `aBarSeed`, `depositCap`.
5. **Cold start:** volatility is `sigmaSeed` until the oracle holds `twapWindow` seconds of intervals. The
   TWAP clamps to available history.
6. **Early-settlement triggers (confirmed):** the primary trigger is the TWAP leaving the position range
   (checked on every swap, unthrottled). The collateral check is an independent trigger. The stress band is not
   used as a TWAP exit boundary.
7. **Mid-epoch collateral check (confirmed):** live mark-to-market `s_R,live = Phi_R,live / H(P_twap)`, where
   `Phi_R,live = max(0, W_live - s_F * H - K_accrued)` and `W_live` is the position valued at the TWAP plus
   uncollected fees (from fee growth inside the range) plus idle holdings. It is compared with `s_0` recomputed
   with current volatility. Throttled to every `nCheck` blocks in `afterSwap`; `settleAndRecenter()` runs it fresh.
8. **Return Side redemptions** are partially filled so that `s_R` stays at or above `s_0`.
9. **Liquidation slippage** (selling base to fund payouts) is socialized pro rata across all existing
   claimants (confirmed). Recentering swap cost reduces `A` of the new epoch, as the spec says.
10. **Rate bounds:** `c_max` is clamped to at least `c_min`; a rate source answering above 50% a year is
    treated as a failed read.
11. **Early settlement eligibility:** the sticky flag set in `afterSwap`, or a fresh unthrottled check.
12. **Own swaps** skip the hook's callbacks, so the oracle is recorded manually after settlement.
13. **Minted liquidity** is reduced by 0.0001% to absorb v4's round-up on owed amounts; the dust stays idle
    and is counted as holdings.

## Known risks to review before anything real

- Contract size (limit 24,576 bytes). If over, move `LPTRXMath.solveRange` to an external linked library.
- Gas of `settleAndRecenter()`: the range search is about 20 lambda evaluations.
- The share/queue accounting (virtual supply, backdated cure accumulator, dust rounding) deserves property tests.
- Tick-based realized variance includes bid/ask-bounce noise.
