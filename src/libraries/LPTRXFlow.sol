// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { ModifyLiquidityParams, SwapParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TransientStateLibrary } from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { FixedPoint128 } from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import { LiquidityAmounts } from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";

import { IRateSource } from "../interfaces/IRateSource.sol";
import { LPTRXShare } from "../LPTRXShare.sol";
import { LPTRXMath } from "./LPTRXMath.sol";
import { OracleLib } from "./OracleLib.sol";

interface IERC20Bal {
    function balanceOf(address) external view returns (uint256);
}

/// @notice Settlement, range mint, and live collateral checks. Linked (not inlined) so the hook
///         stays under the EIP-170 limit. Calls run by delegatecall in the hook's storage.
struct Epoch {
    bool active;
    uint64 start;
    int24 tickLower;
    int24 tickUpper;
    uint128 liquidity;
    uint128 base0;
    uint128 base1;
    uint128 dF;
    uint128 dR;
    uint64 rate;
    uint64 cMax;
    int24 pmP;
    uint256 indexStart;
}

struct Guard {
    int24 trigLower;
    int24 trigUpper;
    uint40 lastCheckBlock;
    bool earlyFlag;
    bool active;
}

struct DepRec {
    uint256 requested;
    uint256 filled;
    uint256 sharesOut;
    uint256 accAfter;
}

struct RedRec {
    uint256 requested;
    uint256 filledShares;
    uint256 assets;
    uint256 accBefore;
}

struct Params {
    uint256 sigma;
    uint256 sTicks;
    uint256 cMin;
    uint256 cMax;
    uint256 sF;
    uint256 s0;
    int24 centerP;
}

struct Plan {
    uint256 reqRedF;
    uint256 reqRedR;
    uint256 redF;
    uint256 redR;
    uint256 cure;
    uint256 tip;
    uint256 depF;
    uint256 depR;
    bool blocked;
}

/// @dev Scalar vault state the settlement library mutates. Libraries cannot take storage pointers to value types.
struct Ledgers {
    uint256 fixedIndex;
    uint256 epochId;
    int256 aBar;
    uint256 aVar;
    bool fixedBlocked;
    uint256 escrow;
    uint256 settleCount;
}

/// @dev All mutable vault slots, passed as one storage pointer so coverage (no via-IR) can compile.
struct Vault {
    OracleLib.Oracle oracle;
    Epoch epoch;
    Guard guard;
    Ledgers ledgers;
    uint256[2] nav;
    uint256[2] unminted;
    uint256[2] redeemQueued;
    uint256[2] depositQueued;
    mapping(uint256 => mapping(uint256 => DepRec)) depRec;
    mapping(uint256 => mapping(uint256 => RedRec)) redRec;
}

library LPTRXFlow {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using OracleLib for OracleLib.Oracle;

    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant LN_TICK_WAD = 99_995_000_333_308;
    uint256 internal constant FIX = 0;
    uint256 internal constant RET = 1;

    error Overflow();

    struct Cfg {
        IPoolManager pm;
        PoolKey key;
        bytes32 poolId;
        bool numIs1;
        address numeraire;
        address cur0;
        address cur1;
        uint32 epochLen;
        uint32 dtMinObs;
        uint32 twapWindow;
        uint256 tExtra;
        uint256 tStress;
        uint256 z;
        uint256 beta;
        uint256 ewmaW;
        uint256 tipFee;
        uint256 tipMax;
        uint256 tipGas;
        uint256 epsilon;
        uint256 slippage;
        uint256 gamma;
        uint256 cMinFallback;
        uint256 sigmaSeed;
        uint256 maxRef;
        int24 spacing;
        uint256 bMin;
        uint256 sFloor;
        IRateSource rate;
        LPTRXShare fixedShare;
        LPTRXShare returnShare;
    }

    event EpochSettled(
        uint256 indexed epochId,
        uint256 netValue,
        uint256 holdValue,
        uint256 fixedLeg,
        uint256 returnPayout,
        uint256 tip
    );
    event EpochStarted(
        uint256 indexed epochId, int24 tickLower, int24 tickUpper, uint256 rate, uint256 fixedSide, uint256 returnSide
    );

    function boundary(Cfg memory c, Vault storage v, address keeper, int24 twapTick, uint160 twapSqrt) public {
        uint256 tip = v.epoch.active ? closeEpoch(c, v, twapSqrt) : 0;
        runBoundary(c, v, keeper, twapTick, twapSqrt, tip);
    }

    function runBoundary(Cfg memory c, Vault storage v, address keeper, int24 twapTick, uint160 twapSqrt, uint256 tip)
        public
    {
        Params memory q = paramsOf(c, v, twapTick);
        finishBoundary(c, v, q, keeper, twapTick, twapSqrt, tip);
    }

    function finishBoundary(
        Cfg memory c,
        Vault storage v,
        Params memory q,
        address keeper,
        int24 twapTick,
        uint160 twapSqrt,
        uint256 tip
    ) public {
        Plan memory p = planOf(c, q, v, tip);
        executePlan(c, p, q, v, keeper, twapTick, twapSqrt);
        startEpoch(c, q, v, twapTick, twapSqrt);
    }

    function bandBreached(Cfg memory c, Vault storage v, int24 twPool) public view returns (bool) {
        if (!v.epoch.active) return false;
        uint256 half =
            LPTRXMath.stressTicks(c.z, v.oracle.sigmaAnnual(c.sigmaSeed, c.twapWindow), remTime(c, v) * WAD / YEAR);
        int24 twP = c.numIs1 ? twPool : -twPool;
        return LPTRXMath.outsideBand(twP, v.epoch.pmP, half);
    }

    function collateralBreached(Cfg memory c, Vault storage v) public view returns (bool) {
        int24 tw = v.oracle.twapTick(uint32(block.timestamp), c.twapWindow);
        return s0Now(c, v) > liveShare(c, v, tw);
    }

    function closeEpoch(Cfg memory c, Vault storage v, uint160 twapSqrt) public returns (uint256 tip) {
        (uint256 f0, uint256 f1) = _remove(c, v.epoch);
        uint256 wGross = markHoldings(c, v, twapSqrt);
        tip = tipOf(c, wGross, LPTRXMath.value(f0, f1, twapSqrt, c.numIs1));
        applyClose(c, v, twapSqrt, tip, wGross);
    }

    function markHoldings(Cfg memory c, Vault storage v, uint160 twapSqrt) public view returns (uint256) {
        (uint256 h0, uint256 h1) = _holdings(c, v.ledgers.escrow);
        return LPTRXMath.value(h0, h1, twapSqrt, c.numIs1);
    }

    function tipOf(Cfg memory c, uint256 wGross, uint256 feeVal) public pure returns (uint256 tip) {
        tip = _min(
            FixedPointMathLib.mulWad(c.tipMax, wGross), _max(c.tipGas, FixedPointMathLib.mulWad(c.tipFee, feeVal))
        );
        if (tip > wGross) tip = wGross;
    }

    function applyClose(Cfg memory c, Vault storage v, uint160 twapSqrt, uint256 tip, uint256 wGross) public {
        uint256 w = wGross - tip;
        Epoch memory e = v.epoch;
        uint256 h = LPTRXMath.value(e.base0, e.base1, twapSqrt, c.numIs1);
        uint256 elapsed = block.timestamp - e.start;
        uint256 newIndex = e.indexStart + uint256(e.rate) * elapsed / YEAR;
        v.ledgers.fixedIndex = newIndex;
        uint256 k = uint256(e.dF) * (newIndex - e.indexStart) / WAD;
        (uint256 phiR, uint256 phiF) = LPTRXMath.claims(w, h, e.dF, e.dR, k);
        v.nav[RET] = phiR;
        v.nav[FIX] = phiF;
        _stats(c, v, int256(w) - int256(h), uint256(e.dF) + e.dR, elapsed);
        v.ledgers.epochId++;
        emit EpochSettled(v.ledgers.epochId, w, h, k, phiR, tip);
    }

    function _stats(Cfg memory c, Vault storage v, int256 a, uint256 w0, uint256 elapsed) public {
        if (elapsed == 0 || w0 == 0) return;
        uint256 dt = elapsed < c.dtMinObs ? c.dtMinObs : elapsed;
        if (dt == 0) return;
        int256 aN = a * int256(WAD) * int256(YEAR) / (int256(w0) * int256(dt));
        (int256 bar, uint256 var_) = LPTRXMath.ewma(v.ledgers.aBar, v.ledgers.aVar, aN, c.ewmaW);
        v.ledgers.aBar = bar;
        v.ledgers.aVar = var_;
    }

    function paramsOf(Cfg memory c, Vault storage v, int24 twapTick) public view returns (Params memory q) {
        q.sigma = v.oracle.sigmaAnnual(c.sigmaSeed, c.twapWindow);
        q.sTicks = LPTRXMath.stressTicks(c.z, q.sigma, c.tStress);
        q.cMin = _cMin(c);
        q.cMax = _cMax(c, v.ledgers.aBar, v.ledgers.aVar, q.cMin);
        q.centerP = LPTRXMath.centerTick(twapTick, c.numIs1, c.spacing);
        uint256 tot = v.nav[FIX] + v.nav[RET];
        q.sF = tot == 0 ? 0 : FullMath.mulDiv(v.nav[FIX], WAD, tot);
        q.s0 = LPTRXMath.hardLimit(_rp(c), q.centerP, q.sTicks, q.cMax, q.sF, c.tStress);
    }

    function planOf(Cfg memory c, Params memory q, Vault storage v, uint256 tip) public view returns (Plan memory p) {
        p.tip = tip;
        uint256 nF = v.nav[FIX];
        uint256 nR = v.nav[RET];
        p.reqRedF = _min(nF, _toAssets(c, v, FIX, v.redeemQueued[FIX]));
        p.reqRedR = _min(nR, _toAssets(c, v, RET, v.redeemQueued[RET]));
        p.redF = p.reqRedF;
        uint256 df1 = nF - p.redF;
        uint256 drAvail = nR + v.depositQueued[RET];
        uint256 drMin = q.s0 >= WAD ? type(uint256).max : FullMath.mulDiv(df1, q.s0, WAD - q.s0);
        uint256 maxRedR = drAvail > drMin ? drAvail - drMin : 0;
        p.redR = _min(p.reqRedR, maxRedR);
        p.depR = v.depositQueued[RET];
        uint256 dr1 = nR - p.redR + p.depR;
        uint256 dfMax = _dfMax(q.s0, dr1);
        if (df1 > dfMax) {
            p.cure = df1 - dfMax;
            p.blocked = true;
        } else {
            p.depF = _min(v.depositQueued[FIX], dfMax - df1);
        }
    }

    function executePlan(
        Cfg memory c,
        Plan memory p,
        Params memory q,
        Vault storage v,
        address keeper,
        int24 twapTick,
        uint160 twapSqrt
    ) public {
        payCash(c, p, v, keeper, twapTick, twapSqrt);
        admitDeposits(c, q, v);
    }

    function payCash(Cfg memory c, Plan memory p, Vault storage v, address keeper, int24 twapTick, uint160 twapSqrt)
        public
    {
        sellIfShort(c, p, v, twapTick, twapSqrt);
        payouts(c, p, v, keeper);
    }

    function sellIfShort(Cfg memory c, Plan memory p, Vault storage v, int24 twapTick, uint160 twapSqrt) public {
        uint256 inflow = p.depF + p.depR;
        uint256 need = p.tip + p.redF + p.redR + p.cure;
        uint256 hNum = _freeNum(c, v.ledgers.escrow);
        if (need > hNum + inflow) _liquidate(c, v.ledgers.escrow, need - hNum - inflow, twapTick, twapSqrt);
    }

    function payouts(Cfg memory c, Plan memory p, Vault storage v, address keeper) public {
        uint256 avail = _freeNum(c, v.ledgers.escrow) + p.depF + p.depR;
        avail -= _tryPay(c.numeraire, keeper, _min(p.tip, avail));
        applyPayouts(c, p, v, avail);
    }

    function applyPayouts(Cfg memory c, Plan memory p, Vault storage v, uint256 avail) public {
        uint256 payF = _min(p.redF, avail);
        avail -= payF;
        uint256 payC = _min(p.cure, avail);
        avail -= payC;
        uint256 payR = _min(p.redR, avail);
        v.nav[FIX] -= payF + payC;
        v.nav[RET] -= payR;
        v.ledgers.escrow += payF + payR + payC;
        recordPays(c, p, v, payF, payR, payC);
    }

    function recordPays(Cfg memory c, Plan memory p, Vault storage v, uint256 payF, uint256 payR, uint256 payC) public {
        _recordRedeem(c, v, FIX, payF, p.reqRedF == 0 ? 0 : FullMath.mulDiv(payF, WAD, p.reqRedF));
        _recordRedeem(c, v, RET, payR, p.reqRedR == 0 ? 0 : FullMath.mulDiv(payR, WAD, p.reqRedR));
        if (payC > 0) c.fixedShare.creditCure(payC, c.fixedShare.totalSupply() + v.unminted[FIX]);
    }

    function admitDeposits(Cfg memory c, Params memory q, Vault storage v) public {
        uint256 df1 = v.nav[FIX];
        uint256 dr1 = v.nav[RET] + v.depositQueued[RET];
        uint256 dfMax = _dfMax(q.s0, dr1);
        uint256 depF;
        bool blocked;
        if (df1 > dfMax) blocked = true;
        else depF = _min(v.depositQueued[FIX], dfMax - df1);

        _recordDeposit(c, v, FIX, depF);
        _recordDeposit(c, v, RET, v.depositQueued[RET]);
        v.ledgers.fixedBlocked = blocked;
        v.ledgers.settleCount++;
    }

    function startEpoch(Cfg memory c, Params memory q, Vault storage v, int24 twapTick, uint160 twapSqrt) public {
        uint256 dF = v.nav[FIX];
        uint256 dR = v.nav[RET];
        uint256 w0 = dF + dR;
        if (w0 == 0 || dR == 0) {
            _clear(v);
            return;
        }
        mintRange(c, q, v, dF, dR, w0, twapTick, twapSqrt);
    }

    function couponOf(Cfg memory c, Params memory q, uint256 dF, uint256 dR) public pure returns (uint256) {
        uint256 dfMax = _dfMax(q.s0, dR);
        uint256 u = dfMax == 0 ? WAD : _min(WAD, FullMath.mulDivRoundingUp(dF, WAD, dfMax));
        return q.cMax - FullMath.mulDiv(q.cMax - q.cMin, _powWad(u, c.beta), WAD);
    }

    function chosenRange(Cfg memory c, Params memory q, uint256 dF, uint256 dR, uint256 w0)
        public
        pure
        returns (int24 tl, int24 tu)
    {
        return wrapSolve(_rp(c), q, FullMath.mulDiv(dR, WAD, w0), FullMath.mulDiv(dF, WAD, w0), c.tStress, c.numIs1);
    }

    function wrapSolve(
        LPTRXMath.RangeParams memory rp,
        Params memory q,
        uint256 sR,
        uint256 sF,
        uint256 tWad,
        bool numIs1
    ) public pure returns (int24, int24) {
        (int24 loP, int24 hiP,,) = LPTRXMath.solveRange(rp, q.centerP, sR, q.sTicks, q.cMax, sF, tWad);
        return LPTRXMath.poolRange(loP, hiP, numIs1);
    }

    function mintRange(
        Cfg memory c,
        Params memory q,
        Vault storage v,
        uint256 dF,
        uint256 dR,
        uint256 w0,
        int24 twapTick,
        uint160 twapSqrt
    ) public {
        (int24 tl, int24 tu) = chosenRange(c, q, dF, dR, w0);
        Mint memory m = Mint(tl, tu, dF, dR, w0, couponOf(c, q, dF, dR), twapTick, twapSqrt);
        storeEpoch(c, q, v, m);
    }

    struct Mint {
        int24 tl;
        int24 tu;
        uint256 dF;
        uint256 dR;
        uint256 w0;
        uint256 rate;
        int24 twapTick;
        uint160 twapSqrt;
    }

    function storeEpoch(Cfg memory c, Params memory q, Vault storage v, Mint memory m) public {
        (uint128 liq, uint256 b0, uint256 b1) = _open(c, v.ledgers.escrow, m.tl, m.tu, m.twapTick, m.twapSqrt);
        writeEpoch(c, q, v, m, liq, b0, b1);
    }

    function writeEpoch(
        Cfg memory c,
        Params memory q,
        Vault storage v,
        Mint memory m,
        uint128 liq,
        uint256 b0,
        uint256 b1
    ) public {
        uint256 wAct = LPTRXMath.value(b0, b1, m.twapSqrt, c.numIs1);
        if (wAct == 0) {
            if (liq > 0) _modify(c, m.tl, m.tu, -int256(uint256(liq)));
            _clear(v);
            return;
        }
        uint256 dF = FullMath.mulDiv(m.dF, wAct, m.w0);
        if (dF > wAct) dF = wAct;
        uint256 dR = wAct - dF;
        if (dR == 0) {
            dR = 1;
            dF = wAct - 1;
        }
        v.nav[FIX] = dF;
        v.nav[RET] = dR;
        v.epoch.active = true;
        v.epoch.start = uint64(block.timestamp);
        v.epoch.tickLower = m.tl;
        v.epoch.tickUpper = m.tu;
        v.epoch.liquidity = liq;
        v.epoch.base0 = _u128(b0);
        v.epoch.base1 = _u128(b1);
        v.epoch.dF = _u128(dF);
        v.epoch.dR = _u128(dR);
        v.epoch.rate = _u64(m.rate);
        v.epoch.cMax = _u64(q.cMax);
        v.epoch.pmP = c.numIs1 ? m.twapTick : -m.twapTick;
        v.epoch.indexStart = v.ledgers.fixedIndex;
        v.guard.trigLower = m.tl;
        v.guard.trigUpper = m.tu;
        v.guard.lastCheckBlock = uint40(block.number);
        v.guard.earlyFlag = false;
        v.guard.active = true;
        emit EpochStarted(v.ledgers.epochId + 1, m.tl, m.tu, m.rate, dF, dR);
    }

    function _open(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu, int24 twapTick, uint160 twapSqrt)
        public
        returns (uint128 liq, uint256 b0, uint256 b1)
    {
        maybeRebalance(c, escrowBal, tl, tu, twapTick, twapSqrt);
        return mintIdle(c, escrowBal, tl, tu);
    }

    function maybeRebalance(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu, int24 twapTick, uint160 twapSqrt)
        public
    {
        (uint256 h0, uint256 h1) = _holdings(c, escrowBal);
        runRebalance(c, escrowBal, h0, h1, tl, tu, twapTick, twapSqrt);
    }

    function runRebalance(
        Cfg memory c,
        uint256 escrowBal,
        uint256 h0,
        uint256 h1,
        int24 tl,
        int24 tu,
        int24 twapTick,
        uint160 twapSqrt
    ) public {
        (bool zeroForOne, uint256 amountIn) = swapSize(h0, h1, twapSqrt, tl, tu, c.numIs1);
        if (amountIn > 0) _swap(c, escrowBal, zeroForOne, amountIn, twapTick);
    }

    function swapSize(uint256 h0, uint256 h1, uint160 twapSqrt, int24 tl, int24 tu, bool numIs1)
        public
        pure
        returns (bool, uint256)
    {
        return LPTRXMath.rebalanceSwap(
            h0, h1, twapSqrt, TickMath.getSqrtPriceAtTick(tl), TickMath.getSqrtPriceAtTick(tu), numIs1
        );
    }

    function mintIdle(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu)
        public
        returns (uint128 liq, uint256 b0, uint256 b1)
    {
        liq = addLiq(c, escrowBal, tl, tu);
        return bookAfterMint(c, escrowBal, tl, tu, liq);
    }

    function addLiq(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu) public returns (uint128 liq) {
        (uint256 h0, uint256 h1) = _holdings(c, escrowBal);
        (uint160 spot,,,) = c.pm.getSlot0(PoolId.wrap(c.poolId));
        liq = LiquidityAmounts.getLiquidityForAmounts(
            spot, TickMath.getSqrtPriceAtTick(tl), TickMath.getSqrtPriceAtTick(tu), h0, h1
        );
        liq -= liq / 1_000_000;
        if (liq > 0) _modify(c, tl, tu, int256(uint256(liq)));
    }

    function bookAfterMint(Cfg memory c, uint256 escrowBal, int24 tl, int24 tu, uint128 liq)
        public
        view
        returns (uint128, uint256 b0, uint256 b1)
    {
        (uint256 i0, uint256 i1) = _holdings(c, escrowBal);
        (uint256 p0, uint256 p1) = lpAmounts(c, tl, tu, liq);
        return (liq, i0 + p0, i1 + p1);
    }

    function lpAmounts(Cfg memory c, int24 tl, int24 tu, uint128 liq) public view returns (uint256 p0, uint256 p1) {
        if (liq == 0) return (0, 0);
        (uint160 spot,,,) = c.pm.getSlot0(PoolId.wrap(c.poolId));
        return
            LPTRXMath.amountsForLiquidity(spot, TickMath.getSqrtPriceAtTick(tl), TickMath.getSqrtPriceAtTick(tu), liq);
    }

    function s0Now(Cfg memory c, Vault storage v) public view returns (uint256) {
        uint256 tWad = (remTime(c, v) + c.tExtra) * WAD / YEAR;
        uint256 sigma = v.oracle.sigmaAnnual(c.sigmaSeed, c.twapWindow);
        uint256 sTicks = LPTRXMath.stressTicks(c.z, sigma, tWad);
        uint256 tot = uint256(v.epoch.dF) + v.epoch.dR;
        uint256 sF = tot == 0 ? 0 : FullMath.mulDiv(v.epoch.dF, WAD, tot);
        return LPTRXMath.hardLimit(_rp(c), v.epoch.pmP, sTicks, v.epoch.cMax, sF, tWad);
    }

    function liveShare(Cfg memory c, Vault storage v, int24 twapTick) public view returns (uint256) {
        uint160 sqrtTw = TickMath.getSqrtPriceAtTick(twapTick);
        uint256 h = LPTRXMath.value(v.epoch.base0, v.epoch.base1, sqrtTw, c.numIs1);
        if (h == 0) return 0;
        return liveShareAt(c, v, sqrtTw, h);
    }

    function liveShareAt(Cfg memory c, Vault storage v, uint160 sqrtTw, uint256 h) public view returns (uint256) {
        (uint256 phiR,) = LPTRXMath.claims(liveW(c, v, sqrtTw), h, v.epoch.dF, v.epoch.dR, liveK(v));
        return FullMath.mulDiv(phiR, WAD, h);
    }

    function liveW(Cfg memory c, Vault storage v, uint160 sqrtTw) public view returns (uint256) {
        (uint160 spot,,,) = c.pm.getSlot0(PoolId.wrap(c.poolId));
        (uint256 p0, uint256 p1) = LPTRXMath.amountsForLiquidity(
            spot,
            TickMath.getSqrtPriceAtTick(v.epoch.tickLower),
            TickMath.getSqrtPriceAtTick(v.epoch.tickUpper),
            v.epoch.liquidity
        );
        (uint256 f0, uint256 f1) = _fees(c, v.epoch);
        (uint256 i0, uint256 i1) = _holdings(c, v.ledgers.escrow);
        return LPTRXMath.value(p0 + f0 + i0, p1 + f1 + i1, sqrtTw, c.numIs1);
    }

    function liveK(Vault storage v) public view returns (uint256) {
        return uint256(v.epoch.dF) * uint256(v.epoch.rate) * (block.timestamp - v.epoch.start) / YEAR / WAD;
    }

    function _fees(Cfg memory c, Epoch storage epoch) private view returns (uint256 f0, uint256 f1) {
        if (epoch.liquidity == 0) return (0, 0);
        PoolId id = PoolId.wrap(c.poolId);
        (uint256 g0, uint256 g1) = c.pm.getFeeGrowthInside(id, epoch.tickLower, epoch.tickUpper);
        (, uint256 last0, uint256 last1) =
            c.pm.getPositionInfo(id, address(this), epoch.tickLower, epoch.tickUpper, bytes32(0));
        unchecked {
            f0 = FullMath.mulDiv(g0 - last0, epoch.liquidity, FixedPoint128.Q128);
            f1 = FullMath.mulDiv(g1 - last1, epoch.liquidity, FixedPoint128.Q128);
        }
    }

    function _remove(Cfg memory c, Epoch memory e) public returns (uint256 f0, uint256 f1) {
        if (e.liquidity == 0) return (0, 0);
        BalanceDelta fees = _modify(c, e.tickLower, e.tickUpper, -int256(uint256(e.liquidity)));
        int128 a0 = fees.amount0();
        int128 a1 = fees.amount1();
        f0 = a0 > 0 ? uint256(uint128(a0)) : 0;
        f1 = a1 > 0 ? uint256(uint128(a1)) : 0;
    }

    function _modify(Cfg memory c, int24 tl, int24 tu, int256 delta) public returns (BalanceDelta fees) {
        (, fees) = c.pm
            .modifyLiquidity(
                c.key,
                ModifyLiquidityParams({ tickLower: tl, tickUpper: tu, liquidityDelta: delta, salt: bytes32(0) }),
                ""
            );
        _resolve(c);
    }

    function _swap(Cfg memory c, uint256 escrowBal, bool zeroForOne, uint256 amountIn, int24 twapTick) public {
        (, int24 spotTick,,) = c.pm.getSlot0(PoolId.wrap(c.poolId));
        int256 d = int256(spotTick) - int256(twapTick);
        if (d < 0) d = -d;
        if (uint256(d) * LN_TICK_WAD > c.epsilon) return;
        (uint256 h0, uint256 h1) = _holdings(c, escrowBal);
        uint256 bal = zeroForOne ? h0 : h1;
        if (amountIn > bal) amountIn = bal;
        if (amountIn == 0) return;
        int256 band = int256(LPTRXMath.ticksFor(c.epsilon + c.slippage));
        int256 lt = int256(twapTick) + (zeroForOne ? -band : band);
        if (lt < int256(TickMath.MIN_TICK) + 1) lt = int256(TickMath.MIN_TICK) + 1;
        if (lt > int256(TickMath.MAX_TICK) - 1) lt = int256(TickMath.MAX_TICK) - 1;
        // A thin or empty book reverts or cannot move. Skip and settle on the balances in hand.
        try c.pm
            .swap(
                c.key,
                SwapParams({
                    zeroForOne: zeroForOne,
                    amountSpecified: -int256(amountIn),
                    sqrtPriceLimitX96: TickMath.getSqrtPriceAtTick(int24(lt))
                }),
                ""
            ) {
            _resolve(c);
        } catch { }
    }

    function _liquidate(Cfg memory c, uint256 escrowBal, uint256 short, int24 twapTick, uint160 twapSqrt) public {
        uint256 numWanted = FixedPointMathLib.mulWad(short, WAD + c.slippage);
        uint256 baseIn = LPTRXMath.numeraireToBase(numWanted, twapSqrt, c.numIs1);
        _swap(c, escrowBal, c.numIs1, baseIn, twapTick);
    }

    function _resolve(Cfg memory c) private {
        _resolveOne(c, c.key.currency0);
        _resolveOne(c, c.key.currency1);
    }

    function _resolveOne(Cfg memory c, Currency cur) private {
        int256 d = c.pm.currencyDelta(address(this), cur);
        if (d > 0) {
            c.pm.take(cur, address(this), uint256(d));
        } else if (d < 0) {
            c.pm.sync(cur);
            SafeTransferLib.safeTransfer(Currency.unwrap(cur), address(c.pm), uint256(-d));
            c.pm.settle();
        }
    }

    function _holdings(Cfg memory c, uint256 escrowBal) public view returns (uint256 h0, uint256 h1) {
        h0 = IERC20Bal(c.cur0).balanceOf(address(this));
        h1 = IERC20Bal(c.cur1).balanceOf(address(this));
        if (c.numIs1) h1 -= escrowBal;
        else h0 -= escrowBal;
    }

    function _freeNum(Cfg memory c, uint256 escrowBal) public view returns (uint256) {
        (uint256 h0, uint256 h1) = _holdings(c, escrowBal);
        return c.numIs1 ? h1 : h0;
    }

    function _recordRedeem(Cfg memory c, Vault storage v, uint256 side, uint256 assets, uint256 fillWad) public {
        uint256 q = v.redeemQueued[side];
        RedRec storage r = v.redRec[side][v.ledgers.settleCount];
        uint256 filled = q * fillWad / WAD;
        r.filledShares = filled;
        r.assets = assets;
        r.accBefore = _share(c, side).accPerShare();
        v.unminted[side] += q - filled;
        v.redeemQueued[side] = 0;
    }

    function _recordDeposit(Cfg memory c, Vault storage v, uint256 side, uint256 filled) public {
        uint256 sh;
        if (filled > 0) {
            sh = filled * (_share(c, side).totalSupply() + v.unminted[side] + 1) / (v.nav[side] + 1);
            if (sh == 0) filled = 0;
        }
        DepRec storage r = v.depRec[side][v.ledgers.settleCount];
        r.filled = filled;
        r.sharesOut = sh;
        r.accAfter = _share(c, side).accPerShare();
        v.unminted[side] += sh;
        v.nav[side] += filled;
        v.ledgers.escrow -= filled;
        v.depositQueued[side] = 0;
    }

    function _tryPay(address token, address to, uint256 amount) public returns (uint256) {
        if (amount == 0 || to == address(0)) return 0;
        (bool ok, bytes memory data) =
            token.call(abi.encodeWithSelector(bytes4(keccak256("transfer(address,uint256)")), to, amount));
        if (!ok) return 0;
        if (data.length == 0) return amount;
        if (data.length >= 32 && abi.decode(data, (bool))) return amount;
        return 0;
    }

    function _clear(Vault storage v) public {
        v.epoch.active = false;
        v.epoch.start = 0;
        v.epoch.tickLower = 0;
        v.epoch.tickUpper = 0;
        v.epoch.liquidity = 0;
        v.epoch.base0 = 0;
        v.epoch.base1 = 0;
        v.epoch.dF = 0;
        v.epoch.dR = 0;
        v.epoch.rate = 0;
        v.epoch.cMax = 0;
        v.epoch.pmP = 0;
        v.epoch.indexStart = 0;
        v.guard.trigLower = 0;
        v.guard.trigUpper = 0;
        v.guard.lastCheckBlock = 0;
        v.guard.earlyFlag = false;
        v.guard.active = false;
    }

    function remTime(Cfg memory c, Vault storage v) public view returns (uint256) {
        uint256 end = uint256(v.epoch.start) + c.epochLen;
        if (block.timestamp >= end) return 0;
        return end - block.timestamp;
    }

    function _cMin(Cfg memory c) private view returns (uint256 r) {
        r = c.cMinFallback;
        if (address(c.rate) != address(0)) {
            try c.rate.currentRate{ gas: 100_000 }() returns (uint256 x) {
                if (x > 0 && x <= c.maxRef) r = x;
            } catch { }
        }
    }

    function _cMax(Cfg memory c, int256 bar, uint256 variance, uint256 cMin) private pure returns (uint256) {
        uint256 sigmaA = FixedPointMathLib.sqrtWad(variance);
        int256 raw = bar - int256(FixedPointMathLib.mulWad(c.gamma, sigmaA));
        return raw > int256(cMin) ? uint256(raw) : cMin;
    }

    function _rp(Cfg memory c) public pure returns (LPTRXMath.RangeParams memory) {
        return LPTRXMath.RangeParams({ spacing: c.spacing, numIs1: c.numIs1, bMin: c.bMin, sFloor: c.sFloor });
    }

    function _share(Cfg memory c, uint256 side) private pure returns (LPTRXShare) {
        return side == FIX ? c.fixedShare : c.returnShare;
    }

    function _toAssets(Cfg memory c, Vault storage v, uint256 side, uint256 shares) public view returns (uint256) {
        uint256 vs = _share(c, side).totalSupply() + v.unminted[side] + v.redeemQueued[side];
        return shares * (v.nav[side] + 1) / (vs + 1);
    }

    function _powWad(uint256 x, uint256 n) public pure returns (uint256 r) {
        r = WAD;
        for (uint256 i; i < n; ++i) {
            r = r * x / WAD;
        }
    }

    function _dfMax(uint256 s0, uint256 dR) private pure returns (uint256) {
        if (s0 == 0) return type(uint256).max;
        if (s0 >= WAD) return 0;
        return FullMath.mulDiv(dR, WAD - s0, s0);
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    function _max(uint256 a, uint256 b) private pure returns (uint256) {
        return a > b ? a : b;
    }

    function _u128(uint256 x) private pure returns (uint128) {
        if (x > type(uint128).max) revert Overflow();
        return uint128(x);
    }

    function _u64(uint256 x) private pure returns (uint64) {
        if (x > type(uint64).max) revert Overflow();
        return uint64(x);
    }
}
