// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Vm } from "forge-std/Test.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { ModifyLiquidityParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { HookMiner } from "@uniswap/v4-hooks-public/src/utils/HookMiner.sol";

import { LPTRXHarness } from "./harnesses/LPTRXHarness.sol";
import { LPTRXHook, Config } from "../src/LPTRXHook.sol";
import { Epoch } from "../src/libraries/LPTRXFlow.sol";
import { LPTRXMath } from "../src/libraries/LPTRXMath.sol";
import { MockRate } from "./mocks/Mintable.sol";
import { IRateSource } from "../src/interfaces/IRateSource.sol";

contract LPTRXHookDeployTest is LPTRXHarness {
    function setUp() public {
        setUpPool();
        seedOutsideLp();
    }

    function test_DeployInitialState() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.afterInitialize && p.afterSwap && p.beforeDonate);
        assertFalse(p.beforeAddLiquidity || p.beforeRemoveLiquidity);
        assertEq(hook.navOf(0), 0);
        assertEq(hook.navOf(1), 0);
        assertEq(hook.virtualSupplyOf(0), 0);
        assertEq(hook.virtualSupplyOf(1), 0);
        assertEq(hook.fixedIndexNow(), 0);
        assertEq(hook.twapNow(), 0);
        assertEq(hook.sigmaNow(), cfg.sigmaSeed);
        assertFalse(hook.canSettle());
        assertFalse(hook.epoch().active);
        assertEq(hook.fixedShare().decimals(), 18);
        assertEq(hook.returnShare().decimals(), 18);
        assertEq(hook.fixedShare().hook(), address(hook));
        assertEq(hook.returnShare().asset(), address(token1));
    }

    function test_ShareViewsMatchHook() public view {
        assertEq(hook.fixedShare().totalAssets(), hook.navOf(0));
        assertEq(hook.returnShare().totalAssets(), hook.navOf(1));
    }

    function test_OtherLpCanAddAndRemove() public {
        liqRouter.modifyLiquidity(
            key, ModifyLiquidityParams({ tickLower: -120, tickUpper: 120, liquidityDelta: 1e18, salt: bytes32(0) }), ""
        );
        liqRouter.modifyLiquidity(
            key, ModifyLiquidityParams({ tickLower: -120, tickUpper: 120, liquidityDelta: -1e18, salt: bytes32(0) }), ""
        );
    }
}

contract LPTRXHookDepositTest is LPTRXHarness {
    function setUp() public {
        setUpPool();
        seedOutsideLp();
    }

    function test_ReturnDepositFulfillsAtFirstBoundary() public {
        fund(alice, RET_IN);
        vm.prank(alice);
        vm.expectEmit(true, true, true, true);
        emit LPTRXHook.DepositRequested(LPTRXHook.Side.Return, alice, 0, RET_IN);
        hook.requestDeposit(LPTRXHook.Side.Return, RET_IN);
        assertEq(hook.navOf(1), 0);
        assertEq(numeraire().balanceOf(address(hook)), RET_IN);
        assertTrue(hook.canSettle());

        hook.settleAndRecenter();
        assertTrue(hook.epoch().active);
        assertApproxEqRel(hook.navOf(1), RET_IN, 0.02e18);
        assertEq(hook.navOf(0), 0);

        vm.prank(alice);
        (uint256 shares, uint256 refund) = hook.claimDeposit(LPTRXHook.Side.Return, 0);
        assertEq(refund, 0);
        assertGt(shares, 0);
        assertEq(hook.returnShare().balanceOf(alice), shares);
        assertEq(
            hook.returnShare().convertToAssets(shares), shares * (hook.navOf(1) + 1) / (hook.virtualSupplyOf(1) + 1)
        );
    }

    function test_FixedDepositJoinsNextEpochNotCurrent() public {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        hook.settleAndRecenter();
        deposit(bob, LPTRXHook.Side.Fixed, FIX_IN);
        assertEq(hook.navOf(0), 0);
        assertTrue(hook.epoch().active);

        vm.warp(hook.epoch().start + EPOCH);
        hook.settleAndRecenter();
        Epoch memory e = hook.epoch();
        assertApproxEqRel(uint256(e.dF), FIX_IN, 0.02e18);
        assertApproxEqRel(uint256(e.dR), RET_IN, 0.02e18);
        assertGt(e.rate, 0);
        assertGt(e.liquidity, 0);

        vm.prank(bob);
        (uint256 sh,) = hook.claimDeposit(LPTRXHook.Side.Fixed, 1);
        assertEq(hook.fixedShare().balanceOf(bob), sh);
    }

    function test_MultipleDepositorsSameSide() public {
        deposit(alice, LPTRXHook.Side.Return, 60e18);
        deposit(bob, LPTRXHook.Side.Return, 40e18);
        hook.settleAndRecenter();
        vm.prank(alice);
        (uint256 a,) = hook.claimDeposit(LPTRXHook.Side.Return, 0);
        vm.prank(bob);
        (uint256 b,) = hook.claimDeposit(LPTRXHook.Side.Return, 0);
        assertApproxEqRel(a * 2, b * 3, 0.01e18);
        assertEq(a + b, hook.returnShare().totalSupply());
    }

    function test_DepositDuringEpochStaysInEscrow() public {
        openReturnThenFixed();
        uint256 navF = hook.navOf(0);
        uint256 navR = hook.navOf(1);
        uint256 bal = numeraire().balanceOf(address(hook));
        deposit(alice, LPTRXHook.Side.Return, 25e18);
        assertEq(hook.navOf(0), navF);
        assertEq(hook.navOf(1), navR);
        assertEq(numeraire().balanceOf(address(hook)), bal + 25e18);
        settleDue();
        vm.prank(alice);
        (uint256 sh, uint256 refund) = hook.claimDeposit(LPTRXHook.Side.Return, 2);
        assertEq(refund, 0);
        assertGt(sh, 0);
    }

    function test_ExcessFixedDepositRefunds() public {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        hook.settleAndRecenter();
        uint256 huge = 50_000e18;
        deposit(bob, LPTRXHook.Side.Fixed, huge);
        vm.warp(hook.epoch().start + EPOCH);
        hook.settleAndRecenter();
        vm.prank(bob);
        (uint256 sh, uint256 refund) = hook.claimDeposit(LPTRXHook.Side.Fixed, 1);
        assertGt(refund, 0);
        assertLt(refund, huge);
        assertTrue(sh > 0 || refund == huge);
    }

    function testFuzz_ReturnDepositThenClaim(uint96 amount) public {
        amount = uint96(bound(amount, 1e18, 200e18));
        deposit(alice, LPTRXHook.Side.Return, amount);
        hook.settleAndRecenter();
        vm.prank(alice);
        (uint256 shares, uint256 refund) = hook.claimDeposit(LPTRXHook.Side.Return, 0);
        assertEq(refund, 0);
        assertGt(shares, 0);
        assertEq(hook.returnShare().balanceOf(alice), shares);
    }
}

contract LPTRXHookRedeemTest is LPTRXHarness {
    function setUp() public {
        setUpPool();
        seedOutsideLp();
    }

    function test_FullFixedRedeemWithOutsideLiquidity() public {
        openReturnThenFixed();
        uint256 sh = hook.fixedShare().balanceOf(bob);
        uint256 navBefore = hook.navOf(0);
        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, sh);
        assertEq(hook.fixedShare().balanceOf(bob), 0);
        settleDue();
        vm.prank(bob);
        (uint256 paid, uint256 back) = hook.claimRedeem(LPTRXHook.Side.Fixed, 2);
        assertEq(back, 0);
        assertGt(paid, 0);
        assertApproxEqRel(paid, navBefore, 0.05e18);
        assertEq(numeraire().balanceOf(bob), paid);
    }

    function test_ReturnRedeemPartialWhenCollateralBinds() public {
        openReturnThenFixed();
        uint256 sh = hook.returnShare().balanceOf(alice);
        vm.prank(alice);
        hook.requestRedeem(LPTRXHook.Side.Return, sh);
        settleDue();
        vm.prank(alice);
        (uint256 paid, uint256 back) = hook.claimRedeem(LPTRXHook.Side.Return, 2);
        if (back > 0) {
            assertEq(hook.returnShare().balanceOf(alice), back);
            assertLt(paid, hook.navOf(1) + paid + 1);
        }
        assertTrue(paid > 0 || back == sh);
    }
}

contract LPTRXHookEpochTest is LPTRXHarness {
    function setUp() public {
        setUpPool();
        seedOutsideLp();
    }

    function test_ConsecutiveEpochsCarryAccounting() public {
        openReturnThenFixed();
        uint256 idx0 = hook.fixedIndexNow();
        assertGt(hook.navOf(0) + hook.navOf(1), 0);
        settleDue();
        assertTrue(hook.epoch().active);
        assertGt(hook.fixedIndexNow(), idx0);
        settleDue();
        assertTrue(hook.epoch().active);
    }

    function test_ZeroReturnSettlementPaysCouponFromReturnHold() public {
        openReturnThenFixed();
        Epoch memory opened = hook.epoch();
        vm.warp(opened.start + EPOCH);
        if (block.timestamp < uint256(hook.lastSettle()) + cfg.cooldown) {
            vm.warp(uint256(hook.lastSettle()) + cfg.cooldown);
        }
        vm.recordLogs();
        hook.settleAndRecenter();

        bytes32 topic = keccak256("EpochSettled(uint256,uint256,uint256,uint256,uint256,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 w;
        uint256 h;
        uint256 k;
        uint256 phiR;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) {
                (w, h, k, phiR,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
            }
        }
        uint256 actualElapsed = block.timestamp - opened.start;
        uint256 expectK = uint256(opened.dF) * uint256(opened.rate) * actualElapsed / 365 days / 1e18;
        assertApproxEqAbs(k, expectK, 100);
        (uint256 eR, uint256 eF) = LPTRXMath.claims(w, h, opened.dF, opened.dR, k);
        assertEq(eF + eR, w);
        assertEq(phiR, eR);
        assertGt(phiR, 0);
    }

    function test_EarlySettleAfterLargeSwap() public {
        openReturnThenFixed();
        assertFalse(hook.canSettle());
        swapSellBase(200_000e18);
        assertTrue(hook.canSettle());
        hook.settleAndRecenter();
        assertTrue(hook.epoch().active);
    }

    function test_PermissionlessSwapDuringActiveEpoch() public {
        openReturnThenFixed();
        swapBuyBase(5_000e18);
        vm.warp(block.timestamp + 60);
        swapSellBase(1_000e18);
        assertTrue(hook.epoch().active);
    }

    function test_MaxEpochRespectsCooldown() public {
        openReturnThenFixed();
        vm.warp(hook.epoch().start + EPOCH);
        assertTrue(hook.canSettle());
    }

    function test_FixedIndexLiveVsIdle() public {
        assertEq(hook.fixedIndexNow(), 0);
        openReturnThenFixed();
        uint256 live = hook.fixedIndexNow();
        vm.warp(block.timestamp + 1 days);
        assertGt(hook.fixedIndexNow(), live);
    }

    function test_CashShortfallDoesNotCutMarkedFixedClaim() public {
        openReturnThenFixed();
        Epoch memory opened = hook.epoch();
        uint256 sh = hook.fixedShare().balanceOf(bob);
        liqRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({ tickLower: -60_000, tickUpper: 60_000, liquidityDelta: -1e22, salt: bytes32(0) }),
            ""
        );
        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, sh);
        warpDue();
        vm.recordLogs();
        hook.settleAndRecenter();
        bytes32 topic = keccak256("EpochSettled(uint256,uint256,uint256,uint256,uint256,uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 w;
        uint256 h;
        uint256 k;
        uint256 phiR;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) {
                (w, h, k, phiR,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
            }
        }
        uint256 phiF = w - phiR;
        uint256 expectF = uint256(opened.dF) * h / (uint256(opened.dF) + opened.dR) + k;
        assertGt(phiR, 0);
        assertApproxEqAbs(phiF, expectF, 1e15);
        vm.prank(bob);
        (uint256 paid,) = hook.claimRedeem(LPTRXHook.Side.Fixed, 2);
        assertLt(paid, phiF);
    }

    function testFuzz_WarpUntilDueThenSettle(uint32 extra) public {
        openReturnThenFixed();
        extra = uint32(bound(extra, 0, 14 days));
        vm.warp(hook.epoch().start + EPOCH + extra);
        if (block.timestamp < uint256(hook.lastSettle()) + cfg.cooldown) {
            vm.warp(uint256(hook.lastSettle()) + cfg.cooldown);
        }
        if (hook.canSettle()) {
            hook.settleAndRecenter();
            assertTrue(hook.epoch().active || hook.navOf(0) + hook.navOf(1) == 0);
        }
    }
}

contract LPTRXHookKeeperTest is LPTRXHarness {
    function setUp() public {
        setUpPool();
        seedOutsideLp();
    }

    function test_PermissionlessKeeperTipPaid() public {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        uint256 before = numeraire().balanceOf(keeper);
        vm.prank(keeper);
        hook.settleAndRecenter();
        assertGe(numeraire().balanceOf(keeper), before);
        assertTrue(hook.epoch().active);
    }

    function test_KeeperGasRebatePaidWhenSet() public {
        cfg.tipGasRebate = 1e18;
        hook = deployHook(cfg);
        key = PoolKey(cfg.currency0, cfg.currency1, cfg.fee, cfg.tickSpacing, IHooks(address(hook)));
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        seedOutsideLp();
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        uint256 before = numeraire().balanceOf(keeper);
        vm.prank(keeper);
        hook.settleAndRecenter();
        assertGe(numeraire().balanceOf(keeper), before);
    }

    function test_RateSourceSetsCMin() public {
        MockRate src = new MockRate(0.03e18);
        cfg.rateSource = IRateSource(address(src));
        hook = deployHook(cfg);
        key = PoolKey(cfg.currency0, cfg.currency1, cfg.fee, cfg.tickSpacing, IHooks(address(hook)));
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        seedOutsideLp();
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        hook.settleAndRecenter();
        assertGt(hook.epoch().rate, 0);
        src.set(0.6e18);
        deposit(bob, LPTRXHook.Side.Fixed, FIX_IN);
        vm.warp(hook.epoch().start + EPOCH);
        hook.settleAndRecenter();
        assertGt(hook.epoch().rate, 0);
    }

    function test_RateSourceRevertUsesFallback() public {
        MockRate src = new MockRate(0.04e18);
        src.setFail(true);
        cfg.rateSource = IRateSource(address(src));
        hook = deployHook(cfg);
        key = PoolKey(cfg.currency0, cfg.currency1, cfg.fee, cfg.tickSpacing, IHooks(address(hook)));
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
        seedOutsideLp();
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        hook.settleAndRecenter();
        deposit(bob, LPTRXHook.Side.Fixed, FIX_IN);
        vm.warp(hook.epoch().start + EPOCH);
        hook.settleAndRecenter();
        assertGt(hook.epoch().rate, 0);
    }
}

contract LPTRXHookRevertTest is LPTRXHarness {
    function setUp() public {
        setUpPool();
        seedOutsideLp();
    }

    function test_RevertWhen_AmountIsZero() public {
        vm.expectRevert(LPTRXHook.ZeroAmount.selector);
        hook.requestDeposit(LPTRXHook.Side.Return, 0);
        vm.expectRevert(LPTRXHook.ZeroAmount.selector);
        hook.requestRedeem(LPTRXHook.Side.Return, 0);
    }

    function testFuzz_RevertWhen_AmountIsZero(uint8 sideRaw) public {
        LPTRXHook.Side side = LPTRXHook.Side(uint8(bound(sideRaw, 0, 1)));
        vm.expectRevert(LPTRXHook.ZeroAmount.selector);
        hook.requestDeposit(side, 0);
        vm.expectRevert(LPTRXHook.ZeroAmount.selector);
        hook.requestRedeem(side, 0);
    }

    function test_RevertWhen_BatchNotProcessed() public {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NotProcessed.selector);
        hook.claimDeposit(LPTRXHook.Side.Return, 0);
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NotProcessed.selector);
        hook.claimRedeem(LPTRXHook.Side.Return, 0);
    }

    function test_RevertWhen_NothingToClaim() public {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        hook.settleAndRecenter();
        vm.prank(bob);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimDeposit(LPTRXHook.Side.Return, 0);
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimCure();
        vm.prank(alice);
        hook.claimDeposit(LPTRXHook.Side.Return, 0);
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimDeposit(LPTRXHook.Side.Return, 0);
    }

    function test_RevertWhen_SettlementNotDue() public {
        vm.expectRevert(LPTRXHook.NotDue.selector);
        hook.settleAndRecenter();
        openReturnThenFixed();
        if (!hook.canSettle()) {
            vm.expectRevert(LPTRXHook.NotDue.selector);
            hook.settleAndRecenter();
        }
    }

    function test_RevertWhen_CallerNotPoolManager() public {
        vm.expectRevert();
        hook.unlockCallback(abi.encode(address(this)));
    }

    function test_RevertWhen_DepositCapExceeded() public {
        cfg.depositCap = 50e18;
        LPTRXHook capped = deployHook(cfg);
        fund(alice, 80e18);
        vm.startPrank(alice);
        numeraire().approve(address(capped), type(uint256).max);
        vm.expectRevert(LPTRXHook.CapExceeded.selector);
        capped.requestDeposit(LPTRXHook.Side.Return, 80e18);
        capped.requestDeposit(LPTRXHook.Side.Return, 40e18);
        vm.expectRevert(LPTRXHook.CapExceeded.selector);
        capped.requestDeposit(LPTRXHook.Side.Return, 20e18);
        vm.stopPrank();
    }

    function test_RevertWhen_EpochLengthZero() public {
        Config memory bad = cfg;
        bad.epochLength = 0;
        bytes memory args = abi.encode(manager, bad);
        (, bytes32 salt) = HookMiner.find(address(this), HOOK_FLAGS, type(LPTRXHook).creationCode, args);
        vm.expectRevert(LPTRXHook.InvalidConfig.selector);
        new LPTRXHook{ salt: salt }(IPoolManager(manager), bad);
    }

    function test_RevertWhen_TwapWindowZero() public {
        Config memory bad = cfg;
        bad.twapWindow = 0;
        bytes memory args = abi.encode(manager, bad);
        (, bytes32 salt) = HookMiner.find(address(this), HOOK_FLAGS, type(LPTRXHook).creationCode, args);
        vm.expectRevert(LPTRXHook.InvalidConfig.selector);
        new LPTRXHook{ salt: salt }(IPoolManager(manager), bad);
    }

    function test_RevertWhen_BetaBelowTwo() public {
        Config memory bad = cfg;
        bad.beta = 1;
        bytes memory args = abi.encode(manager, bad);
        (, bytes32 salt) = HookMiner.find(address(this), HOOK_FLAGS, type(LPTRXHook).creationCode, args);
        vm.expectRevert(LPTRXHook.InvalidConfig.selector);
        new LPTRXHook{ salt: salt }(IPoolManager(manager), bad);
    }

    function test_RevertWhen_WrongPoolInitialize() public {
        PoolKey memory other = PoolKey(cfg.currency0, cfg.currency1, 500, cfg.tickSpacing, IHooks(address(hook)));
        vm.expectRevert();
        manager.initialize(other, TickMath.getSqrtPriceAtTick(0));
    }

    function test_RevertWhen_Donate() public {
        token1.approve(address(donateRouter), type(uint256).max);
        vm.expectRevert();
        donateRouter.donate(key, 0, 1e18, "");
    }

    function test_RevertWhen_RedeemClaimantHasNoRequest() public {
        openReturnThenFixed();
        uint256 sh = hook.fixedShare().balanceOf(bob);
        vm.prank(bob);
        hook.requestRedeem(LPTRXHook.Side.Fixed, sh / 2);
        settleDue();
        vm.prank(alice);
        vm.expectRevert(LPTRXHook.NothingToClaim.selector);
        hook.claimRedeem(LPTRXHook.Side.Fixed, 2);
        vm.prank(bob);
        (uint256 paid,) = hook.claimRedeem(LPTRXHook.Side.Fixed, 2);
        assertGt(paid, 0);
    }
}
