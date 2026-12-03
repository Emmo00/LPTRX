// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice Reference (risk-free) rate adapter read once per epoch start to set c_min
///         (the minimum Fixed-side coupon rate).
/// @dev Must be a view call that returns an annualized rate in WAD (0.04e18 = 4%).
///      The hook calls it with a gas stipend and ignores reverts, falling back to an immutable constant.
interface IRateSource {
    /// @notice Current annualized reference rate used as c_min when in (0, MAX_REF_RATE].
    /// @return annualRateWad Rate in WAD (1e18 = 100% per year).
    function currentRate() external view returns (uint256 annualRateWad);
}
