// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPTRXMath} from "../src/libraries/LPTRXMath.sol";
import {OracleLib} from "../src/libraries/OracleLib.sol";

contract LPTRXMathTest is Test {
    using OracleLib for OracleLib.Oracle;

    OracleLib.Oracle internal oracle;

    function _rp(bool numIs1) internal pure returns (LPTRXMath.RangeParams memory) {
        return LPTRXMath.RangeParams({spacing: 60, numIs1: numIs1, bMin: 0.1e18, sFloor: 0.1e18});
    }

    // ------------------------------------------------------------------ lambda

    /// Full-range IL fraction at a 4x move is 1 - 2*sqrt(4)/(1+4) = 20%.
    function test_fullRangeLambdaAt4x() public pure {
        LPTRXMath.RangeParams memory rp = _rp(true);
        int24 mn = TickMath.minUsableTick(60);
        int24 mx = TickMath.maxUsableTick(60);
        uint256 lam = LPTRXMath.lambda(rp, mn, mx, 0, 13863);
        assertApproxEqAbs(lam, 0.2e18, 0.005e18);
    }

    /// The numeraire orientation must not change lambda for a centered range.
    function test_lambdaSymmetricAcrossNumeraire() public pure {
        int24 mn = TickMath.minUsableTick(60);
        int24 mx = TickMath.maxUsableTick(60);
        uint256 a = LPTRXMath.lambda(_rp(true), mn, mx, 0, 13863);
        uint256 b = LPTRXMath.lambda(_rp(false), mn, mx, 0, 13863);
        assertApproxEqAbs(a, b, 0.001e18);
    }

    // ------------------------------------------------------------------ ranges

    function test_moreCollateralGivesNarrowerRange() public pure {
        LPTRXMath.RangeParams memory rp = _rp(true);
        (int24 lo1, int24 hi1, bool f1,) = LPTRXMath.solveRange(rp, 0, 0.21e18, 6931, 0.005e18);
        (int24 lo2, int24 hi2, bool f2,) = LPTRXMath.solveRange(rp, 0, 0.4e18, 6931, 0.005e18);
        assertTrue(f1);
        assertTrue(f2);
        assertLe(hi2 - lo2, hi1 - lo1);
        // never narrower than b_min (0.10 of log price = about 1000 ticks each side)
        assertGe(hi2 - lo2, 2000);
    }

    function test_infeasibleWhenCollateralBelowHardLimit() public pure {
        (,, bool feasible, uint256 s0) = LPTRXMath.solveRange(_rp(true), 0, 0.05e18, 6931, 0.005e18);
        assertFalse(feasible);
        assertGt(s0, 0.05e18);
    }

    function test_centerTickFloorsToSpacing() public pure {
        assertEq(LPTRXMath.centerTick(-61, true, 60), -120);
        assertEq(LPTRXMath.centerTick(61, true, 60), 60);
        assertEq(LPTRXMath.centerTick(61, false, 60), -120); // negated, then floored
    }

    // ------------------------------------------------------------------ oracle

    function test_twapOfConstantTick() public {
        vm.warp(1_000);
        oracle.record(100);
        vm.warp(1_100);
        oracle.record(100);
        vm.warp(1_200);
        assertEq(int256(oracle.twapTick(uint32(block.timestamp), 150)), 100);
    }

    function test_sameBlockObservationOverwrites() public {
        vm.warp(1_000);
        oracle.record(0);
        vm.warp(1_100);
        oracle.record(500);
        oracle.record(10); // same timestamp: replaces the tick, not a new interval
        assertEq(uint256(oracle.s.count), 2);
        assertEq(int256(oracle.newestTick()), 10);
        assertEq(uint256(oracle.s.sumSq), 100); // (10 - 0)^2
    }

    function test_sigmaIsSeedUntilEnoughHistoryThenZeroWhenFlat() public {
        assertEq(oracle.sigmaAnnual(0.5e18, 0), 0.5e18);
        vm.warp(1_000);
        oracle.record(7);
        vm.warp(2_000);
        oracle.record(7);
        assertEq(oracle.sigmaAnnual(0.5e18, 0), 0);
        assertEq(oracle.sigmaAnnual(0.5e18, 5_000), 0.5e18); // not enough sampled time yet
    }

    /// After the ring wraps, the running sums must cover exactly CAP - 1 intervals.
    function test_ringWrapKeepsRunningSumsConsistent() public {
        uint256 n = uint256(OracleLib.CAP) * 2 + 37;
        for (uint256 i; i < n; ++i) {
            vm.warp(1_000 + i * 10);
            oracle.record(int24(int256((i % 7) * 10)));
        }
        assertEq(uint256(oracle.s.count), uint256(OracleLib.CAP));
        assertEq(uint256(oracle.s.sumDt), 10 * (uint256(OracleLib.CAP) - 1));
    }
}
