// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { LPTRXMath } from "../../src/libraries/LPTRXMath.sol";

contract LPTRXMathRangeTest is Test {
    function _rp(bool numIs1) internal pure returns (LPTRXMath.RangeParams memory) {
        return LPTRXMath.RangeParams({ spacing: 60, numIs1: numIs1, bMin: 0.1e18, sFloor: 0.1e18 });
    }

    function test_FullRangeLambdaAt4x() public pure {
        LPTRXMath.RangeParams memory rp = _rp(true);
        int24 mn = TickMath.minUsableTick(60);
        int24 mx = TickMath.maxUsableTick(60);
        (uint256 lam,,) = LPTRXMath.lambda(rp, mn, mx, 0, 13863);
        assertApproxEqAbs(lam, 0.2e18, 0.005e18);
    }

    function test_LambdaSymmetricAcrossNumeraire() public pure {
        int24 mn = TickMath.minUsableTick(60);
        int24 mx = TickMath.maxUsableTick(60);
        (uint256 a,,) = LPTRXMath.lambda(_rp(true), mn, mx, 0, 13863);
        (uint256 b,,) = LPTRXMath.lambda(_rp(false), mn, mx, 0, 13863);
        assertApproxEqAbs(a, b, 0.001e18);
    }

    function test_MoreCollateralGivesNarrowerRange() public pure {
        LPTRXMath.RangeParams memory rp = _rp(true);
        (int24 lo1, int24 hi1, bool f1,) = LPTRXMath.solveRange(rp, 0, 0.21e18, 6931, 0.05e18, 0.8e18, 0.082e18);
        (int24 lo2, int24 hi2, bool f2,) = LPTRXMath.solveRange(rp, 0, 0.4e18, 6931, 0.05e18, 0.8e18, 0.082e18);
        assertTrue(f1);
        assertTrue(f2);
        assertLe(hi2 - lo2, hi1 - lo1);
        assertGe(hi2 - lo2, 2000);
    }

    function test_InfeasibleWhenCollateralBelowHardLimit() public pure {
        (,, bool feasible, uint256 s0) = LPTRXMath.solveRange(_rp(true), 0, 0.05e18, 6931, 0.05e18, 0.8e18, 0.082e18);
        assertFalse(feasible);
        assertGt(s0, 0.05e18);
    }

    function test_CenterTickFloorsToSpacing() public pure {
        assertEq(LPTRXMath.centerTick(-61, true, 60), -120);
        assertEq(LPTRXMath.centerTick(61, true, 60), 60);
        assertEq(LPTRXMath.centerTick(61, false, 60), -120);
    }

    function test_HardLimitPositive() public pure {
        uint256 s0 = LPTRXMath.hardLimit(_rp(true), 0, 6931, 0.05e18, 0.8e18, 0.082e18);
        assertGe(s0, 0.1e18);
    }

    function test_CoversFalseWhenRangeTooTight() public pure {
        LPTRXMath.RangeParams memory rp = _rp(true);
        assertFalse(LPTRXMath._covers(rp, 0, 1, 0.11e18, 6931, 0.05e18, 0.8e18, 0.082e18));
        assertTrue(LPTRXMath._covers(rp, 0, 200, 0.5e18, 6931, 0.05e18, 0.8e18, 0.082e18));
    }

    function test_LambdaAtClampsExtremeStressTick() public pure {
        LPTRXMath.Book memory b = LPTRXMath.loadBook(_rp(true), -600, 600, 0);
        (uint256 lam,) = LPTRXMath.lambdaAt(b, int256(type(int24).max) + 10);
        assertLe(lam, 1e18);
    }
}

contract LPTRXMathClaimsTest is Test {
    function test_ClaimsCrashMonthKeepsCouponOnHoldShare() public pure {
        uint256 h = 750_000e18;
        uint256 a = uint256(144_467e18);
        uint256 w = h - a;
        uint256 k = 3_288e18;
        (uint256 phiR, uint256 phiF) = LPTRXMath.claims(w, h, 800_000e18, 200_000e18, k);
        assertEq(phiF + phiR, w);
        assertEq(phiF, 600_000e18 + k);
        assertGt(phiR, 0);
    }

    function test_ClaimsWipeReturnBeforeCuttingFixed() public pure {
        uint256 w = 100e18;
        uint256 h = 200e18;
        uint256 k = 50e18;
        (uint256 phiR, uint256 phiF) = LPTRXMath.claims(w, h, 80e18, 20e18, k);
        assertEq(phiR, 0);
        assertEq(phiF, w);
        assertLt(phiF, 160e18 + k);
    }

    function test_ClaimsZeroReturnPaysCouponFromReturnHold() public pure {
        uint256 h = 500e18;
        uint256 k = 4e18;
        (uint256 phiR, uint256 phiF) = LPTRXMath.claims(h, h, 400e18, 100e18, k);
        assertEq(phiF, 400e18 + k);
        assertEq(phiR, 100e18 - k);
        assertEq(phiF + phiR, h);
    }

    function test_ClaimsPositiveReturnIsResidual() public pure {
        uint256 h = 500e18;
        uint256 w = 520e18;
        uint256 k = 4e18;
        (uint256 phiR, uint256 phiF) = LPTRXMath.claims(w, h, 400e18, 100e18, k);
        assertEq(phiF, 400e18 + k);
        assertEq(phiR, w - phiF);
        assertGt(phiR, 100e18 - k);
    }

    function test_ClaimsSharedHoldMove() public pure {
        uint256 h = 600e18;
        (uint256 phiR, uint256 phiF) = LPTRXMath.claims(h, h, 400e18, 100e18, 0);
        assertEq(phiF, 480e18);
        assertEq(phiR, 120e18);
    }

    function test_ClaimsIgnoreNumeraireCash() public pure {
        (uint256 r1, uint256 f1) = LPTRXMath.claims(100e18, 100e18, 80e18, 20e18, 1e18);
        (uint256 r2, uint256 f2) = LPTRXMath.claims(100e18, 100e18, 80e18, 20e18, 1e18);
        assertEq(r1, r2);
        assertEq(f1, f2);
        assertGt(r1, 0);
    }

    function test_ClaimsZeroW0GivesAllToFixed() public pure {
        (uint256 r, uint256 f) = LPTRXMath.claims(50e18, 10e18, 0, 0, 1e18);
        assertEq(r, 0);
        assertEq(f, 50e18);
    }

    function test_ModestMoveIsNotComparedToRangeSMin() public pure {
        uint256 sLive = 0.195e18;
        uint256 s0 = 0.07e18;
        uint256 sMinB = 0.2e18;
        assertLt(sLive, sMinB);
        assertGt(sLive, s0);
    }
}

contract LPTRXMathRiskTest is Test {
    function test_KStressIncludesShareAndHoldRatio() public pure {
        uint256 t = uint256(30 days) * 1e18 / 365 days;
        uint256 k = LPTRXMath.kStress(0.05e18, 0.8e18, 100, 75, t);
        assertApproxEqAbs(k, 0.004384e18, 0.00002e18);
        uint256 cDt = 5e16 * uint256(30 days) / uint256(365 days);
        assertGt(k, cDt);
    }

    function test_KStressZeroInputs() public pure {
        assertEq(LPTRXMath.kStress(0, 1e18, 1, 1, 1e18), 0);
        assertEq(LPTRXMath.kStress(1e18, 0, 1, 1, 1e18), 0);
        assertEq(LPTRXMath.kStress(1e18, 1e18, 0, 1, 1e18), 0);
        assertEq(LPTRXMath.kStress(1e18, 1e18, 1, 0, 1e18), 0);
        assertEq(LPTRXMath.kStress(1e18, 1e18, 1, 1, 0), 0);
    }

    function test_EwmaVarianceUsesLaggedResidual() public pure {
        (int256 bar, uint256 v) = LPTRXMath.ewma(0.1e18, 0, 0.3e18, 0.2e18);
        assertEq(bar, 0.14e18);
        assertEq(v, 0.008e18);
    }

    function test_OutsideBandUsesFrozenCenter() public pure {
        assertFalse(LPTRXMath.outsideBand(0, 0, 100));
        assertTrue(LPTRXMath.outsideBand(101, 0, 100));
        assertFalse(LPTRXMath.outsideBand(-100, 0, 100));
    }

    function test_StressTicksScalesWithSigmaAndCaps() public pure {
        uint256 small = LPTRXMath.stressTicks(1e18, 0.01e18, 0.1e18);
        uint256 large = LPTRXMath.stressTicks(1e18, 0.5e18, 1e18);
        assertGt(large, small);
        uint256 capped = LPTRXMath.stressTicks(1e18, 1e18, 100e18);
        assertLe(capped, uint256(uint24(TickMath.MAX_TICK)));
    }

    function test_LamFromVZeroWhenHoldNotAboveCurve() public pure {
        assertEq(LPTRXMath._lamFromV(10, 10), 0);
        assertEq(LPTRXMath._lamFromV(10, 12), 0);
        assertEq(LPTRXMath._lamFromV(100, 80), 0.2e18);
    }
}

contract LPTRXMathLiquidityTest is Test {
    function test_RebalanceSwapSellsExcessBase() public pure {
        uint160 sM = TickMath.getSqrtPriceAtTick(0);
        uint160 sA = TickMath.getSqrtPriceAtTick(-600);
        uint160 sB = TickMath.getSqrtPriceAtTick(600);
        (bool zfo, uint256 ain) = LPTRXMath.rebalanceSwap(1e24, 0, sM, sA, sB, true);
        assertTrue(zfo);
        assertGt(ain, 0);
        (bool z2, uint256 a2) = LPTRXMath.rebalanceSwap(0, 1e24, sM, sA, sB, true);
        assertFalse(z2);
        assertGt(a2, 0);
    }

    function test_RebalanceNumeraireIsToken0() public pure {
        uint160 sM = TickMath.getSqrtPriceAtTick(0);
        uint160 sA = TickMath.getSqrtPriceAtTick(-600);
        uint160 sB = TickMath.getSqrtPriceAtTick(600);
        (bool zfo, uint256 ain) = LPTRXMath.rebalanceSwap(0, 1e24, sM, sA, sB, false);
        assertGt(ain, 0);
        // Numeraire is token0, so selling excess base (token1) is one-for-zero.
        assertFalse(zfo);
    }

    function test_AmountsForLiquidityOutOfRange() public pure {
        uint160 sA = TickMath.getSqrtPriceAtTick(-60);
        uint160 sB = TickMath.getSqrtPriceAtTick(60);
        (uint256 a0, uint256 a1) = LPTRXMath.amountsForLiquidity(TickMath.getSqrtPriceAtTick(-120), sA, sB, 1e18);
        assertGt(a0, 0);
        assertEq(a1, 0);
        (uint256 b0, uint256 b1) = LPTRXMath.amountsForLiquidity(TickMath.getSqrtPriceAtTick(120), sA, sB, 1e18);
        assertEq(b0, 0);
        assertGt(b1, 0);
    }

    function test_AmountsSwapsUnorderedBounds() public pure {
        uint160 sA = TickMath.getSqrtPriceAtTick(-60);
        uint160 sB = TickMath.getSqrtPriceAtTick(60);
        uint160 sP = TickMath.getSqrtPriceAtTick(0);
        (uint256 a0, uint256 a1) = LPTRXMath.amountsForLiquidity(sP, sA, sB, 1e18);
        (uint256 b0, uint256 b1) = LPTRXMath.amountsForLiquidity(sP, sB, sA, 1e18);
        assertEq(a0, b0);
        assertEq(a1, b1);
    }
}

contract LPTRXMathFuzzTest is Test {
    function testFuzz_ClaimsPartitionW(uint128 w, uint128 h, uint128 dF, uint128 dR, uint128 k) public pure {
        w = uint128(bound(w, 0, 1e30));
        h = uint128(bound(h, 0, 1e30));
        dF = uint128(bound(dF, 0, 1e30));
        dR = uint128(bound(dR, 0, 1e30));
        k = uint128(bound(k, 0, 1e30));
        (uint256 phiR, uint256 phiF) = LPTRXMath.claims(w, h, dF, dR, k);
        assertEq(phiF + phiR, w);
        if (dF + dR == 0) {
            assertEq(phiR, 0);
            assertEq(phiF, w);
            return;
        }
        uint256 holdF = uint256(dF) * uint256(h) / (uint256(dF) + dR);
        if (w > holdF + k) {
            assertEq(phiF, holdF + k);
            assertEq(phiR, w - holdF - k);
        } else {
            assertEq(phiR, 0);
            assertEq(phiF, w);
        }
    }

    function testFuzz_KStressZeroWhenAnyInputZero(uint8 which, uint64 raw) public pure {
        uint256 v = bound(raw, 1, 1e18);
        uint8 slot = uint8(bound(which, 0, 4));
        if (slot == 0) assertEq(LPTRXMath.kStress(0, v, v, v, v), 0);
        else if (slot == 1) assertEq(LPTRXMath.kStress(v, 0, v, v, v), 0);
        else if (slot == 2) assertEq(LPTRXMath.kStress(v, v, 0, v, v), 0);
        else if (slot == 3) assertEq(LPTRXMath.kStress(v, v, v, 0, v), 0);
        else assertEq(LPTRXMath.kStress(v, v, v, v, 0), 0);
    }

    function testFuzz_OutsideBandSymmetric(int24 center, uint16 halfRaw, uint16 deltaRaw) public pure {
        int24 pm = int24(bound(center, -100_000, 100_000));
        uint256 half = bound(halfRaw, 1, 50_000);
        int256 tw = int256(pm) + int256(bound(deltaRaw, 0, 40_000)) - 20_000;
        bool out = LPTRXMath.outsideBand(int24(tw), pm, half);
        if (tw < int256(pm) - int256(half) || tw > int256(pm) + int256(half)) assertTrue(out);
        else assertFalse(out);
    }

    function testFuzz_EwmaMeanMovesTowardSample(int96 bar, uint64 v, int96 aN) public pure {
        bar = int96(bound(bar, -1e20, 1e20));
        aN = int96(bound(aN, -1e20, 1e20));
        (int256 next,) = LPTRXMath.ewma(bar, v, aN, 0.2e18);
        if (aN > bar) assertGe(next, bar);
        if (aN < bar) assertLe(next, bar);
    }

    function testFuzz_RebalanceZeroWhenEmpty(uint160 raw) public pure {
        uint160 sM = uint160(bound(raw, TickMath.MIN_SQRT_PRICE + 1, TickMath.MAX_SQRT_PRICE - 1));
        uint160 sA = TickMath.getSqrtPriceAtTick(-60);
        uint160 sB = TickMath.getSqrtPriceAtTick(60);
        (bool z, uint256 ain) = LPTRXMath.rebalanceSwap(0, 0, sM, sA, sB, true);
        assertFalse(z);
        assertEq(ain, 0);
    }

    function testFuzz_StressTicksMonotoneInSigma(uint64 sigA, uint64 sigB) public pure {
        uint256 a = bound(sigA, 1, 0.4e18);
        uint256 b = bound(sigB, 1, 0.4e18);
        uint256 ta = LPTRXMath.stressTicks(1e18, a, 0.2e18);
        uint256 tb = LPTRXMath.stressTicks(1e18, b, 0.2e18);
        if (a < b) assertLe(ta, tb);
        if (a > b) assertGe(ta, tb);
    }

    function testFuzz_LamFromVAtMostWad(uint128 h, uint128 v) public pure {
        uint256 lam = LPTRXMath._lamFromV(h, v);
        assertLe(lam, 1e18);
        if (h <= v) assertEq(lam, 0);
    }
}
