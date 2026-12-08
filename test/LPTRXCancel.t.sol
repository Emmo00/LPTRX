// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

import { LPTRXHarness } from "./harnesses/LPTRXHarness.sol";
import { LPTRXHook } from "../src/LPTRXHook.sol";
import { LPTRXShare } from "../src/LPTRXShare.sol";
import { Mintable } from "./mocks/Mintable.sol";

/// @notice Numeraire that reenters both cancel functions from `transfer`.
contract ReenteringNumeraire is Mintable {
    address public hook;
    uint256 public batch;
    bool public armed;
    bytes public depositRevert;
    bytes public redeemRevert;

    constructor() Mintable("Evil", 18) { }

    function arm(address hook_, uint256 batch_) external {
        hook = hook_;
        batch = batch_;
        armed = true;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (armed) {
            armed = false;
            try LPTRXHook(hook).cancelDeposit(LPTRXHook.Side.Return, batch) { }
            catch (bytes memory err) {
                depositRevert = err;
            }
            try LPTRXHook(hook).cancelRedeem(LPTRXHook.Side.Return, batch) { }
            catch (bytes memory err) {
                redeemRevert = err;
            }
        }
        return super.transfer(to, amount);
    }
}

contract LPTRXHookCancelTest is LPTRXHarness {
    address internal carol = makeAddr("carol");

    function setUp() public {
        setUpPool();
        seedOutsideLp();
    }

    function test_CancelReturnDepositRefundsEscrowAndQueue() public {
        uint256 id = hook.openBatch();
        deposit(alice, LPTRXHook.Side.Return, 30e18);
        deposit(alice, LPTRXHook.Side.Return, 70e18);
        assertEq(hook.depReq(uint256(LPTRXHook.Side.Return), id, alice), 100e18);
        assertEq(hook.depositQueued(1), 100e18);
        assertEq(hook.depositRequested(1, id), 100e18);
        assertEq(hook.escrow(), 100e18);
        assertEq(numeraire().balanceOf(address(hook)), hook.escrow());

        uint256 nav = hook.navOf(1);
        vm.expectEmit(true, true, true, true);
        emit LPTRXHook.DepositCancelled(LPTRXHook.Side.Return, alice, id, 100e18);
        vm.prank(alice);
        uint256 refunded = hook.cancelDeposit(LPTRXHook.Side.Return, id);

        assertEq(refunded, 100e18);
        assertEq(numeraire().balanceOf(alice), 100e18);
        assertEq(hook.depReq(1, id, alice), 0);
        assertEq(hook.depositQueued(1), 0);
        assertEq(hook.depositRequested(1, id), 0);
        assertEq(hook.escrow(), 0);
        assertEq(numeraire().balanceOf(address(hook)), 0);
        assertEq(hook.navOf(1), nav);
        assertEq(hook.virtualSupplyOf(1), 0);
        assertFalse(hook.canSettle());
    }

    function test_CancelOneDepositorLeavesTheOtherIntact() public {
        uint256 id = hook.openBatch();
        deposit(alice, LPTRXHook.Side.Return, 60e18);
        deposit(bob, LPTRXHook.Side.Return, 40e18);

        vm.prank(alice);
        assertEq(hook.cancelDeposit(LPTRXHook.Side.Return, id), 60e18);

        assertEq(hook.depReq(1, id, alice), 0);
        assertEq(hook.depReq(1, id, bob), 40e18);
        assertEq(hook.depositQueued(1), 40e18);
        assertEq(hook.depositRequested(1, id), 40e18);
        assertEq(hook.escrow(), 40e18);
        assertEq(numeraire().balanceOf(alice), 60e18);
        assertEq(numeraire().balanceOf(bob), 0);
        assertGe(numeraire().balanceOf(address(hook)), hook.escrow());

        hook.settleAndRecenter();
        vm.prank(bob);
        (uint256 shares, uint256 refund) = hook.claimDeposit(LPTRXHook.Side.Return, id);
        assertEq(refund, 0);
        assertGt(shares, 0);
        assertEq(hook.returnShare().balanceOf(bob), shares);
        assertEq(hook.returnShare().totalSupply(), shares);
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimDeposit(LPTRXHook.Side.Return, id);
        assertLt(hook.navOf(1), 50e18);
        assertGt(hook.navOf(1), 0);
    }

    function test_CancelFixedDepositBeforeSettlement() public {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        hook.settleAndRecenter();
        vm.prank(alice);
        hook.claimDeposit(LPTRXHook.Side.Return, 0);

        uint256 id = hook.openBatch();
        uint256 navF = hook.navOf(0);
        uint256 escrowBefore = hook.escrow();
        deposit(bob, LPTRXHook.Side.Fixed, FIX_IN);
        assertEq(hook.depositQueued(0), FIX_IN);
        assertEq(hook.escrow(), escrowBefore + FIX_IN);

        vm.prank(bob);
        assertEq(hook.cancelDeposit(LPTRXHook.Side.Fixed, id), FIX_IN);
        assertEq(hook.depositQueued(0), 0);
        assertEq(hook.depositRequested(0, id), 0);
        assertEq(hook.escrow(), escrowBefore);
        assertEq(numeraire().balanceOf(bob), FIX_IN);
        assertEq(hook.navOf(0), navF);

        settleDue();
        assertEq(hook.navOf(0), 0);
        vm.prank(bob);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimDeposit(LPTRXHook.Side.Fixed, id);
    }

    function test_CancelThenRedepositSameBatchSettlesOnlyTheNewAmount() public {
        uint256 id = hook.openBatch();
        deposit(alice, LPTRXHook.Side.Return, 80e18);
        vm.prank(alice);
        hook.cancelDeposit(LPTRXHook.Side.Return, id);
        deposit(alice, LPTRXHook.Side.Return, 25e18);
        assertEq(hook.depReq(1, id, alice), 25e18);
        assertEq(hook.depositQueued(1), 25e18);
        assertEq(hook.depositRequested(1, id), 25e18);
        assertEq(hook.escrow(), 25e18);

        hook.settleAndRecenter();
        vm.prank(alice);
        (uint256 shares, uint256 refund) = hook.claimDeposit(LPTRXHook.Side.Return, id);
        assertEq(refund, 0);
        assertGt(shares, 0);
        assertEq(hook.returnShare().balanceOf(alice), shares);
    }

    function test_CancelDepositFreesCap() public {
        cfg.depositCap = 100e18;
        hook = deployHook(cfg);
        key = PoolKey(cfg.currency0, cfg.currency1, cfg.fee, cfg.tickSpacing, IHooks(address(hook)));
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));

        deposit(alice, LPTRXHook.Side.Return, 60e18);
        uint256 id = hook.openBatch();
        vm.prank(alice);
        hook.cancelDeposit(LPTRXHook.Side.Return, id);
        deposit(alice, LPTRXHook.Side.Return, 80e18);
        assertEq(hook.depositQueued(1), 80e18);
        assertEq(hook.escrow(), 80e18);
    }

    function test_CancelRedeemRestoresSharesAndIndex() public {
        openReturnThenFixed();
        LPTRXShare share = hook.fixedShare();
        uint256 bal = share.balanceOf(bob);
        uint256 supply = share.totalSupply();
        // Cure is only credited at a boundary, which also closes the batch, so a live redeem never
        // sees `accPerShare` move. Credit here as the hook to prove remint uses the burn snapshot:
        // owed already contains that cure, and cancel must not add it again.
        vm.prank(address(hook));
        share.creditCure(10e18, supply);
        uint256 acc = share.accPerShare();
        assertGt(acc, 0);
        assertEq(share.userAcc(bob), 0);
        assertEq(share.owed(bob), 0);

        uint256 id = hook.openBatch();
        uint256 idx = hook.fixedIndexNow();
        uint256 nav = hook.navOf(0);
        uint256 vs = hook.virtualSupplyOf(0);
        uint256 half = bal / 2;

        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, half);
        uint256 owedAfterBurn = share.owed(bob);
        assertEq(owedAfterBurn, bal * acc / 1e18);
        assertEq(share.userAcc(bob), acc);
        assertEq(share.balanceOf(bob), bal - half);
        assertEq(hook.redeemQueued(0), half);
        assertEq(hook.redeemRequested(0, id), half);
        assertEq(hook.virtualSupplyOf(0), vs);

        vm.expectEmit(true, true, true, true);
        emit LPTRXHook.RedeemCancelled(LPTRXHook.Side.Fixed, bob, id, half);
        vm.prank(bob);
        uint256 restored = hook.cancelRedeem(LPTRXHook.Side.Fixed, id);

        assertEq(restored, half);
        assertEq(share.balanceOf(bob), bal);
        assertEq(share.totalSupply(), supply);
        assertEq(share.owed(bob), owedAfterBurn);
        assertEq(share.userAcc(bob), acc);
        assertEq(share.accPerShare(), acc);
        assertEq(hook.redeemQueued(0), 0);
        assertEq(hook.redeemRequested(0, id), 0);
        assertEq(hook.redReq(0, id, bob), 0);
        assertEq(hook.virtualSupplyOf(0), vs);
        assertEq(hook.navOf(0), nav);
        assertEq(hook.fixedIndexNow(), idx);
        assertGe(numeraire().balanceOf(address(hook)), hook.escrow());
        _assertNextCureUsesFullBalance(share, bob, bal, owedAfterBurn);
    }

    /// @notice After restoration, the next cure accrues on the full balance from the saved index.
    function _assertNextCureUsesFullBalance(LPTRXShare share, address user, uint256 bal, uint256 owedBefore) internal {
        uint256 accBefore = share.accPerShare();
        uint256 supplyNow = share.totalSupply();
        vm.prank(address(hook));
        share.creditCure(5e18, supplyNow);
        uint256 accAfter = share.accPerShare();
        vm.prank(address(hook));
        uint256 paid = share.takeOwed(user);
        uint256 delta = bal * (accAfter - accBefore) / 1e18;
        assertEq(paid, owedBefore + delta);
    }

    function test_CancelOneRedeemerLeavesTheOtherInTheBatch() public {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        hook.settleAndRecenter();
        vm.prank(alice);
        hook.claimDeposit(LPTRXHook.Side.Return, 0);

        deposit(bob, LPTRXHook.Side.Fixed, 200e18);
        deposit(carol, LPTRXHook.Side.Fixed, 150e18);
        vm.warp(hook.epoch().start + EPOCH);
        hook.settleAndRecenter();
        vm.prank(bob);
        hook.claimDeposit(LPTRXHook.Side.Fixed, 1);
        vm.prank(carol);
        hook.claimDeposit(LPTRXHook.Side.Fixed, 1);

        uint256 bobShares = hook.fixedShare().balanceOf(bob);
        uint256 carolShares = hook.fixedShare().balanceOf(carol);
        uint256 id = hook.openBatch();
        uint256 vs = hook.virtualSupplyOf(0);
        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, bobShares);
        vm.prank(carol);
        hook.requestRedeem(LPTRXHook.Side.Fixed, carolShares);
        assertEq(hook.redeemQueued(0), bobShares + carolShares);
        assertEq(hook.redeemRequested(0, id), bobShares + carolShares);

        vm.prank(carol);
        assertEq(hook.cancelRedeem(LPTRXHook.Side.Fixed, id), carolShares);
        assertEq(hook.fixedShare().balanceOf(carol), carolShares);
        assertEq(hook.fixedShare().userAcc(carol), hook.fixedShare().accPerShare());
        assertEq(hook.redeemQueued(0), bobShares);
        assertEq(hook.redeemRequested(0, id), bobShares);
        assertEq(hook.redReq(0, id, bob), bobShares);
        assertEq(hook.virtualSupplyOf(0), vs);

        uint256 carolBal = numeraire().balanceOf(carol);
        settleDue();
        assertEq(hook.fixedShare().balanceOf(carol), carolShares);
        assertEq(numeraire().balanceOf(carol), carolBal);

        vm.prank(bob);
        (uint256 paid, uint256 back) = hook.claimRedeem(LPTRXHook.Side.Fixed, id);
        assertEq(back, 0);
        assertGt(paid, 0);
        vm.prank(carol);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimRedeem(LPTRXHook.Side.Fixed, id);
    }

    function test_CancelReturnRedeemThenClaimALaterRedeem() public {
        openReturnThenFixed();
        uint256 shares = hook.returnShare().balanceOf(alice);
        uint256 id = hook.openBatch();
        vm.prank(alice);
        hook.requestRedeem(LPTRXHook.Side.Return, shares);
        vm.prank(alice);
        hook.cancelRedeem(LPTRXHook.Side.Return, id);
        assertEq(hook.returnShare().balanceOf(alice), shares);
        assertEq(hook.redeemQueued(1), 0);

        vm.prank(alice);
        hook.requestRedeem(LPTRXHook.Side.Return, shares / 2);
        assertEq(hook.redeemQueued(1), shares / 2);
        settleDue();
        vm.prank(alice);
        (uint256 paid, uint256 back) = hook.claimRedeem(LPTRXHook.Side.Return, id);
        assertEq(back <= shares / 2, true);
        assertTrue(paid > 0 || back == shares / 2);
    }

    function test_DepositAndRedeemCancelsAreIndependent() public {
        openReturnThenFixed();
        uint256 shares = hook.returnShare().balanceOf(alice);
        uint256 id = hook.openBatch();
        uint256 navR = hook.navOf(1);
        deposit(alice, LPTRXHook.Side.Return, 20e18);
        vm.prank(alice);
        hook.requestRedeem(LPTRXHook.Side.Return, shares);

        vm.prank(alice);
        assertEq(hook.cancelDeposit(LPTRXHook.Side.Return, id), 20e18);
        assertEq(hook.depReq(1, id, alice), 0);
        assertEq(hook.redReq(1, id, alice), shares);
        assertEq(hook.redeemQueued(1), shares);
        assertEq(hook.depositQueued(1), 0);
        assertEq(hook.navOf(1), navR);

        settleDue();
        vm.prank(alice);
        (uint256 paid, uint256 back) = hook.claimRedeem(LPTRXHook.Side.Return, id);
        assertTrue(paid > 0 || back == shares);
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimDeposit(LPTRXHook.Side.Return, id);
    }

    function test_CancelRedeemLeavesQueuedDeposit() public {
        openReturnThenFixed();
        uint256 shares = hook.fixedShare().balanceOf(bob);
        uint256 id = hook.openBatch();
        deposit(bob, LPTRXHook.Side.Return, 15e18);
        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, shares);

        vm.prank(bob);
        hook.cancelRedeem(LPTRXHook.Side.Fixed, id);
        assertEq(hook.fixedShare().balanceOf(bob), shares);
        assertEq(hook.depReq(1, id, bob), 15e18);
        assertEq(hook.depositQueued(1), 15e18);
        assertEq(hook.redeemQueued(0), 0);

        settleDue();
        vm.prank(bob);
        (uint256 minted, uint256 refund) = hook.claimDeposit(LPTRXHook.Side.Return, id);
        assertEq(refund, 0);
        assertGt(minted, 0);
        vm.prank(bob);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimRedeem(LPTRXHook.Side.Fixed, id);
    }

    function test_RevertWhen_CancelDepositTwiceOrBySomeoneElse() public {
        uint256 id = hook.openBatch();
        deposit(alice, LPTRXHook.Side.Return, RET_IN);

        vm.prank(bob);
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelDeposit(LPTRXHook.Side.Return, id);
        assertEq(hook.depReq(1, id, alice), RET_IN);

        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelDeposit(LPTRXHook.Side.Fixed, id);
        assertEq(hook.depositQueued(1), RET_IN);

        vm.prank(alice);
        hook.cancelDeposit(LPTRXHook.Side.Return, id);
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelDeposit(LPTRXHook.Side.Return, id);
        assertEq(hook.escrow(), 0);
    }

    function test_RevertWhen_CancelRedeemTwiceOrBySomeoneElse() public {
        openReturnThenFixed();
        uint256 shares = hook.fixedShare().balanceOf(bob);
        uint256 id = hook.openBatch();
        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, shares);

        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelRedeem(LPTRXHook.Side.Fixed, id);
        vm.prank(bob);
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelRedeem(LPTRXHook.Side.Return, id);
        assertEq(hook.redReq(0, id, bob), shares);

        vm.prank(bob);
        hook.cancelRedeem(LPTRXHook.Side.Fixed, id);
        vm.prank(bob);
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelRedeem(LPTRXHook.Side.Fixed, id);
        assertEq(hook.fixedShare().balanceOf(bob), shares);
        assertEq(hook.redeemQueued(0), 0);
    }

    function test_RevertWhen_CancelDepositAfterSettlementAndClaimStillWorks() public {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        uint256 id = 0;
        assertEq(hook.depReq(1, id, alice), RET_IN);
        hook.settleAndRecenter();
        assertGt(hook.openBatch(), id);

        uint256 later = hook.openBatch() + 1;
        vm.expectRevert(LPTRXHook.NotCancelable.selector);
        vm.prank(alice);
        hook.cancelDeposit(LPTRXHook.Side.Return, id);
        vm.expectRevert(LPTRXHook.NotCancelable.selector);
        vm.prank(alice);
        hook.cancelDeposit(LPTRXHook.Side.Return, later);
        assertEq(hook.depReq(1, id, alice), RET_IN);

        vm.prank(alice);
        (uint256 shares, uint256 refund) = hook.claimDeposit(LPTRXHook.Side.Return, id);
        assertEq(refund, 0);
        assertGt(shares, 0);
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimDeposit(LPTRXHook.Side.Return, id);
    }

    function test_RevertWhen_CancelRedeemAfterSettlementAndClaimStillWorks() public {
        openReturnThenFixed();
        uint256 shares = hook.fixedShare().balanceOf(bob);
        uint256 id = hook.openBatch();
        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, shares);
        settleDue();

        vm.expectRevert(LPTRXHook.NotCancelable.selector);
        vm.prank(bob);
        hook.cancelRedeem(LPTRXHook.Side.Fixed, id);
        assertEq(hook.redReq(0, id, bob), shares);

        vm.prank(bob);
        (uint256 paid, uint256 back) = hook.claimRedeem(LPTRXHook.Side.Fixed, id);
        assertEq(back, 0);
        assertGt(paid, 0);
    }

    function test_RevertWhen_CancelUnknownOpenBatch() public {
        uint256 id = hook.openBatch();
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelDeposit(LPTRXHook.Side.Return, id);
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelRedeem(LPTRXHook.Side.Fixed, id);
        vm.expectRevert(LPTRXHook.NotCancelable.selector);
        hook.cancelDeposit(LPTRXHook.Side.Return, type(uint256).max);
        vm.expectRevert(LPTRXHook.NotCancelable.selector);
        hook.cancelRedeem(LPTRXHook.Side.Return, type(uint256).max);
    }

    function test_RevertWhen_CancelReenters() public {
        ReenteringNumeraire evil = new ReenteringNumeraire();
        Mintable plain = new Mintable("Plain", 18);
        bool evilIs0 = address(evil) < address(plain);
        cfg.currency0 = Currency.wrap(evilIs0 ? address(evil) : address(plain));
        cfg.currency1 = Currency.wrap(evilIs0 ? address(plain) : address(evil));
        cfg.numeraireIsToken1 = !evilIs0;
        hook = deployHook(cfg);
        key = PoolKey(cfg.currency0, cfg.currency1, cfg.fee, cfg.tickSpacing, IHooks(address(hook)));
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));

        uint256 id = hook.openBatch();
        assertEq(hook.returnShare().asset(), address(evil));
        evil.mint(alice, 10e18);
        vm.startPrank(alice);
        evil.approve(address(hook), type(uint256).max);
        hook.requestDeposit(LPTRXHook.Side.Return, 10e18);
        vm.stopPrank();
        evil.arm(address(hook), id);
        vm.prank(alice);
        uint256 refunded = hook.cancelDeposit(LPTRXHook.Side.Return, id);
        assertEq(refunded, 10e18);
        assertEq(evil.balanceOf(alice), 10e18);
        assertEq(_selector(evil.depositRevert()), LPTRXHook.Reentrancy.selector);
        assertEq(_selector(evil.redeemRevert()), LPTRXHook.Reentrancy.selector);

        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToCancel.selector);
        hook.cancelDeposit(LPTRXHook.Side.Return, id);
    }

    function testFuzz_CancelReturnDepositRefundsExactAmount(uint96 amount) public {
        amount = uint96(bound(amount, 1, 200e18));
        uint256 id = hook.openBatch();
        deposit(alice, LPTRXHook.Side.Return, amount);
        vm.prank(alice);
        assertEq(hook.cancelDeposit(LPTRXHook.Side.Return, id), amount);
        assertEq(numeraire().balanceOf(alice), amount);
        assertEq(hook.escrow(), 0);
        assertEq(hook.depositQueued(1), 0);
        assertEq(hook.depositRequested(1, id), 0);
    }

    function testFuzz_CancelFixedRedeemRestoresShares(uint256 frac) public {
        openReturnThenFixed();
        uint256 bal = hook.fixedShare().balanceOf(bob);
        uint256 shares = bound(frac, 1, bal);
        uint256 id = hook.openBatch();
        uint256 vs = hook.virtualSupplyOf(0);
        uint256 acc = hook.fixedShare().userAcc(bob);
        uint256 owed = hook.fixedShare().owed(bob);

        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, shares);
        vm.prank(bob);
        assertEq(hook.cancelRedeem(LPTRXHook.Side.Fixed, id), shares);

        assertEq(hook.fixedShare().balanceOf(bob), bal);
        assertEq(hook.fixedShare().userAcc(bob), hook.fixedShare().accPerShare());
        assertEq(hook.fixedShare().userAcc(bob), acc);
        assertEq(hook.fixedShare().owed(bob), owed);
        assertEq(hook.virtualSupplyOf(0), vs);
        assertEq(hook.redeemQueued(0), 0);
        assertGe(numeraire().balanceOf(address(hook)), hook.escrow());
    }

    function _selector(bytes memory err) internal pure returns (bytes4 sel) {
        require(err.length >= 4, "revert data");
        assembly {
            sel := mload(add(err, 32))
        }
    }
}
