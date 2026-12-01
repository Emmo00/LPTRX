// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolManager } from "@uniswap/v4-core/src/PoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { ModifyLiquidityParams, SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { PoolModifyLiquidityTest } from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import { PoolDonateTest } from "@uniswap/v4-core/src/test/PoolDonateTest.sol";
import { PoolSwapTest } from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import { HookMiner } from "@uniswap/v4-hooks-public/src/utils/HookMiner.sol";

import { LPTRXHook, Config } from "../../src/LPTRXHook.sol";
import { IRateSource } from "../../src/interfaces/IRateSource.sol";
import { Mintable } from "../mocks/Mintable.sol";

abstract contract LPTRXHarness is Test {
    uint32 internal constant EPOCH = 7 days;
    uint256 internal constant RET_IN = 100e18;
    uint256 internal constant FIX_IN = 400e18;

    Mintable internal token0;
    Mintable internal token1;
    PoolManager internal manager;
    PoolModifyLiquidityTest internal liqRouter;
    PoolDonateTest internal donateRouter;
    PoolSwapTest internal swapRouter;
    LPTRXHook internal hook;
    PoolKey internal key;
    Config internal cfg;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");

    uint160 internal constant HOOK_FLAGS =
        uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_DONATE_FLAG);

    function defaultConfig(Currency c0, Currency c1) internal pure returns (Config memory c) {
        c.currency0 = c0;
        c.currency1 = c1;
        c.fee = 3000;
        c.tickSpacing = 60;
        c.numeraireIsToken1 = true;
        c.epochLength = EPOCH;
        c.dtMinObs = 1 days;
        c.twapWindow = 30 minutes;
        c.cooldown = 1 hours;
        c.keeperDelay = 0;
        c.blockTime = 12;
        c.nCheck = 50;
        c.z = 1e18;
        c.bMin = 0.05e18;
        c.sFloor = 0.02e18;
        c.beta = 2;
        c.gamma = 0;
        c.ewmaW = 0.2e18;
        c.tipFeeShare = 0.1e18;
        c.tipMaxShare = 0.01e18;
        c.tipGasRebate = 0;
        c.epsilon = 0.05e18;
        c.maxSlippage = 0.05e18;
        c.cMinFallback = 0.01e18;
        c.aBarSeed = 0.05e18;
        c.sigmaASeed = 0.01e18;
        c.sigmaSeed = 0.05e18;
        c.depositCap = 0;
        c.rateSource = IRateSource(address(0));
    }

    function deployTokens() internal {
        Mintable a = new Mintable("A", 18);
        Mintable b = new Mintable("B", 18);
        if (address(a) < address(b)) {
            token0 = a;
            token1 = b;
        } else {
            token0 = b;
            token1 = a;
        }
    }

    function deployHook(Config memory c) internal returns (LPTRXHook h) {
        bytes memory args = abi.encode(manager, c);
        (address predicted, bytes32 salt) =
            HookMiner.find(address(this), HOOK_FLAGS, type(LPTRXHook).creationCode, args);
        h = new LPTRXHook{ salt: salt }(IPoolManager(manager), c);
        require(address(h) == predicted, "salt");
    }

    function setUpPool() internal {
        deployTokens();
        manager = new PoolManager(address(this));
        liqRouter = new PoolModifyLiquidityTest(manager);
        donateRouter = new PoolDonateTest(manager);
        swapRouter = new PoolSwapTest(manager);
        cfg = defaultConfig(Currency.wrap(address(token0)), Currency.wrap(address(token1)));
        hook = deployHook(cfg);
        key = PoolKey(cfg.currency0, cfg.currency1, cfg.fee, cfg.tickSpacing, IHooks(address(hook)));
        manager.initialize(key, TickMath.getSqrtPriceAtTick(0));
    }

    function numeraire() internal view returns (Mintable) {
        return cfg.numeraireIsToken1 ? token1 : token0;
    }

    function fund(address user, uint256 amount) internal {
        numeraire().mint(user, amount);
        vm.prank(user);
        numeraire().approve(address(hook), type(uint256).max);
    }

    function seedOutsideLp() internal {
        token0.mint(address(this), 5_000_000e18);
        token1.mint(address(this), 5_000_000e18);
        token0.approve(address(liqRouter), type(uint256).max);
        token1.approve(address(liqRouter), type(uint256).max);
        liqRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({ tickLower: -60_000, tickUpper: 60_000, liquidityDelta: 1e22, salt: bytes32(0) }),
            ""
        );
    }

    function deposit(address user, LPTRXHook.Side side, uint256 assets) internal {
        fund(user, assets);
        vm.prank(user);
        hook.requestDeposit(side, assets);
    }

    function openReturnThenFixed() internal {
        deposit(alice, LPTRXHook.Side.Return, RET_IN);
        hook.settleAndRecenter();
        vm.prank(alice);
        hook.claimDeposit(LPTRXHook.Side.Return, 0);
        deposit(bob, LPTRXHook.Side.Fixed, FIX_IN);
        vm.warp(hook.epoch().start + EPOCH);
        hook.settleAndRecenter();
        vm.prank(bob);
        hook.claimDeposit(LPTRXHook.Side.Fixed, 1);
    }

    function warpDue() internal {
        vm.warp(hook.epoch().start + EPOCH);
        if (block.timestamp < uint256(hook.lastSettle()) + cfg.cooldown) {
            vm.warp(uint256(hook.lastSettle()) + cfg.cooldown);
        }
    }

    function settleDue() internal {
        warpDue();
        hook.settleAndRecenter();
    }

    function swapBuyBase(uint256 amountIn) internal {
        token1.mint(address(this), amountIn);
        token1.approve(address(swapRouter), type(uint256).max);
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: false, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false }),
            ""
        );
    }

    function swapSellBase(uint256 amountIn) internal {
        token0.mint(address(this), amountIn);
        token0.approve(address(swapRouter), type(uint256).max);
        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: true, amountSpecified: -int256(amountIn), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({ takeClaims: false, settleUsingBurn: false }),
            ""
        );
    }
}
