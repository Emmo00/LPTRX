# LPTRX

Autonomous total-return-swap vault implemented as a Uniswap v4 hook. The spec is `whitepaper.md` (Draft v0.5). The hook has no owner, curator, or pause.

## Partner integrations

Uniswap v4 is the integration this repository calls.

| Integration | Where |
|---|---|
| `PoolManager` unlock, pool initialize, position, and swap | `src/LPTRXHook.sol`, `src/libraries/LPTRXFlow.sol` |
| Hook callbacks `afterInitialize`, `afterSwap`, `beforeDonate` | `src/LPTRXHook.sol` (`getHookPermissions` and the `_afterInitialize`, `_afterSwap`, `_beforeDonate` hooks), through `lib/v4-hooks-public/src/base/BaseHook.sol` |
| Pool tick, sqrt price, fee growth, and liquidity math | `src/libraries/LPTRXMath.sol`, `src/libraries/LPTRXFlow.sol` |
| CREATE2 hook-address mining and pool initialization against an existing `PoolManager` | `script/DeployLPTRX.s.sol` (`HookMiner` from `lib/v4-hooks-public`) |

## Code credits

LPTRX contracts under `src/` are original. They import these libraries rather than copying them into `src/`:

| Source | Used for | Where |
|---|---|---|
| [Uniswap/v4-core](https://github.com/Uniswap/v4-core) (MIT) | `IPoolManager`, hook types, `TickMath`, `FullMath`, `SqrtPriceMath`, `StateLibrary`, `TransientStateLibrary` | `src/LPTRXHook.sol`, `src/libraries/LPTRXMath.sol`, `src/libraries/LPTRXFlow.sol` |
| [Uniswap/v4-periphery](https://github.com/Uniswap/v4-periphery) (MIT) | `LiquidityAmounts` | `src/LPTRXHook.sol`, `src/libraries/LPTRXFlow.sol` |
| [Uniswap/v4-hooks-public](https://github.com/Uniswap/v4-hooks-public) (MIT, Copyright 2026 Universal Navigation Inc.) | `BaseHook`; `HookMiner` in scripts and tests | `src/LPTRXHook.sol`, `script/DeployLPTRX.s.sol`, `test/harnesses/LPTRXHarness.sol` |
| [Vectorized/solady](https://github.com/Vectorized/solady) (MIT) | `ERC20` (Solady's implementation, itself modified from Solmate and OpenZeppelin), `FixedPointMathLib`, `SafeTransferLib` | `src/LPTRXShare.sol`, `src/LPTRXHook.sol`, `src/libraries/LPTRXMath.sol`, `src/libraries/LPTRXFlow.sol`, `src/libraries/OracleLib.sol` |
| [foundry-rs/forge-std](https://github.com/foundry-rs/forge-std) (MIT OR Apache-2.0) | Tests and the deployment script | `test/`, `script/` |

## Layout

| Path | Role |
|---|---|
| `src/LPTRXHook.sol` | Hook: queues, escrow, settlement entry, permissions |
| `src/LPTRXShare.sol` | Fixed and Return share tokens |
| `src/libraries/LPTRXFlow.sol` | Settlement, range mint, collateral checks (linked library) |
| `src/libraries/LPTRXMath.sol` | Claims, lambda, stress, range, rebalance sizing |
| `src/libraries/OracleLib.sol` | Hook-local tick observations, TWAP, variance |
| `src/interfaces/IRateSource.sol` | Interface for an optional reference-rate contract supplied at deploy |
| `test/` | Tests mirroring `src/` |
| `script/DeployLPTRX.s.sol` | Deployment. See `script/DEPLOY.md` |

## Setup

```bash
forge install Uniswap/v4-core Uniswap/v4-periphery Uniswap/v4-hooks-public Vectorized/solady foundry-rs/forge-std
git submodule update --init --recursive
forge build
forge test
forge build --sizes
```

`remappings.txt`:

```
@uniswap/v4-core/=lib/v4-core/
@uniswap/v4-periphery/=lib/v4-periphery/
@uniswap/v4-hooks-public/=lib/v4-hooks-public/
solady/=lib/solady/src/
forge-std/=lib/forge-std/src/
```

`LPTRXFlow`, `LPTRXMath`, and `OracleLib` are linked libraries. `forge test` and `forge script` deploy and link them. The hook runtime must stay at or below 24,576 bytes.

The hook address must include `AFTER_INITIALIZE_FLAG | AFTER_SWAP_FLAG | BEFORE_DONATE_FLAG`. `script/DeployLPTRX.s.sol` mines that address, deploys the hook, and initializes one pool on the `PoolManager` address in the environment. `afterInitialize` reverts for any other pool key.
