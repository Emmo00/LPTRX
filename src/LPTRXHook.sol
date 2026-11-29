// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@uniswap/v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {FixedPoint128} from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

import {IRateSource} from "./interfaces/IRateSource.sol";
import {LPTRXShare} from "./LPTRXShare.sol";
import {LPTRXMath} from "./libraries/LPTRXMath.sol";
import {OracleLib} from "./libraries/OracleLib.sol";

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
    uint32 twapWindow; // seconds
    uint32 cooldown; // seconds, applies to early settlement only
    uint32 keeperDelay; // longest expected keeper delay, seconds (part of T_stress)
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
/// @notice See the accompanying spec (Draft v0.3). No owner, no admin key, no pause.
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

    struct Epoch {
        bool active;
        uint64 start;
        int24 tickLower; // pool ticks
        int24 tickUpper;
        uint128 liquidity;
        uint128 base0; // hold baseline (x_0, y_0) as currency0/currency1 amounts
        uint128 base1;
        uint128 dF; // side values at epoch start (numeraire)
        uint128 dR;
        uint64 rate; // c, WAD annual
        uint256 indexStart; // fixed-leg index at epoch start
    }

    /// @dev Everything afterSwap needs, packed in one slot.
    struct Guard {
        int24 trigLower; // pool ticks: TWAP outside [trigLower, trigUpper) = position range exit
        int24 trigUpper;
        uint40 lastCheckBlock;
        bool earlyFlag;
        bool active;
        uint64 cMaxDt; // c_max * dt for the epoch, WAD
    }

    struct DepRec {
        uint256 requested;
        uint256 filled;
        uint256 sharesOut;
        uint256 accAfter;
    }

    struct RedRec {
        uint256 requested; // shares
        uint256 filledShares;
        uint256 assets; // numeraire paid for the filled shares
        uint256 accBefore;
    }

    struct Params {
        uint256 sigma;
        uint256 sTicks;
        uint256 cMin;
        uint256 cMax;
        uint256 cMaxDt;
        uint256 s0;
        int24 centerP;
    }

    struct Plan {
        uint256 reqRedF;
        uint256 reqRedR;
        uint256 redF;
        uint256 redR;
        uint256 cure;
        uint256 tip;
        uint256 depF;
        uint256 depR;
        bool blocked;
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

    // ---------------------------------------------------------------- events

    event EpochSettled(
        uint256 indexed epochId,
        uint256 netValue,
        uint256 holdValue,
        uint256 fixedLeg,
        uint256 returnPayout,
        uint256 fixedPayout,
        uint256 tip,
        address keeper
    );
    event EpochStarted(uint256 indexed epochId, int24 tickLower, int24 tickUpper, uint256 rate, uint256 fixedSide, uint256 returnSide);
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
    uint32 internal immutable TWAP_WINDOW;
    uint32 internal immutable COOLDOWN;
    uint32 internal immutable N_CHECK;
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

    OracleLib.Oracle internal oracle;
    Epoch public epoch;
    Guard public guard;
    uint256 public fixedIndex; // I_t, cumulative c * dt / year (WAD)
    uint256 public epochId;
    uint64 public lastSettle;
    int256 public aBar; // EWMA of annualized epoch net LP return (WAD)
    uint256 public aVar; // EWMA variance of the same (WAD)
    bool public fixedBlocked;

    uint256[2] public nav; // side NAV in numeraire as of the last settlement
    uint256[2] public unminted; // shares owed to claimants but not yet minted
    uint256[2] public redeemQueued; // shares burned and waiting for the next settlement
    uint256[2] public depositQueued; // numeraire escrowed for the next settlement
    uint256 public escrow; // numeraire held for users (queued deposits, unclaimed proceeds)
    uint256 public settleCount; // id of the batch currently collecting requests

    mapping(uint256 => mapping(uint256 => DepRec)) public depRec; // side => batch
    mapping(uint256 => mapping(uint256 => RedRec)) public redRec;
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
        POOL_ID = PoolId.unwrap(
            PoolKey(c.currency0, c.currency1, c.fee, c.tickSpacing, IHooks(address(this))).toId()
        );

        EPOCH_LEN = c.epochLength;
        TWAP_WINDOW = c.twapWindow;
        COOLDOWN = c.cooldown;
        N_CHECK = c.nCheck;
        T_STRESS_WAD = (uint256(c.epochLength) + c.keeperDelay + uint256(c.nCheck) * c.blockTime) * WAD / YEAR;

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

        aBar = c.aBarSeed;
        aVar = FixedPointMathLib.mulWad(c.sigmaASeed, c.sigmaASeed);

        uint8 dec = IERC20Min(numeraire).decimals();
        fixedShare = new LPTRXShare("LPTRX Fixed Side", "lptrxF", numeraire, dec, FIX);
        returnShare = new LPTRXShare("LPTRX Return Side", "lptrxR", numeraire, dec, RET);
    }

    // ------------------------------------------------------- hook permissions

    /// @dev The spec lists beforeAdd/RemoveLiquidity guards. On an open pool they are redundant by
    ///      construction: the vault's position is keyed to this contract, only this contract can
    ///      modify it, and its own calls bypass its callbacks. They are therefore not enabled.
    ///      afterInitialize binds the hook to the single configured pool and seeds the oracle.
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
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        if (PoolId.unwrap(key.toId()) != POOL_ID) revert WrongPool();
        oracle.record(tick);
        return BaseHook.afterInitialize.selector;
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        if (PoolId.unwrap(key.toId()) != POOL_ID) revert WrongPool();
        (, int24 tick,,) = poolManager.getSlot0(PoolId.wrap(POOL_ID));
        oracle.record(tick);

        Guard memory g = guard;
        if (g.active && !g.earlyFlag) {
            int24 tw = oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
            // Primary trigger: TWAP leaves the position range. Cheap, never throttled.
            bool flag = tw < g.trigLower || tw >= g.trigUpper;
            bool wrote;
            // Independent trigger: live Return Side collateral below the current s_0. Throttled.
            if (!flag && block.number >= uint256(g.lastCheckBlock) + N_CHECK) {
                g.lastCheckBlock = uint40(block.number);
                flag = _collateralBreached(tw, g.cMaxDt);
                wrote = true;
            }
            if (flag) {
                g.earlyFlag = true;
                wrote = true;
            }
            if (wrote) guard = g;
        }
        return (BaseHook.afterSwap.selector, 0);
    }

    // ------------------------------------------------------- user entry points

    /// @notice Escrow numeraire now; shares are minted at the next epoch start at that NAV.
    function requestDeposit(Side side, uint256 assets) external nonReentrant {
        if (assets == 0) revert ZeroAmount();
        uint256 s = uint256(side);
        if (s == FIX && fixedBlocked) revert FixedDepositsBlocked();

        uint256 balBefore = IERC20Min(NUMERAIRE).balanceOf(address(this));
        SafeTransferLib.safeTransferFrom(NUMERAIRE, msg.sender, address(this), assets);
        assets = IERC20Min(NUMERAIRE).balanceOf(address(this)) - balBefore;

        if (DEPOSIT_CAP != 0) {
            if (nav[FIX] + nav[RET] + depositQueued[FIX] + depositQueued[RET] + assets > DEPOSIT_CAP) {
                revert CapExceeded();
            }
        }
        uint256 id = settleCount;
        escrow += assets;
        depositQueued[s] += assets;
        depReq[s][id][msg.sender] += assets;
        depRec[s][id].requested += assets;
        emit DepositRequested(side, msg.sender, id, assets);
    }

    /// @notice Burn shares now; they are redeemed at the next settlement's NAV (partial fills possible).
    function requestRedeem(Side side, uint256 shares) external nonReentrant {
        if (shares == 0) revert ZeroAmount();
        uint256 s = uint256(side);
        _share(s).burn(msg.sender, shares);
        uint256 id = settleCount;
        redeemQueued[s] += shares;
        redReq[s][id][msg.sender] += shares;
        redRec[s][id].requested += shares;
        emit RedeemRequested(side, msg.sender, id, shares);
    }

    /// @notice After batch `id` has settled: mint the shares you are owed and refund any unfilled deposit.
    function claimDeposit(Side side, uint256 id) external nonReentrant returns (uint256 sharesOut, uint256 refund) {
        if (id >= settleCount) revert NotProcessed();
        uint256 s = uint256(side);
        uint256 a = depReq[s][id][msg.sender];
        if (a == 0) revert NothingToClaim();
        delete depReq[s][id][msg.sender];

        DepRec memory r = depRec[s][id];
        sharesOut = FullMath.mulDiv(a, r.sharesOut, r.requested);
        refund = FullMath.mulDiv(a, r.requested - r.filled, r.requested);

        if (sharesOut > 0) {
            unminted[s] -= sharesOut;
            _share(s).mint(msg.sender, sharesOut, r.accAfter);
        }
        if (refund > 0) {
            escrow -= refund;
            SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, refund);
        }
    }

    /// @notice After batch `id` has settled: collect the numeraire for filled shares and get unfilled shares back.
    function claimRedeem(Side side, uint256 id) external nonReentrant returns (uint256 assetsOut, uint256 sharesBack) {
        if (id >= settleCount) revert NotProcessed();
        uint256 s = uint256(side);
        uint256 sh = redReq[s][id][msg.sender];
        if (sh == 0) revert NothingToClaim();
        delete redReq[s][id][msg.sender];

        RedRec memory r = redRec[s][id];
        assetsOut = FullMath.mulDiv(sh, r.assets, r.requested);
        sharesBack = sh - FullMath.mulDiv(sh, r.filledShares, r.requested);

        if (sharesBack > 0) {
            unminted[s] -= sharesBack;
            _share(s).mint(msg.sender, sharesBack, r.accBefore);
        }
        if (assetsOut > 0) {
            escrow -= assetsOut;
            SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, assetsOut);
        }
    }

    /// @notice Collect your pro rata share of Fixed Side redemptions forced by the cure ladder.
    function claimCure() external nonReentrant returns (uint256 amount) {
        amount = fixedShare.takeOwed(msg.sender);
        if (amount == 0) revert NothingToClaim();
        escrow -= amount;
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
        return nav[side];
    }

    function virtualSupplyOf(uint256 side) external view returns (uint256) {
        return _vs(side);
    }

    function fixedIndexNow() external view returns (uint256) {
        Epoch memory e = epoch;
        if (!e.active) return fixedIndex;
        return e.indexStart + uint256(e.rate) * (block.timestamp - e.start) / YEAR;
    }

    function twapNow() external view returns (int24) {
        return oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
    }

    function sigmaNow() external view returns (uint256) {
        return oracle.sigmaAnnual(SIGMA_SEED, TWAP_WINDOW);
    }

    // ================================================================ settlement

    function _eligible() internal view returns (bool) {
        Epoch memory e = epoch;
        if (!e.active) return depositQueued[RET] > 0;
        if (block.timestamp >= uint256(e.start) + EPOCH_LEN) return true;
        // Early settlement: cooldown applies here only.
        if (block.timestamp < uint256(lastSettle) + COOLDOWN) return false;
        Guard memory g = guard;
        if (g.earlyFlag) return true;
        int24 tw = oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
        if (tw < g.trigLower || tw >= g.trigUpper) return true;
        return _collateralBreached(tw, g.cMaxDt); // always a fresh, unthrottled check
    }

    function _settleAndRecenter(address keeper) internal {
        Epoch memory e = epoch;
        (int24 twapTick, uint160 twapSqrt) = _twap();

        uint256 tip = e.active ? _closeEpoch(e, twapSqrt, keeper) : 0;
        Params memory q = _params(twapTick);
        Plan memory p = _makePlan(q, tip);
        _execute(p, keeper, twapTick, twapSqrt);
        _startEpoch(q, twapTick, twapSqrt);

        (, int24 spotTick) = _spot();
        oracle.record(spotTick); // the hook's own swaps do not trigger its callbacks
        lastSettle = uint64(block.timestamp);
    }

    /// @dev Removes the position and runs the settlement waterfall at the TWAP.
    ///      W is the vault's actual holdings valued at the TWAP, net of the keeper tip; the swapped
    ///      leg is A = W - H, which equals fees - tip - IL. Then
    ///          K     = D_F * (I_T - I_0)
    ///          Phi_R = max(0, s_R * H + A - K) = max(0, W - s_F * H - K)
    ///          Phi_F = W - Phi_R
    function _closeEpoch(Epoch memory e, uint160 twapSqrt, address keeper) internal returns (uint256 tip) {
        (uint256 f0, uint256 f1) = _removePosition(e);
        (uint256 h0, uint256 h1) = _holdings();

        uint256 wGross = LPTRXMath.value(h0, h1, twapSqrt, NUM_IS_1);
        uint256 feeVal = LPTRXMath.value(f0, f1, twapSqrt, NUM_IS_1);
        // tip = min(tau_max * W, max(g, tau_f * F))
        tip = _min(
            FixedPointMathLib.mulWad(TIP_MAX_SHARE, wGross),
            _max(TIP_GAS_REBATE, FixedPointMathLib.mulWad(TIP_FEE_SHARE, feeVal))
        );
        if (tip > wGross) tip = wGross;
        uint256 w = wGross - tip;

        uint256 h = LPTRXMath.value(e.base0, e.base1, twapSqrt, NUM_IS_1);
        uint256 elapsed = block.timestamp - e.start;

        uint256 newIndex = e.indexStart + uint256(e.rate) * elapsed / YEAR;
        fixedIndex = newIndex;
        uint256 k = uint256(e.dF) * (newIndex - e.indexStart) / WAD;

        uint256 w0 = uint256(e.dF) + e.dR;
        uint256 holdF = FullMath.mulDiv(e.dF, h, w0);
        uint256 phiR = w > holdF + k ? w - holdF - k : 0;
        nav[RET] = phiR;
        nav[FIX] = w - phiR;

        _updateStats(int256(w) - int256(h), w0, elapsed);
        epochId++;
        emit EpochSettled(epochId, w, h, k, phiR, w - phiR, tip, keeper);
    }

    /// @dev EWMA of annualized net LP return and of its variance (drives c_max = a_bar - gamma * sigma_a).
    function _updateStats(int256 a, uint256 w0, uint256 elapsed) internal {
        if (elapsed == 0 || w0 == 0) return;
        int256 aN = a * int256(WAD) * int256(YEAR) / (int256(w0) * int256(elapsed));
        int256 diff = aN - aBar;
        aBar = aBar + diff * int256(EWMA_W) / int256(WAD);
        uint256 d2 = uint256(diff * diff / int256(WAD));
        aVar = FixedPointMathLib.mulWad(WAD - EWMA_W, aVar + FixedPointMathLib.mulWad(EWMA_W, d2));
    }

    /// @dev Next-epoch parameters from the current oracle and rate state.
    function _params(int24 twapTick) internal view returns (Params memory q) {
        q.sigma = oracle.sigmaAnnual(SIGMA_SEED, TWAP_WINDOW);
        q.sTicks = LPTRXMath.stressTicks(Z, q.sigma, T_STRESS_WAD);
        q.cMin = _cMin();
        q.cMax = _cMax(q.cMin);
        q.cMaxDt = q.cMax * EPOCH_LEN / YEAR;
        q.centerP = LPTRXMath.centerTick(twapTick, NUM_IS_1, SPACING);
        q.s0 = LPTRXMath.hardLimit(_rp(), q.centerP, q.sTicks, q.cMaxDt);
    }

    /// @dev Decide redemptions, deposits and the cure ladder for this boundary.
    ///      Return Side redemptions are partially filled so s_R stays >= s_0. Queued Return Side
    ///      deposits count toward s_R (ladder step 1); the range widens to full range in
    ///      _startEpoch (step 2); any Fixed Side excess above D_F_max is redeemed pro rata (step 3).
    function _makePlan(Params memory q, uint256 tip) internal view returns (Plan memory p) {
        p.tip = tip;
        uint256 nF = nav[FIX];
        uint256 nR = nav[RET];

        p.reqRedF = _min(nF, _toAssets(FIX, redeemQueued[FIX]));
        p.reqRedR = _min(nR, _toAssets(RET, redeemQueued[RET]));
        p.redF = p.reqRedF;

        uint256 df1 = nF - p.redF;
        uint256 drAvail = nR + depositQueued[RET];
        uint256 drMin = q.s0 >= WAD ? type(uint256).max : FullMath.mulDiv(df1, q.s0, WAD - q.s0);
        uint256 maxRedR = drAvail > drMin ? drAvail - drMin : 0;
        p.redR = _min(p.reqRedR, maxRedR);
        p.depR = depositQueued[RET];

        uint256 dr1 = nR - p.redR + p.depR;
        uint256 dfMax = q.s0 >= WAD ? 0 : FullMath.mulDiv(dr1, WAD - q.s0, q.s0);
        if (df1 > dfMax) {
            p.cure = df1 - dfMax;
            p.blocked = true; // no new Fixed Side deposits until s_R >= s_0 again
        } else {
            p.depF = _min(depositQueued[FIX], dfMax - df1);
        }
    }

    /// @dev Liquidates just enough base for payouts, scales fills if liquidity falls short,
    ///      socializes any liquidation slippage across existing claimants, and records all queue results.
    function _execute(Plan memory p, address keeper, int24 twapTick, uint160 twapSqrt) internal {
        (uint256 h0, uint256 h1) = _holdings();
        uint256 inflow = p.depF + p.depR;
        uint256 need = p.tip + p.redF + p.redR + p.cure;
        uint256 hNum = NUM_IS_1 ? h1 : h0;

        if (need > hNum + inflow) {
            _liquidate(need - hNum - inflow, twapTick, twapSqrt);
            (h0, h1) = _holdings();
            hNum = NUM_IS_1 ? h1 : h0;
        }

        uint256 avail = hNum + inflow;
        if (avail < need) {
            uint256 forced = p.tip + p.cure;
            if (avail <= forced) {
                p.redF = 0;
                p.redR = 0;
                p.tip = _min(p.tip, avail);
                p.cure = avail - p.tip;
            } else {
                uint256 room = avail - forced;
                uint256 reds = p.redF + p.redR;
                p.redF = p.redF * room / reds;
                p.redR = p.redR * room / reds;
            }
        }

        uint256 fillF = p.reqRedF == 0 ? 0 : FullMath.mulDiv(p.redF, WAD, p.reqRedF);
        uint256 fillR = p.reqRedR == 0 ? 0 : FullMath.mulDiv(p.redR, WAD, p.reqRedR);

        uint256 exF = nav[FIX] - p.redF - p.cure;
        uint256 exR = nav[RET] - p.redR;
        {
            // Pro rata haircut if liquidation slippage left the vault short of existing claims.
            uint256 claims = p.redF + p.redR + p.cure + exF + exR;
            uint256 vv = LPTRXMath.value(h0, h1, twapSqrt, NUM_IS_1);
            uint256 pool = vv > p.tip ? vv - p.tip : 0;
            if (claims > 0 && pool < claims) {
                uint256 rho = FullMath.mulDiv(pool, WAD, claims);
                p.redF = p.redF * rho / WAD;
                p.redR = p.redR * rho / WAD;
                p.cure = p.cure * rho / WAD;
                exF = exF * rho / WAD;
                exR = exR * rho / WAD;
            }
        }

        escrow += p.redF + p.redR + p.cure;
        _recordRedeem(FIX, p.redF, fillF);
        _recordRedeem(RET, p.redR, fillR);
        nav[FIX] = exF;
        nav[RET] = exR;
        if (p.cure > 0) fixedShare.creditCure(p.cure, fixedShare.totalSupply() + unminted[FIX]);

        _recordDeposit(FIX, p.depF);
        _recordDeposit(RET, p.depR);
        fixedBlocked = p.blocked;
        settleCount++;

        if (p.tip > 0) SafeTransferLib.safeTransfer(NUMERAIRE, keeper, p.tip);
    }

    function _recordRedeem(uint256 side, uint256 assets, uint256 fillWad) internal {
        uint256 q = redeemQueued[side];
        RedRec storage r = redRec[side][settleCount];
        uint256 filled = q * fillWad / WAD;
        r.filledShares = filled;
        r.assets = assets;
        r.accBefore = _share(side).accPerShare();
        unminted[side] += q - filled; // unfilled shares are re-minted on claim
        redeemQueued[side] = 0;
    }

    function _recordDeposit(uint256 side, uint256 filled) internal {
        uint256 sh;
        if (filled > 0) {
            sh = filled * (_share(side).totalSupply() + unminted[side] + 1) / (nav[side] + 1);
            if (sh == 0) filled = 0; // dust: leave it in escrow for a refund
        }
        DepRec storage r = depRec[side][settleCount];
        r.filled = filled;
        r.sharesOut = sh;
        r.accAfter = _share(side).accPerShare();
        unminted[side] += sh;
        nav[side] += filled;
        escrow -= filled;
        depositQueued[side] = 0;
    }

    // ================================================================ new epoch

    function _startEpoch(Params memory q, int24 twapTick, uint160 twapSqrt) internal {
        uint256 dF = nav[FIX];
        uint256 dR = nav[RET];
        uint256 w0 = dF + dR;
        if (w0 == 0 || dR == 0) {
            delete epoch;
            delete guard;
            return;
        }

        // Fixed rate from the utilization curve: c(u) = c_max - (c_max - c_min) * u^beta
        uint256 dfMax = q.s0 >= WAD ? 0 : FullMath.mulDiv(dR, WAD - q.s0, q.s0);
        uint256 u = dfMax == 0 ? WAD : _min(WAD, FullMath.mulDiv(dF, WAD, dfMax));
        uint256 c = q.cMax - FullMath.mulDiv(q.cMax - q.cMin, FixedPointMathLib.rpow(u, BETA, WAD), WAD);

        uint256 sR = FullMath.mulDiv(dR, WAD, w0);
        (int24 loP, int24 hiP,,) = LPTRXMath.solveRange(_rp(), q.centerP, sR, q.sTicks, q.cMaxDt);
        (int24 tl, int24 tu) = LPTRXMath.poolRange(loP, hiP, NUM_IS_1);

        (uint128 liq, uint256 b0, uint256 b1) = _openPosition(tl, tu, twapTick, twapSqrt);

        epoch = Epoch({
            active: true,
            start: uint64(block.timestamp),
            tickLower: tl,
            tickUpper: tu,
            liquidity: liq,
            base0: _u128(b0),
            base1: _u128(b1),
            dF: _u128(dF),
            dR: _u128(dR),
            rate: _u64(c),
            indexStart: fixedIndex
        });
        _setGuard(q, tl, tu);
        emit EpochStarted(epochId + 1, tl, tu, c, dF, dR);
    }

    /// @dev Early-settlement trigger band = the position range itself. The collateral check is a
    ///      separate, independent trigger (see _collateralBreached).
    function _setGuard(Params memory q, int24 tl, int24 tu) internal {
        guard = Guard({
            trigLower: tl,
            trigUpper: tu,
            lastCheckBlock: uint40(block.number),
            earlyFlag: false,
            active: true,
            cMaxDt: _u64(q.cMaxDt)
        });
    }

    /// @dev Baseline (x_0, y_0) is the vault's holdings at the TWAP before the rebalancing swap, so the
    ///      swap cost reduces A for the new epoch. The swap only runs within the epsilon / slippage bounds.
    function _openPosition(int24 tl, int24 tu, int24 twapTick, uint160 twapSqrt)
        internal
        returns (uint128 liq, uint256 b0, uint256 b1)
    {
        (b0, b1) = _holdings();
        uint160 sA = TickMath.getSqrtPriceAtTick(tl);
        uint160 sB = TickMath.getSqrtPriceAtTick(tu);

        (bool zeroForOne, uint256 amountIn) = LPTRXMath.rebalanceSwap(b0, b1, twapSqrt, sA, sB, NUM_IS_1);
        if (amountIn > 0) _boundedSwap(zeroForOne, amountIn, twapTick);

        (uint256 h0, uint256 h1) = _holdings();
        (uint160 spot,,,) = poolManager.getSlot0(PoolId.wrap(POOL_ID));
        liq = LiquidityAmounts.getLiquidityForAmounts(spot, sA, sB, h0, h1);
        liq -= liq / 1_000_000; // headroom: v4 rounds owed amounts up when adding liquidity
        if (liq > 0) {
            poolManager.modifyLiquidity(
                _key(),
                ModifyLiquidityParams({
                    tickLower: tl,
                    tickUpper: tu,
                    liquidityDelta: int256(uint256(liq)),
                    salt: bytes32(0)
                }),
                ""
            );
            _resolve();
        }
    }

    // ============================================================ pool plumbing

    function _removePosition(Epoch memory e) internal returns (uint256 f0, uint256 f1) {
        if (e.liquidity == 0) return (0, 0);
        (, BalanceDelta fees) = poolManager.modifyLiquidity(
            _key(),
            ModifyLiquidityParams({
                tickLower: e.tickLower,
                tickUpper: e.tickUpper,
                liquidityDelta: -int256(uint256(e.liquidity)),
                salt: bytes32(0)
            }),
            ""
        );
        _resolve();
        int128 a0 = fees.amount0();
        int128 a1 = fees.amount1();
        f0 = a0 > 0 ? uint256(uint128(a0)) : 0;
        f1 = a1 > 0 ? uint256(uint128(a1)) : 0;
    }

    /// @dev Exact-input swap through the pool, only when spot is within epsilon of the TWAP, with a
    ///      price limit at (epsilon + slippage) from the TWAP so a thin pool fills partially, never at a bad price.
    function _boundedSwap(bool zeroForOne, uint256 amountIn, int24 twapTick) internal {
        (, int24 spotTick) = _spot();
        int256 d = int256(spotTick) - int256(twapTick);
        if (d < 0) d = -d;
        if (uint256(d) * LN_TICK_WAD > EPSILON) return;

        (uint256 h0, uint256 h1) = _holdings();
        uint256 bal = zeroForOne ? h0 : h1;
        if (amountIn > bal) amountIn = bal;
        if (amountIn == 0) return;

        int256 band = int256(LPTRXMath.ticksFor(EPSILON + MAX_SLIPPAGE));
        int256 lt = int256(twapTick) + (zeroForOne ? -band : band);
        if (lt < int256(TickMath.MIN_TICK) + 1) lt = int256(TickMath.MIN_TICK) + 1;
        if (lt > int256(TickMath.MAX_TICK) - 1) lt = int256(TickMath.MAX_TICK) - 1;

        poolManager.swap(
            _key(),
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(int24(lt))
            }),
            ""
        );
        _resolve();
    }

    /// @dev Sell base for `short` numeraire (plus the slippage allowance).
    function _liquidate(uint256 short, int24 twapTick, uint160 twapSqrt) internal {
        uint256 numWanted = FixedPointMathLib.mulWad(short, WAD + MAX_SLIPPAGE);
        uint256 baseIn = LPTRXMath.numeraireToBase(numWanted, twapSqrt, NUM_IS_1);
        _boundedSwap(NUM_IS_1, baseIn, twapTick); // base is currency0 iff numeraire is currency1
    }

    /// @dev Flash-accounting settlement: take what the pool owes the hook, pay what the hook owes.
    function _resolve() internal {
        _resolveCurrency(CUR0);
        _resolveCurrency(CUR1);
    }

    function _resolveCurrency(Currency cur) internal {
        int256 d = poolManager.currencyDelta(address(this), cur);
        if (d > 0) {
            poolManager.take(cur, address(this), uint256(d));
        } else if (d < 0) {
            poolManager.sync(cur);
            SafeTransferLib.safeTransfer(Currency.unwrap(cur), address(poolManager), uint256(-d));
            poolManager.settle();
        }
    }

    // ================================================================== helpers

    function _key() internal view returns (PoolKey memory) {
        return PoolKey(CUR0, CUR1, FEE, SPACING, IHooks(address(this)));
    }

    function _rp() internal view returns (LPTRXMath.RangeParams memory) {
        return LPTRXMath.RangeParams({spacing: SPACING, numIs1: NUM_IS_1, bMin: B_MIN, sFloor: S_FLOOR});
    }

    function _spot() internal view returns (uint160 sqrtP, int24 tick) {
        (sqrtP, tick,,) = poolManager.getSlot0(PoolId.wrap(POOL_ID));
    }

    function _twap() internal view returns (int24 t, uint160 sqrtP) {
        t = oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
        sqrtP = TickMath.getSqrtPriceAtTick(t);
    }

    /// @dev Vault-owned token balances: everything the hook holds except numeraire escrowed for users.
    function _holdings() internal view returns (uint256 h0, uint256 h1) {
        h0 = IERC20Min(Currency.unwrap(CUR0)).balanceOf(address(this));
        h1 = IERC20Min(Currency.unwrap(CUR1)).balanceOf(address(this));
        if (NUM_IS_1) h1 -= escrow;
        else h0 -= escrow;
    }

    /// @dev s_0 recomputed with the current volatility estimate around the current TWAP.
    function _hardLimitNow(int24 twapTick, uint256 cMaxDt) internal view returns (uint256) {
        uint256 sigma = oracle.sigmaAnnual(SIGMA_SEED, TWAP_WINDOW);
        uint256 sTicks = LPTRXMath.stressTicks(Z, sigma, T_STRESS_WAD);
        int24 center = LPTRXMath.centerTick(twapTick, NUM_IS_1, SPACING);
        return LPTRXMath.hardLimit(_rp(), center, sTicks, cMaxDt);
    }

    /// @dev Live Return Side collateral against the current hold benchmark:
    ///          s_R,live = Phi_R,live / H(P_twap)
    ///      where Phi_R,live = max(0, W_live - s_F * H - K_accrued) and W_live is the position valued at
    ///      the TWAP, plus uncollected fees (from fee growth inside the range), plus idle holdings.
    ///      At epoch start this equals the epoch's s_R, and it falls as impermanent loss accrues.
    function _liveReturnShare(int24 twapTick) internal view returns (uint256) {
        Epoch memory e = epoch;
        uint160 sqrtTw = TickMath.getSqrtPriceAtTick(twapTick);
        uint256 h = LPTRXMath.value(e.base0, e.base1, sqrtTw, NUM_IS_1);
        if (h == 0) return 0;

        (uint256 p0, uint256 p1) = LiquidityAmounts.getAmountsForLiquidity(
            sqrtTw, TickMath.getSqrtPriceAtTick(e.tickLower), TickMath.getSqrtPriceAtTick(e.tickUpper), e.liquidity
        );
        (uint256 f0, uint256 f1) = _pendingFees(e);
        (uint256 i0, uint256 i1) = _holdings();
        uint256 w = LPTRXMath.value(p0 + f0 + i0, p1 + f1 + i1, sqrtTw, NUM_IS_1);

        uint256 w0 = uint256(e.dF) + e.dR;
        uint256 k = uint256(e.dF) * uint256(e.rate) * (block.timestamp - e.start) / YEAR / WAD;
        uint256 owedToFixed = FullMath.mulDiv(e.dF, h, w0) + k;
        uint256 phiR = w > owedToFixed ? w - owedToFixed : 0;
        return FullMath.mulDiv(phiR, WAD, h);
    }

    /// @dev Uncollected fees of the vault position, read from fee growth inside the range.
    function _pendingFees(Epoch memory e) internal view returns (uint256 f0, uint256 f1) {
        if (e.liquidity == 0) return (0, 0);
        PoolId id = PoolId.wrap(POOL_ID);
        (uint256 g0, uint256 g1) = poolManager.getFeeGrowthInside(id, e.tickLower, e.tickUpper);
        (, uint256 last0, uint256 last1) =
            poolManager.getPositionInfo(id, address(this), e.tickLower, e.tickUpper, bytes32(0));
        unchecked {
            // fee growth counters are allowed to wrap
            f0 = FullMath.mulDiv(g0 - last0, e.liquidity, FixedPoint128.Q128);
            f1 = FullMath.mulDiv(g1 - last1, e.liquidity, FixedPoint128.Q128);
        }
    }

    /// @dev True when live collateral has fallen below the hard limit s_0 recomputed with current volatility.
    function _collateralBreached(int24 twapTick, uint256 cMaxDt) internal view returns (bool) {
        return _hardLimitNow(twapTick, cMaxDt) > _liveReturnShare(twapTick);
    }

    /// @dev c_min: the reference rate if the source answers sanely, else the immutable fallback.
    function _cMin() internal view returns (uint256 r) {
        r = C_MIN_FALLBACK;
        if (address(RATE_SOURCE) != address(0)) {
            try RATE_SOURCE.currentRate{gas: 100_000}() returns (uint256 x) {
                if (x <= MAX_REF_RATE) r = x;
            } catch {}
        }
    }

    /// @dev c_max = a_bar - gamma * sigma_a, never below c_min.
    function _cMax(uint256 cMin) internal view returns (uint256) {
        uint256 sigmaA = FixedPointMathLib.sqrtWad(aVar);
        int256 raw = aBar - int256(FixedPointMathLib.mulWad(GAMMA, sigmaA));
        return raw > int256(cMin) ? uint256(raw) : cMin;
    }

    function _share(uint256 side) internal view returns (LPTRXShare) {
        return side == FIX ? fixedShare : returnShare;
    }

    /// @dev Minted supply + shares owed to claimants + shares burned awaiting redemption.
    function _vs(uint256 side) internal view returns (uint256) {
        return _share(side).totalSupply() + unminted[side] + redeemQueued[side];
    }

    function _toAssets(uint256 side, uint256 shares) internal view returns (uint256) {
        return shares * (nav[side] + 1) / (_vs(side) + 1);
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    function _max(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a : b;
    }

    function _u128(uint256 x) private pure returns (uint128) {
        require(x <= type(uint128).max, "u128");
        return uint128(x);
    }

    function _u64(uint256 x) private pure returns (uint64) {
        require(x <= type(uint64).max, "u64");
        return uint64(x);
    }
}
