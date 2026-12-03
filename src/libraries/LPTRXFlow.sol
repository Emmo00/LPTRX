// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { ModifyLiquidityParams, SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TransientStateLibrary } from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { FixedPoint128 } from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import { LiquidityAmounts } from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";

import { IRateSource } from "../interfaces/IRateSource.sol";
import { LPTRXShare } from "../LPTRXShare.sol";
import { LPTRXMath } from "./LPTRXMath.sol";
import { OracleLib } from "./OracleLib.sol";

/// @notice Minimal ERC-20 view interface used to read pool token balances.
interface IERC20Bal {
    /// @notice Returns the token balance held by an account.
    /// @param account Address whose balance is read.
    /// @return Balance of `account` in token base units.
    function balanceOf(address account) external view returns (uint256);
}

/// @notice On-chain snapshot of one active LP epoch: range, inventory, frozen NAVs, and coupon state.
/// @dev Linked (not inlined) so the hook stays under the EIP-170 limit; mutations run via delegatecall in hook storage.
struct Epoch {
    /// @notice True while an epoch is open (concentrated LP is deployed).
    bool active;
    /// @notice Block timestamp when this epoch started (seconds).
    uint64 start;
    /// @notice Lower pool tick of the concentrated liquidity position.
    int24 tickLower;
    /// @notice Upper pool tick of the concentrated liquidity position.
    int24 tickUpper;
    /// @notice Active Uniswap v4 liquidity units in the position.
    uint128 liquidity;
    /// @notice Token0 inventory after mint (LP principal + idle), frozen for hold value H and IL accounting.
    uint128 base0;
    /// @notice Token1 inventory after mint (LP principal + idle), frozen for hold value H and IL accounting.
    uint128 base1;
    /// @notice Fixed side starting NAV (numeraire) after epoch-open write-down; with dR defines frozen s_F = dF/(dF+dR).
    uint128 dF;
    /// @notice Return side starting NAV (numeraire) after epoch-open write-down.
    uint128 dR;
    /// @notice Frozen annual Fixed coupon rate for this epoch (WAD-scaled).
    uint64 rate;
    /// @notice Frozen epoch-start c_max (annual, WAD); live s_0 does not chase a rising a_bar mid-epoch.
    uint64 cMax;
    /// @notice Frozen epoch-start mark price tick in P-space (TWAP); stress band centers here, not on live TWAP.
    int24 pmP;
    /// @notice Fixed share index (WAD) at epoch start, before coupon accrual this epoch.
    uint256 indexStart;
}

/// @notice Early-settlement guard tracking LP range edges and throttle state between full boundaries.
struct Guard {
    /// @notice Lower pool tick edge of the LP range; TWAP below triggers unthrottled early settlement.
    int24 trigLower;
    /// @notice Upper pool tick edge of the LP range; TWAP at/above triggers unthrottled early settlement.
    int24 trigUpper;
    /// @notice Last block number when collateral/band checks were evaluated (throttle).
    uint40 lastCheckBlock;
    /// @notice True once an early trigger condition was observed this epoch.
    bool earlyFlag;
    /// @notice True while guard monitoring is enabled for the active epoch.
    bool active;
}

/// @notice Per-batch record of a deposit queue entry after boundary settlement.
struct DepRec {
    /// @notice Numeraire amount the user originally queued to deposit.
    uint256 requested;
    /// @notice Numeraire actually admitted to vault NAV this boundary (may be less than requested).
    uint256 filled;
    /// @notice Share tokens minted (held in unminted until claim).
    uint256 sharesOut;
    /// @notice Fixed/Return accPerShare snapshot after this fill (for cure/deposit accounting).
    uint256 accAfter;
}

/// @notice Per-batch record of a redeem queue entry after boundary settlement.
struct RedRec {
    /// @notice Share amount the user originally queued to redeem.
    uint256 requested;
    /// @notice Shares treated as filled (burned) at this boundary (pro-rata under cash shortfall).
    uint256 filledShares;
    /// @notice Numeraire paid out to escrow for the filled portion.
    uint256 assets;
    /// @notice accPerShare snapshot before boundary payouts (unfilled remints accrue cure from this point).
    uint256 accBefore;
}

/// @notice Derived risk and coupon inputs computed once per boundary from oracle and vault state.
struct Params {
    /// @notice Annualized price volatility σ (WAD) from the oracle.
    uint256 sigma;
    /// @notice Stress move width in P-space ticks for horizon T_stress (from z and σ).
    uint256 sTicks;
    /// @notice Minimum annual coupon c_min (WAD) for the utilization curve this boundary.
    uint256 cMin;
    /// @notice Maximum annual coupon c_max (WAD) from EWMA risk adjustment this boundary.
    uint256 cMax;
    /// @notice Fixed side's share of total NAV s_F = D_F/(D_F+D_R) (WAD).
    uint256 sF;
    /// @notice Full-range minimum Return-side collateral share s_0 (WAD); drives capacity, cure, and s_live trigger.
    uint256 s0;
    /// @notice Center tick in P-space for range solving, aligned to pool spacing.
    int24 centerP;
}

/// @notice Cash-flow plan for one boundary: redemptions, cure, tip, and deposits (no transfers).
struct Plan {
    /// @notice Requested Fixed-side redeem NAV (assets) from queued burns.
    uint256 reqRedF;
    /// @notice Requested Return-side redeem NAV from queued burns.
    uint256 reqRedR;
    /// @notice Planned Fixed redeem payout after collateral caps (may be less than reqRedF).
    uint256 redF;
    /// @notice Planned Return redeem payout capped so post-flow s_R ≥ s_0.
    uint256 redR;
    /// @notice Excess Fixed NAV force-reduced to restore s_R ≥ s_0 (cure), paid to Fixed holders.
    uint256 cure;
    /// @notice Keeper tip (numeraire) taken from gross mark W before coupon split.
    uint256 tip;
    /// @notice Fixed deposits to admit this boundary (capped by D_F_max).
    uint256 depF;
    /// @notice Return deposits to admit (always full queue when planned).
    uint256 depR;
    /// @notice True when Fixed is over capacity: new Fixed deposits blocked until cure restores s_0.
    bool blocked;
}

/// @notice Scalar accounting slots the settlement library updates (not a single storage struct in the hook).
/// @dev Libraries cannot take storage pointers to bare value types; these live inside `Vault.ledgers`.
struct Ledgers {
    /// @notice Cumulative Fixed share index for coupon accrual (WAD).
    uint256 fixedIndex;
    /// @notice Monotonic epoch counter; incremented when an epoch closes.
    uint256 epochId;
    /// @notice EWMA mean a_bar of annualized fees−IL residual per unit capital (WAD-scaled int).
    int256 aBar;
    /// @notice EWMA variance of that residual (WAD) for c_max risk adjustment.
    uint256 aVar;
    /// @notice True when Fixed deposits are blocked until collateral is restored.
    bool fixedBlocked;
    /// @notice Numeraire reserved for refund/claim payouts; excluded from W, H, and s_live.
    uint256 escrow;
    /// @notice Batch id for deposit/redeem records; incremented once per boundary.
    uint256 settleCount;
}

/// @notice Aggregate mutable vault storage passed as one pointer for settlement and coverage builds.
/// @dev Bundled so coverage tooling can compile without via-IR splitting storage references.
struct Vault {
    /// @notice TWAP/oracle state for ticks, volatility, and observations.
    OracleLib.Oracle oracle;
    /// @notice Active epoch LP and frozen NAV snapshot.
    Epoch epoch;
    /// @notice Early-trigger guard around the LP range.
    Guard guard;
    /// @notice Ledger indices, escrow, and settlement batch counter.
    Ledgers ledgers;
    /// @notice Side NAV in numeraire: index 0 = Fixed (FIX), index 1 = Return (RET).
    uint256[2] nav;
    /// @notice Shares not yet minted to users (unfilled redeems + unclaimed deposits); counted in virtual supply.
    uint256[2] unminted;
    /// @notice Shares burned at queue time, awaiting this boundary fill or remint.
    uint256[2] redeemQueued;
    /// @notice Numeraire queued to deposit per side, cleared or partially filled at boundary.
    uint256[2] depositQueued;
    /// @notice Deposit settlement records: side → settleCount → DepRec.
    mapping(uint256 => mapping(uint256 => DepRec)) depRec;
    /// @notice Redeem settlement records: side → settleCount → RedRec.
    mapping(uint256 => mapping(uint256 => RedRec)) redRec;
}

/// @notice Settlement, range mint, rebalance swaps, and live collateral checks for the LPTRX hook.
/// @dev Public functions are delegate-called from the hook; linked library keeps hook bytecode under EIP-170.
library LPTRXFlow {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using OracleLib for OracleLib.Oracle;

    /// @notice Fixed-point scale (1e18).
    uint256 internal constant WAD = 1e18;
    /// @notice Seconds in a 365-day year (annualization base).
    uint256 internal constant YEAR = 365 days;
    /// @notice ln(1.0001) in WAD; converts log-price distances to Uniswap ticks.
    uint256 internal constant LN_TICK_WAD = 99_995_000_333_308;
    /// @notice Side index for the Fixed Side.
    uint256 internal constant FIX = 0;
    /// @notice Side index for the Return Side.
    uint256 internal constant RET = 1;

    /// @notice Thrown when a uint128/uint64 downcast would overflow.
    error Overflow();

    /// @notice Immutable hook configuration and external contract references for one pool deployment.
    struct Cfg {
        /// @notice Uniswap v4 pool manager used for liquidity, swaps, and settlement deltas.
        IPoolManager pm;
        /// @notice Full v4 pool key (currencies, fee tier, hooks).
        PoolKey key;
        /// @notice Wrapped pool identifier for manager calls.
        bytes32 poolId;
        /// @notice True when the numeraire is token1 (else token0 is numeraire).
        bool numIs1;
        /// @notice ERC-20 address of the numeraire used for NAV and payouts.
        address numeraire;
        /// @notice ERC-20 address of pool currency0.
        address cur0;
        /// @notice ERC-20 address of pool currency1.
        address cur1;
        /// @notice Target epoch duration in seconds before scheduled boundary.
        uint32 epochLen;
        /// @notice Minimum observation window (seconds) when annualizing EWMA residual a_N.
        uint32 dtMinObs;
        /// @notice TWAP lookback window in seconds for marks and volatility.
        uint32 twapWindow;
        /// @notice Extra stress horizon (seconds) added to T_rem for live s_0 only (not frozen band checks).
        uint256 tExtra;
        /// @notice Stress horizon T_stress (seconds) for range solve and s_0 at boundary (WAD time in math).
        uint256 tStress;
        /// @notice Stress multiplier z: width of price move in units of σ√T (standard-deviation scaling).
        uint256 z;
        /// @notice Exponent β on utilization u in coupon curve c(u) = c_max − (c_max−c_min)·u^β.
        uint256 beta;
        /// @notice EWMA weight on new residual observation (WAD).
        uint256 ewmaW;
        /// @notice Keeper tip fee fraction τ_f applied to swap/fee value at close (WAD).
        uint256 tipFee;
        /// @notice Cap τ_max on keeper tip as fraction of gross mark W_gross (WAD).
        uint256 tipMax;
        /// @notice Minimum keeper tip g (numeraire wei) when fee-based tip is small.
        uint256 tipGas;
        /// @notice Max allowed |spot−TWAP| in log-price (WAD) before skipping rebalance swap.
        uint256 epsilon;
        /// @notice Extra slippage budget (WAD) on swaps and liquidation sizing vs TWAP.
        uint256 slippage;
        /// @notice Risk-aversion γ in c_max = max(c_min, a_bar − γ·σ_a).
        uint256 gamma;
        /// @notice Fallback c_min when external rate source fails or is zero (annual, WAD).
        uint256 cMinFallback;
        /// @notice Seed σ passed to oracle when history is thin (annual, WAD).
        uint256 sigmaSeed;
        /// @notice Upper bound on external rate quotes accepted from `rate` (WAD).
        uint256 maxRef;
        /// @notice Pool tick spacing for aligning range bounds.
        int24 spacing;
        /// @notice Minimum range width parameter b_min in P-space range solver.
        uint256 bMin;
        /// @notice Floor s_floor on concentrated-range collateral s_min in range solver (WAD).
        uint256 sFloor;
        /// @notice Optional external benchmark for c_min (e.g. money-market rate).
        IRateSource rate;
        /// @notice Fixed-side share token contract.
        LPTRXShare fixedShare;
        /// @notice Return-side share token contract.
        LPTRXShare returnShare;
    }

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

    /// @notice Full settlement boundary: close active epoch if any, then plan, pay, and open the next epoch.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param keeper Address receiving the keeper tip.
    /// @param twapTick TWAP tick for planning and swaps.
    /// @param twapSqrt TWAP sqrt price for marking and mint.
    function boundary(Cfg memory c, Vault storage v, address keeper, int24 twapTick, uint160 twapSqrt) public {
        uint256 tip = v.epoch.active ? closeEpoch(c, v, twapSqrt) : 0;
        runBoundary(c, v, keeper, twapTick, twapSqrt, tip);
    }

    /// @notice Post-close boundary: derive params, finish payouts, and start the next epoch.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param keeper Address receiving the keeper tip.
    /// @param twapTick TWAP tick for planning and swaps.
    /// @param twapSqrt TWAP sqrt price for mint.
    /// @param tip Tip already computed at close (0 if no epoch was active).
    function runBoundary(Cfg memory c, Vault storage v, address keeper, int24 twapTick, uint160 twapSqrt, uint256 tip)
        public
    {
        Params memory q = paramsOf(c, v, twapTick);
        finishBoundary(c, v, q, keeper, twapTick, twapSqrt, tip);
    }

    /// @notice Execute cash plan and mint the next LP epoch from precomputed params.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param q Boundary risk/coupon parameters.
    /// @param keeper Address receiving the keeper tip.
    /// @param twapTick TWAP tick for swaps and mint.
    /// @param twapSqrt TWAP sqrt price for mint.
    /// @param tip Keeper tip for this boundary.
    function finishBoundary(
        Cfg memory c,
        Vault storage v,
        Params memory q,
        address keeper,
        int24 twapTick,
        uint160 twapSqrt,
        uint256 tip
    ) public {
        Plan memory p = planOf(c, q, v, tip);
        executePlan(c, p, q, v, keeper, twapTick, twapSqrt);
        startEpoch(c, q, v, twapTick, twapSqrt);
    }

    /// @notice True when live TWAP has left the frozen epoch-start stress band around pmP.
    /// @dev Frozen-mark stress band uses √T_rem only (spec). Live s_0 uses T_rem + T_extra — see `s0Now`.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param twPool Pool-native TWAP tick (converted to P-space internally).
    /// @return True if TWAP is outside [pmP ± stress ticks].
    function bandBreached(Cfg memory c, Vault storage v, int24 twPool) public view returns (bool) {
        if (!v.epoch.active) return false;
        uint256 half =
            LPTRXMath.stressTicks(c.z, v.oracle.sigmaAnnual(c.sigmaSeed, c.twapWindow), remTime(c, v) * WAD / YEAR);
        int24 twP = c.numIs1 ? twPool : -twPool;
        return LPTRXMath.outsideBand(twP, v.epoch.pmP, half);
    }

    /// @notice True when live Return collateral share s_live is below the full-range floor s_0.
    /// @dev Live trigger is s_live < s_0 (full-range floor), never s_live < s_min(b) of the concentrated range.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @return True if s_live < s_0 at current TWAP.
    function collateralBreached(Cfg memory c, Vault storage v) public view returns (bool) {
        int24 tw = v.oracle.twapTick(uint32(block.timestamp), c.twapWindow);
        return s0Now(c, v) > liveShare(c, v, tw);
    }

    /// @notice Remove LP, mark holdings, pay keeper tip, and apply epoch-close accounting.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param twapSqrt TWAP sqrt price for marking.
    /// @return tip Keeper tip taken from gross mark (numeraire).
    function closeEpoch(Cfg memory c, Vault storage v, uint160 twapSqrt) public returns (uint256 tip) {
        (uint256 f0, uint256 f1) = _remove(c, v.epoch);
        uint256 wGross = markHoldings(c, v, twapSqrt);
        tip = tipOf(c, wGross, LPTRXMath.value(f0, f1, twapSqrt, c.numIs1));
        applyClose(c, v, twapSqrt, tip, wGross);
    }

    /// @notice Mark all non-escrow token inventory at TWAP sqrt price in numeraire.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param twapSqrt TWAP sqrt price for valuation.
    /// @return Total numeraire value W of escrow-excluded holdings.
    function markHoldings(Cfg memory c, Vault storage v, uint160 twapSqrt) public view returns (uint256) {
        (uint256 h0, uint256 h1) = _holdings(c, v.ledgers.escrow);
        return LPTRXMath.value(h0, h1, twapSqrt, c.numIs1);
    }

    /// @notice Compute keeper tip from gross mark and fee value at epoch close.
    /// @dev tip* = min(τ_max · W_gross, max(g, τ_f · feeValue)); unpaid tip is forgiven, never a debt.
    /// @param c Hook configuration (tipFee, tipMax, tipGas).
    /// @param wGross Gross mark W_gross before tip (numeraire).
    /// @param feeVal Fee component used for τ_f·feeValue (numeraire).
    /// @return tip Capped keeper tip (numeraire).
    function tipOf(Cfg memory c, uint256 wGross, uint256 feeVal) public pure returns (uint256 tip) {
        tip = _min(
            FixedPointMathLib.mulWad(c.tipMax, wGross), _max(c.tipGas, FixedPointMathLib.mulWad(c.tipFee, feeVal))
        );
        if (tip > wGross) tip = wGross;
    }

    /// @notice Split net mark into side NAVs, accrue coupon, update EWMA stats, and bump epoch id.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param twapSqrt TWAP sqrt price for hold value H.
    /// @param tip Keeper tip already deducted from wGross in w = wGross - tip.
    /// @param wGross Gross mark before tip (for events and tip sizing context).
    function applyClose(Cfg memory c, Vault storage v, uint160 twapSqrt, uint256 tip, uint256 wGross) public {
        uint256 w = wGross - tip;
        Epoch memory e = v.epoch;
        uint256 h = LPTRXMath.value(e.base0, e.base1, twapSqrt, c.numIs1);
        uint256 elapsed = block.timestamp - e.start;
        uint256 newIndex = e.indexStart + uint256(e.rate) * elapsed / YEAR;
        v.ledgers.fixedIndex = newIndex;
        // Coupon K accrues on Fixed starting NAV at the frozen rate; index is WAD-scaled.
        uint256 k = uint256(e.dF) * (newIndex - e.indexStart) / WAD;
        (uint256 phiR, uint256 phiF) = LPTRXMath.claims(w, h, e.dF, e.dR, k);
        v.nav[RET] = phiR;
        v.nav[FIX] = phiF;
        // EWMA of fees−IL return must update before the next epoch's c_max.
        _stats(c, v, int256(w) - int256(h), uint256(e.dF) + e.dR, elapsed);
        v.ledgers.epochId++;
        emit EpochSettled(v.ledgers.epochId, w, h, k, phiR, tip);
    }

    /// @notice Update EWMA mean and variance of annualized fees−IL residual after epoch close.
    /// @param c Hook configuration (dtMinObs, ewmaW).
    /// @param v Vault storage (ledgers.aBar, aVar).
    /// @param a Raw residual W−H over the epoch (numeraire).
    /// @param w0 Starting capital base for normalization (dF+dR at epoch start).
    /// @param elapsed Epoch duration in seconds.
    function _stats(Cfg memory c, Vault storage v, int256 a, uint256 w0, uint256 elapsed) public {
        if (elapsed == 0 || w0 == 0) return;
        // Floor Δt so a tiny early settlement cannot explode the annualized residual.
        uint256 dt = elapsed < c.dtMinObs ? c.dtMinObs : elapsed;
        if (dt == 0) return;
        int256 aN = a * int256(WAD) * int256(YEAR) / (int256(w0) * int256(dt));
        (int256 bar, uint256 var_) = LPTRXMath.ewma(v.ledgers.aBar, v.ledgers.aVar, aN, c.ewmaW);
        v.ledgers.aBar = bar;
        v.ledgers.aVar = var_;
    }

    /// @notice Build boundary `Params`: σ, stress ticks, coupons, s_F, and full-range floor s_0.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param twapTick TWAP tick for centerP and oracle reads.
    /// @return q Computed parameters for plan and range mint.
    function paramsOf(Cfg memory c, Vault storage v, int24 twapTick) public view returns (Params memory q) {
        q.sigma = v.oracle.sigmaAnnual(c.sigmaSeed, c.twapWindow);
        q.sTicks = LPTRXMath.stressTicks(c.z, q.sigma, c.tStress);
        q.cMin = _cMin(c);
        q.cMax = _cMax(c, v.ledgers.aBar, v.ledgers.aVar, q.cMin);
        q.centerP = LPTRXMath.centerTick(twapTick, c.numIs1, c.spacing);
        uint256 tot = v.nav[FIX] + v.nav[RET];
        q.sF = tot == 0 ? 0 : FullMath.mulDiv(v.nav[FIX], WAD, tot);
        q.s0 = LPTRXMath.hardLimit(_rp(c), q.centerP, q.sTicks, q.cMax, q.sF, c.tStress);
    }

    /// @notice Build the boundary cash plan: redemptions, cure, tip, and deposit caps.
    /// @dev Cash plan only (no transfers). Order matches Section 8: Fixed redeem in full, Return redeem
    ///      capped so post-flow s_R ≥ s_0, then cure excess Fixed / admit Fixed deposits under D_F_max.
    ///      Queued Return deposits count toward collateral before the cure decision.
    /// @param c Hook configuration.
    /// @param q Boundary parameters including s_0.
    /// @param v Vault storage.
    /// @param tip Keeper tip reserved in the plan.
    /// @return p Settlement plan amounts and blocked flag.
    function planOf(Cfg memory c, Params memory q, Vault storage v, uint256 tip) public view returns (Plan memory p) {
        p.tip = tip;
        uint256 nF = v.nav[FIX];
        uint256 nR = v.nav[RET];
        p.reqRedF = _min(nF, _toAssets(c, v, FIX, v.redeemQueued[FIX]));
        p.reqRedR = _min(nR, _toAssets(c, v, RET, v.redeemQueued[RET]));
        p.redF = p.reqRedF;
        uint256 df1 = nF - p.redF;
        uint256 drAvail = nR + v.depositQueued[RET];
        // Minimum Return NAV (incl. queued Return deposits) that keeps s_R ≥ s_0 after Fixed redemptions.
        uint256 drMin = q.s0 >= WAD ? type(uint256).max : FullMath.mulDiv(df1, q.s0, WAD - q.s0);
        uint256 maxRedR = drAvail > drMin ? drAvail - drMin : 0;
        p.redR = _min(p.reqRedR, maxRedR);
        p.depR = v.depositQueued[RET];
        uint256 dr1 = nR - p.redR + p.depR;
        uint256 dfMax = _dfMax(q.s0, dr1);
        if (df1 > dfMax) {
            p.cure = df1 - dfMax;
            p.blocked = true;
        } else {
            p.depF = _min(v.depositQueued[FIX], dfMax - df1);
        }
    }

    /// @notice Run cash payouts then admit queued deposits for one boundary.
    /// @param c Hook configuration.
    /// @param p Cash plan from `planOf`.
    /// @param q Boundary parameters for deposit capacity.
    /// @param v Vault storage.
    /// @param keeper Tip recipient.
    /// @param twapTick TWAP tick for swaps.
    /// @param twapSqrt TWAP sqrt for liquidation sizing.
    function executePlan(
        Cfg memory c,
        Plan memory p,
        Params memory q,
        Vault storage v,
        address keeper,
        int24 twapTick,
        uint160 twapSqrt
    ) public {
        payCash(c, p, v, keeper, twapTick, twapSqrt);
        admitDeposits(c, q, v);
    }

    /// @notice Rebalance inventory if short of cash, then pay tip and redemption/cure proceeds.
    /// @param c Hook configuration.
    /// @param p Cash plan.
    /// @param v Vault storage.
    /// @param keeper Tip recipient.
    /// @param twapTick TWAP tick for swaps.
    /// @param twapSqrt TWAP sqrt price for liquidation.
    function payCash(Cfg memory c, Plan memory p, Vault storage v, address keeper, int24 twapTick, uint160 twapSqrt)
        public
    {
        sellIfShort(c, p, v, twapTick, twapSqrt);
        payouts(c, p, v, keeper);
    }

    /// @notice Swap base into numeraire only when free numeraire is short of planned outflows.
    /// @dev Liquidate only for planned cash needs (tip + redemptions + cure), never to flat remaining NAV.
    /// @param c Hook configuration.
    /// @param p Cash plan with tip, redemptions, cure, and deposit inflows.
    /// @param v Vault storage.
    /// @param twapTick TWAP tick for swap limits.
    /// @param twapSqrt TWAP sqrt price for liquidation size.
    function sellIfShort(Cfg memory c, Plan memory p, Vault storage v, int24 twapTick, uint160 twapSqrt) public {
        uint256 inflow = p.depF + p.depR;
        uint256 need = p.tip + p.redF + p.redR + p.cure;
        uint256 hNum = _freeNum(c, v.ledgers.escrow);
        if (need > hNum + inflow) _liquidate(c, v.ledgers.escrow, need - hNum - inflow, twapTick, twapSqrt);
    }

    /// @notice Pay keeper tip (best-effort) then apply redemption/cure payouts from available numeraire.
    /// @param c Hook configuration.
    /// @param p Cash plan.
    /// @param v Vault storage.
    /// @param keeper Tip recipient.
    function payouts(Cfg memory c, Plan memory p, Vault storage v, address keeper) public {
        uint256 avail = _freeNum(c, v.ledgers.escrow) + p.depF + p.depR;
        // Tip is best-effort: a failed/partial transfer must not revert settlement.
        avail -= _tryPay(c.numeraire, keeper, _min(p.tip, avail));
        applyPayouts(c, p, v, avail);
    }

    /// @notice Deduct paid amounts from side NAV and move them to escrow; priority Fixed → cure → Return.
    /// @param c Hook configuration.
    /// @param p Cash plan.
    /// @param v Vault storage.
    /// @param avail Numeraire available after tip and deposit inflows.
    function applyPayouts(Cfg memory c, Plan memory p, Vault storage v, uint256 avail) public {
        // Priority under a cash shortfall: Fixed redeem → cure → Return redeem. Unpaid amounts stay as NAV.
        uint256 payF = _min(p.redF, avail);
        avail -= payF;
        uint256 payC = _min(p.cure, avail);
        avail -= payC;
        uint256 payR = _min(p.redR, avail);
        v.nav[FIX] -= payF + payC;
        v.nav[RET] -= payR;
        // Move paid amounts into escrow until users claim; they are no longer vault risk capital.
        v.ledgers.escrow += payF + payR + payC;
        recordPays(c, p, v, payF, payR, payC);
    }

    /// @notice Record redeem fills and spread cure credit across Fixed shares.
    /// @param c Hook configuration.
    /// @param p Original cash plan (for requested amounts and pro-rata).
    /// @param v Vault storage.
    /// @param payF Fixed redeem assets paid.
    /// @param payR Return redeem assets paid.
    /// @param payC Cure amount paid to Fixed holders via accPerShare.
    function recordPays(Cfg memory c, Plan memory p, Vault storage v, uint256 payF, uint256 payR, uint256 payC) public {
        _recordRedeem(c, v, FIX, payF, p.reqRedF == 0 ? 0 : FullMath.mulDiv(payF, WAD, p.reqRedF));
        _recordRedeem(c, v, RET, payR, p.reqRedR == 0 ? 0 : FullMath.mulDiv(payR, WAD, p.reqRedR));
        // Spread cure over minted + already-unminted Fixed shares. Filled redeemers (burned) are excluded;
        // unfilled redeem shares were just moved into `unminted` by `_recordRedeem` and do participate.
        if (payC > 0) c.fixedShare.creditCure(payC, c.fixedShare.totalSupply() + v.unminted[FIX]);
    }

    /// @notice Mint shares for filled deposits, update NAV, and set Fixed block flag if over capacity.
    /// @param c Hook configuration.
    /// @param q Boundary parameters including s_0 for D_F_max.
    /// @param v Vault storage.
    function admitDeposits(Cfg memory c, Params memory q, Vault storage v) public {
        // Recompute capacity from post-payout NAV (cure may have reduced Fixed). Return deposits always fill.
        uint256 df1 = v.nav[FIX];
        uint256 dr1 = v.nav[RET] + v.depositQueued[RET];
        uint256 dfMax = _dfMax(q.s0, dr1);
        uint256 depF;
        bool blocked;
        if (df1 > dfMax) blocked = true;
        else depF = _min(v.depositQueued[FIX], dfMax - df1);

        _recordDeposit(c, v, FIX, depF);
        _recordDeposit(c, v, RET, v.depositQueued[RET]);
        v.ledgers.fixedBlocked = blocked;
        v.ledgers.settleCount++;
    }

    /// @notice Open a new LP epoch after payouts, or clear epoch if no Return capital remains.
    /// @param c Hook configuration.
    /// @param q Boundary parameters for range and coupon.
    /// @param v Vault storage.
    /// @param twapTick TWAP tick for rebalance and mint.
    /// @param twapSqrt TWAP sqrt price for mint and NAV write-down.
    function startEpoch(Cfg memory c, Params memory q, Vault storage v, int24 twapTick, uint160 twapSqrt) public {
        uint256 dF = v.nav[FIX];
        uint256 dR = v.nav[RET];
        uint256 w0 = dF + dR;
        // No LP without Return first-loss capital; Fixed-only idle waits for the next Return deposit.
        if (w0 == 0 || dR == 0) {
            _clear(v);
            return;
        }
        mintRange(c, q, v, dF, dR, w0, twapTick, twapSqrt);
    }

    /// @notice Fixed coupon rate for the new epoch from utilization u = D_F / D_F_max.
    /// @dev c(u) = c_max − (c_max − c_min)·u^β with u = D_F / D_F_max (rounded up). Higher utilization → lower coupon.
    /// @param c Hook configuration (beta).
    /// @param q Boundary coupons c_min and c_max and s_0 for capacity.
    /// @param dF Fixed NAV before mint.
    /// @param dR Return NAV before mint.
    /// @return Annual coupon rate (WAD).
    function couponOf(Cfg memory c, Params memory q, uint256 dF, uint256 dR) public pure returns (uint256) {
        uint256 dfMax = _dfMax(q.s0, dR);
        uint256 u = dfMax == 0 ? WAD : _min(WAD, FullMath.mulDivRoundingUp(dF, WAD, dfMax));
        return q.cMax - FullMath.mulDiv(q.cMax - q.cMin, _powWad(u, c.beta), WAD);
    }

    /// @notice Pool tick lower/upper for concentrated liquidity from collateral and coupon inputs.
    /// @param c Hook configuration for range solver.
    /// @param q Boundary parameters.
    /// @param dF Fixed NAV.
    /// @param dR Return NAV.
    /// @param w0 Total NAV dF+dR.
    /// @return tl Lower pool tick of the chosen range.
    /// @return tu Upper pool tick of the chosen range.
    function chosenRange(Cfg memory c, Params memory q, uint256 dF, uint256 dR, uint256 w0)
        public
        pure
        returns (int24 tl, int24 tu)
    {
        return wrapSolve(_rp(c), q, FullMath.mulDiv(dR, WAD, w0), FullMath.mulDiv(dF, WAD, w0), c.tStress, c.numIs1);
    }

    /// @notice Solve concentrated range in P-space and map tick bounds to pool ticks.
    /// @param rp Range solver immutables (spacing, s_floor, etc.).
    /// @param q Boundary parameters (centerP, sTicks, cMax).
    /// @param sR Return share s_R (WAD).
    /// @param sF Fixed share s_F (WAD).
    /// @param tWad Stress horizon as year fraction (WAD).
    /// @param numIs1 Whether numeraire is token1.
    /// @return Lower pool tick of the solved range.
    /// @return Upper pool tick of the solved range.
    function wrapSolve(
        LPTRXMath.RangeParams memory rp,
        Params memory q,
        uint256 sR,
        uint256 sF,
        uint256 tWad,
        bool numIs1
    ) public pure returns (int24, int24) {
        // Ignore `feasible`: if s_R < s_0 after the cure ladder, solveRange still returns full range.
        (int24 loP, int24 hiP,,) = LPTRXMath.solveRange(rp, q.centerP, sR, q.sTicks, q.cMax, sF, tWad);
        return LPTRXMath.poolRange(loP, hiP, numIs1);
    }

    /// @notice Pick range ticks, compute coupon, rebalance, mint LP, and persist epoch state.
    /// @param c Hook configuration.
    /// @param q Boundary parameters.
    /// @param v Vault storage.
    /// @param dF Fixed NAV entering mint.
    /// @param dR Return NAV entering mint.
    /// @param w0 Total NAV dF+dR.
    /// @param twapTick TWAP tick for swaps and frozen pmP.
    /// @param twapSqrt TWAP sqrt for valuation write-down.
    function mintRange(
        Cfg memory c,
        Params memory q,
        Vault storage v,
        uint256 dF,
        uint256 dR,
        uint256 w0,
        int24 twapTick,
        uint160 twapSqrt
    ) public {
        (int24 tl, int24 tu) = chosenRange(c, q, dF, dR, w0);
        Mint memory m = Mint(tl, tu, dF, dR, w0, couponOf(c, q, dF, dR), twapTick, twapSqrt);
        storeEpoch(c, q, v, m);
    }

    /// @notice Transient inputs for one epoch open: range, NAVs, coupon, and mark prices.
    struct Mint {
        /// @notice Lower pool tick of the range to mint.
        int24 tl;
        /// @notice Upper pool tick of the range to mint.
        int24 tu;
        /// @notice Fixed starting NAV before write-down (numeraire).
        uint256 dF;
        /// @notice Return starting NAV before write-down (numeraire).
        uint256 dR;
        /// @notice Total NAV w0 = dF + dR before mint.
        uint256 w0;
        /// @notice Frozen annual Fixed coupon rate for the epoch (WAD).
        uint256 rate;
        /// @notice TWAP tick at mint for rebalance limits and pmP.
        int24 twapTick;
        /// @notice TWAP sqrt price at mint for inventory valuation.
        uint160 twapSqrt;
    }

    /// @notice Rebalance, add liquidity, then write epoch storage from mint results.
    /// @param c Hook configuration.
    /// @param q Boundary parameters (c_max frozen on epoch).
    /// @param v Vault storage.
    /// @param m Planned mint ticks, NAVs, rate, and TWAP mark.
    function storeEpoch(Cfg memory c, Params memory q, Vault storage v, Mint memory m) public {
        (uint128 liq, uint256 b0, uint256 b1) = _open(c, v.ledgers.escrow, m.tl, m.tu, m.twapTick, m.twapSqrt);
        writeEpoch(c, q, v, m, liq, b0, b1);
    }

    /// @notice Scale NAV to post-mint inventory, set epoch/guard fields, or clear on zero liquidity.
    /// @param c Hook configuration.
    /// @param q Boundary parameters (c_max stored on epoch).
    /// @param v Vault storage.
    /// @param m Mint intent (ticks, pre-mint NAVs, rate, TWAP).
    /// @param liq Liquidity units added to the pool.
    /// @param b0 Token0 inventory after mint (principal + idle).
    /// @param b1 Token1 inventory after mint (principal + idle).
    function writeEpoch(
        Cfg memory c,
        Params memory q,
        Vault storage v,
        Mint memory m,
        uint128 liq,
        uint256 b0,
        uint256 b1
    ) public {
        // Write down W_0 to post-rebalance inventory so mint dust/slippage sits in starting NAV, not in A.
        uint256 wAct = LPTRXMath.value(b0, b1, m.twapSqrt, c.numIs1);
        if (wAct == 0) {
            if (liq > 0) _modify(c, m.tl, m.tu, -int256(uint256(liq)));
            _clear(v);
            return;
        }
        uint256 dF = FullMath.mulDiv(m.dF, wAct, m.w0);
        if (dF > wAct) dF = wAct;
        uint256 dR = wAct - dF;
        // Keep a 1-wei Return stub so s_R never collapses to 0 from rounding alone.
        if (dR == 0) {
            dR = 1;
            dF = wAct - 1;
        }
        v.nav[FIX] = dF;
        v.nav[RET] = dR;
        v.epoch.active = true;
        v.epoch.start = uint64(block.timestamp);
        v.epoch.tickLower = m.tl;
        v.epoch.tickUpper = m.tu;
        v.epoch.liquidity = liq;
        v.epoch.base0 = _u128(b0);
        v.epoch.base1 = _u128(b1);
        v.epoch.dF = _u128(dF);
        v.epoch.dR = _u128(dR);
        v.epoch.rate = _u64(m.rate);
        v.epoch.cMax = _u64(q.cMax);
        v.epoch.pmP = c.numIs1 ? m.twapTick : -m.twapTick;
        v.epoch.indexStart = v.ledgers.fixedIndex;
        v.guard.trigLower = m.tl;
        v.guard.trigUpper = m.tu;
        v.guard.lastCheckBlock = uint40(block.number);
        v.guard.earlyFlag = false;
        v.guard.active = true;
        emit EpochStarted(v.ledgers.epochId + 1, m.tl, m.tu, m.rate, dF, dR);
    }

    /// @notice Rebalance escrow inventory toward range weights, then mint concentrated liquidity.
    /// @param c Hook configuration.
    /// @param escrowBal Numeraire escrow balance excluded from holdings.
    /// @param tl Lower tick of the range.
    /// @param tu Upper tick of the range.
    /// @param twapTick TWAP tick for swap guardrails.
    /// @param twapSqrt TWAP sqrt for rebalance sizing.
    /// @return liq Liquidity units minted.
    /// @return b0 Total token0 after mint.
    /// @return b1 Total token1 after mint.
    function _open(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu, int24 twapTick, uint160 twapSqrt)
        public
        returns (uint128 liq, uint256 b0, uint256 b1)
    {
        maybeRebalance(c, escrowBal, tl, tu, twapTick, twapSqrt);
        return mintIdle(c, escrowBal, tl, tu);
    }

    /// @notice Read holdings and run pre-mint rebalance swap toward the target range.
    /// @param c Hook configuration.
    /// @param escrowBal Escrowed numeraire excluded from tradable inventory.
    /// @param tl Lower range tick.
    /// @param tu Upper range tick.
    /// @param twapTick TWAP tick for epsilon guard.
    /// @param twapSqrt TWAP sqrt price for swap amount.
    function maybeRebalance(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu, int24 twapTick, uint160 twapSqrt)
        public
    {
        (uint256 h0, uint256 h1) = _holdings(c, escrowBal);
        runRebalance(c, escrowBal, h0, h1, tl, tu, twapTick, twapSqrt);
    }

    /// @notice Execute a single rebalance swap if `swapSize` returns a positive input.
    /// @param c Hook configuration.
    /// @param escrowBal Escrowed numeraire.
    /// @param h0 Token0 balance before swap.
    /// @param h1 Token1 balance before swap.
    /// @param tl Lower range tick.
    /// @param tu Upper range tick.
    /// @param twapTick TWAP tick.
    /// @param twapSqrt TWAP sqrt price.
    function runRebalance(
        Cfg memory c,
        uint256 escrowBal,
        uint256 h0,
        uint256 h1,
        int24 tl,
        int24 tu,
        int24 twapTick,
        uint160 twapSqrt
    ) public {
        (bool zeroForOne, uint256 amountIn) = swapSize(h0, h1, twapSqrt, tl, tu, c.numIs1);
        if (amountIn > 0) _swap(c, escrowBal, zeroForOne, amountIn, twapTick);
    }

    /// @notice Direction and size of the inventory swap needed before minting the range.
    /// @param h0 Token0 holdings.
    /// @param h1 Token1 holdings.
    /// @param twapSqrt TWAP sqrt price for target weights.
    /// @param tl Lower range tick.
    /// @param tu Upper range tick.
    /// @param numIs1 Whether numeraire is token1.
    /// @return zeroForOne Swap direction for v4 pool.
    /// @return amountIn Input token amount for the swap.
    function swapSize(uint256 h0, uint256 h1, uint160 twapSqrt, int24 tl, int24 tu, bool numIs1)
        public
        pure
        returns (bool, uint256)
    {
        return LPTRXMath.rebalanceSwap(
            h0, h1, twapSqrt, TickMath.getSqrtPriceAtTick(tl), TickMath.getSqrtPriceAtTick(tu), numIs1
        );
    }

    /// @notice Add liquidity from idle balances and return post-mint totals.
    /// @param c Hook configuration.
    /// @param escrowBal Escrowed numeraire.
    /// @param tl Lower tick.
    /// @param tu Upper tick.
    /// @return liq Minted liquidity.
    /// @return b0 Token0 total after mint.
    /// @return b1 Token1 total after mint.
    function mintIdle(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu)
        public
        returns (uint128 liq, uint256 b0, uint256 b1)
    {
        liq = addLiq(c, escrowBal, tl, tu);
        return bookAfterMint(c, escrowBal, tl, tu, liq);
    }

    /// @notice Compute liquidity from spot and non-escrow balances, then `modifyLiquidity` add.
    /// @param c Hook configuration.
    /// @param escrowBal Escrowed numeraire.
    /// @param tl Lower tick.
    /// @param tu Upper tick.
    /// @return liq Liquidity units added (after ppm haircut).
    function addLiq(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu) public returns (uint128 liq) {
        (uint256 h0, uint256 h1) = _holdings(c, escrowBal);
        (uint160 spot,,,) = c.pm.getSlot0(PoolId.wrap(c.poolId));
        liq = LiquidityAmounts.getLiquidityForAmounts(
            spot, TickMath.getSqrtPriceAtTick(tl), TickMath.getSqrtPriceAtTick(tu), h0, h1
        );
        // 1 ppm haircut: amount→L→amount round-trips can otherwise revert modifyLiquidity.
        liq -= liq / 1_000_000;
        if (liq > 0) _modify(c, tl, tu, int256(uint256(liq)));
    }

    /// @notice Idle inventory plus LP principal amounts after a mint (view-only booking).
    /// @param c Hook configuration.
    /// @param escrowBal Escrowed numeraire.
    /// @param tl Lower tick.
    /// @param tu Upper tick.
    /// @param liq Assumed liquidity in the position.
    /// @return Booked liquidity (echo of `liq`).
    /// @return b0 Token0 idle plus LP token0.
    /// @return b1 Token1 idle plus LP token1.
    function bookAfterMint(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu, uint128 liq)
        public
        view
        returns (uint128, uint256 b0, uint256 b1)
    {
        (uint256 i0, uint256 i1) = _holdings(c, escrowBal);
        (uint256 p0, uint256 p1) = lpAmounts(c, tl, tu, liq);
        return (liq, i0 + p0, i1 + p1);
    }

    /// @notice Token amounts locked in `liq` at current spot inside [tl, tu].
    /// @param c Hook configuration.
    /// @param tl Lower tick.
    /// @param tu Upper tick.
    /// @param liq Position liquidity.
    /// @return p0 Token0 principal.
    /// @return p1 Token1 principal.
    function lpAmounts(Cfg memory c, int24 tl, int24 tu, uint128 liq) public view returns (uint256 p0, uint256 p1) {
        if (liq == 0) return (0, 0);
        (uint160 spot,,,) = c.pm.getSlot0(PoolId.wrap(c.poolId));
        return
            LPTRXMath.amountsForLiquidity(spot, TickMath.getSqrtPriceAtTick(tl), TickMath.getSqrtPriceAtTick(tu), liq);
    }

    /// @notice Recompute full-range floor s_0 during an active epoch (live collateral trigger).
    /// @dev Live s_0 at current σ with T_stress = T_rem + T_extra, frozen (pmP, cMax, s_F).
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @return s_0 Minimum Return share required on a full-range stress move (WAD).
    function s0Now(Cfg memory c, Vault storage v) public view returns (uint256) {
        uint256 tWad = (remTime(c, v) + c.tExtra) * WAD / YEAR;
        uint256 sigma = v.oracle.sigmaAnnual(c.sigmaSeed, c.twapWindow);
        uint256 sTicks = LPTRXMath.stressTicks(c.z, sigma, tWad);
        uint256 tot = uint256(v.epoch.dF) + v.epoch.dR;
        uint256 sF = tot == 0 ? 0 : FullMath.mulDiv(v.epoch.dF, WAD, tot);
        return LPTRXMath.hardLimit(_rp(c), v.epoch.pmP, sTicks, v.epoch.cMax, sF, tWad);
    }

    /// @notice Live Return collateral share s_live = phi_R / H at TWAP hold value H.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param twapTick TWAP tick for sqrt price and H.
    /// @return Return share of hold value (WAD); 0 if H is 0.
    function liveShare(Cfg memory c, Vault storage v, int24 twapTick) public view returns (uint256) {
        uint160 sqrtTw = TickMath.getSqrtPriceAtTick(twapTick);
        uint256 h = LPTRXMath.value(v.epoch.base0, v.epoch.base1, sqrtTw, c.numIs1);
        // H = 0 is treated as s_live = 0, which trips s_live < s_0 whenever s_0 > 0.
        if (h == 0) return 0;
        return liveShareAt(c, v, sqrtTw, h);
    }

    /// @notice s_live given precomputed TWAP sqrt and hold value H.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param sqrtTw TWAP sqrt price.
    /// @param h Hold value H in numeraire at TWAP.
    /// @return Return share phi_R/H (WAD).
    function liveShareAt(Cfg memory c, Vault storage v, uint160 sqrtTw, uint256 h) public view returns (uint256) {
        (uint256 phiR,) = LPTRXMath.claims(liveW(c, v, sqrtTw), h, v.epoch.dF, v.epoch.dR, liveK(v));
        return FullMath.mulDiv(phiR, WAD, h);
    }

    /// @notice Live gross mark W_live at TWAP using spot LP notionals plus fees and idle.
    /// @dev W_live marks spot LP amounts (+ fees + idle − escrow) at TWAP — not V(P_mark) on the curve.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param sqrtTw TWAP sqrt price for numeraire conversion.
    /// @return W_live Numeraire mark for claim splitting.
    function liveW(Cfg memory c, Vault storage v, uint160 sqrtTw) public view returns (uint256) {
        (uint160 spot,,,) = c.pm.getSlot0(PoolId.wrap(c.poolId));
        (uint256 p0, uint256 p1) = LPTRXMath.amountsForLiquidity(
            spot,
            TickMath.getSqrtPriceAtTick(v.epoch.tickLower),
            TickMath.getSqrtPriceAtTick(v.epoch.tickUpper),
            v.epoch.liquidity
        );
        (uint256 f0, uint256 f1) = _fees(c, v.epoch);
        (uint256 i0, uint256 i1) = _holdings(c, v.ledgers.escrow);
        return LPTRXMath.value(p0 + f0 + i0, p1 + f1 + i1, sqrtTw, c.numIs1);
    }

    /// @notice Accrued Fixed coupon K since epoch start from frozen dF and rate.
    /// @param v Vault storage.
    /// @return Coupon liability in numeraire for live claim split.
    function liveK(Vault storage v) public view returns (uint256) {
        return uint256(v.epoch.dF) * uint256(v.epoch.rate) * (block.timestamp - v.epoch.start) / YEAR / WAD;
    }

    /// @notice Uncollected LP fees in token0/token1 for the active epoch position.
    /// @param c Hook configuration.
    /// @param epoch Epoch storage with ticks and liquidity.
    /// @return f0 Token0 fees.
    /// @return f1 Token1 fees.
    function _fees(Cfg memory c, Epoch storage epoch) private view returns (uint256 f0, uint256 f1) {
        if (epoch.liquidity == 0) return (0, 0);
        PoolId id = PoolId.wrap(c.poolId);
        (uint256 g0, uint256 g1) = c.pm.getFeeGrowthInside(id, epoch.tickLower, epoch.tickUpper);
        (, uint256 last0, uint256 last1) =
            c.pm.getPositionInfo(id, address(this), epoch.tickLower, epoch.tickUpper, bytes32(0));
        // Fee growth is cumulative and may wrap; unchecked delta matches v4 position accounting.
        unchecked {
            f0 = FullMath.mulDiv(g0 - last0, epoch.liquidity, FixedPoint128.Q128);
            f1 = FullMath.mulDiv(g1 - last1, epoch.liquidity, FixedPoint128.Q128);
        }
    }

    /// @notice Burn epoch liquidity and return fee amounts credited in the burn delta.
    /// @param c Hook configuration.
    /// @param e Epoch to close (memory copy).
    /// @return f0 Token0 fees from burn.
    /// @return f1 Token1 fees from burn.
    function _remove(Cfg memory c, Epoch memory e) public returns (uint256 f0, uint256 f1) {
        if (e.liquidity == 0) return (0, 0);
        // modifyLiquidity's fee delta is principal-exclusive; principal returns via currencyDelta/_resolve.
        BalanceDelta fees = _modify(c, e.tickLower, e.tickUpper, -int256(uint256(e.liquidity)));
        int128 a0 = fees.amount0();
        int128 a1 = fees.amount1();
        f0 = a0 > 0 ? uint256(uint128(a0)) : 0;
        f1 = a1 > 0 ? uint256(uint128(a1)) : 0;
    }

    /// @notice Apply liquidity delta on the hook position and settle currency deltas with the manager.
    /// @param c Hook configuration.
    /// @param tl Position lower tick.
    /// @param tu Position upper tick.
    /// @param delta Liquidity change (negative to remove).
    /// @return fees Fee component of the balance delta from modifyLiquidity.
    function _modify(Cfg memory c, int24 tl, int24 tu, int256 delta) public returns (BalanceDelta fees) {
        (, fees) = c.pm
            .modifyLiquidity(
                c.key,
                ModifyLiquidityParams({ tickLower: tl, tickUpper: tu, liquidityDelta: delta, salt: bytes32(0) }),
                ""
            );
        _resolve(c);
    }

    /// @notice TWAP-banded exact-in swap for rebalance/liquidation; no-ops if spot diverges beyond epsilon.
    /// @param c Hook configuration (epsilon, slippage).
    /// @param escrowBal Escrowed numeraire excluded from spendable balance.
    /// @param zeroForOne Swap direction.
    /// @param amountIn Desired input amount (capped by balance).
    /// @param twapTick TWAP tick for limit price.
    function _swap(Cfg memory c, uint256 escrowBal, bool zeroForOne, uint256 amountIn, int24 twapTick) public {
        (, int24 spotTick,,) = c.pm.getSlot0(PoolId.wrap(c.poolId));
        int256 d = int256(spotTick) - int256(twapTick);
        if (d < 0) d = -d;
        // Spot already outside ε of TWAP: skip rather than chase a stale book (do not revert settlement).
        if (uint256(d) * LN_TICK_WAD > c.epsilon) return;
        (uint256 h0, uint256 h1) = _holdings(c, escrowBal);
        uint256 bal = zeroForOne ? h0 : h1;
        if (amountIn > bal) amountIn = bal;
        if (amountIn == 0) return;
        // Limit at ε + slippage vs TWAP so a thin book partial-fills and never takes a worse price.
        int256 band = int256(LPTRXMath.ticksFor(c.epsilon + c.slippage));
        int256 lt = int256(twapTick) + (zeroForOne ? -band : band);
        if (lt < int256(TickMath.MIN_TICK) + 1) lt = int256(TickMath.MIN_TICK) + 1;
        if (lt > int256(TickMath.MAX_TICK) - 1) lt = int256(TickMath.MAX_TICK) - 1;
        // A thin or empty book reverts or cannot move. Skip and settle on the balances in hand.
        try c.pm
            .swap(
                c.key,
                SwapParams({
                    zeroForOne: zeroForOne,
                    amountSpecified: -int256(amountIn),
                    sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(int24(lt))
                }),
                ""
            ) {
            _resolve(c);
        } catch { }
    }

    /// @notice Sell base token into numeraire to cover a numeraire shortfall at boundary.
    /// @param c Hook configuration.
    /// @param escrowBal Escrowed numeraire.
    /// @param short Numeraire amount still needed.
    /// @param twapTick TWAP tick for swap limit.
    /// @param twapSqrt TWAP sqrt to size base input with slippage buffer.
    function _liquidate(Cfg memory c, uint256 escrowBal, uint256 short, int24 twapTick, uint160 twapSqrt) public {
        uint256 numWanted = FixedPointMathLib.mulWad(short, WAD + c.slippage);
        uint256 baseIn = LPTRXMath.numeraireToBase(numWanted, twapSqrt, c.numIs1);
        _swap(c, escrowBal, c.numIs1, baseIn, twapTick);
    }

    /// @notice Settle both pool currencies after modifyLiquidity or swap.
    /// @param c Hook configuration.
    function _resolve(Cfg memory c) private {
        _resolveOne(c, c.key.currency0);
        _resolveOne(c, c.key.currency1);
    }

    /// @notice Take credit or pay debt for one currency with the pool manager.
    /// @param c Hook configuration.
    /// @param cur Pool currency to settle.
    function _resolveOne(Cfg memory c, Currency cur) private {
        int256 d = c.pm.currencyDelta(address(this), cur);
        if (d > 0) {
            c.pm.take(cur, address(this), uint256(d));
        } else if (d < 0) {
            c.pm.sync(cur);
            SafeTransferLib.safeTransfer(Currency.unwrap(cur), address(c.pm), uint256(-d));
            c.pm.settle();
        }
    }

    /// @notice ERC-20 balances of cur0/cur1 minus numeraire escrow.
    /// @dev Non-escrow balances only. Escrow is claimable user cash and must not enter W, H, or s_live.
    /// @param c Hook configuration.
    /// @param escrowBal Numeraire amount held in escrow.
    /// @return h0 Token0 vault inventory excluding escrow.
    /// @return h1 Token1 vault inventory excluding escrow.
    function _holdings(Cfg memory c, uint256 escrowBal) public view returns (uint256 h0, uint256 h1) {
        h0 = IERC20Bal(c.cur0).balanceOf(address(this));
        h1 = IERC20Bal(c.cur1).balanceOf(address(this));
        if (c.numIs1) h1 -= escrowBal;
        else h0 -= escrowBal;
    }

    /// @notice Spendable numeraire in the hook wallet (non-escrow side of the pair).
    /// @param c Hook configuration.
    /// @param escrowBal Escrowed numeraire subtracted from holdings.
    /// @return Free numeraire balance for payouts and swaps.
    function _freeNum(Cfg memory c, uint256 escrowBal) public view returns (uint256) {
        (uint256 h0, uint256 h1) = _holdings(c, escrowBal);
        return c.numIs1 ? h1 : h0;
    }

    /// @notice Finalize redeem queue for one side: partial fill, escrow assets, remint unfilled to unminted.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param side FIX or RET index.
    /// @param assets Numeraire paid for filled portion.
    /// @param fillWad Fraction of queued shares filled (WAD).
    function _recordRedeem(Cfg memory c, Vault storage v, uint256 side, uint256 assets, uint256 fillWad) public {
        uint256 q = v.redeemQueued[side];
        RedRec storage r = v.redRec[side][v.ledgers.settleCount];
        uint256 filled = q * fillWad / WAD;
        r.filledShares = filled;
        r.assets = assets;
        // Snapshot before cure credit so reminted unfilled shares still accrue this boundary's cure.
        r.accBefore = _share(c, side).accPerShare();
        // Unfilled shares stay economically on-side via unminted until claimRedeem remints them.
        v.unminted[side] += q - filled;
        v.redeemQueued[side] = 0;
    }

    /// @notice Admit deposit fill to NAV, mint shares to unminted, and reduce escrow.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param side FIX or RET index.
    /// @param filled Numeraire admitted this boundary.
    function _recordDeposit(Cfg memory c, Vault storage v, uint256 side, uint256 filled) public {
        uint256 sh;
        if (filled > 0) {
            // +1 / +1 matches share conversions elsewhere (round against the depositor). Dust → 0 shares → refund.
            sh = filled * (_share(c, side).totalSupply() + v.unminted[side] + 1) / (v.nav[side] + 1);
            if (sh == 0) filled = 0;
        }
        DepRec storage r = v.depRec[side][v.ledgers.settleCount];
        r.filled = filled;
        r.sharesOut = sh;
        r.accAfter = _share(c, side).accPerShare();
        v.unminted[side] += sh;
        v.nav[side] += filled;
        // Filled deposits leave escrow into vault capital; unfilled stay escrowed as claim refunds.
        v.ledgers.escrow -= filled;
        v.depositQueued[side] = 0;
    }

    /// @notice ERC-20 transfer that never reverts; returns amount actually sent.
    /// @dev Low-level transfer that never reverts the caller; used for the keeper tip only.
    /// @param token ERC-20 to transfer.
    /// @param to Recipient.
    /// @param amount Requested transfer amount.
    /// @return Amount treated as paid (0 on failure).
    function _tryPay(address token, address to, uint256 amount) public returns (uint256) {
        if (amount == 0 || to == address(0)) return 0;
        (bool ok, bytes memory data) =
            token.call(abi.encodeWithSelector(bytes4(keccak256("transfer(address,uint256)")), to, amount));
        if (!ok) return 0;
        if (data.length == 0) return amount;
        if (data.length >= 32 && abi.decode(data, (bool))) return amount;
        return 0;
    }

    /// @notice Reset epoch and guard slots when no LP epoch is opened.
    /// @param v Vault storage.
    function _clear(Vault storage v) public {
        v.epoch.active = false;
        v.epoch.start = 0;
        v.epoch.tickLower = 0;
        v.epoch.tickUpper = 0;
        v.epoch.liquidity = 0;
        v.epoch.base0 = 0;
        v.epoch.base1 = 0;
        v.epoch.dF = 0;
        v.epoch.dR = 0;
        v.epoch.rate = 0;
        v.epoch.cMax = 0;
        v.epoch.pmP = 0;
        v.epoch.indexStart = 0;
        v.guard.trigLower = 0;
        v.guard.trigUpper = 0;
        v.guard.lastCheckBlock = 0;
        v.guard.earlyFlag = false;
        v.guard.active = false;
    }

    /// @notice Seconds remaining until scheduled epoch end (0 if past).
    /// @param c Hook configuration (epochLen).
    /// @param v Vault storage (epoch.start).
    /// @return T_rem Remaining epoch time in seconds.
    function remTime(Cfg memory c, Vault storage v) public view returns (uint256) {
        uint256 end = uint256(v.epoch.start) + c.epochLen;
        if (block.timestamp >= end) return 0;
        return end - block.timestamp;
    }

    /// @notice Resolve c_min from external rate source or fallback.
    /// @dev Gas-stipended view; any revert/OOG/out-of-range read falls back to the immutable c_min.
    /// @param c Hook configuration.
    /// @return r Annual minimum coupon (WAD).
    function _cMin(Cfg memory c) private view returns (uint256 r) {
        r = c.cMinFallback;
        if (address(c.rate) != address(0)) {
            try c.rate.currentRate{ gas: 100_000 }() returns (uint256 x) {
                if (x > 0 && x <= c.maxRef) r = x;
            } catch { }
        }
    }

    /// @notice Risk-adjusted maximum coupon c_max from EWMA statistics.
    /// @dev c_max = max(c_min, a_bar − γ·σ_a). Risk-adjusted EWMA mean of the fees−IL residual.
    /// @param c Hook configuration (gamma).
    /// @param bar EWMA mean a_bar.
    /// @param variance EWMA variance of residual.
    /// @param cMin Floor from `_cMin`.
    /// @return Annual maximum coupon (WAD).
    function _cMax(Cfg memory c, int256 bar, uint256 variance, uint256 cMin) private pure returns (uint256) {
        uint256 sigmaA = FixedPointMathLib.sqrtWad(variance);
        int256 raw = bar - int256(FixedPointMathLib.mulWad(c.gamma, sigmaA));
        return raw > int256(cMin) ? uint256(raw) : cMin;
    }

    /// @notice Pack range-solver immutables from hook config.
    /// @param c Hook configuration.
    /// @return RangeParams for LPTRXMath.
    function _rp(Cfg memory c) public pure returns (LPTRXMath.RangeParams memory) {
        return LPTRXMath.RangeParams({ spacing: c.spacing, numIs1: c.numIs1, bMin: c.bMin, sFloor: c.sFloor });
    }

    /// @notice Return Fixed or Return share token for a side index.
    /// @param c Hook configuration.
    /// @param side FIX (0) or RET (1).
    /// @return Share token contract for the side.
    function _share(Cfg memory c, uint256 side) private pure returns (LPTRXShare) {
        return side == FIX ? c.fixedShare : c.returnShare;
    }

    /// @notice Convert queued shares to numeraire assets using virtual supply and NAV.
    /// @param c Hook configuration.
    /// @param v Vault storage.
    /// @param side FIX or RET.
    /// @param shares Share amount to convert.
    /// @return Asset value in numeraire.
    function _toAssets(Cfg memory c, Vault storage v, uint256 side, uint256 shares) public view returns (uint256) {
        uint256 vs = _share(c, side).totalSupply() + v.unminted[side] + v.redeemQueued[side];
        return shares * (v.nav[side] + 1) / (vs + 1);
    }

    /// @notice Raise WAD-scaled `x` to integer exponent `n` by repeated mulWad.
    /// @param x Base in WAD (e.g. utilization u).
    /// @param n Exponent (e.g. beta on coupon curve); loop runs `n` times.
    /// @return r x^n in WAD.
    function _powWad(uint256 x, uint256 n) public pure returns (uint256 r) {
        r = WAD;
        for (uint256 i; i < n; ++i) {
            r = r * x / WAD;
        }
    }

    /// @notice Maximum Fixed NAV D_F_max consistent with Return NAV dR and floor s_0.
    /// @dev D_F_max = D_R · (1 − s_0) / s_0. s_0 ≥ 1 → no Fixed capacity; s_0 = 0 → uncapped.
    /// @param s0 Full-range minimum Return share s_0 (WAD).
    /// @param dR Return NAV (including queued deposits when used in planning).
    /// @return Maximum allowed Fixed NAV.
    function _dfMax(uint256 s0, uint256 dR) private pure returns (uint256) {
        if (s0 == 0) return type(uint256).max;
        if (s0 >= WAD) return 0;
        return FullMath.mulDiv(dR, WAD - s0, s0);
    }

    /// @notice Minimum of two uint256 values.
    /// @param a First value.
    /// @param b Second value.
    /// @return Smaller of `a` and `b`.
    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    /// @notice Maximum of two uint256 values.
    /// @param a First value.
    /// @param b Second value.
    /// @return Larger of `a` and `b`.
    function _max(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a : b;
    }

    /// @notice Downcast to uint128 or revert on overflow.
    /// @param x Value to cast.
    /// @return x as uint128.
    function _u128(uint256 x) private pure returns (uint128) {
        if (x > type(uint128).max) revert Overflow();
        return uint128(x);
    }

    /// @notice Downcast to uint64 or revert on overflow.
    /// @param x Value to cast.
    /// @return x as uint64.
    function _u64(uint256 x) private pure returns (uint64) {
        if (x > type(uint64).max) revert Overflow();
        return uint64(x);
    }
}
