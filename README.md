# LPTRX

Autonomous total-return-swap vault implemented as a Uniswap v4 hook. The protocol specification is [`whitepaper.md`](./whitepaper.md) (Draft v0.5). The hook has no owner, curator, or pause.

## Partner integrations

No partner integrations.

## Code

This repository is original. No code was copied or borrowed.

## Layout

| Path | Role |
|---|---|
| [`whitepaper.md`](./whitepaper.md) | Protocol specification (Draft v0.5) |
| `src/LPTRXHook.sol` | Hook: queues, escrow, settlement entry, permissions |
| `src/LPTRXShare.sol` | Fixed and Return share tokens |
| `src/libraries/LPTRXFlow.sol` | Settlement, range mint, collateral checks (linked library) |
| `src/libraries/LPTRXMath.sol` | Claims, lambda, stress, range, rebalance sizing |
| `src/libraries/OracleLib.sol` | Hook-local tick observations, TWAP, variance |
| `src/interfaces/IRateSource.sol` | Interface for an optional reference-rate contract supplied at deploy |
| `test/` | Tests mirroring `src/` |
| `script/DeployLPTRX.s.sol` | Deployment. See `script/DEPLOY.md` |

## Setup

`v4-core` and `v4-periphery` come from `v4-hooks-public`. Do not `forge install` that repo: it clones every submodule it vendors.

```bash
git submodule update --init --depth 1 lib/forge-std lib/solady lib/v4-hooks-public
git -C lib/v4-hooks-public submodule update --init --depth 1 lib/v4-core lib/v4-periphery
git -C lib/v4-hooks-public/lib/v4-core submodule update --init --depth 1 lib/solmate
forge build
forge test
forge build --sizes
```

`LPTRXFlow`, `LPTRXMath`, and `OracleLib` are linked libraries. `forge test` and `forge script` deploy and link them. The hook runtime must stay at or below 24,576 bytes.

The hook address must include `AFTER_INITIALIZE_FLAG | AFTER_SWAP_FLAG | BEFORE_DONATE_FLAG`. `script/DeployLPTRX.s.sol` mines that address, deploys the hook, and initializes one pool on the `PoolManager` address in the environment. `afterInitialize` reverts for any other pool key.
