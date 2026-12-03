// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Vm } from "forge-std/Vm.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { LPFeeLibrary } from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

import { IRateSource } from "../src/interfaces/IRateSource.sol";
import { Config } from "../src/LPTRXHook.sol";

/// @notice Loads and checks deployment inputs. Every protocol parameter is required.
///         Nothing here is an audited preset: Draft v0.5 names typical ranges, and this repo does not encode them.
/// @dev See [`whitepaper.md`](../whitepaper.md) for economic meaning of risk parameters (z, β, γ, ε, …).
library LPTRXParams {
    /// @notice Foundry cheatcode address.
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// @notice Fixed-point scale (1e18).
    uint256 internal constant WAD = 1e18;

    error ConfigRejected(string field);
    error NativeCurrency();
    error CurrenciesOutOfOrder(address currency0, address currency1);
    error MissingCode(string field, address account);
    error NotPoolManager(address account);
    error NumeraireDecimalsFailed(address numeraire);
    error DynamicFeeUnsupported();
    error FeeTooHigh(uint256 fee);
    error TickSpacingOutOfRange(uint256 tickSpacing);
    error SqrtPriceOutOfRange(uint256 sqrtPriceX96);

    /// @notice Fully resolved deployment package: env config plus derived checks.
    struct Deployment {
        /// @notice Broadcast / ownership EOA from `DEPLOYER`.
        address deployer;
        /// @notice Target Uniswap v4 PoolManager.
        IPoolManager poolManager;
        /// @notice Immutable hook `Config` loaded from the environment.
        Config config;
        /// @notice Initial pool sqrt price X96 from `SQRT_PRICE_X96`.
        uint160 sqrtPriceX96;
        /// @notice Resolved numeraire ERC-20 address.
        address numeraire;
        /// @notice Numeraire `decimals()` result (must match share tokens).
        uint8 numeraireDecimals;
        /// @notice True if `RATE_SOURCE.currentRate()` returned successfully.
        bool rateSourceResponded;
        /// @notice Value returned by the rate source when `rateSourceResponded` is true (WAD annual).
        uint256 rateSourceValue;
    }

    /// @notice Read all required env vars into a `Deployment` (does not validate contracts yet).
    /// @return d Populated deployment package.
    function load() internal view returns (Deployment memory d) {
        d.deployer = VM.envAddress("DEPLOYER");
        d.poolManager = IPoolManager(VM.envAddress("POOL_MANAGER"));

        Config memory c;
        c.currency0 = Currency.wrap(VM.envAddress("CURRENCY_0"));
        c.currency1 = Currency.wrap(VM.envAddress("CURRENCY_1"));
        c.numeraireIsToken1 = VM.envBool("NUMERAIRE_IS_TOKEN1");
        c.fee = _fee();
        c.tickSpacing = _tickSpacing();
        c.epochLength = _u32("EPOCH_LENGTH");
        c.dtMinObs = _u32("DT_MIN_OBS");
        c.twapWindow = _u32("TWAP_WINDOW");
        c.cooldown = _u32("COOLDOWN");
        c.keeperDelay = _u32("KEEPER_DELAY");
        c.blockTime = _u32("BLOCK_TIME");
        c.nCheck = _u32("N_CHECK");
        c.z = VM.envUint("Z");
        c.bMin = VM.envUint("B_MIN");
        c.sFloor = VM.envUint("S_FLOOR");
        c.beta = VM.envUint("BETA");
        c.gamma = VM.envUint("GAMMA");
        c.ewmaW = VM.envUint("EWMA_W");
        c.tipFeeShare = VM.envUint("TIP_FEE_SHARE");
        c.tipMaxShare = VM.envUint("TIP_MAX_SHARE");
        c.tipGasRebate = VM.envUint("TIP_GAS_REBATE");
        c.epsilon = VM.envUint("EPSILON");
        c.maxSlippage = VM.envUint("MAX_SLIPPAGE");
        c.cMinFallback = VM.envUint("C_MIN_FALLBACK");
        c.aBarSeed = VM.envInt("A_BAR_SEED");
        c.sigmaASeed = VM.envUint("SIGMA_A_SEED");
        c.sigmaSeed = VM.envUint("SIGMA_SEED");
        c.depositCap = VM.envUint("DEPOSIT_CAP");
        c.rateSource = IRateSource(VM.envAddress("RATE_SOURCE"));
        d.config = c;

        uint256 sqrtRaw = VM.envUint("SQRT_PRICE_X96");
        if (sqrtRaw < TickMath.MIN_SQRT_PRICE || sqrtRaw >= TickMath.MAX_SQRT_PRICE) {
            revert SqrtPriceOutOfRange(sqrtRaw);
        }
        d.sqrtPriceX96 = uint160(sqrtRaw);

        d.numeraire = c.numeraireIsToken1 ? Currency.unwrap(c.currency1) : Currency.unwrap(c.currency0);
        d.numeraireDecimals = _decimals(d.numeraire);
        (d.rateSourceResponded, d.rateSourceValue) = _readRate(address(c.rateSource));
    }

    /// @notice Reject invalid config and missing on-chain contracts before broadcast.
    /// @dev Mirrors `LPTRXHook` constructor checks, then checks external contracts the constructor calls.
    /// @param d Deployment package from `load()`.
    function validate(Deployment memory d) internal view {
        if (d.deployer == address(0)) revert ConfigRejected("DEPLOYER");
        Config memory c = d.config;
        address c0 = Currency.unwrap(c.currency0);
        address c1 = Currency.unwrap(c.currency1);
        if (c0 == address(0)) revert NativeCurrency();
        if (c0 >= c1) revert CurrenciesOutOfOrder(c0, c1);
        if (LPFeeLibrary.isDynamicFee(c.fee)) revert DynamicFeeUnsupported();
        if (!LPFeeLibrary.isValid(c.fee)) revert FeeTooHigh(c.fee);
        if (d.sqrtPriceX96 < TickMath.MIN_SQRT_PRICE || d.sqrtPriceX96 >= TickMath.MAX_SQRT_PRICE) {
            revert SqrtPriceOutOfRange(d.sqrtPriceX96);
        }

        if (c.tickSpacing <= 0 || c.tickSpacing > TickMath.MAX_TICK_SPACING) {
            revert TickSpacingOutOfRange(uint256(uint24(c.tickSpacing)));
        }
        if (
            c.epochLength == 0 || c.twapWindow == 0 || c.nCheck == 0 || c.blockTime == 0 || c.sFloor == 0
                || c.sFloor >= WAD || c.maxSlippage == 0 || c.epsilon == 0 || c.beta < 2 || c.ewmaW == 0
                || c.ewmaW > WAD || c.z == 0 || c.sigmaSeed == 0
        ) revert ConfigRejected("hook");

        if (d.poolManager == IPoolManager(address(0)) || address(d.poolManager).code.length == 0) {
            revert MissingCode("POOL_MANAGER", address(d.poolManager));
        }
        (bool ok, bytes memory data) =
            address(d.poolManager).staticcall(abi.encodeWithSignature("extsload(bytes32)", bytes32(0)));
        if (!ok || data.length < 32) revert NotPoolManager(address(d.poolManager));

        if (c0.code.length == 0) revert MissingCode("CURRENCY_0", c0);
        if (c1.code.length == 0) revert MissingCode("CURRENCY_1", c1);
        if (address(c.rateSource) != address(0) && address(c.rateSource).code.length == 0) {
            revert MissingCode("RATE_SOURCE", address(c.rateSource));
        }
    }

    /// @notice Parse and validate `FEE` from the environment.
    /// @return fee Pool fee tier as uint24.
    function _fee() private view returns (uint24 fee) {
        uint256 raw = VM.envUint("FEE");
        if (raw > type(uint24).max) revert FeeTooHigh(raw);
        fee = uint24(raw);
        if (LPFeeLibrary.isDynamicFee(fee)) revert DynamicFeeUnsupported();
        if (!LPFeeLibrary.isValid(fee)) revert FeeTooHigh(raw);
    }

    /// @notice Parse and validate `TICK_SPACING` from the environment.
    /// @return spacing Pool tick spacing.
    function _tickSpacing() private view returns (int24 spacing) {
        uint256 raw = VM.envUint("TICK_SPACING");
        if (raw == 0 || raw > uint256(uint24(TickMath.MAX_TICK_SPACING))) revert TickSpacingOutOfRange(raw);
        spacing = int24(uint24(raw));
    }

    /// @notice Read an env uint and require it fits in uint32.
    /// @param key Environment variable name.
    /// @return v Parsed uint32 value.
    function _u32(string memory key) private view returns (uint32 v) {
        uint256 raw = VM.envUint(key);
        if (raw > type(uint32).max) revert ConfigRejected(key);
        v = uint32(raw);
    }

    /// @notice Read ERC-20 `decimals()` for the numeraire.
    /// @param numeraire Token address.
    /// @return Token decimals.
    function _decimals(address numeraire) private view returns (uint8) {
        (bool ok, bytes memory data) = numeraire.staticcall(abi.encodeWithSignature("decimals()"));
        if (!ok || data.length < 32) revert NumeraireDecimalsFailed(numeraire);
        return abi.decode(data, (uint8));
    }

    /// @notice Best-effort `currentRate()` probe (does not revert on failure).
    /// @param rateSource Optional rate adapter; address(0) returns (false, 0).
    /// @return ok True if a uint256 was returned.
    /// @return value Decoded annual rate in WAD when `ok`.
    function _readRate(address rateSource) private view returns (bool ok, uint256 value) {
        if (rateSource == address(0)) return (false, 0);
        bytes memory data;
        (ok, data) = rateSource.staticcall(abi.encodeWithSignature("currentRate()"));
        if (!ok || data.length < 32) return (false, 0);
        value = abi.decode(data, (uint256));
    }
}
