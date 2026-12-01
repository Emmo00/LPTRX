// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { LPTRXFlow } from "../../src/libraries/LPTRXFlow.sol";

/// @notice Pure Flow helpers that do not need a live PoolManager.
contract LPTRXFlowTipTest is Test {
    function _cfg(uint256 tipFee, uint256 tipMax, uint256 tipGas) internal pure returns (LPTRXFlow.Cfg memory c) {
        c.tipFee = tipFee;
        c.tipMax = tipMax;
        c.tipGas = tipGas;
    }

    function test_TipIsZeroWhenSharesAreZero() public pure {
        uint256 tip = LPTRXFlow.tipOf(_cfg(0, 0, 0), 100e18, 50e18);
        assertEq(tip, 0);
    }

    function test_TipCapsAtMaxShareOfVault() public pure {
        // fee share of 50e18 at 10% is 5e18; max is 1% of 100e18 = 1e18.
        uint256 tip = LPTRXFlow.tipOf(_cfg(0.1e18, 0.01e18, 0), 100e18, 50e18);
        assertEq(tip, 1e18);
    }

    function test_TipUsesGasFloorWhenLargerThanFeeShare() public pure {
        uint256 tip = LPTRXFlow.tipOf(_cfg(0, 0.05e18, 2e18), 100e18, 0);
        assertEq(tip, 2e18);
    }

    function test_TipCannotExceedGrossValue() public pure {
        uint256 tip = LPTRXFlow.tipOf(_cfg(0, 1e18, 50e18), 10e18, 0);
        assertEq(tip, 10e18);
    }

    function testFuzz_TipNeverExceedsGross(uint96 wGross, uint96 feeVal, uint64 fee, uint64 maxShare, uint64 gas)
        public
        pure
    {
        uint256 w = bound(wGross, 0, 1e30);
        uint256 f = bound(feeVal, 0, 1e30);
        LPTRXFlow.Cfg memory c = _cfg(bound(fee, 0, 1e18), bound(maxShare, 0, 1e18), bound(gas, 0, 1e30));
        uint256 tip = LPTRXFlow.tipOf(c, w, f);
        assertLe(tip, w);
    }
}
