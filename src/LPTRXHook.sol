// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BaseHook } from "@uniswap/v4-hooks-public/src/base/BaseHook.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { IUnlockCallback } from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { SwapParams, ModifyLiquidityParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TransientStateLibrary } from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { FixedPoint128 } from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import { LiquidityAmounts } from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";

import { IRateSource } from "./interfaces/IRateSource.sol";
import { LPTRXShare } from "./LPTRXShare.sol";
import { LPTRXMath } from "./libraries/LPTRXMath.sol";
import { OracleLib } from "./libraries/OracleLib.sol";
import { LPTRXFlow, Epoch, Guard, DepRec, RedRec, Vault } from "./libraries/LPTRXFlow.sol";

interface IERC20Min {
    function balanceOf(address) external view returns (uint256);
    function decimals() external view returns (uint8);
}

/// @notice Deployment-time constants. Every field is immutable in the hook; there is no setter.
struct Config {
    Currency currency0;
    Currency currency1;
    uint24 fee;
    int24 tickSpacing;
    bool numeraireIsToken1;
    uint32 epochLength; // max epoch length, seconds (delta t)
    uint32 dtMinObs; // floor for annualizing a_n, seconds (0 = no floor)
    uint32 twapWindow; // seconds
    uint32 cooldown; // seconds; blocks only a max-epoch settlement
    uint32 keeperDelay; // unused by v0.5 T_stress (kept so older configs still decode)
    uint32 blockTime; // seconds per block (converts N_check to time for T_stress)
    uint32 nCheck; // blocks between throttled collateral checks
    uint256 z; // stress multiplier, WAD
    uint256 bMin; // minimum half-width in log price, WAD
    uint256 sFloor; // WAD
    uint256 beta; // utilization-curve exponent (integer, > 1)
    uint256 gamma; // risk aversion, WAD
    uint256 ewmaW; // EWMA weight, WAD
    uint256 tipFeeShare; // tau_f, WAD
    uint256 tipMaxShare; // tau_max, WAD of vault value
    uint256 tipGasRebate; // g, numeraire units
    uint256 epsilon; // swap deviation bound vs TWAP, WAD
    uint256 maxSlippage; // recentering swap slippage bound, WAD
    uint256 cMinFallback; // WAD annual, used when the rate source is unset or fails
    int256 aBarSeed; // a_bar_0, WAD annual
    uint256 sigmaASeed; // initial std dev of epoch returns, WAD annual
    uint256 sigmaSeed; // volatility used until the oracle has history, WAD annual
    uint256 depositCap; // total numeraire cap (0 = none)
    IRateSource rateSource; // optional
}

/// @title LPTRX: an autonomous total return swap vault for Uniswap v4
/// @notice See the accompanying spec (Draft v0.5). No owner, no admin key, no pause.
contract LPTRXHook is BaseHook, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using OracleLib for OracleLib.Oracle;

    // ------------------------------------------------------------------ types

    enum Side {
        Fixed,
        Return
    }

    // ---------------------------------------------------------------- errors

    error WrongPool();
    error NotDue();
    error Reentrancy();
    error ZeroAmount();
    error FixedDepositsBlocked();
    error CapExceeded();
    error NotProcessed();
    error NothingToClaim();
    error InvalidConfig();
    error Overflow();
    error DonationsDisabled();

    // ---------------------------------------------------------------- events

    event EpochSettled(
        uint256 indexed epochId,
        uint256 netValue,
        uint256 holdValue,
        uint256 fixedLeg,
        uint256 returnPayout,
        uint256 tip
    );
    event EpochStarted(
        uint256 indexed epochId, int24 tickLower, int24 tickUpper, uint256 rate, uint256 fixedSide, uint256 returnSide
    );
    event DepositRequested(Side indexed side, address indexed user, uint256 indexed batch, uint256 assets);
    event RedeemRequested(Side indexed side, address indexed user, uint256 indexed batch, uint256 shares);

    // ------------------------------------------------------------- constants

    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant LN_TICK_WAD = 99_995_000_333_308;
    uint256 internal constant FIX = 0;
    uint256 internal constant RET = 1;
    /// A reference rate above this is treated as a failed read (50% a year).
    uint256 internal constant MAX_REF_RATE = 0.5e18;

    // ------------------------------------------------------------- immutables

    Currency internal immutable CUR0;
    Currency internal immutable CUR1;
    uint24 internal immutable FEE;
    int24 internal immutable SPACING;
    bool internal immutable NUM_IS_1;
    address internal immutable NUMERAIRE;
    bytes32 internal immutable POOL_ID;

    uint32 internal immutable EPOCH_LEN;
    uint32 internal immutable DT_MIN_OBS;
    uint32 internal immutable TWAP_WINDOW;
    uint32 internal immutable COOLDOWN;
    uint32 internal immutable N_CHECK;
    /// @dev Seconds added to remaining epoch time: TWAP window + cooldown + one N_check window.
    uint256 internal immutable T_EXTRA;
    uint256 internal immutable T_STRESS_WAD;

    uint256 internal immutable Z;
    uint256 internal immutable B_MIN;
    uint256 internal immutable S_FLOOR;
    uint256 internal immutable BETA;
    uint256 internal immutable GAMMA;
    uint256 internal immutable EWMA_W;
    uint256 internal immutable TIP_FEE_SHARE;
    uint256 internal immutable TIP_MAX_SHARE;
    uint256 internal immutable TIP_GAS_REBATE;
    uint256 internal immutable EPSILON;
    uint256 internal immutable MAX_SLIPPAGE;
    uint256 internal immutable C_MIN_FALLBACK;
    uint256 internal immutable SIGMA_SEED;
    uint256 internal immutable DEPOSIT_CAP;
    IRateSource internal immutable RATE_SOURCE;

    LPTRXShare public immutable fixedShare;
    LPTRXShare public immutable returnShare;

    // ---------------------------------------------------------------- storage

    Vault internal vault;
    uint64 public lastSettle;

    function epoch() external view returns (Epoch memory) {
        return vault.epoch;
    }
    mapping(uint256 => mapping(uint256 => mapping(address => uint256))) public depReq; // side => batch => user
    mapping(uint256 => mapping(uint256 => mapping(address => uint256))) public redReq;

    uint256 private _lock = 1;

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    // ------------------------------------------------------------ constructor

    constructor(IPoolManager pm, Config memory c) BaseHook(pm) {
        if (
            Currency.unwrap(c.currency0) == address(0) || Currency.unwrap(c.currency0) >= Currency.unwrap(c.currency1)
                || c.tickSpacing <= 0 || c.epochLength == 0 || c.twapWindow == 0 || c.nCheck == 0 || c.blockTime == 0
                || c.sFloor == 0 || c.sFloor >= WAD || c.maxSlippage == 0 || c.epsilon == 0 || c.beta < 2
                || c.ewmaW == 0 || c.ewmaW > WAD || c.z == 0 || c.sigmaSeed == 0
        ) revert InvalidConfig();

        CUR0 = c.currency0;
        CUR1 = c.currency1;
        FEE = c.fee;
        SPACING = c.tickSpacing;
        NUM_IS_1 = c.numeraireIsToken1;
        address numeraire = c.numeraireIsToken1 ? Currency.unwrap(c.currency1) : Currency.unwrap(c.currency0);
        NUMERAIRE = numeraire;
        POOL_ID = PoolId.unwrap(PoolKey(c.currency0, c.currency1, c.fee, c.tickSpacing, IHooks(address(this))).toId());

        EPOCH_LEN = c.epochLength;
        DT_MIN_OBS = c.dtMinObs;
        TWAP_WINDOW = c.twapWindow;
        COOLDOWN = c.cooldown;
        N_CHECK = c.nCheck;
        T_EXTRA = uint256(c.twapWindow) + c.cooldown + uint256(c.nCheck) * c.blockTime;
        T_STRESS_WAD = (uint256(c.epochLength) + T_EXTRA) * WAD / YEAR;

        Z = c.z;
        B_MIN = c.bMin;
        S_FLOOR = c.sFloor;
        BETA = c.beta;
        GAMMA = c.gamma;
        EWMA_W = c.ewmaW;
        TIP_FEE_SHARE = c.tipFeeShare;
        TIP_MAX_SHARE = c.tipMaxShare;
        TIP_GAS_REBATE = c.tipGasRebate;
        EPSILON = c.epsilon;
        MAX_SLIPPAGE = c.maxSlippage;
        C_MIN_FALLBACK = c.cMinFallback;
        SIGMA_SEED = c.sigmaSeed;
        DEPOSIT_CAP = c.depositCap;
        RATE_SOURCE = c.rateSource;

        vault.ledgers.aBar = c.aBarSeed;
        vault.ledgers.aVar = FixedPointMathLib.mulWad(c.sigmaASeed, c.sigmaASeed);

        uint8 dec = IERC20Min(numeraire).decimals();
        fixedShare = new LPTRXShare("LPTRX Fixed Side", "lptrxF", numeraire, dec, FIX);
        returnShare = new LPTRXShare("LPTRX Return Side", "lptrxR", numeraire, dec, RET);
    }

    // ------------------------------------------------------- hook permissions

    /// @dev beforeAdd/RemoveLiquidity stay off so other LPs can be rebalance counterparties. The vault
    ///      position is keyed to this contract. beforeDonate is on and reverts: a donation would be
    ///      fee growth and would inflate the swapped leg.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: true,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        if (PoolId.unwrap(key.toId()) != POOL_ID) revert WrongPool();
        vault.oracle.record(tick);
        return BaseHook.afterInitialize.selector;
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        if (PoolId.unwrap(key.toId()) != POOL_ID) revert WrongPool();
        (, int24 tick,,) = poolManager.getSlot0(PoolId.wrap(POOL_ID));
        vault.oracle.record(tick);

        Guard memory g = vault.guard;
        if (g.active && !g.earlyFlag) {
            int24 tw = vault.oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
            // Unthrottled: LP range exit, or TWAP outside the band centered on the frozen epoch-start mark.
            LPTRXFlow.Cfg memory cfg = _cfg();
            bool flag = tw < g.trigLower || tw >= g.trigUpper || LPTRXFlow.bandBreached(cfg, vault, tw);
            bool wrote;
            // s_live < s_0. Throttled. Not s_live < s_min(b).
            if (!flag && block.number >= uint256(g.lastCheckBlock) + N_CHECK) {
                g.lastCheckBlock = uint40(block.number);
                flag = LPTRXFlow.collateralBreached(cfg, vault);
                wrote = true;
            }
            if (flag) {
                g.earlyFlag = true;
                wrote = true;
            }
            if (wrote) vault.guard = g;
        }
        return (BaseHook.afterSwap.selector, 0);
    }

    function _beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert DonationsDisabled();
    }

    // ------------------------------------------------------- user entry points

    /// @notice Escrow numeraire now; shares are minted at the next epoch start at that NAV.
    function requestDeposit(Side side, uint256 assets) external nonReentrant {
        if (assets == 0) revert ZeroAmount();
        uint256 s = uint256(side);
        if (s == FIX && vault.ledgers.fixedBlocked) revert FixedDepositsBlocked();

        uint256 balBefore = IERC20Min(NUMERAIRE).balanceOf(address(this));
        SafeTransferLib.safeTransferFrom(NUMERAIRE, msg.sender, address(this), assets);
        assets = IERC20Min(NUMERAIRE).balanceOf(address(this)) - balBefore;

        if (DEPOSIT_CAP != 0) {
            if (
                vault.nav[FIX] + vault.nav[RET] + vault.depositQueued[FIX] + vault.depositQueued[RET] + assets
                    > DEPOSIT_CAP
            ) {
                revert CapExceeded();
            }
        }
        uint256 id = vault.ledgers.settleCount;
        vault.ledgers.escrow += assets;
        vault.depositQueued[s] += assets;
        depReq[s][id][msg.sender] += assets;
        vault.depRec[s][id].requested += assets;
        emit DepositRequested(side, msg.sender, id, assets);
    }

    /// @notice Burn shares now; they are redeemed at the next settlement's NAV (partial fills possible).
    function requestRedeem(Side side, uint256 shares) external nonReentrant {
        if (shares == 0) revert ZeroAmount();
        uint256 s = uint256(side);
        _share(s).burn(msg.sender, shares);
        uint256 id = vault.ledgers.settleCount;
        vault.redeemQueued[s] += shares;
        redReq[s][id][msg.sender] += shares;
        vault.redRec[s][id].requested += shares;
        emit RedeemRequested(side, msg.sender, id, shares);
    }

    /// @notice After batch `id` has settled: mint the shares you are owed and refund any unfilled deposit.
    function claimDeposit(Side side, uint256 id) external nonReentrant returns (uint256 sharesOut, uint256 refund) {
        if (id >= vault.ledgers.settleCount) revert NotProcessed();
        uint256 s = uint256(side);
        uint256 a = depReq[s][id][msg.sender];
        if (a == 0) revert NothingToClaim();
        delete depReq[s][id][msg.sender];

        DepRec memory r = vault.depRec[s][id];
        sharesOut = FullMath.mulDiv(a, r.sharesOut, r.requested);
        refund = FullMath.mulDiv(a, r.requested - r.filled, r.requested);

        if (sharesOut > 0) {
            vault.unminted[s] -= sharesOut;
            _share(s).mint(msg.sender, sharesOut, r.accAfter);
        }
        if (refund > 0) {
            vault.ledgers.escrow -= refund;
            SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, refund);
        }
    }

    /// @notice After batch `id` has settled: collect the numeraire for filled shares and get unfilled shares back.
    function claimRedeem(Side side, uint256 id) external nonReentrant returns (uint256 assetsOut, uint256 sharesBack) {
        if (id >= vault.ledgers.settleCount) revert NotProcessed();
        uint256 s = uint256(side);
        uint256 sh = redReq[s][id][msg.sender];
        if (sh == 0) revert NothingToClaim();
        delete redReq[s][id][msg.sender];

        RedRec memory r = vault.redRec[s][id];
        assetsOut = FullMath.mulDiv(sh, r.assets, r.requested);
        sharesBack = sh - FullMath.mulDiv(sh, r.filledShares, r.requested);

        if (sharesBack > 0) {
            vault.unminted[s] -= sharesBack;
            _share(s).mint(msg.sender, sharesBack, r.accBefore);
        }
        if (assetsOut > 0) {
            vault.ledgers.escrow -= assetsOut;
            SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, assetsOut);
        }
    }

    /// @notice Collect your pro rata share of Fixed Side redemptions forced by the cure ladder.
    function claimCure() external nonReentrant returns (uint256 amount) {
        amount = fixedShare.takeOwed(msg.sender);
        if (amount == 0) revert NothingToClaim();
        vault.ledgers.escrow -= amount;
        SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, amount);
    }

    /// @notice Permissionless: settle the epoch (when it ended, or early when triggered) and start the next one.
    function settleAndRecenter() external nonReentrant {
        if (!_eligible()) revert NotDue();
        poolManager.unlock(abi.encode(msg.sender));
    }

    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        _settleAndRecenter(abi.decode(data, (address)));
        return "";
    }

    // ------------------------------------------------------------------ views

    function canSettle() external view returns (bool) {
        return _eligible();
    }

    function navOf(uint256 side) external view returns (uint256) {
        return vault.nav[side];
    }

    function virtualSupplyOf(uint256 side) external view returns (uint256) {
        return _vs(side);
    }

    function fixedIndexNow() external view returns (uint256) {
        Epoch memory e = vault.epoch;
        if (!e.active) return vault.ledgers.fixedIndex;
        return e.indexStart + uint256(e.rate) * (block.timestamp - e.start) / YEAR;
    }

    function twapNow() external view returns (int24) {
        return vault.oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
    }

    function sigmaNow() external view returns (uint256) {
        return vault.oracle.sigmaAnnual(SIGMA_SEED, TWAP_WINDOW);
    }

    // ================================================================ settlement

    function _eligible() internal view returns (bool) {
        Epoch memory e = vault.epoch;
        if (!e.active) return vault.depositQueued[RET] > 0;
        Guard memory g = vault.guard;
        int24 tw = vault.oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
        LPTRXFlow.Cfg memory cfg = _cfg();
        // Range exit, frozen-mark band, and s_live < s_0 bypass the cooldown.
        if (
            g.earlyFlag || tw < g.trigLower || tw >= g.trigUpper || LPTRXFlow.bandBreached(cfg, vault, tw)
                || LPTRXFlow.collateralBreached(cfg, vault)
        ) {
            return true;
        }
        // Max epoch length is the only reason left, and the cooldown applies to it.
        if (block.timestamp < uint256(e.start) + EPOCH_LEN) return false;
        return block.timestamp >= uint256(lastSettle) + COOLDOWN;
    }

    function _settleAndRecenter(address keeper) internal {
        (int24 twapTick, uint160 twapSqrt) = _twap();

        LPTRXFlow.boundary(_cfg(), vault, keeper, twapTick, twapSqrt);

        (, int24 spotTick) = _spot();
        vault.oracle.record(spotTick); // the hook's own swaps do not trigger its callbacks
        lastSettle = uint64(block.timestamp);
    }

    function _spot() internal view returns (uint160 sqrtP, int24 tick) {
        (sqrtP, tick,,) = poolManager.getSlot0(PoolId.wrap(POOL_ID));
    }

    function _twap() internal view returns (int24 t, uint160 sqrtP) {
        t = vault.oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
        sqrtP = TickMath.getSqrtPriceAtTick(t);
    }

    function _cfg() internal view returns (LPTRXFlow.Cfg memory) {
        return LPTRXFlow.Cfg({
            pm: poolManager,
            key: PoolKey(CUR0, CUR1, FEE, SPACING, IHooks(address(this))),
            poolId: POOL_ID,
            numIs1: NUM_IS_1,
            numeraire: NUMERAIRE,
            cur0: Currency.unwrap(CUR0),
            cur1: Currency.unwrap(CUR1),
            epochLen: EPOCH_LEN,
            dtMinObs: DT_MIN_OBS,
            twapWindow: TWAP_WINDOW,
            tExtra: T_EXTRA,
            tStress: T_STRESS_WAD,
            z: Z,
            beta: BETA,
            ewmaW: EWMA_W,
            tipFee: TIP_FEE_SHARE,
            tipMax: TIP_MAX_SHARE,
            tipGas: TIP_GAS_REBATE,
            epsilon: EPSILON,
            slippage: MAX_SLIPPAGE,
            gamma: GAMMA,
            cMinFallback: C_MIN_FALLBACK,
            sigmaSeed: SIGMA_SEED,
            maxRef: MAX_REF_RATE,
            spacing: SPACING,
            bMin: B_MIN,
            sFloor: S_FLOOR,
            rate: RATE_SOURCE,
            fixedShare: fixedShare,
            returnShare: returnShare
        });
    }

    function _share(uint256 side) internal view returns (LPTRXShare) {
        return side == FIX ? fixedShare : returnShare;
    }

    /// @dev Minted supply + shares owed to claimants + shares burned awaiting redemption.
    function _vs(uint256 side) internal view returns (uint256) {
        return _share(side).totalSupply() + vault.unminted[side] + vault.redeemQueued[side];
    }

    function _toAssets(uint256 side, uint256 shares) internal view returns (uint256) {
        return shares * (vault.nav[side] + 1) / (_vs(side) + 1);
    }
}
