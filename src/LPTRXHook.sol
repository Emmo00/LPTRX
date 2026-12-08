// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { BaseHook } from "@uniswap/v4-hooks-public/src/base/BaseHook.sol";
import { Hooks } from "@uniswap/v4-core/src/libraries/Hooks.sol";
import { IPoolManager } from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import { IHooks } from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import { IUnlockCallback } from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import { PoolKey } from "@uniswap/v4-core/src/types/PoolKey.sol";
import { PoolId, PoolIdLibrary } from "@uniswap/v4-core/src/types/PoolId.sol";
import { Currency } from "@uniswap/v4-core/src/types/Currency.sol";
import { BalanceDelta } from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import { SwapParams, ModifyLiquidityParams } from "@uniswap/v4-core/src/types/PoolOperation.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import { TransientStateLibrary } from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import { TickMath } from "@uniswap/v4-core/src/libraries/TickMath.sol";
import { FullMath } from "@uniswap/v4-core/src/libraries/FullMath.sol";
import { FixedPoint128 } from "@uniswap/v4-core/src/libraries/FixedPoint128.sol";
import { LiquidityAmounts } from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";

import { IRateSource } from "./interfaces/IRateSource.sol";
import { LPTRXShare } from "./LPTRXShare.sol";
import { LPTRXMath } from "./libraries/LPTRXMath.sol";
import { OracleLib } from "./libraries/OracleLib.sol";
import { LPTRXFlow, Epoch, Guard, DepRec, RedRec, Vault } from "./libraries/LPTRXFlow.sol";

/// @notice Minimal ERC-20 surface used for numeraire balance and decimals reads.
interface IERC20Min {
    /// @notice Token balance of `account`.
    /// @param account Address to query.
    /// @return Token balance.
    function balanceOf(address account) external view returns (uint256);

    /// @notice Token decimal places.
    /// @return Number of decimals.
    function decimals() external view returns (uint8);
}

/// @notice Deployment-time constants. Every field is immutable in the hook; there is no setter.
/// @dev See `whitepaper.md` (Draft v0.5) for economic meaning of the risk parameters.
struct Config {
    /// @notice Pool currency0 (must be strictly less than currency1 as addresses).
    Currency currency0;
    /// @notice Pool currency1.
    Currency currency1;
    /// @notice Uniswap v4 pool LP fee tier.
    uint24 fee;
    /// @notice Pool tick spacing.
    int24 tickSpacing;
    /// @notice True if the vault's unit of account (numeraire) is currency1; else currency0.
    bool numeraireIsToken1;
    /// @notice Maximum epoch length in seconds (Δt_max).
    uint32 epochLength;
    /// @notice Floor on elapsed time when annualizing the fees−IL residual a_n, in seconds (0 = no floor).
    uint32 dtMinObs;
    /// @notice TWAP lookback window in seconds.
    uint32 twapWindow;
    /// @notice Cooldown after a boundary, in seconds; applies only to max-epoch-length settlements.
    uint32 cooldown;
    /// @notice Unused by v0.5 T_stress; retained so older configs still ABI-decode.
    uint32 keeperDelay;
    /// @notice Assumed seconds per block; converts N_check into time inside T_stress.
    uint32 blockTime;
    /// @notice Blocks between throttled live-collateral (s_live vs s_0) checks in afterSwap.
    uint32 nCheck;
    /// @notice Stress multiplier z: number of volatility standard deviations in the stress move (WAD).
    uint256 z;
    /// @notice Minimum half-width of the LP range in log-price space (WAD).
    uint256 bMin;
    /// @notice Floor on the Return-side collateral requirement s_min / s_0 (WAD share of hold value).
    uint256 sFloor;
    /// @notice Exponent β on the utilization coupon curve c(u) (integer, must be > 1).
    uint256 beta;
    /// @notice Risk-aversion γ used in c_max = max(c_min, a_bar − γ·σ_a) (WAD).
    uint256 gamma;
    /// @notice EWMA weight w when updating a_bar and variance of epoch residuals (WAD).
    uint256 ewmaW;
    /// @notice Keeper tip share of realized fee value, τ_f (WAD).
    uint256 tipFeeShare;
    /// @notice Cap on keeper tip as a share of gross vault value, τ_max (WAD).
    uint256 tipMaxShare;
    /// @notice Floor on keeper tip in numeraire units, g (gas rebate).
    uint256 tipGasRebate;
    /// @notice Max spot-vs-TWAP log-price deviation before a rebalance/liquidation swap is skipped (WAD).
    uint256 epsilon;
    /// @notice Extra slippage allowed beyond ε for recentering / cash swaps (WAD log-price).
    uint256 maxSlippage;
    /// @notice Fallback minimum coupon c_min when the rate source is unset or fails (WAD annual).
    uint256 cMinFallback;
    /// @notice Seed for the EWMA mean of annualized fees−IL residuals, a_bar_0 (WAD annual).
    int256 aBarSeed;
    /// @notice Seed standard deviation of epoch residuals used to initialize variance (WAD annual).
    uint256 sigmaASeed;
    /// @notice Seed price volatility σ used until the oracle has enough history (WAD annual).
    uint256 sigmaSeed;
    /// @notice Cap on total marked NAV plus queued deposits in numeraire (0 = uncapped).
    uint256 depositCap;
    /// @notice Optional on-chain reference-rate adapter for c_min; address(0) uses cMinFallback only.
    IRateSource rateSource;
}

/// @title LPTRX: an autonomous total return swap vault for Uniswap v4
/// @notice See [`whitepaper.md`](../whitepaper.md) (Draft v0.5). No owner, no admin key, no pause.
contract LPTRXHook is BaseHook, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using OracleLib for OracleLib.Oracle;

    // ------------------------------------------------------------------ types

    /// @notice Which economic side a deposit or redeem request targets.
    enum Side {
        Fixed,
        Return
    }

    // ---------------------------------------------------------------- errors

    error WrongPool();
    error NotDue();
    error Reentrancy();
    error ZeroAmount();
    error FixedDepositsBlocked();
    error CapExceeded();
    error NotProcessed();
    error NothingToClaim();
    error InvalidConfig();
    error Overflow();
    error DonationsDisabled();
    /// @notice The batch is not the open one (`settleCount`), so it cannot be cancelled.
    error NotCancelable();
    /// @notice The caller has nothing pending in that open batch.
    error NothingToCancel();

    // ---------------------------------------------------------------- events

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
    event DepositRequested(Side indexed side, address indexed user, uint256 indexed batch, uint256 assets);
    event RedeemRequested(Side indexed side, address indexed user, uint256 indexed batch, uint256 shares);
    event DepositCancelled(Side indexed side, address indexed user, uint256 indexed batch, uint256 assets);
    event RedeemCancelled(Side indexed side, address indexed user, uint256 indexed batch, uint256 shares);

    // ------------------------------------------------------------- constants

    /// @notice Fixed-point scale (1e18).
    uint256 internal constant WAD = 1e18;
    /// @notice Seconds in a 365-day year (annualization base).
    uint256 internal constant YEAR = 365 days;
    /// @notice ln(1.0001) in WAD; converts log-price distances to Uniswap ticks.
    uint256 internal constant LN_TICK_WAD = 99_995_000_333_308;
    /// @notice Side index for the Fixed Side.
    uint256 internal constant FIX = 0;
    /// @notice Side index for the Return Side.
    uint256 internal constant RET = 1;
    /// @notice Reference rates above this (50% a year, WAD) are treated as a failed oracle read.
    uint256 internal constant MAX_REF_RATE = 0.5e18;

    // ------------------------------------------------------------- immutables

    /// @notice Pool currency0.
    Currency internal immutable CUR0;
    /// @notice Pool currency1.
    Currency internal immutable CUR1;
    /// @notice Pool fee tier.
    uint24 internal immutable FEE;
    /// @notice Pool tick spacing.
    int24 internal immutable SPACING;
    /// @notice True if numeraire is currency1.
    bool internal immutable NUM_IS_1;
    /// @notice Address of the numeraire ERC-20.
    address internal immutable NUMERAIRE;
    /// @notice Canonical pool id this hook will serve (any other pool reverts).
    bytes32 internal immutable POOL_ID;

    /// @notice Maximum epoch length in seconds.
    uint32 internal immutable EPOCH_LEN;
    /// @notice Floor on Δt when annualizing a_n, in seconds.
    uint32 internal immutable DT_MIN_OBS;
    /// @notice TWAP window in seconds.
    uint32 internal immutable TWAP_WINDOW;
    /// @notice Cooldown after settlement, in seconds (max-epoch settlements only).
    uint32 internal immutable COOLDOWN;
    /// @notice Blocks between throttled s_live vs s_0 checks in afterSwap.
    uint32 internal immutable N_CHECK;
    /// @dev Seconds added to remaining epoch time: TWAP window + cooldown + one N_check window.
    ///      Sized for the afterSwap-flag → keeper gap and the throttled collateral check cadence.
    uint256 internal immutable T_EXTRA;
    /// @dev Full-epoch T_stress in WAD-years: (epochLength + T_EXTRA) / YEAR. Used at boundary sizing.
    uint256 internal immutable T_STRESS_WAD;

    /// @notice Stress multiplier z (WAD).
    uint256 internal immutable Z;
    /// @notice Minimum LP half-width in log price (WAD).
    uint256 internal immutable B_MIN;
    /// @notice Floor on collateral requirement (WAD share).
    uint256 internal immutable S_FLOOR;
    /// @notice Utilization-curve exponent β.
    uint256 internal immutable BETA;
    /// @notice Risk-aversion γ for c_max (WAD).
    uint256 internal immutable GAMMA;
    /// @notice EWMA weight for a_bar / variance (WAD).
    uint256 internal immutable EWMA_W;
    /// @notice Keeper tip share of fee value τ_f (WAD).
    uint256 internal immutable TIP_FEE_SHARE;
    /// @notice Keeper tip cap as share of vault value τ_max (WAD).
    uint256 internal immutable TIP_MAX_SHARE;
    /// @notice Keeper tip floor g in numeraire units.
    uint256 internal immutable TIP_GAS_REBATE;
    /// @notice Spot-vs-TWAP skip threshold ε (WAD log-price).
    uint256 internal immutable EPSILON;
    /// @notice Extra swap slippage bound beyond ε (WAD log-price).
    uint256 internal immutable MAX_SLIPPAGE;
    /// @notice Fallback c_min (WAD annual).
    uint256 internal immutable C_MIN_FALLBACK;
    /// @notice Seed σ until the oracle has history (WAD annual).
    uint256 internal immutable SIGMA_SEED;
    /// @notice Deposit cap in numeraire (0 = none).
    uint256 internal immutable DEPOSIT_CAP;
    /// @notice Optional reference-rate source for c_min.
    IRateSource internal immutable RATE_SOURCE;

    /// @notice ERC-20 share token for the Fixed Side.
    LPTRXShare public immutable fixedShare;
    /// @notice ERC-20 share token for the Return Side.
    LPTRXShare public immutable returnShare;

    // ---------------------------------------------------------------- storage

    /// @notice All mutable vault state (oracle, epoch, queues, NAVs).
    Vault internal vault;
    /// @dev Timestamp of the last boundary; cooldown is measured from here, not from epoch.start.
    uint64 public lastSettle;

    /// @notice Current epoch snapshot (empty / inactive when no LP is open).
    /// @return The active `Epoch` struct.
    function epoch() external view returns (Epoch memory) {
        return vault.epoch;
    }

    /// @notice Pending deposit assets by side, batch id (= settleCount at request), and user.
    mapping(uint256 => mapping(uint256 => mapping(address => uint256))) public depReq;
    /// @notice Pending redeem shares by side, batch id, and user.
    mapping(uint256 => mapping(uint256 => mapping(address => uint256))) public redReq;

    /// @notice Reentrancy lock (1 = free, 2 = entered).
    uint256 private _lock = 1;

    /// @notice Simple non-reentrant guard for user entry points and settlement.
    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    // ------------------------------------------------------------ constructor

    /// @notice Deploys the hook, freezes `Config`, and creates Fixed/Return share tokens.
    /// @param pm Uniswap v4 PoolManager.
    /// @param c Immutable deployment config (see `Config`).
    constructor(IPoolManager pm, Config memory c) BaseHook(pm) {
        if (
            Currency.unwrap(c.currency0) == address(0) || Currency.unwrap(c.currency0) >= Currency.unwrap(c.currency1)
                || c.tickSpacing <= 0 || c.epochLength == 0 || c.twapWindow == 0 || c.nCheck == 0 || c.blockTime == 0
                || c.sFloor == 0 || c.sFloor >= WAD || c.maxSlippage == 0 || c.epsilon == 0 || c.beta < 2
                || c.ewmaW == 0 || c.ewmaW > WAD || c.z == 0 || c.sigmaSeed == 0
        ) revert InvalidConfig();

        CUR0 = c.currency0;
        CUR1 = c.currency1;
        FEE = c.fee;
        SPACING = c.tickSpacing;
        NUM_IS_1 = c.numeraireIsToken1;
        address numeraire = c.numeraireIsToken1 ? Currency.unwrap(c.currency1) : Currency.unwrap(c.currency0);
        NUMERAIRE = numeraire;
        POOL_ID = PoolId.unwrap(PoolKey(c.currency0, c.currency1, c.fee, c.tickSpacing, IHooks(address(this))).toId());

        EPOCH_LEN = c.epochLength;
        DT_MIN_OBS = c.dtMinObs;
        TWAP_WINDOW = c.twapWindow;
        COOLDOWN = c.cooldown;
        N_CHECK = c.nCheck;
        T_EXTRA = uint256(c.twapWindow) + c.cooldown + uint256(c.nCheck) * c.blockTime;
        T_STRESS_WAD = (uint256(c.epochLength) + T_EXTRA) * WAD / YEAR;

        Z = c.z;
        B_MIN = c.bMin;
        S_FLOOR = c.sFloor;
        BETA = c.beta;
        GAMMA = c.gamma;
        EWMA_W = c.ewmaW;
        TIP_FEE_SHARE = c.tipFeeShare;
        TIP_MAX_SHARE = c.tipMaxShare;
        TIP_GAS_REBATE = c.tipGasRebate;
        EPSILON = c.epsilon;
        MAX_SLIPPAGE = c.maxSlippage;
        C_MIN_FALLBACK = c.cMinFallback;
        SIGMA_SEED = c.sigmaSeed;
        DEPOSIT_CAP = c.depositCap;
        RATE_SOURCE = c.rateSource;

        vault.ledgers.aBar = c.aBarSeed;
        vault.ledgers.aVar = FixedPointMathLib.mulWad(c.sigmaASeed, c.sigmaASeed);

        uint8 dec = IERC20Min(numeraire).decimals();
        fixedShare = new LPTRXShare("LPTRX Fixed Side", "lptrxF", numeraire, dec, FIX);
        returnShare = new LPTRXShare("LPTRX Return Side", "lptrxR", numeraire, dec, RET);
    }

    // ------------------------------------------------------- hook permissions

    /// @notice Declares which Uniswap v4 hook callbacks this contract implements.
    /// @dev beforeAdd/RemoveLiquidity stay off so other LPs can be rebalance counterparties. The vault
    ///      position is keyed to this contract. beforeDonate is on and reverts: a donation would be
    ///      fee growth and would inflate the swapped leg.
    /// @return permissions Bitmask of enabled hook callbacks.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: true,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: true,
            beforeDonate: true,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @notice Records the initial tick into the oracle; reverts if the pool is not this vault's pool.
    /// @param key Pool that was initialized.
    /// @param tick Initial tick after initialize.
    /// @return selector `afterInitialize` selector.
    function _afterInitialize(address, PoolKey calldata key, uint160, int24 tick) internal override returns (bytes4) {
        if (PoolId.unwrap(key.toId()) != POOL_ID) revert WrongPool();
        vault.oracle.record(tick);
        return BaseHook.afterInitialize.selector;
    }

    /// @notice Records the post-swap tick and may set the early-settlement flag (range exit, stress band, or s_live < s_0).
    /// @param key Pool that was swapped.
    /// @return selector `afterSwap` selector.
    /// @return delta Always 0 (hook takes no swap delta).
    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        if (PoolId.unwrap(key.toId()) != POOL_ID) revert WrongPool();
        (, int24 tick,,) = poolManager.getSlot0(PoolId.wrap(POOL_ID));
        vault.oracle.record(tick);

        Guard memory g = vault.guard;
        if (g.active && !g.earlyFlag) {
            int24 tw = vault.oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
            // Unthrottled: LP range exit, or TWAP outside the band centered on the frozen epoch-start mark.
            LPTRXFlow.Cfg memory cfg = _cfg();
            bool flag = tw < g.trigLower || tw >= g.trigUpper || LPTRXFlow.bandBreached(cfg, vault, tw);
            bool wrote;
            // Live Return share s_live below full-range floor s_0. Throttled. Not s_live < s_min(b).
            if (!flag && block.number >= uint256(g.lastCheckBlock) + N_CHECK) {
                g.lastCheckBlock = uint40(block.number);
                flag = LPTRXFlow.collateralBreached(cfg, vault);
                wrote = true;
            }
            if (flag) {
                g.earlyFlag = true;
                wrote = true;
            }
            if (wrote) vault.guard = g;
        }
        return (BaseHook.afterSwap.selector, 0);
    }

    /// @notice Always reverts; donations would look like fee growth and inflate the swapped leg.
    /// @return Never returns.
    function _beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert DonationsDisabled();
    }

    // ------------------------------------------------------- user entry points

    /// @notice Escrow numeraire now; shares are minted at the next epoch start at that NAV.
    /// @param side Fixed or Return.
    /// @param assets Amount of numeraire to deposit (actual credited amount may be less for fee-on-transfer tokens).
    function requestDeposit(Side side, uint256 assets) external nonReentrant {
        if (assets == 0) revert ZeroAmount();
        uint256 s = uint256(side);
        if (s == FIX && vault.ledgers.fixedBlocked) revert FixedDepositsBlocked();

        // Credit actual received amount so fee-on-transfer tokens cannot inflate the queue.
        uint256 balBefore = IERC20Min(NUMERAIRE).balanceOf(address(this));
        SafeTransferLib.safeTransferFrom(NUMERAIRE, msg.sender, address(this), assets);
        assets = IERC20Min(NUMERAIRE).balanceOf(address(this)) - balBefore;

        if (DEPOSIT_CAP != 0) {
            // Cap is marked NAV + all queued deposits (escrowed), including this one.
            if (
                vault.nav[FIX] + vault.nav[RET] + vault.depositQueued[FIX] + vault.depositQueued[RET] + assets
                    > DEPOSIT_CAP
            ) {
                revert CapExceeded();
            }
        }
        // Batch id is the current settleCount; this request cannot join a boundary in the same tx (nonReentrant).
        uint256 id = vault.ledgers.settleCount;
        vault.ledgers.escrow += assets;
        vault.depositQueued[s] += assets;
        depReq[s][id][msg.sender] += assets;
        vault.depRec[s][id].requested += assets;
        emit DepositRequested(side, msg.sender, id, assets);
    }

    /// @notice Burn shares now; they are redeemed at the next settlement's NAV (partial fills possible).
    /// @dev Burned shares remain in virtual supply via `redeemQueued` so they still ride this side's Φ until the boundary.
    /// @param side Fixed or Return.
    /// @param shares Share amount to queue for redemption.
    function requestRedeem(Side side, uint256 shares) external nonReentrant {
        if (shares == 0) revert ZeroAmount();
        uint256 s = uint256(side);
        _share(s).burn(msg.sender, shares);
        uint256 id = vault.ledgers.settleCount;
        vault.redeemQueued[s] += shares;
        redReq[s][id][msg.sender] += shares;
        vault.redRec[s][id].requested += shares;
        emit RedeemRequested(side, msg.sender, id, shares);
    }

    /// @notice Cancel the caller's aggregated deposit in the open batch and refund the escrowed numeraire.
    /// @dev Allowed only while `id` is still `settleCount`. The batch requested-total, side queue, and escrow
    ///      all decrease by the refunded amount, so a later pro-rata claim does not treat the cancelled
    ///      numeraire as unfilled. Side NAV and share supply are unchanged. A second cancel, or a cancel
    ///      from another account, finds a zero balance.
    /// @param side Fixed or Return.
    /// @param id Batch id from `DepositRequested`. Must be the open batch.
    /// @return assets Numeraire returned to the caller.
    function cancelDeposit(Side side, uint256 id) external nonReentrant returns (uint256 assets) {
        if (id != vault.ledgers.settleCount) revert NotCancelable();
        uint256 s = uint256(side);
        assets = depReq[s][id][msg.sender];
        if (assets == 0) revert NothingToCancel();
        delete depReq[s][id][msg.sender];
        vault.depositQueued[s] -= assets;
        vault.depRec[s][id].requested -= assets;
        vault.ledgers.escrow -= assets;
        emit DepositCancelled(side, msg.sender, id, assets);
        SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, assets);
    }

    /// @notice Cancel the caller's aggregated redeem in the open batch and restore the burned shares.
    /// @dev `requestRedeem` already folded cure earned up to the burn into `owed` and set `userAcc` to that
    ///      index. Reminting at that same `userAcc` does not pay the cure again. `accPerShare` changes only
    ///      inside settlement, which also advances `settleCount`, so a cancellable redeem never observes a
    ///      later index. `redeemQueued` falls by the same amount minted supply rises, so virtual supply,
    ///      side NAV, and the global Fixed coupon index stay put. Unminted claim shares are not touched.
    /// @param side Fixed or Return.
    /// @param id Batch id from `RedeemRequested`. Must be the open batch.
    /// @return shares Shares reminted to the caller.
    function cancelRedeem(Side side, uint256 id) external nonReentrant returns (uint256 shares) {
        if (id != vault.ledgers.settleCount) revert NotCancelable();
        uint256 s = uint256(side);
        shares = redReq[s][id][msg.sender];
        if (shares == 0) revert NothingToCancel();
        delete redReq[s][id][msg.sender];
        vault.redeemQueued[s] -= shares;
        vault.redRec[s][id].requested -= shares;
        LPTRXShare token = _share(s);
        // Snapshot before mint: mint accrues and overwrites `userAcc` with the live accumulator.
        uint256 index = token.userAcc(msg.sender);
        token.mint(msg.sender, shares, index);
        emit RedeemCancelled(side, msg.sender, id, shares);
    }

    /// @notice After batch `id` has settled: mint the shares you are owed and refund any unfilled deposit.
    /// @param side Fixed or Return.
    /// @param id Batch id from `DepositRequested`.
    /// @return sharesOut Shares minted to the caller.
    /// @return refund Unfilled deposit returned in numeraire.
    function claimDeposit(Side side, uint256 id) external nonReentrant returns (uint256 sharesOut, uint256 refund) {
        if (id >= vault.ledgers.settleCount) revert NotProcessed();
        uint256 s = uint256(side);
        uint256 a = depReq[s][id][msg.sender];
        if (a == 0) revert NothingToClaim();
        delete depReq[s][id][msg.sender];

        DepRec memory r = vault.depRec[s][id];
        // Pro rata of the batch fill; Fixed may be partially admitted under D_F_max.
        sharesOut = FullMath.mulDiv(a, r.sharesOut, r.requested);
        refund = FullMath.mulDiv(a, r.requested - r.filled, r.requested);

        if (sharesOut > 0) {
            vault.unminted[s] -= sharesOut;
            // backdatedAcc = acc after this boundary's cure so late claimers do not miss it.
            _share(s).mint(msg.sender, sharesOut, r.accAfter);
        }
        if (refund > 0) {
            vault.ledgers.escrow -= refund;
            SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, refund);
        }
    }

    /// @notice After batch `id` has settled: collect the numeraire for filled shares and get unfilled shares back.
    /// @param side Fixed or Return.
    /// @param id Batch id from `RedeemRequested`.
    /// @return assetsOut Numeraire paid for filled shares.
    /// @return sharesBack Unfilled shares reminted to the caller.
    function claimRedeem(Side side, uint256 id) external nonReentrant returns (uint256 assetsOut, uint256 sharesBack) {
        if (id >= vault.ledgers.settleCount) revert NotProcessed();
        uint256 s = uint256(side);
        uint256 sh = redReq[s][id][msg.sender];
        if (sh == 0) revert NothingToClaim();
        delete redReq[s][id][msg.sender];

        RedRec memory r = vault.redRec[s][id];
        assetsOut = FullMath.mulDiv(sh, r.assets, r.requested);
        sharesBack = sh - FullMath.mulDiv(sh, r.filledShares, r.requested);

        if (sharesBack > 0) {
            vault.unminted[s] -= sharesBack;
            // Remint at accBefore so unfilled Fixed shares still receive this boundary's cure credit.
            _share(s).mint(msg.sender, sharesBack, r.accBefore);
        }
        if (assetsOut > 0) {
            vault.ledgers.escrow -= assetsOut;
            SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, assetsOut);
        }
    }

    /// @notice Collect your pro rata share of Fixed Side redemptions forced by the cure ladder.
    /// @return amount Numeraire paid from escrow.
    function claimCure() external nonReentrant returns (uint256 amount) {
        amount = fixedShare.takeOwed(msg.sender);
        if (amount == 0) revert NothingToClaim();
        vault.ledgers.escrow -= amount;
        SafeTransferLib.safeTransfer(NUMERAIRE, msg.sender, amount);
    }

    /// @notice Permissionless: settle the epoch (when it ended, or early when triggered) and start the next one.
    function settleAndRecenter() external nonReentrant {
        if (!_eligible()) revert NotDue();
        poolManager.unlock(abi.encode(msg.sender));
    }

    /// @notice PoolManager unlock callback that runs the full boundary inside the lock.
    /// @param data ABI-encoded keeper address (`msg.sender` of `settleAndRecenter`).
    /// @return Empty bytes.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        _settleAndRecenter(abi.decode(data, (address)));
        return "";
    }

    // ------------------------------------------------------------------ views

    /// @notice Whether `settleAndRecenter` would succeed right now.
    /// @return True if a boundary is due (bootstrap, early trigger, or max epoch + cooldown).
    function canSettle() external view returns (bool) {
        return _eligible();
    }

    /// @notice Marked NAV of a side as of the last boundary (numeraire units).
    /// @param side 0 = Fixed, 1 = Return.
    /// @return Side NAV.
    function navOf(uint256 side) external view returns (uint256) {
        return vault.nav[side];
    }

    /// @notice Virtual share supply: minted + unminted claims + queued redeems.
    /// @param side 0 = Fixed, 1 = Return.
    /// @return Virtual supply used for share pricing.
    function virtualSupplyOf(uint256 side) external view returns (uint256) {
        return _vs(side);
    }

    /// @notice Open batch id. New requests use it; cancellation is allowed only for this id.
    /// @return Current `settleCount` (advanced once per successful boundary).
    function openBatch() external view returns (uint256) {
        return vault.ledgers.settleCount;
    }

    /// @notice Numeraire reserved for queued deposits and unpaid claims. Excluded from NAV marks.
    /// @return Escrow balance in numeraire units.
    function escrow() external view returns (uint256) {
        return vault.ledgers.escrow;
    }

    /// @notice Numeraire still queued to deposit on a side (open batch only; cleared at the boundary).
    /// @param side 0 = Fixed, 1 = Return.
    /// @return Queued deposit assets.
    function depositQueued(uint256 side) external view returns (uint256) {
        return vault.depositQueued[side];
    }

    /// @notice Shares still queued to redeem on a side (open batch only; cleared at the boundary).
    /// @param side 0 = Fixed, 1 = Return.
    /// @return Queued redeem shares.
    function redeemQueued(uint256 side) external view returns (uint256) {
        return vault.redeemQueued[side];
    }

    /// @notice Aggregate deposit assets recorded for a batch. This is the claim pro-rata denominator.
    /// @param side 0 = Fixed, 1 = Return.
    /// @param id Batch id.
    /// @return Sum of deposit requests that have not been cancelled.
    function depositRequested(uint256 side, uint256 id) external view returns (uint256) {
        return vault.depRec[side][id].requested;
    }

    /// @notice Aggregate redeem shares recorded for a batch. This is the claim pro-rata denominator.
    /// @param side 0 = Fixed, 1 = Return.
    /// @param id Batch id.
    /// @return Sum of redeem requests that have not been cancelled.
    function redeemRequested(uint256 side, uint256 id) external view returns (uint256) {
        return vault.redRec[side][id].requested;
    }

    /// @notice Fixed-side accrual index (WAD-scaled); grows at the frozen coupon during an active epoch.
    /// @return Current index value.
    function fixedIndexNow() external view returns (uint256) {
        Epoch memory e = vault.epoch;
        if (!e.active) return vault.ledgers.fixedIndex;
        return e.indexStart + uint256(e.rate) * (block.timestamp - e.start) / YEAR;
    }

    /// @notice Current TWAP tick over `TWAP_WINDOW`.
    /// @return Mean pool tick.
    function twapNow() external view returns (int24) {
        return vault.oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
    }

    /// @notice Current annualized price volatility σ (WAD); seed until the oracle has enough history.
    /// @return Annualized σ in WAD.
    function sigmaNow() external view returns (uint256) {
        return vault.oracle.sigmaAnnual(SIGMA_SEED, TWAP_WINDOW);
    }

    // ================================================================ settlement

    /// @notice True when a boundary may run: bootstrap Return deposit, early trigger, or max epoch past cooldown.
    /// @return Eligibility flag.
    function _eligible() internal view returns (bool) {
        Epoch memory e = vault.epoch;
        // Bootstrap: no active epoch until a keeper can process a queued Return deposit.
        if (!e.active) return vault.depositQueued[RET] > 0;
        Guard memory g = vault.guard;
        int24 tw = vault.oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
        LPTRXFlow.Cfg memory cfg = _cfg();
        // Range exit, frozen-mark band, and s_live < s_0 bypass the cooldown.
        // Fresh collateral check here (unlike afterSwap, which throttles it).
        if (
            g.earlyFlag || tw < g.trigLower || tw >= g.trigUpper || LPTRXFlow.bandBreached(cfg, vault, tw)
                || LPTRXFlow.collateralBreached(cfg, vault)
        ) {
            return true;
        }
        // Max epoch length is the only reason left, and the cooldown applies to it.
        if (block.timestamp < uint256(e.start) + EPOCH_LEN) return false;
        return block.timestamp >= uint256(lastSettle) + COOLDOWN;
    }

    /// @notice Runs close → plan → payouts → admit → mint inside the PoolManager unlock.
    /// @param keeper Address paid the tip (caller of `settleAndRecenter`).
    function _settleAndRecenter(address keeper) internal {
        (int24 twapTick, uint160 twapSqrt) = _twap();

        LPTRXFlow.boundary(_cfg(), vault, keeper, twapTick, twapSqrt);

        (, int24 spotTick) = _spot();
        // Hook-initiated swaps/mints do not hit afterSwap; record the post-boundary tick explicitly.
        vault.oracle.record(spotTick);
        lastSettle = uint64(block.timestamp);
    }

    /// @notice Current pool spot sqrt price and tick.
    /// @return sqrtP Spot sqrt price X96.
    /// @return tick Spot tick.
    function _spot() internal view returns (uint160 sqrtP, int24 tick) {
        (sqrtP, tick,,) = poolManager.getSlot0(PoolId.wrap(POOL_ID));
    }

    /// @notice TWAP tick and corresponding sqrt price used as the settlement mark.
    /// @return t TWAP tick.
    /// @return sqrtP Sqrt price at that tick.
    function _twap() internal view returns (int24 t, uint160 sqrtP) {
        t = vault.oracle.twapTick(uint32(block.timestamp), TWAP_WINDOW);
        sqrtP = TickMath.getSqrtPriceAtTick(t);
    }

    /// @notice Packs immutables into the settlement library's config struct.
    /// @return Memory config consumed by `LPTRXFlow`.
    function _cfg() internal view returns (LPTRXFlow.Cfg memory) {
        return LPTRXFlow.Cfg({
            pm: poolManager,
            key: PoolKey(CUR0, CUR1, FEE, SPACING, IHooks(address(this))),
            poolId: POOL_ID,
            numIs1: NUM_IS_1,
            numeraire: NUMERAIRE,
            cur0: Currency.unwrap(CUR0),
            cur1: Currency.unwrap(CUR1),
            epochLen: EPOCH_LEN,
            dtMinObs: DT_MIN_OBS,
            twapWindow: TWAP_WINDOW,
            tExtra: T_EXTRA,
            tStress: T_STRESS_WAD,
            z: Z,
            beta: BETA,
            ewmaW: EWMA_W,
            tipFee: TIP_FEE_SHARE,
            tipMax: TIP_MAX_SHARE,
            tipGas: TIP_GAS_REBATE,
            epsilon: EPSILON,
            slippage: MAX_SLIPPAGE,
            gamma: GAMMA,
            cMinFallback: C_MIN_FALLBACK,
            sigmaSeed: SIGMA_SEED,
            maxRef: MAX_REF_RATE,
            spacing: SPACING,
            bMin: B_MIN,
            sFloor: S_FLOOR,
            rate: RATE_SOURCE,
            fixedShare: fixedShare,
            returnShare: returnShare
        });
    }

    /// @notice Share token for a side index.
    /// @param side 0 = Fixed, 1 = Return.
    /// @return The side's `LPTRXShare` contract.
    function _share(uint256 side) internal view returns (LPTRXShare) {
        return side == FIX ? fixedShare : returnShare;
    }

    /// @notice Minted supply + shares owed to claimants + shares burned awaiting redemption.
    /// @param side 0 = Fixed, 1 = Return.
    /// @return Virtual supply.
    function _vs(uint256 side) internal view returns (uint256) {
        return _share(side).totalSupply() + vault.unminted[side] + vault.redeemQueued[side];
    }

    /// @notice Convert shares to assets at last-boundary NAV (rounds against the shareholder).
    /// @dev +1 avoids zero-supply division and matches deposit minting.
    /// @param side 0 = Fixed, 1 = Return.
    /// @param shares Share amount.
    /// @return Asset amount in numeraire.
    function _toAssets(uint256 side, uint256 shares) internal view returns (uint256) {
        return shares * (vault.nav[side] + 1) / (_vs(side) + 1);
    }
}
