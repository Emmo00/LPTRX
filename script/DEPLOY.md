# Deploy LPTRX

One broadcast deploys a single immutable vault. The hook constructor deploys `lptrxF` and `lptrxR`. Forge also deploys the linked `LPTRXFlow`, `LPTRXMath`, and `OracleLib` contracts from the broadcaster. The hook itself is `CREATE2` from `0x4e59b44847b379578588920cA78FbF26c0B4956C`, which is how Forge broadcasts a salted `new`. Uniswap v4 `PoolManager` is an input, not a deployment.

There is no owner, role, curator, proxy, or pause. A wrong parameter is replaced by deploying another vault.

Copy `.env.example` to `.env` and set every variable. The script does not fill protocol parameters.

## Simulation

Against the RPC in `.env`, no transactions:

```bash
forge script script/DeployLPTRX.s.sol --rpc-url $RPC_URL
```

The in-repo simulation is `forge test --match-contract DeployLPTRXTest`. It deploys a local PoolManager and both tokens, then runs this script.

## Testnet or mainnet

```bash
cast wallet import deployer --interactive
forge script script/DeployLPTRX.s.sol --rpc-url $RPC_URL --account deployer --broadcast --verify --etherscan-api-key $ETHERSCAN_API_KEY
```

`--account deployer` must be the `DEPLOYER` address. Verification uses the compiler settings in `foundry.toml` (`solc 0.8.26`, `cancun`, `via_ir`, optimizer runs 200, `bytecode_hash = "none"`).

A local Anvil key is public. Use it only on a local chain:

```bash
anvil
forge script script/DeployLPTRX.s.sol --rpc-url http://127.0.0.1:8545 --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 --broadcast
```

The PoolManager and both ERC-20s must already exist at the addresses in `.env`. Anvil's default accounts do not include Uniswap v4.

## Record

On `--broadcast` or `--resume`, the script writes `deployments/<chainId>/lptrx.json` with the hook, both shares, pool id, salt, and the parameters that were sent. Forge also writes `broadcast/`.
