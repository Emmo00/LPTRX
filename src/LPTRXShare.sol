// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC20 } from "solady/tokens/ERC20.sol";

/// @notice Minimal vault views the share token needs for ERC-4626-style conversions.
interface ILPTRXVault {
    /// @notice Marked NAV of `side` in numeraire units as of the last settlement.
    /// @param side 0 = Fixed, 1 = Return.
    /// @return Side NAV.
    function navOf(uint256 side) external view returns (uint256);

    /// @notice Virtual share supply of `side` (minted + unminted + queued redeems).
    /// @param side 0 = Fixed, 1 = Return.
    /// @return Virtual supply.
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

    /// @notice Address of the LPTRX hook (sole minter/burner and cure payer).
    address public immutable hook;
    /// @notice Underlying numeraire asset address (for ERC-4626-style views).
    address public immutable asset;
    /// @notice Side index this token represents (0 = Fixed, 1 = Return).
    uint256 public immutable side;
    /// @notice Cached decimals matching the numeraire.
    uint8 private immutable _decimals;
    /// @notice ERC-20 name.
    string private _name;
    /// @notice ERC-20 symbol.
    string private _symbol;

    /// @notice Cumulative cure assets per share, scaled by 1e18.
    uint256 public accPerShare;
    /// @notice Last `accPerShare` snapshot already applied to `owed` for each holder.
    mapping(address => uint256) public userAcc;
    /// @notice Cure assets owed to each holder, not yet claimed via the hook.
    mapping(address => uint256) public owed;

    /// @notice Restricts mint/burn/cure accounting to the deploying hook.
    modifier onlyHook() {
        if (msg.sender != hook) revert NotHook();
        _;
    }

    /// @notice Creates a share token; `msg.sender` becomes the immutable hook.
    /// @param name_ ERC-20 name.
    /// @param symbol_ ERC-20 symbol.
    /// @param asset_ Numeraire asset address.
    /// @param decimals_ Decimals to report (matches numeraire).
    /// @param side_ 0 = Fixed, 1 = Return.
    constructor(string memory name_, string memory symbol_, address asset_, uint8 decimals_, uint256 side_) {
        hook = msg.sender;
        asset = asset_;
        side = side_;
        _decimals = decimals_;
        _name = name_;
        _symbol = symbol_;
    }

    /// @notice ERC-20 name.
    /// @return Token name.
    function name() public view override returns (string memory) {
        return _name;
    }

    /// @notice ERC-20 symbol.
    /// @return Token symbol.
    function symbol() public view override returns (string memory) {
        return _symbol;
    }

    /// @notice ERC-20 decimals (mirrors the numeraire).
    /// @return Decimal places.
    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    // ------------------------------------------------------ ERC-4626-style views

    /// @notice Side NAV in numeraire units as of the last settlement.
    /// @return Total assets attributable to this side.
    function totalAssets() external view returns (uint256) {
        return ILPTRXVault(hook).navOf(side);
    }

    /// @notice Convert shares to assets at last-boundary NAV.
    /// @dev Mid-epoch mark is not reflected. +1 rounds against the caller.
    /// @param shares Share amount.
    /// @return Asset amount in numeraire.
    function convertToAssets(uint256 shares) external view returns (uint256) {
        ILPTRXVault v = ILPTRXVault(hook);
        return shares * (v.navOf(side) + 1) / (v.virtualSupplyOf(side) + 1);
    }

    /// @notice Convert assets to shares at last-boundary NAV.
    /// @dev Mid-epoch mark is not reflected. +1 rounds against the caller.
    /// @param assets Asset amount in numeraire.
    /// @return Share amount.
    function convertToShares(uint256 assets) external view returns (uint256) {
        ILPTRXVault v = ILPTRXVault(hook);
        return assets * (v.virtualSupplyOf(side) + 1) / (v.navOf(side) + 1);
    }

    // ------------------------------------------------------------- hook only

    /// @notice Mint shares to `to`, backdating cure accrual from `backdatedAcc`.
    /// @param to Recipient.
    /// @param amount Shares to mint.
    /// @param backdatedAcc Accumulator value the shares were priced at; any cure credited since
    ///        then is added to `owed` so claimants who mint late lose nothing.
    function mint(address to, uint256 amount, uint256 backdatedAcc) external onlyHook {
        _mint(to, amount); // _beforeTokenTransfer accrues `to` at the current accumulator first
        uint256 acc = accPerShare;
        if (acc > backdatedAcc) owed[to] += amount * (acc - backdatedAcc) / 1e18;
    }

    /// @notice Burn shares from `from` (used when queuing a redeem).
    /// @param from Holder.
    /// @param amount Shares to burn.
    function burn(address from, uint256 amount) external onlyHook {
        _burn(from, amount);
    }

    /// @notice Credit a forced Fixed-side cure across `supply` shares via the accumulator.
    /// @param assets Numeraire amount of cure to distribute.
    /// @param supply Virtual supply (minted + owed-but-unminted shares) the cure is spread over.
    ///        Floor division may leave dust wei of cure unallocated — accepted vs reverting settlement.
    function creditCure(uint256 assets, uint256 supply) external onlyHook {
        if (supply == 0) return;
        accPerShare += assets * 1e18 / supply;
    }

    /// @notice Accrue and pull the caller's outstanding cure balance (hook pays it out).
    /// @param user Holder to settle.
    /// @return amount Cure assets owed (cleared to zero).
    function takeOwed(address user) external onlyHook returns (uint256 amount) {
        _accrue(user);
        amount = owed[user];
        owed[user] = 0;
    }

    // -------------------------------------------------------------- internals

    /// @notice Accrue cure on both sides of a transfer before balances change.
    /// @param from Sender (zero on mint).
    /// @param to Recipient (zero on burn).
    function _beforeTokenTransfer(address from, address to, uint256) internal override {
        if (from != address(0)) _accrue(from);
        if (to != address(0)) _accrue(to);
    }

    /// @notice Fold pending accumulator growth into `owed[a]` and snapshot `userAcc`.
    /// @param a Holder to accrue.
    function _accrue(address a) internal {
        uint256 acc = accPerShare;
        owed[a] += balanceOf(a) * (acc - userAcc[a]) / 1e18;
        userAcc[a] = acc;
    }
}
