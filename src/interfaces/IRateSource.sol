// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Reference (risk-free) rate adapter read once per epoch start to set c_min.
/// @dev Must be a view call that returns an annualized rate in WAD (0.04e18 = 4%).
///      The hook calls it with a gas stipend and ignores reverts, falling back to an immutable constant.
interface IRateSource {
    function currentRate() external view returns (uint256 annualRateWad);
}
