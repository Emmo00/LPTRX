// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Script } from "forge-std/Script.sol";
import { console2 } from "forge-std/console2.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { HookMiner } from "@uniswap/v4-hooks-public/src/utils/HookMiner.sol";

import { LPTRXHook } from "../src/LPTRXHook.sol";
import { LPTRXShare } from "../src/LPTRXShare.sol";
import { LPTRXParams } from "./LPTRXParams.sol";

/// @notice Deploys one immutable LPTRX vault against an existing Uniswap v4 PoolManager.
/// @dev There is no owner, role admin, curator, or pause. Share tokens are created by the hook constructor.
///      Forge deploys the linked LPTRXFlow, LPTRXMath, and OracleLib contracts in this same broadcast.
contract DeployLPTRX is Script {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @notice Canonical CREATE2 deployer Forge uses for `new {salt}`; hook address is mined for this, not the EOA.
    address public constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    /// @notice Required hook permission bits encoded in the mined address.
    uint160 public constant HOOK_FLAGS =
        uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG);

    error HookAddressMismatch(address predicted, address actual);
    error HookTooLarge(uint256 size);
    error UnexpectedOwner();
    error ShareMisconfigured(address share);
    error PoolPriceMismatch(uint160 expected, uint160 actual);
    error PoolTickMismatch(int24 expected, int24 actual);
    error UnexpectedInitialState();

    /// @notice Load env config and deploy a vault on the configured PoolManager.
    /// @return hookAddr Deployed `LPTRXHook` address.
    /// @return fixedShare Fixed-side share token.
    /// @return returnShare Return-side share token.
    function run() external returns (address hookAddr, address fixedShare, address returnShare) {
        return deploy(LPTRXParams.load());
    }

    /// @notice Mine CREATE2 salt, deploy the hook, initialize the pool, then verify and record artifacts.
    /// @param d Validated deployment package from `LPTRXParams`.
    /// @return hookAddr Deployed `LPTRXHook` address.
    /// @return fixedShare Fixed-side share token.
    /// @return returnShare Return-side share token.
    function deploy(LPTRXParams.Deployment memory d)
        public
        returns (address hookAddr, address fixedShare, address returnShare)
    {
        LPTRXParams.validate(d);

        bytes memory args = abi.encode(d.poolManager, d.config);
        (address predicted, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, HOOK_FLAGS, type(LPTRXHook).creationCode, args);

        console2.log("Deployer", d.deployer);
        console2.log("PoolManager", address(d.poolManager));
        console2.log("Predicted hook", predicted);
        console2.log("Chain id", block.chainid);
        if (address(d.config.rateSource) != address(0) && !d.rateSourceResponded) {
            console2.log("RATE_SOURCE did not return currentRate; the hook will use C_MIN_FALLBACK");
        }

        vm.startBroadcast();
        LPTRXHook hook = new LPTRXHook{ salt: salt }(d.poolManager, d.config);
        if (address(hook) != predicted) revert HookAddressMismatch(predicted, address(hook));

        PoolKey memory key =
            PoolKey(d.config.currency0, d.config.currency1, d.config.fee, d.config.tickSpacing, IHooks(address(hook)));
        d.poolManager.initialize(key, d.sqrtPriceX96);
        vm.stopBroadcast();

        _check(hook, d, key);
        _log(hook, key);
        _record(d, hook, key, salt);

        hookAddr = address(hook);
        fixedShare = address(hook.fixedShare());
        returnShare = address(hook.returnShare());
    }

    /// @notice Post-deploy sanity checks: size, permissions, shares, idle epoch, and pool price.
    /// @param hook Deployed hook.
    /// @param d Deployment inputs used for expected values.
    /// @param key Initialized pool key.
    function _check(LPTRXHook hook, LPTRXParams.Deployment memory d, PoolKey memory key) internal view {
        uint256 size = address(hook).code.length;
        if (size == 0 || size > 24_576) revert HookTooLarge(size);
        Hooks.validateHookPermissions(IHooks(address(hook)), hook.getHookPermissions());
        if (uint160(address(hook)) & Hooks.ALL_HOOK_MASK != HOOK_FLAGS) {
            revert HookAddressMismatch(address(uint160(HOOK_FLAGS)), address(hook));
        }
        if (address(hook.poolManager()) != address(d.poolManager)) revert NotPool(address(hook.poolManager()));

        (bool ownerOk,) = address(hook).staticcall(abi.encodeWithSignature("owner()"));
        if (ownerOk) revert UnexpectedOwner();

        _checkShare(hook.fixedShare(), address(hook), d, 0, "LPTRX Fixed Side", "lptrxF");
        _checkShare(hook.returnShare(), address(hook), d, 1, "LPTRX Return Side", "lptrxR");
        if (hook.epoch().active || hook.lastSettle() != 0) revert UnexpectedInitialState();

        (uint160 sqrtP, int24 tick,,) = d.poolManager.getSlot0(key.toId());
        if (sqrtP != d.sqrtPriceX96) revert PoolPriceMismatch(d.sqrtPriceX96, sqrtP);
        int24 expectedTick = TickMath.getTickAtSqrtPrice(d.sqrtPriceX96);
        if (tick != expectedTick) revert PoolTickMismatch(expectedTick, tick);
    }

    error NotPool(address actual);

    /// @notice Assert a share token is wired to this hook/numeraire/side with the expected metadata.
    /// @param share Share contract to inspect.
    /// @param hook Expected hook address.
    /// @param d Deployment package (numeraire + decimals).
    /// @param side Expected side index (0 Fixed, 1 Return).
    /// @param name_ Expected ERC-20 name.
    /// @param symbol_ Expected ERC-20 symbol.
    function _checkShare(
        LPTRXShare share,
        address hook,
        LPTRXParams.Deployment memory d,
        uint256 side,
        string memory name_,
        string memory symbol_
    ) private view {
        if (
            address(share).code.length == 0 || share.hook() != hook || share.asset() != d.numeraire
                || share.side() != side
        ) revert ShareMisconfigured(address(share));
        if (share.decimals() != d.numeraireDecimals) revert ShareMisconfigured(address(share));
        if (keccak256(bytes(share.name())) != keccak256(bytes(name_))) revert ShareMisconfigured(address(share));
        if (keccak256(bytes(share.symbol())) != keccak256(bytes(symbol_))) revert ShareMisconfigured(address(share));
    }

    /// @notice Console-log deployment addresses and pool id.
    /// @param hook Deployed hook.
    /// @param key Initialized pool key.
    function _log(LPTRXHook hook, PoolKey memory key) private view {
        console2.log("Hook", address(hook));
        console2.log("Fixed share", address(hook.fixedShare()));
        console2.log("Return share", address(hook.returnShare()));
        console2.log("Numeraire", hook.fixedShare().asset());
        console2.logBytes32(PoolId.unwrap(key.toId()));
        console2.log("No owner, role, or pause is configured; v0.5 has none");
    }

    /// @notice On broadcast, write `deployments/<chainId>/lptrx.json` with addresses and frozen params.
    /// @param d Deployment inputs.
    /// @param hook Deployed hook.
    /// @param key Initialized pool key.
    /// @param salt CREATE2 salt used for the hook.
    function _record(LPTRXParams.Deployment memory d, LPTRXHook hook, PoolKey memory key, bytes32 salt) private {
        if (!vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) && !vm.isContext(VmSafe.ForgeContext.ScriptResume)) {
            return;
        }

        string memory root = "lptrx";
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeUint(root, "blockNumber", block.number);
        vm.serializeAddress(root, "deployer", d.deployer);
        vm.serializeAddress(root, "create2Deployer", CREATE2_DEPLOYER);
        vm.serializeAddress(root, "poolManager", address(d.poolManager));
        vm.serializeAddress(root, "hook", address(hook));
        vm.serializeAddress(root, "fixedShare", address(hook.fixedShare()));
        vm.serializeAddress(root, "returnShare", address(hook.returnShare()));
        vm.serializeAddress(root, "currency0", Currency.unwrap(d.config.currency0));
        vm.serializeAddress(root, "currency1", Currency.unwrap(d.config.currency1));
        vm.serializeAddress(root, "numeraire", d.numeraire);
        vm.serializeBool(root, "numeraireIsToken1", d.config.numeraireIsToken1);
        vm.serializeUint(root, "fee", d.config.fee);
        vm.serializeInt(root, "tickSpacing", d.config.tickSpacing);
        vm.serializeUint(root, "sqrtPriceX96", d.sqrtPriceX96);
        vm.serializeBytes32(root, "poolId", PoolId.unwrap(key.toId()));
        vm.serializeBytes32(root, "salt", salt);
        vm.serializeAddress(root, "rateSource", address(d.config.rateSource));
        vm.serializeUint(root, "epochLength", d.config.epochLength);
        vm.serializeUint(root, "dtMinObs", d.config.dtMinObs);
        vm.serializeUint(root, "twapWindow", d.config.twapWindow);
        vm.serializeUint(root, "cooldown", d.config.cooldown);
        vm.serializeUint(root, "keeperDelay", d.config.keeperDelay);
        vm.serializeUint(root, "blockTime", d.config.blockTime);
        vm.serializeUint(root, "nCheck", d.config.nCheck);
        vm.serializeUint(root, "z", d.config.z);
        vm.serializeUint(root, "bMin", d.config.bMin);
        vm.serializeUint(root, "sFloor", d.config.sFloor);
        vm.serializeUint(root, "beta", d.config.beta);
        vm.serializeUint(root, "gamma", d.config.gamma);
        vm.serializeUint(root, "ewmaW", d.config.ewmaW);
        vm.serializeUint(root, "tipFeeShare", d.config.tipFeeShare);
        vm.serializeUint(root, "tipMaxShare", d.config.tipMaxShare);
        vm.serializeUint(root, "tipGasRebate", d.config.tipGasRebate);
        vm.serializeUint(root, "epsilon", d.config.epsilon);
        vm.serializeUint(root, "maxSlippage", d.config.maxSlippage);
        vm.serializeUint(root, "cMinFallback", d.config.cMinFallback);
        vm.serializeInt(root, "aBarSeed", d.config.aBarSeed);
        vm.serializeUint(root, "sigmaASeed", d.config.sigmaASeed);
        vm.serializeUint(root, "sigmaSeed", d.config.sigmaSeed);
        string memory out = vm.serializeUint(root, "depositCap", d.config.depositCap);

        string memory dir = string.concat("deployments/", vm.toString(block.chainid));
        vm.createDir(dir, true);
        vm.writeJson(out, string.concat(dir, "/lptrx.json"));
        console2.log("Wrote", string.concat(dir, "/lptrx.json"));
    }
}
