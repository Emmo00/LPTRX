// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { OracleLib } from "../../src/libraries/OracleLib.sol";

contract OracleLibTest is Test {
    using OracleLib for OracleLib.Oracle;

    OracleLib.Oracle internal oracle;

    function test_TwapOfConstantTick() public {
        vm.warp(1_000);
        oracle.record(100);
        vm.warp(1_100);
        oracle.record(100);
        vm.warp(1_200);
        assertEq(int256(oracle.twapTick(uint32(block.timestamp), 150)), 100);
    }

    function test_SameBlockObservationOverwrites() public {
        vm.warp(1_000);
        oracle.record(0);
        vm.warp(1_100);
        oracle.record(500);
        oracle.record(10);
        assertEq(uint256(oracle.s.count), 2);
        assertEq(int256(oracle.newestTick()), 10);
        assertEq(uint256(oracle.s.sumSq), 100);
    }

    function test_SigmaIsSeedUntilEnoughHistoryThenZeroWhenFlat() public {
        assertEq(oracle.sigmaAnnual(0.5e18, 0), 0.5e18);
        vm.warp(1_000);
        oracle.record(7);
        vm.warp(2_000);
        oracle.record(7);
        assertEq(oracle.sigmaAnnual(0.5e18, 0), 0);
        assertEq(oracle.sigmaAnnual(0.5e18, 5_000), 0.5e18);
    }

    function test_RingWrapKeepsRunningSumsConsistent() public {
        uint256 n = uint256(OracleLib.CAP) * 2 + 37;
        for (uint256 i; i < n; ++i) {
            vm.warp(1_000 + i * 10);
            oracle.record(int24(int256((i % 7) * 10)));
        }
        assertEq(uint256(oracle.s.count), uint256(OracleLib.CAP));
        assertEq(uint256(oracle.s.sumDt), 10 * (uint256(OracleLib.CAP) - 1));
    }
}
