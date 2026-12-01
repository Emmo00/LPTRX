// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC20 } from "solady/tokens/ERC20.sol";

interface ILPTRXVault {
    function navOf(uint256 side) external view returns (uint256);
    function virtualSupplyOf(uint256 side) external view returns (uint256);
}

/// @notice Share token for one side of the LPTRX vault. Async deposits and redemptions are handled
///         by the hook. This is not ERC-7540 and not synchronous ERC-4626. `convertToAssets` and
///         `convertToShares` report last-boundary NAV only.
/// @dev Only the hook can mint or burn. Forced ("cure") redemptions of the Fixed Side are paid
///      through a per-share accumulator so every holder gets their pro rata cut without iteration:
///      `owed` is settled on every balance change, and the hook pays it out on `claimCure()`.
contract LPTRXShare is ERC20 {
    error NotHook();

    address public immutable hook;
    address public immutable asset;
    uint256 public immutable side;
    uint8 private immutable _decimals;
    string private _name;
    string private _symbol;

    /// Cumulative cure assets per share, scaled by 1e18.
    uint256 public accPerShare;
    mapping(address => uint256) public userAcc;
    mapping(address => uint256) public owed;

    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    constructor(string memory name_, string memory symbol_, address asset_, uint8 decimals_, uint256 side_) {
        hook = msg.sender;
        asset = asset_;
        side = side_;
        _decimals = decimals_;
        _name = name_;
        _symbol = symbol_;
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    // ------------------------------------------------------ ERC-4626-style views

    /// @notice Side NAV in numeraire units as of the last settlement.
    function totalAssets() external view returns (uint256) {
        return ILPTRXVault(hook).navOf(side);
    }

    function convertToAssets(uint256 shares) external view returns (uint256) {
        ILPTRXVault v = ILPTRXVault(hook);
        return shares * (v.navOf(side) + 1) / (v.virtualSupplyOf(side) + 1);
    }

    function convertToShares(uint256 assets) external view returns (uint256) {
        ILPTRXVault v = ILPTRXVault(hook);
        return assets * (v.virtualSupplyOf(side) + 1) / (v.navOf(side) + 1);
    }

    // ------------------------------------------------------------- hook only

    /// @param backdatedAcc The accumulator value the shares were priced at; any cure credited since
    ///        then is added to `owed` so claimants who mint late lose nothing.
    function mint(address to, uint256 amount, uint256 backdatedAcc) external onlyHook {
        _mint(to, amount); // _beforeTokenTransfer accrues `to` at the current accumulator first
        uint256 acc = accPerShare;
        if (acc > backdatedAcc) owed[to] += amount * (acc - backdatedAcc) / 1e18;
    }

    function burn(address from, uint256 amount) external onlyHook {
        _burn(from, amount);
    }

    /// @param supply Virtual supply (minted + owed-but-unminted shares) the cure is spread over.
    function creditCure(uint256 assets, uint256 supply) external onlyHook {
        if (supply == 0) return;
        accPerShare += assets * 1e18 / supply;
    }

    function takeOwed(address user) external onlyHook returns (uint256 amount) {
        _accrue(user);
        amount = owed[user];
        owed[user] = 0;
    }

    // -------------------------------------------------------------- internals

    function _beforeTokenTransfer(address from, address to, uint256) internal override {
        if (from != address(0)) _accrue(from);
        if (to != address(0)) _accrue(to);
    }

    function _accrue(address a) internal {
        uint256 acc = accPerShare;
        owed[a] += balanceOf(a) * (acc - userAcc[a]) / 1e18;
        userAcc[a] = acc;
    }
}
