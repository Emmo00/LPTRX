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
    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;
    /// ln(1.0001) * 1e18
    uint256 internal constant LN_TICK_WAD = 99_995_000_333_308;
    /// Reference liquidity used for scale-free ratio calculations.
    uint128 internal constant L_REF = 1e24;

    struct RangeParams {
        int24 spacing;
        bool numIs1; // numeraire is currency1
        uint256 bMin; // minimum half-width in log price, WAD
        uint256 sFloor; // WAD
    }

    // ------------------------------------------------------ liquidity amounts

    /// @notice Token amounts held by `liquidity` over [sqrtA, sqrtB] at price `sqrtP` (rounded down).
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

    /// @notice Value of (a0, a1) in numeraire units at pool sqrt price `sqrtP`.
    function value(uint256 a0, uint256 a1, uint160 sqrtP, bool numIs1) internal pure returns (uint256) {
        if (numIs1) {
            return a1 + FullMath.mulDiv(FullMath.mulDiv(a0, sqrtP, FixedPoint96.Q96), sqrtP, FixedPoint96.Q96);
        }
        return a0 + FullMath.mulDiv(FullMath.mulDiv(a1, FixedPoint96.Q96, sqrtP), FixedPoint96.Q96, sqrtP);
    }

    /// @notice Base-token amount worth `num` numeraire units at `sqrtP`.
    function numeraireToBase(uint256 num, uint160 sqrtP, bool numIs1) internal pure returns (uint256) {
        if (numIs1) {
            // base = currency0; price p = token1/token0
            return FullMath.mulDiv(FullMath.mulDiv(num, FixedPoint96.Q96, sqrtP), FixedPoint96.Q96, sqrtP);
        }
        // base = currency1
        return FullMath.mulDiv(FullMath.mulDiv(num, sqrtP, FixedPoint96.Q96), sqrtP, FixedPoint96.Q96);
    }

    // ---------------------------------------------------------------- ticks

    function poolTick(int24 pTick, bool numIs1) internal pure returns (int24) {
        return numIs1 ? pTick : -pTick;
    }

    /// @notice Map a P-space range to a pool-tick range (lower < upper).
    function poolRange(int24 loP, int24 hiP, bool numIs1) internal pure returns (int24 tl, int24 tu) {
        return numIs1 ? (loP, hiP) : (-hiP, -loP);
    }

    /// @notice P-space center: pool tick -> P-tick, floored to the spacing and clamped to usable ticks.
    function centerTick(int24 twapPoolTick, bool numIs1, int24 spacing) internal pure returns (int24) {
        int256 p = numIs1 ? int256(twapPoolTick) : -int256(twapPoolTick);
        int256 sp = int256(spacing);
        int256 q = p / sp;
        if (p < 0 && p % sp != 0) q--;
        int256 c = q * sp;
        int256 mn = int256(TickMath.minUsableTick(spacing));
        int256 mx = int256(TickMath.maxUsableTick(spacing));
        if (c < mn) c = mn;
        if (c > mx) c = mx;
        return int24(c);
    }

    /// @notice Number of ticks for a log-price distance d (WAD), rounded up.
    function ticksFor(uint256 d) internal pure returns (uint256) {
        return _ceilDiv(d, LN_TICK_WAD);
    }

    /// @notice Stress move in ticks: z * sigma * sqrt(T) / ln(1.0001), rounded up, capped at MAX_TICK.
    function stressTicks(uint256 z, uint256 sigma, uint256 tWad) public pure returns (uint256 t) {
        uint256 sqrtT = FixedPointMathLib.sqrtWad(tWad);
        uint256 d = FixedPointMathLib.mulWad(FixedPointMathLib.mulWad(z, sigma), sqrtT);
        t = _ceilDiv(d, LN_TICK_WAD);
        uint256 cap = uint256(uint24(TickMath.MAX_TICK));
        if (t > cap) t = cap;
    }

    /// @notice True when P-space tick `twP` is strictly outside `[pmP - half, pmP + half]`.
    function outsideBand(int24 twP, int24 pmP, uint256 half) public pure returns (bool) {
        int256 lo = int256(pmP) - int256(half);
        int256 hi = int256(pmP) + int256(half);
        return int256(twP) < lo || int256(twP) > hi;
    }

    // --------------------------------------------------------------- lambda

    /// @notice IL fraction of hold value, lambda_b(P_stress), for a candidate P-space range. Takes the
    ///         worse of the up and down stress prices. Computed exactly from V and H, not approximated.
    /// @notice Worst-side IL fraction (rounded up) plus hold value at the center and at that stress price.
    ///         `hPm / hStress` is the scale-free stand-in for `W_ref / H_stress` on this candidate book.
    /// @dev Memory pointer so `lambda` does not keep every sqrt and amount on the stack (coverage has no via-IR).
    struct Book {
        bool numIs1;
        uint160 sA;
        uint160 sB;
        uint160 sM;
        uint256 x0;
        uint256 y0;
    }

    function lambda(RangeParams memory rp, int24 loP, int24 hiP, int24 centerP, uint256 sTicks)
        public
        pure
        returns (uint256 worst, uint256 hPm, uint256 hStress)
    {
        return _lambda(loadBook(rp, loP, hiP, centerP), centerP, sTicks);
    }

    function loadBook(RangeParams memory rp, int24 loP, int24 hiP, int24 centerP) public pure returns (Book memory b) {
        b.numIs1 = rp.numIs1;
        (int24 tl, int24 tu) = poolRange(loP, hiP, rp.numIs1);
        b.sA = TickMath.getSqrtPriceAtTick(tl);
        b.sB = TickMath.getSqrtPriceAtTick(tu);
        b.sM = TickMath.getSqrtPriceAtTick(poolTick(centerP, rp.numIs1));
        (b.x0, b.y0) = amountsForLiquidity(b.sM, b.sA, b.sB, L_REF);
    }

    function _lambda(Book memory b, int24 centerP, uint256 sTicks)
        public
        pure
        returns (uint256 worst, uint256 hPm, uint256 hStress)
    {
        hPm = value(b.x0, b.y0, b.sM, b.numIs1);
        (worst, hStress) = worseSide(b, centerP, sTicks);
    }

    function worseSide(Book memory b, int24 centerP, uint256 sTicks)
        public
        pure
        returns (uint256 worst, uint256 hStress)
    {
        (uint256 down, uint256 hDown) = lambdaAt(b, int256(centerP) - int256(sTicks));
        (uint256 up, uint256 hUp) = lambdaAt(b, int256(centerP) + int256(sTicks));
        if (down > up || (down == up && hDown < hUp)) return (down, hDown);
        return (up, hUp);
    }

    function lambdaAt(Book memory b, int256 stressP) public pure returns (uint256 lam, uint256 h) {
        if (stressP > TickMath.MAX_TICK) stressP = TickMath.MAX_TICK;
        if (stressP < TickMath.MIN_TICK) stressP = TickMath.MIN_TICK;
        uint160 sS = TickMath.getSqrtPriceAtTick(b.numIs1 ? int24(stressP) : int24(-stressP));
        h = value(b.x0, b.y0, sS, b.numIs1);
        lam = _lamFromV(h, curveAt(sS, b.sA, b.sB, b.numIs1));
    }

    function curveAt(uint160 sS, uint160 sA, uint160 sB, bool numIs1) public pure returns (uint256) {
        (uint256 xs, uint256 ys) = amountsForLiquidity(sS, sA, sB, L_REF);
        return value(xs, ys, sS, numIs1);
    }

    function _lamFromV(uint256 h, uint256 v) public pure returns (uint256) {
        return h > v ? FullMath.mulDivRoundingUp(h - v, WAD, h) : 0;
    }

    /// @notice k_stress = c_max * s_F * (hPm / hStress) * T, rounded up. Zero when the stress hold is zero.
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

    /// @notice s_min = max(s_floor, lambda + k_stress)
    function sMin(RangeParams memory rp, uint256 lam, uint256 k) internal pure returns (uint256) {
        uint256 s = lam + k;
        return s > rp.sFloor ? s : rp.sFloor;
    }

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

    /// @notice Marked claims. While Return equity is positive, Fixed receives s_F * H + K and nothing above it.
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

    /// @notice One EWMA step. `d` is the residual versus the previous mean. Variance is (1-w)*v + w*d^2.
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

    /// @notice Candidate range of n spacing-steps either side of the center, clamped to usable ticks.
    function candidate(RangeParams memory rp, int24 centerP, uint256 n) internal pure returns (int24 lo, int24 hi) {
        int256 h = int256(n) * int256(rp.spacing);
        int256 l = int256(centerP) - h;
        int256 u = int256(centerP) + h;
        int256 mn = int256(TickMath.minUsableTick(rp.spacing));
        int256 mx = int256(TickMath.maxUsableTick(rp.spacing));
        lo = int24(l < mn ? mn : l);
        hi = int24(u > mx ? mx : u);
    }

    /// @notice Smallest n at which the candidate is the full usable range.
    function fullN(RangeParams memory rp, int24 centerP) internal pure returns (uint256 n) {
        int256 sp = int256(rp.spacing);
        int256 a = (int256(centerP) - int256(TickMath.minUsableTick(rp.spacing))) / sp;
        int256 b = (int256(TickMath.maxUsableTick(rp.spacing)) - int256(centerP)) / sp;
        n = uint256(a > b ? a : b);
        if (n == 0) n = 1;
    }

    /// @notice s_0: the collateral requirement under full range (the hard limit).
    function hardLimit(RangeParams memory rp, int24 centerP, uint256 sTicks, uint256 cMax, uint256 sF, uint256 tWad)
        public
        pure
        returns (uint256)
    {
        (int24 lo, int24 hi) = candidate(rp, centerP, fullN(rp, centerP));
        return _requirement(rp, lo, hi, centerP, sTicks, cMax, sF, tWad);
    }

    /// @notice Range rule: the smallest half-width b >= b_min such that s_R >= s_min(b), by binary
    ///         search over spacing steps. If even full range fails (s_R < s_0), returns full range
    ///         with feasible = false. s_min includes k_stress, not c_max * dt alone.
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

    /// @notice Exact-input swap that moves holdings (h0, h1) toward the split the target range wants
    ///         at the TWAP price. Returns amountIn = 0 when nothing needs to move.
    function rebalanceSwap(uint256 h0, uint256 h1, uint160 sM, uint160 sA, uint160 sB, bool numIs1)
        public
        pure
        returns (bool zeroForOne, uint256 amountIn)
    {
        (uint256 t0, uint256 t1) = amountsForLiquidity(sM, sA, sB, L_REF);
        uint256 tTot = value(t0, t1, sM, numIs1);
        if (tTot == 0) return (false, 0);
        uint256 wv = value(h0, h1, sM, numIs1);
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

    function _ceilDiv(uint256 a, uint256 b) private pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }
}
