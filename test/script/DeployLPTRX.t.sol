// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/Test.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { PoolManager } from "@uniswap/v4-core/src/PoolManager.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";

import { LPTRXHook, Config } from "../../src/LPTRXHook.sol";
import { IRateSource } from "../../src/interfaces/IRateSource.sol";
import { DeployLPTRX } from "../../script/DeployLPTRX.s.sol";
import { LPTRXParams } from "../../script/LPTRXParams.sol";
import { Mintable, MockRate } from "../mocks/Mintable.sol";

contract DeployLPTRXTest is Test {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    address internal constant DEPLOYER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;

    uint160 internal sqrtPrice;

    Mintable internal currency0;
    Mintable internal currency1;
    PoolManager internal manager;
    MockRate internal rate;

    function setUp() public {
        Mintable a = new Mintable("A", 18);
        Mintable b = new Mintable("B", 6);
        if (address(a) < address(b)) {
            currency0 = a;
            currency1 = b;
        } else {
            currency0 = b;
            currency1 = a;
        }
        manager = new PoolManager(address(this));
        rate = new MockRate(0.04e18);
        sqrtPrice = TickMath.getSqrtPriceAtTick(0);
    }

    function test_DeploysHookAgainstExistingPoolManager() public {
        (address hookAddr, address fixedShare, address returnShare) = new DeployLPTRX().deploy(_deployment());

        LPTRXHook hook = LPTRXHook(hookAddr);
        assertEq(address(hook.poolManager()), address(manager));
        assertEq(fixedShare, address(hook.fixedShare()));
        assertEq(returnShare, address(hook.returnShare()));
        assertEq(hook.fixedShare().asset(), address(currency1));
        assertEq(hook.fixedShare().decimals(), currency1.decimals());
        assertEq(hook.returnShare().decimals(), currency1.decimals());
        assertFalse(hook.epoch().active);
        assertEq(hook.lastSettle(), 0);

        PoolKey memory key =
            PoolKey(Currency.wrap(address(currency0)), Currency.wrap(address(currency1)), 3000, 60, IHooks(hookAddr));
        (uint160 sqrtP, int24 tick,,) = IPoolManager(manager).getSlot0(key.toId());
        assertEq(sqrtP, sqrtPrice);
        assertEq(tick, TickMath.getTickAtSqrtPrice(sqrtPrice));

        (bool ownerOk,) = hookAddr.staticcall(abi.encodeWithSignature("owner()"));
        assertFalse(ownerOk);
    }

    function test_LoadReadsEnvironment() public {
        _validEnv();
        LPTRXParams.Deployment memory d = this.loadOnly();
        assertEq(address(d.poolManager), address(manager));
        assertEq(d.numeraire, address(currency1));
        assertEq(d.numeraireDecimals, currency1.decimals());
        assertTrue(d.rateSourceResponded);
        assertEq(d.rateSourceValue, 0.04e18);
    }

    function test_RevertWhen_CurrencyIsNative() public {
        LPTRXParams.Deployment memory d = _deployment();
        d.config.currency0 = Currency.wrap(address(0));
        vm.expectRevert(LPTRXParams.NativeCurrency.selector);
        this.validateOnly(d);
    }

    function test_RevertWhen_CurrenciesUnordered() public {
        LPTRXParams.Deployment memory d = _deployment();
        (d.config.currency0, d.config.currency1) = (d.config.currency1, d.config.currency0);
        vm.expectRevert(
            abi.encodeWithSelector(LPTRXParams.CurrenciesOutOfOrder.selector, address(currency1), address(currency0))
        );
        this.validateOnly(d);
    }

    function test_RevertWhen_PoolManagerHasNoCode() public {
        LPTRXParams.Deployment memory d = _deployment();
        d.poolManager = IPoolManager(address(0xBEEF));
        vm.expectRevert(abi.encodeWithSelector(LPTRXParams.MissingCode.selector, "POOL_MANAGER", address(0xBEEF)));
        this.validateOnly(d);
    }

    function test_RevertWhen_DynamicFee() public {
        LPTRXParams.Deployment memory d = _deployment();
        d.config.fee = 0x800000;
        vm.expectRevert(LPTRXParams.DynamicFeeUnsupported.selector);
        this.validateOnly(d);
    }

    function test_RevertWhen_BetaBelowTwo() public {
        LPTRXParams.Deployment memory d = _deployment();
        d.config.beta = 1;
        vm.expectRevert(abi.encodeWithSelector(LPTRXParams.ConfigRejected.selector, "hook"));
        this.validateOnly(d);
    }

    function test_RevertWhen_SqrtPriceOutOfRange() public {
        LPTRXParams.Deployment memory d = _deployment();
        d.sqrtPriceX96 = 1;
        vm.expectRevert(abi.encodeWithSelector(LPTRXParams.SqrtPriceOutOfRange.selector, uint256(1)));
        this.validateOnly(d);
    }

    function loadOnly() external view returns (LPTRXParams.Deployment memory d) {
        d = LPTRXParams.load();
    }

    function validateOnly(LPTRXParams.Deployment memory d) external view {
        LPTRXParams.validate(d);
    }

    function _deployment() private view returns (LPTRXParams.Deployment memory d) {
        d.deployer = DEPLOYER;
        d.poolManager = manager;
        d.sqrtPriceX96 = sqrtPrice;
        d.numeraire = address(currency1);
        d.numeraireDecimals = currency1.decimals();
        d.rateSourceResponded = true;
        d.rateSourceValue = 0.04e18;

        Config memory c;
        c.currency0 = Currency.wrap(address(currency0));
        c.currency1 = Currency.wrap(address(currency1));
        c.fee = 3000;
        c.tickSpacing = 60;
        c.numeraireIsToken1 = true;
        c.epochLength = 7 days;
        c.dtMinObs = 1 days;
        c.twapWindow = 30 minutes;
        c.cooldown = 1 hours;
        c.blockTime = 12;
        c.nCheck = 50;
        c.z = 1e18;
        c.bMin = 0.05e18;
        c.sFloor = 0.02e18;
        c.beta = 2;
        c.ewmaW = 0.2e18;
        c.tipFeeShare = 0.1e18;
        c.tipMaxShare = 0.01e18;
        c.epsilon = 0.05e18;
        c.maxSlippage = 0.05e18;
        c.cMinFallback = 0.01e18;
        c.aBarSeed = 0.05e18;
        c.sigmaASeed = 0.01e18;
        c.sigmaSeed = 0.05e18;
        c.rateSource = IRateSource(address(rate));
        d.config = c;
    }

    function _validEnv() private {
        vm.setEnv("DEPLOYER", vm.toString(DEPLOYER));
        vm.setEnv("POOL_MANAGER", vm.toString(address(manager)));
        vm.setEnv("CURRENCY_0", vm.toString(address(currency0)));
        vm.setEnv("CURRENCY_1", vm.toString(address(currency1)));
        vm.setEnv("NUMERAIRE_IS_TOKEN1", "true");
        vm.setEnv("FEE", "3000");
        vm.setEnv("TICK_SPACING", "60");
        vm.setEnv("SQRT_PRICE_X96", vm.toString(uint256(sqrtPrice)));
        vm.setEnv("EPOCH_LENGTH", "604800");
        vm.setEnv("DT_MIN_OBS", "86400");
        vm.setEnv("TWAP_WINDOW", "1800");
        vm.setEnv("COOLDOWN", "3600");
        vm.setEnv("KEEPER_DELAY", "0");
        vm.setEnv("BLOCK_TIME", "12");
        vm.setEnv("N_CHECK", "50");
        vm.setEnv("Z", "1000000000000000000");
        vm.setEnv("B_MIN", "50000000000000000");
        vm.setEnv("S_FLOOR", "20000000000000000");
        vm.setEnv("BETA", "2");
        vm.setEnv("GAMMA", "0");
        vm.setEnv("EWMA_W", "200000000000000000");
        vm.setEnv("TIP_FEE_SHARE", "100000000000000000");
        vm.setEnv("TIP_MAX_SHARE", "10000000000000000");
        vm.setEnv("TIP_GAS_REBATE", "0");
        vm.setEnv("EPSILON", "50000000000000000");
        vm.setEnv("MAX_SLIPPAGE", "50000000000000000");
        vm.setEnv("C_MIN_FALLBACK", "10000000000000000");
        vm.setEnv("A_BAR_SEED", "50000000000000000");
        vm.setEnv("SIGMA_A_SEED", "10000000000000000");
        vm.setEnv("SIGMA_SEED", "50000000000000000");
        vm.setEnv("DEPOSIT_CAP", "0");
        vm.setEnv("RATE_SOURCE", vm.toString(address(rate)));
    }
}
