// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { FixedPoint96 } from "@uniswap/v4-core/src/libraries/FixedPoint96.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { SqrtPriceMath } from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";

/// @notice Pure math for LPTRX: position valuation, IL fraction (lambda), stress ranges, the
///         range rule (Section 7) and rebalancing swap sizing (Section 8).
///
/// Conventions
///  - "P-space" is the numeraire-quoted price (quote per base). A P-tick is the pool tick when the
///    numeraire is currency1, and the negated pool tick when the numeraire is currency0. Ranges are
///    searched in P-space (symmetric around the TWAP) and mapped to pool ticks at the edge.
///  - Liquidity L is invariant under price inversion, so lambda is computed with a reference L.
///  - All values are in numeraire units; ratios are WAD.
/// @dev `solveRange`, `hardLimit`, `rebalanceSwap`, `stressTicks` and `amountsForLiquidity` are `public`, so
///      they live in a separately deployed, linked library instead of being inlined into the hook.
///      The remaining helpers are `internal` and are inlined where used.
library LPTRXMath {
    /// @notice Fixed-point scale: 1e18 represents a unit ratio (100%).
    uint256 internal constant WAD = 1e18;
    /// @notice Seconds in a 365-day year, used when annualizing volatility and returns.
    uint256 internal constant YEAR = 365 days;
    /// @notice Natural log of the per-tick price factor ln(1.0001), scaled by WAD (tick size in log-price space).
    uint256 internal constant LN_TICK_WAD = 99_995_000_333_308;
    /// @notice Reference liquidity for scale-free token amounts and value ratios (not a live position size).
    uint128 internal constant L_REF = 1e24;

    /// @notice Shared configuration for range construction, impermanent-loss (lambda), and collateral floors.
    struct RangeParams {
        /// @notice Pool tick spacing; candidate range edges are multiples of this increment.
        int24 spacing;
        /// @notice If true, numeraire is pool currency1; if false, numeraire is currency0 (sets P-space vs pool-tick mapping).
        bool numIs1;
        /// @notice Minimum half-width of the LP range in log-price (WAD); the range rule never narrows below this.
        uint256 bMin;
        /// @notice Floor on the minimum Return-side collateral requirement s_min as a WAD share of vault value.
        uint256 sFloor;
    }

    // ------------------------------------------------------ liquidity amounts

    /// @notice Token amounts held by a concentrated position at `sqrtP` within [sqrtA, sqrtB] (rounded down).
    /// @param sqrtP Current sqrt price Q64.96 of the pool.
    /// @param sqrtA Sqrt price at the lower tick bound of the range.
    /// @param sqrtB Sqrt price at the upper tick bound of the range.
    /// @param liquidity Position liquidity L (Uniswap v4 units).
    /// @return amount0 Currency0 amount in the position at `sqrtP`.
    /// @return amount1 Currency1 amount in the position at `sqrtP`.
    /// @dev Built on v4-core's SqrtPriceMath. The periphery LiquidityAmounts library only exposes the
    ///      amounts -> liquidity direction, so this is the inverse.
    function amountsForLiquidity(uint160 sqrtP, uint160 sqrtA, uint160 sqrtB, uint128 liquidity)
        public
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        if (sqrtA > sqrtB) (sqrtA, sqrtB) = (sqrtB, sqrtA);
        if (sqrtP <= sqrtA) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtA, sqrtB, liquidity, false);
        } else if (sqrtP < sqrtB) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtP, sqrtB, liquidity, false);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtP, liquidity, false);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtA, sqrtB, liquidity, false);
        }
    }

    // ------------------------------------------------------------ valuation

    /// @notice Converts a (currency0, currency1) bundle to numeraire value at `sqrtP`.
    /// @param a0 Amount of currency0.
    /// @param a1 Amount of currency1.
    /// @param sqrtP Pool sqrt price Q64.96 used for valuation.
    /// @param numIs1 If true, numeraire is currency1; if false, numeraire is currency0.
    /// @return Numeraire-denominated value of (a0, a1).
    function value(uint256 a0, uint256 a1, uint160 sqrtP, bool numIs1) internal pure returns (uint256) {
        if (numIs1) {
            return a1 + FullMath.mulDiv(FullMath.mulDiv(a0, sqrtP, FixedPoint96.Q96), sqrtP, FixedPoint96.Q96);
        }
        return a0 + FullMath.mulDiv(FullMath.mulDiv(a1, FixedPoint96.Q96, sqrtP), FixedPoint96.Q96, sqrtP);
    }

    /// @notice Converts a numeraire notional into the equivalent amount of the base (non-numeraire) token at `sqrtP`.
    /// @param num Value expressed in numeraire units.
    /// @param sqrtP Pool sqrt price Q64.96 for the conversion.
    /// @param numIs1 If true, base is currency0; if false, base is currency1.
    /// @return Base-token amount equivalent to `num` numeraire.
    function numeraireToBase(uint256 num, uint160 sqrtP, bool numIs1) internal pure returns (uint256) {
        if (numIs1) {
            // base = currency0; price p = token1/token0
            return FullMath.mulDiv(FullMath.mulDiv(num, FixedPoint96.Q96, sqrtP), FixedPoint96.Q96, sqrtP);
        }
        // base = currency1
        return FullMath.mulDiv(FullMath.mulDiv(num, sqrtP, FixedPoint96.Q96), sqrtP, FixedPoint96.Q96);
    }

    // ---------------------------------------------------------------- ticks

    /// @notice Maps a P-space tick to the corresponding Uniswap pool tick.
    /// @param pTick Tick in numeraire (P) price space.
    /// @param numIs1 If true, P-space matches pool ticks; if false, pool tick is the negation of P-space.
    /// @return Pool tick index used by TickMath.
    function poolTick(int24 pTick, bool numIs1) internal pure returns (int24) {
        return numIs1 ? pTick : -pTick;
    }

    /// @notice Maps a P-space tick interval [loP, hiP] to pool ticks with tl < tu.
    /// @param loP Lower P-space tick of the range.
    /// @param hiP Upper P-space tick of the range.
    /// @param numIs1 Numeraire-side flag controlling the P-space to pool-tick map.
    /// @return tl Lower pool tick (strictly less than upper when valid).
    /// @return tu Upper pool tick.
    function poolRange(int24 loP, int24 hiP, bool numIs1) internal pure returns (int24 tl, int24 tu) {
        return numIs1 ? (loP, hiP) : (-hiP, -loP);
    }

    /// @notice Derives the symmetric range center in P-space from the TWAP pool tick.
    /// @param twapPoolTick Time-weighted average pool tick.
    /// @param numIs1 If true, convert pool tick to P-space without negation; if false, negate first.
    /// @param spacing Pool tick spacing for flooring the center to a valid tick.
    /// @return P-space center tick, floored to spacing and clamped to min/max usable ticks.
    function centerTick(int24 twapPoolTick, bool numIs1, int24 spacing) internal pure returns (int24) {
        int256 p = numIs1 ? int256(twapPoolTick) : -int256(twapPoolTick);
        int256 sp = int256(spacing);
        int256 q = p / sp;
        // Solidity truncates toward zero; floor negative non-multiples so the center never sits above TWAP.
        if (p < 0 && p % sp != 0) q--;
        int256 c = q * sp;
        int256 mn = int256(TickMath.minUsableTick(spacing));
        int256 mx = int256(TickMath.maxUsableTick(spacing));
        if (c < mn) c = mn;
        if (c > mx) c = mx;
        return int24(c);
    }

    /// @notice Converts a log-price distance to a tick count, rounded up.
    /// @param d Log-price half-width or move size in WAD (same units as LN_TICK_WAD).
    /// @return Tick count equivalent to `d`, using ceil division by LN_TICK_WAD.
    function ticksFor(uint256 d) internal pure returns (uint256) {
        return _ceilDiv(d, LN_TICK_WAD);
    }

    /// @notice Stress move size in ticks from volatility and horizon (rounded up, capped at MAX_TICK).
    /// @param z Stress multiplier: number of standard deviations for the stress move (WAD).
    /// @param sigma Annualized return volatility in WAD.
    /// @param tWad Time horizon as a fraction of a year in WAD (T).
    /// @return t Stress distance in P-space ticks: z * sigma * sqrt(T) / ln(1.0001), rounded up.
    function stressTicks(uint256 z, uint256 sigma, uint256 tWad) public pure returns (uint256 t) {
        uint256 sqrtT = FixedPointMathLib.sqrtWad(tWad);
        uint256 d = FixedPointMathLib.mulWad(FixedPointMathLib.mulWad(z, sigma), sqrtT);
        t = _ceilDiv(d, LN_TICK_WAD);
        uint256 cap = uint256(uint24(TickMath.MAX_TICK));
        if (t > cap) t = cap;
    }

    /// @notice Reports whether a TWAP tick lies outside a symmetric P-space band around the mark.
    /// @param twP Time-weighted average tick in P-space.
    /// @param pmP Mark / center tick in P-space.
    /// @param half Half-width of the band in P-space ticks.
    /// @return True if `twP` is strictly below pmP - half or strictly above pmP + half.
    function outsideBand(int24 twP, int24 pmP, uint256 half) public pure returns (bool) {
        int256 lo = int256(pmP) - int256(half);
        int256 hi = int256(pmP) + int256(half);
        return int256(twP) < lo || int256(twP) > hi;
    }

    // --------------------------------------------------------------- lambda

    /// @notice Cached geometry and token amounts for one candidate range at L_REF (used in lambda paths).
    /// @dev Stored in memory so `lambda` does not retain every sqrt price and amount on the stack (coverage has no via-IR).
    struct Book {
        /// @notice If true, numeraire is currency1; governs value() and stress tick sign.
        bool numIs1;
        /// @notice Sqrt price at the lower pool-tick edge of the candidate range.
        uint160 sA;
        /// @notice Sqrt price at the upper pool-tick edge of the candidate range.
        uint160 sB;
        /// @notice Sqrt price at the range center (mark / TWAP) in pool coordinates.
        uint160 sM;
        /// @notice Currency0 amount for liquidity L_REF at mark inside the range.
        uint256 x0;
        /// @notice Currency1 amount for liquidity L_REF at mark inside the range.
        uint256 y0;
    }

    /// @notice Worst-side impermanent-loss fraction lambda and hold values for a candidate P-space range.
    /// @param rp Range configuration (spacing, numeraire side, bMin, sFloor).
    /// @param loP Lower P-space tick of the candidate range.
    /// @param hiP Upper P-space tick of the candidate range.
    /// @param centerP P-space center tick (mark).
    /// @param sTicks Stress move size in ticks (from stressTicks).
    /// @return worst Largest IL fraction of hold value over up/down stress (WAD, rounded up).
    /// @return hPm Hold-portfolio value at mark (center) in numeraire at L_REF.
    /// @return hStress Hold-portfolio value at the stress price that produced `worst`, in numeraire.
    /// @dev Computed exactly from hold vs curve values V and H, not from approximations; hPm/hStress scales k_stress.
    function lambda(RangeParams memory rp, int24 loP, int24 hiP, int24 centerP, uint256 sTicks)
        public
        pure
        returns (uint256 worst, uint256 hPm, uint256 hStress)
    {
        return _lambda(loadBook(rp, loP, hiP, centerP), centerP, sTicks);
    }

    /// @notice Builds a Book for a candidate range: pool sqrt bounds and L_REF token amounts at mark.
    /// @param rp Range configuration.
    /// @param loP Lower P-space tick of the candidate.
    /// @param hiP Upper P-space tick of the candidate.
    /// @param centerP P-space center tick.
    /// @return b Filled Book struct for lambda and requirement helpers.
    function loadBook(RangeParams memory rp, int24 loP, int24 hiP, int24 centerP) public pure returns (Book memory b) {
        b.numIs1 = rp.numIs1;
        (int24 tl, int24 tu) = poolRange(loP, hiP, rp.numIs1);
        b.sA = TickMath.getSqrtPriceAtTick(tl);
        b.sB = TickMath.getSqrtPriceAtTick(tu);
        b.sM = TickMath.getSqrtPriceAtTick(poolTick(centerP, rp.numIs1));
        (b.x0, b.y0) = amountsForLiquidity(b.sM, b.sA, b.sB, L_REF);
    }

    /// @notice Internal lambda entry: mark hold value then worst-side IL over stress moves.
    /// @param b Preloaded range geometry and L_REF amounts at mark.
    /// @param centerP P-space center tick used for up/down stress offsets.
    /// @param sTicks Stress move half-width in ticks applied above and below centerP.
    /// @return worst Worst-case IL fraction (WAD).
    /// @return hPm Hold value at mark.
    /// @return hStress Hold value at the stress tick that achieved `worst`.
    function _lambda(Book memory b, int24 centerP, uint256 sTicks)
        public
        pure
        returns (uint256 worst, uint256 hPm, uint256 hStress)
    {
        hPm = value(b.x0, b.y0, b.sM, b.numIs1);
        (worst, hStress) = worseSide(b, centerP, sTicks);
    }

    /// @notice Picks the worse IL side between stress moves below and above the center tick.
    /// @param b Book with range geometry and mark amounts.
    /// @param centerP P-space center tick.
    /// @param sTicks Stress offset in ticks applied up and down from centerP.
    /// @return worst Larger of the two side lambdas (WAD).
    /// @return hStress Hold value at the stress price that produced `worst`.
    /// @dev On a tie in lambda, returns the side with smaller hStress so k_stress (∝ hPm/hStress) is maximized.
    function worseSide(Book memory b, int24 centerP, uint256 sTicks)
        public
        pure
        returns (uint256 worst, uint256 hStress)
    {
        (uint256 down, uint256 hDown) = lambdaAt(b, int256(centerP) - int256(sTicks));
        (uint256 up, uint256 hUp) = lambdaAt(b, int256(centerP) + int256(sTicks));
        // Prefer the worse lambda; on a tie take the smaller H_stress so k_stress (∝ hPm/hStress) is larger.
        if (down > up || (down == up && hDown < hUp)) return (down, hDown);
        return (up, hUp);
    }

    /// @notice IL fraction lambda and hold value at a single P-space stress tick.
    /// @param b Book with frozen mark amounts (x0, y0) and range bounds.
    /// @param stressP P-space tick for the stress scenario (clamped to MIN/MAX_TICK).
    /// @return lam Impermanent-loss fraction of hold value at stress: (H - V)+ / H in WAD, rounded up.
    /// @return h Hold-portfolio value H at the stress sqrt price in numeraire.
    function lambdaAt(Book memory b, int256 stressP) public pure returns (uint256 lam, uint256 h) {
        if (stressP > TickMath.MAX_TICK) stressP = TickMath.MAX_TICK;
        if (stressP < TickMath.MIN_TICK) stressP = TickMath.MIN_TICK;
        uint160 sS = TickMath.getSqrtPriceAtTick(b.numIs1 ? int24(stressP) : int24(-stressP));
        h = value(b.x0, b.y0, sS, b.numIs1);
        lam = _lamFromV(h, curveAt(sS, b.sA, b.sB, b.numIs1));
    }

    /// @notice On-curve portfolio value V at stress: redeploy L_REF into the same range at sqrt price sS.
    /// @param sS Sqrt price at the stress scenario.
    /// @param sA Lower sqrt bound of the range.
    /// @param sB Upper sqrt bound of the range.
    /// @param numIs1 Numeraire-side flag for value().
    /// @return Numeraire value V of the curve (rebalanced LP) position at sS.
    function curveAt(uint160 sS, uint160 sA, uint160 sB, bool numIs1) public pure returns (uint256) {
        (uint256 xs, uint256 ys) = amountsForLiquidity(sS, sA, sB, L_REF);
        return value(xs, ys, sS, numIs1);
    }

    /// @notice IL fraction from hold value H and curve value V: max(0, (H - V) / H) in WAD, rounded up.
    /// @param h Hold-portfolio value at stress.
    /// @param v On-curve portfolio value at the same stress price.
    /// @return lam Impermanent-loss fraction lambda (WAD); zero when H <= V.
    function _lamFromV(uint256 h, uint256 v) public pure returns (uint256) {
        return h > v ? FullMath.mulDivRoundingUp(h - v, WAD, h) : 0;
    }

    /// @notice Coupon buffer k_stress added to lambda in the Return collateral requirement (rounded up).
    /// @param cMax Maximum Fixed-side coupon rate over the horizon (WAD).
    /// @param sF Fixed side share of vault value (WAD).
    /// @param hPm Hold value at mark (center).
    /// @param hStress Hold value at the governing stress price.
    /// @param tWad Horizon as fraction of year T (WAD).
    /// @return k_stress Term c_max * s_F * (hPm / hStress) * T in WAD; zero if any input is zero.
    function kStress(uint256 cMax, uint256 sF, uint256 hPm, uint256 hStress, uint256 tWad)
        public
        pure
        returns (uint256)
    {
        if (cMax == 0 || sF == 0 || hPm == 0 || hStress == 0 || tWad == 0) return 0;
        uint256 a = FullMath.mulDivRoundingUp(cMax, sF, WAD);
        uint256 b = FullMath.mulDivRoundingUp(a, hPm, hStress);
        return FullMath.mulDivRoundingUp(b, tWad, WAD);
    }

    /// @notice Minimum Return-side collateral share for a range: max(s_floor, lambda + k_stress).
    /// @param rp Range params supplying s_floor.
    /// @param lam Impermanent-loss fraction lambda (WAD).
    /// @param k Coupon buffer k_stress (WAD).
    /// @return s_min Required Return share s_R minimum (WAD).
    function sMin(RangeParams memory rp, uint256 lam, uint256 k) internal pure returns (uint256) {
        uint256 s = lam + k;
        return s > rp.sFloor ? s : rp.sFloor;
    }

    /// @notice Return-side collateral requirement s_min for a P-space range [lo, hi].
    /// @param rp Range configuration.
    /// @param lo Lower P-space tick of the candidate range.
    /// @param hi Upper P-space tick of the candidate range.
    /// @param centerP P-space center tick.
    /// @param sTicks Stress move size in ticks for lambda.
    /// @param cMax Maximum coupon rate c_max (WAD).
    /// @param sF Fixed side vault share s_F (WAD).
    /// @param tWad Horizon T as WAD fraction of a year.
    /// @return Collateral requirement s_min = max(s_floor, lambda + k_stress) for this range.
    function _requirement(
        RangeParams memory rp,
        int24 lo,
        int24 hi,
        int24 centerP,
        uint256 sTicks,
        uint256 cMax,
        uint256 sF,
        uint256 tWad
    ) public pure returns (uint256) {
        (uint256 lam, uint256 hPm, uint256 hStress) = lambda(rp, lo, hi, centerP, sTicks);
        return sMin(rp, lam, kStress(cMax, sF, hPm, hStress, tWad));
    }

    /// @notice Splits marked vault wealth w into Return and Fixed claims Φ_R and Φ_F.
    /// @param w Total marked vault value in numeraire.
    /// @param h Hold value of the LP portfolio at the mark price.
    /// @param dF Fixed tranche deposit notional (for share weighting).
    /// @param dR Return tranche deposit notional (for share weighting).
    /// @param k Accrued coupon / buffer k already owed to Fixed (numeraire).
    /// @return phiR Return-side marked claim Φ_R; absorbs upside after Fixed cap, losses first.
    /// @return phiF Fixed-side marked claim Φ_F; capped at s_F·H + K while Return equity is positive.
    /// @dev While Return equity is positive, Fixed is capped at s_F·H + K; excess (fees − IL − K) is Return's.
    function claims(uint256 w, uint256 h, uint256 dF, uint256 dR, uint256 k)
        public
        pure
        returns (uint256 phiR, uint256 phiF)
    {
        uint256 w0 = dF + dR;
        if (w0 == 0) return (0, w);
        uint256 holdF = FullMath.mulDiv(dF, h, w0);
        phiR = w > holdF + k ? w - holdF - k : 0;
        phiF = w - phiR;
    }

    /// @notice One exponentially weighted moving average step for mean return and variance.
    /// @param aBarPrev Prior EWMA mean of annualized residual return ā (WAD-scaled int).
    /// @param vPrev Prior EWMA variance of residuals (WAD).
    /// @param aN Latest observed annualized residual return a_N (WAD-scaled int).
    /// @param w EWMA weight for the new observation (WAD).
    /// @return aBarNext Updated mean ā after blending in a_N.
    /// @return vNext Updated variance: (1-w)*vPrev + w*(a_N - ā_prev)² (WAD arithmetic).
    function ewma(int256 aBarPrev, uint256 vPrev, int256 aN, uint256 w)
        public
        pure
        returns (int256 aBarNext, uint256 vNext)
    {
        int256 diff = aN - aBarPrev;
        aBarNext = aBarPrev + diff * int256(w) / int256(WAD);
        uint256 d2 = uint256(diff * diff / int256(WAD));
        vNext = FullMath.mulDiv(WAD - w, vPrev, WAD) + FullMath.mulDiv(w, d2, WAD);
    }

    // --------------------------------------------------------------- ranges

    /// @notice Builds a symmetric P-space range n spacing steps on each side of the center.
    /// @param rp Range configuration (spacing and clamps).
    /// @param centerP P-space center tick.
    /// @param n Half-width in multiples of tick spacing.
    /// @return lo Lower P-space tick, clamped to min usable tick.
    /// @return hi Upper P-space tick, clamped to max usable tick.
    function candidate(RangeParams memory rp, int24 centerP, uint256 n) internal pure returns (int24 lo, int24 hi) {
        int256 h = int256(n) * int256(rp.spacing);
        int256 l = int256(centerP) - h;
        int256 u = int256(centerP) + h;
        int256 mn = int256(TickMath.minUsableTick(rp.spacing));
        int256 mx = int256(TickMath.maxUsableTick(rp.spacing));
        lo = int24(l < mn ? mn : l);
        hi = int24(u > mx ? mx : u);
    }

    /// @notice Smallest half-width index n such that candidate spans the entire usable tick domain.
    /// @param rp Range configuration with spacing.
    /// @param centerP P-space center tick.
    /// @return n Number of spacing steps from center to the nearer global bound (at least 1).
    function fullN(RangeParams memory rp, int24 centerP) internal pure returns (uint256 n) {
        int256 sp = int256(rp.spacing);
        int256 a = (int256(centerP) - int256(TickMath.minUsableTick(rp.spacing))) / sp;
        int256 b = (int256(TickMath.maxUsableTick(rp.spacing)) - int256(centerP)) / sp;
        n = uint256(a > b ? a : b);
        if (n == 0) n = 1;
    }

    /// @notice Hard limit s_0: minimum Return collateral required even at the widest (full) range.
    /// @param rp Range configuration.
    /// @param centerP P-space center tick.
    /// @param sTicks Stress move size in ticks.
    /// @param cMax Maximum coupon rate c_max (WAD).
    /// @param sF Fixed side share s_F (WAD).
    /// @param tWad Horizon T (WAD year fraction).
    /// @return s0 Collateral requirement s_min over the full usable P-space range.
    function hardLimit(RangeParams memory rp, int24 centerP, uint256 sTicks, uint256 cMax, uint256 sF, uint256 tWad)
        public
        pure
        returns (uint256)
    {
        (int24 lo, int24 hi) = candidate(rp, centerP, fullN(rp, centerP));
        return _requirement(rp, lo, hi, centerP, sTicks, cMax, sF, tWad);
    }

    /// @notice Range rule: narrowest LP band with half-width >= b_min whose requirement satisfies s_R >= s_min.
    /// @param rp Range configuration including b_min and s_floor.
    /// @param centerP P-space center tick.
    /// @param sR Actual Return side share of vault value s_R (WAD) to compare against s_min.
    /// @param sTicks Stress move size in ticks for lambda and k_stress.
    /// @param cMax Maximum coupon rate c_max (WAD).
    /// @param sF Fixed side share s_F (WAD).
    /// @param tWad Horizon T (WAD year fraction).
    /// @return loP Lower P-space tick of the chosen range.
    /// @return hiP Upper P-space tick of the chosen range.
    /// @return feasible False when s_R < s_0 even at full range; true when a qualifying band was found.
    /// @return s0 Hard limit s_0 at full range (same as hardLimit output).
    /// @dev Binary search over spacing steps; s_min includes lambda + k_stress, not c_max * dt alone.
    function solveRange(
        RangeParams memory rp,
        int24 centerP,
        uint256 sR,
        uint256 sTicks,
        uint256 cMax,
        uint256 sF,
        uint256 tWad
    ) public pure returns (int24 loP, int24 hiP, bool feasible, uint256 s0) {
        uint256 nFull = fullN(rp, centerP);
        (loP, hiP) = candidate(rp, centerP, nFull);
        s0 = _requirement(rp, loP, hiP, centerP, sTicks, cMax, sF, tWad);
        if (sR < s0) return (loP, hiP, false, s0);
        (loP, hiP) = candidate(rp, centerP, _tightestN(rp, centerP, sR, sTicks, cMax, sF, tWad, nFull));
        feasible = true;
    }

    /// @notice Binary search for the smallest n (>= b_min width) such that s_R covers s_min for that range.
    /// @param rp Range configuration.
    /// @param centerP P-space center tick.
    /// @param sR Return side vault share s_R (WAD).
    /// @param sTicks Stress move in ticks.
    /// @param cMax Maximum coupon c_max (WAD).
    /// @param sF Fixed share s_F (WAD).
    /// @param tWad Horizon T (WAD).
    /// @param nFull Full-range half-width index from fullN.
    /// @return lo Minimal feasible n respecting b_min floor; search lower bound is also the result.
    function _tightestN(
        RangeParams memory rp,
        int24 centerP,
        uint256 sR,
        uint256 sTicks,
        uint256 cMax,
        uint256 sF,
        uint256 tWad,
        uint256 nFull
    ) public pure returns (uint256 lo) {
        lo = _ceilDiv(ticksFor(rp.bMin), uint256(int256(rp.spacing)));
        if (lo == 0) lo = 1;
        if (lo > nFull) lo = nFull;
        uint256 hi = nFull;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_covers(rp, centerP, mid, sR, sTicks, cMax, sF, tWad)) hi = mid;
            else lo = mid + 1;
        }
    }

    /// @notice True when Return share s_R meets or exceeds s_min for the n-step candidate range.
    /// @param rp Range configuration.
    /// @param centerP P-space center tick.
    /// @param n Half-width in spacing steps for candidate().
    /// @param sR Return side vault share s_R (WAD).
    /// @param sTicks Stress move in ticks.
    /// @param cMax Maximum coupon c_max (WAD).
    /// @param sF Fixed share s_F (WAD).
    /// @param tWad Horizon T (WAD).
    /// @return True if s_R >= s_min for the candidate range built with n.
    function _covers(
        RangeParams memory rp,
        int24 centerP,
        uint256 n,
        uint256 sR,
        uint256 sTicks,
        uint256 cMax,
        uint256 sF,
        uint256 tWad
    ) public pure returns (bool) {
        (int24 a, int24 b) = candidate(rp, centerP, n);
        return sR >= _requirement(rp, a, b, centerP, sTicks, cMax, sF, tWad);
    }

    // ------------------------------------------------------------ rebalance

    /// @notice Exact-input swap sizing to align holdings with the target range's token split at TWAP.
    /// @param h0 Current currency0 balance in the vault.
    /// @param h1 Current currency1 balance in the vault.
    /// @param sM Sqrt price at TWAP / mark (range center).
    /// @param sA Lower sqrt bound of the target range.
    /// @param sB Upper sqrt bound of the target range.
    /// @param numIs1 Numeraire-side flag (sets swap direction conventions).
    /// @return zeroForOne Swap direction: true sells currency0 for currency1.
    /// @return amountIn Input amount of the sold token; zero when holdings already match the target split.
    function rebalanceSwap(uint256 h0, uint256 h1, uint160 sM, uint160 sA, uint160 sB, bool numIs1)
        public
        pure
        returns (bool zeroForOne, uint256 amountIn)
    {
        (uint256 t0, uint256 t1) = amountsForLiquidity(sM, sA, sB, L_REF);
        uint256 tTot = value(t0, t1, sM, numIs1);
        if (tTot == 0) return (false, 0);
        uint256 wv = value(h0, h1, sM, numIs1);
        // Match the target range's base/numeraire value split at TWAP (scale-free via L_REF).
        uint256 tBase = numIs1 ? value(t0, 0, sM, true) : value(0, t1, sM, false);
        uint256 hBase = numIs1 ? value(h0, 0, sM, true) : value(0, h1, sM, false);
        uint256 target = FullMath.mulDiv(wv, tBase, tTot);
        if (hBase > target) {
            // sell base for numeraire: base is currency0 iff numeraire is currency1
            zeroForOne = numIs1;
            amountIn = numeraireToBase(hBase - target, sM, numIs1);
        } else if (target > hBase) {
            // spend numeraire for base
            zeroForOne = !numIs1;
            amountIn = target - hBase;
        }
    }

    /// @notice Ceiling division: ceil(a / b) for unsigned integers; returns 0 when a is 0.
    /// @param a Dividend.
    /// @param b Divisor (must be non-zero in all current callers).
    /// @return Smallest integer q such that q * b >= a (equivalently (a - 1) / b + 1 when a > 0).
    function _ceilDiv(uint256 a, uint256 b) private pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }
}
