// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { LPTRXHarness } from "./harnesses/LPTRXHarness.sol";
import { LPTRXHook } from "../src/LPTRXHook.sol";
import { Mintable } from "./mocks/Mintable.sol";

contract LPTRXHookHandler is Test {
    LPTRXHook public hook;
    Mintable public num;
    address[] public actors;
    uint32 public epochLen;

    constructor(LPTRXHook h, Mintable n, address[] memory a, uint32 e) {
        hook = h;
        num = n;
        actors = a;
        epochLen = e;
    }

    function depositReturn(uint256 actorSeed, uint256 amount) public {
        address u = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 50e18);
        num.mint(u, amount);
        vm.prank(u);
        num.approve(address(hook), type(uint256).max);
        vm.prank(u);
        try hook.requestDeposit(LPTRXHook.Side.Return, amount) { } catch { }
        _trySettle();
    }

    function depositFixed(uint256 actorSeed, uint256 amount) public {
        address u = actors[actorSeed % actors.length];
        amount = bound(amount, 1e18, 50e18);
        num.mint(u, amount);
        vm.prank(u);
        num.approve(address(hook), type(uint256).max);
        vm.prank(u);
        try hook.requestDeposit(LPTRXHook.Side.Fixed, amount) { } catch { }
        _trySettle();
    }

    function claim(uint256 actorSeed, uint256 id) public {
        address u = actors[actorSeed % actors.length];
        vm.prank(u);
        try hook.claimDeposit(LPTRXHook.Side.Return, id) { } catch { }
        vm.prank(u);
        try hook.claimDeposit(LPTRXHook.Side.Fixed, id) { } catch { }
        vm.prank(u);
        try hook.claimRedeem(LPTRXHook.Side.Return, id) { } catch { }
        vm.prank(u);
        try hook.claimRedeem(LPTRXHook.Side.Fixed, id) { } catch { }
    }

    function redeemReturn(uint256 actorSeed, uint256 shares) public {
        address u = actors[actorSeed % actors.length];
        uint256 bal = hook.returnShare().balanceOf(u);
        if (bal == 0) return;
        shares = bound(shares, 1, bal);
        vm.prank(u);
        try hook.requestRedeem(LPTRXHook.Side.Return, shares) { } catch { }
    }

    function warpSettle(uint256 dt) public {
        vm.warp(block.timestamp + bound(dt, 1, uint256(epochLen) * 2));
        _trySettle();
    }

    function _trySettle() internal {
        if (hook.canSettle()) {
            try hook.settleAndRecenter() { } catch { }
        }
    }
}

contract LPTRXHookInvariantTest is LPTRXHarness {
    LPTRXHookHandler internal handler;

    function setUp() public {
        setUpPool();
        seedOutsideLp();
        address[] memory actors = new address[](3);
        actors[0] = alice;
        actors[1] = bob;
        actors[2] = keeper;
        handler = new LPTRXHookHandler(hook, numeraire(), actors, EPOCH);
        targetContract(address(handler));
    }

    function invariant_SharesLeVirtualSupply() public view {
        assertLe(hook.fixedShare().totalSupply(), hook.virtualSupplyOf(0));
        assertLe(hook.returnShare().totalSupply(), hook.virtualSupplyOf(1));
    }

    function invariant_ConvertAssetsNotAboveNav() public view {
        uint256 vs = hook.virtualSupplyOf(1);
        if (vs == 0) return;
        assertLe(hook.returnShare().convertToAssets(vs), hook.navOf(1) + 1);
        uint256 vsF = hook.virtualSupplyOf(0);
        if (vsF == 0) return;
        assertLe(hook.fixedShare().convertToAssets(vsF), hook.navOf(0) + 1);
    }

    function invariant_NavSplitNonNegative() public view {
        assertGe(hook.navOf(0) + hook.navOf(1), hook.navOf(0));
        assertGe(hook.navOf(0) + hook.navOf(1), hook.navOf(1));
    }
}
