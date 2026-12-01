// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { LPTRXShare } from "../src/LPTRXShare.sol";

contract FakeVault {
    uint256 public navAmt;
    uint256 public supplyAmt;

    function navOf(uint256) external view returns (uint256) {
        return navAmt;
    }

    function virtualSupplyOf(uint256) external view returns (uint256) {
        return supplyAmt;
    }

    function set(uint256 n, uint256 s) external {
        navAmt = n;
        supplyAmt = s;
    }
}

contract LPTRXShareMetadataTest is Test {
    FakeVault internal vault;
    LPTRXShare internal share;

    function setUp() public {
        vault = new FakeVault();
        vm.prank(address(vault));
        share = new LPTRXShare("LPTRX Fixed Side", "lptrxF", address(0xA), 6, 0);
    }

    function test_MetadataMatchesConstructor() public view {
        assertEq(share.name(), "LPTRX Fixed Side");
        assertEq(share.symbol(), "lptrxF");
        assertEq(share.decimals(), 6);
        assertEq(share.hook(), address(vault));
        assertEq(share.asset(), address(0xA));
        assertEq(share.side(), 0);
    }

    function test_RevertWhen_CallerNotHook() public {
        address user = address(0xB0B);
        vm.expectRevert(LPTRXShare.NotHook.selector);
        share.mint(user, 1, 0);
        vm.expectRevert(LPTRXShare.NotHook.selector);
        share.burn(user, 1);
        vm.expectRevert(LPTRXShare.NotHook.selector);
        share.creditCure(1, 1);
        vm.expectRevert(LPTRXShare.NotHook.selector);
        share.takeOwed(user);
    }
}

contract LPTRXShareConvertTest is Test {
    FakeVault internal vault;
    LPTRXShare internal share;

    function setUp() public {
        vault = new FakeVault();
        vm.prank(address(vault));
        share = new LPTRXShare("LPTRX Fixed Side", "lptrxF", address(0xA), 6, 0);
    }

    function test_ConvertUsesLastBoundaryNav() public {
        vault.set(100e18, 50e18);
        uint256 assets = share.convertToAssets(50e18);
        uint256 shares_ = share.convertToShares(100e18);
        assertEq(assets, uint256(50e18) * (uint256(100e18) + 1) / (uint256(50e18) + 1));
        assertEq(shares_, uint256(100e18) * (uint256(50e18) + 1) / (uint256(100e18) + 1));
        assertEq(share.totalAssets(), 100e18);
    }
}

contract LPTRXShareCureTest is Test {
    FakeVault internal vault;
    LPTRXShare internal share;
    address internal user = address(0xB0B);

    function setUp() public {
        vault = new FakeVault();
        vm.prank(address(vault));
        share = new LPTRXShare("LPTRX Fixed Side", "lptrxF", address(0xA), 6, 0);
    }

    function test_CureAccruesOnMint() public {
        vm.startPrank(address(vault));
        share.mint(user, 100e18, 0);
        share.creditCure(10e18, 100e18);
        uint256 owed = share.takeOwed(user);
        assertEq(owed, 10e18);

        share.mint(user, 50e18, share.accPerShare());
        share.creditCure(3e18, 150e18);
        uint256 again = share.takeOwed(user);
        assertEq(again, 3e18);
        vm.stopPrank();
    }

    function test_TransferSettlesOwedBeforeMovingBalance() public {
        address other = address(0x11);
        vm.startPrank(address(vault));
        share.mint(user, 100e18, 0);
        share.creditCure(10e18, 100e18);
        vm.stopPrank();

        vm.prank(user);
        share.transfer(other, 40e18);
        assertEq(share.balanceOf(user), 60e18);
        assertEq(share.balanceOf(other), 40e18);

        vm.startPrank(address(vault));
        assertEq(share.takeOwed(user), 10e18);
        assertEq(share.takeOwed(other), 0);
        share.creditCure(5e18, 100e18);
        assertEq(share.takeOwed(user), 3e18);
        assertEq(share.takeOwed(other), 2e18);
        vm.stopPrank();
    }

    function test_BackdatedMintCreditsMissedCure() public {
        vm.startPrank(address(vault));
        share.mint(user, 100e18, 0);
        share.creditCure(10e18, 100e18);
        address late = address(0x11);
        share.mint(late, 100e18, 0);
        uint256 lateOwed = share.takeOwed(late);
        assertEq(lateOwed, 10e18);
        vm.stopPrank();
    }

    function test_CreditCureZeroSupplyIsNoop() public {
        vm.prank(address(vault));
        share.creditCure(1e18, 0);
        assertEq(share.accPerShare(), 0);
    }

    function test_BurnReducesBalance() public {
        vm.startPrank(address(vault));
        share.mint(user, 10e18, 0);
        share.burn(user, 4e18);
        vm.stopPrank();
        assertEq(share.balanceOf(user), 6e18);
    }
}
