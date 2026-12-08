# LPTRX: An Autonomous Total Return Swap Vault for Uniswap v4

Draft v0.5

## 1. Introduction

Providing liquidity on Uniswap earns trading fees, but it also causes impermanent loss (IL): the value an LP loses compared with simply holding the same tokens. Fees and IL both move with the market, so an LP never knows what they will end up with.

LPTRX lets two kinds of depositors trade that uncertainty. One side gives up the unpredictable result of the LP position (fees minus IL) and receives a **fixed coupon on its hold share**, not a guarantee of deposited principal. The other side takes the unpredictable result and pays that coupon, betting that fees minus IL will beat it. The hook watches the LP position's fee counters and value, then settles the difference between the two sides. The first side gets a known coupon on a still-risky hold portfolio; the second gets leveraged exposure to fee income.

In technical terms, LPTRX is an autonomous liquidity vault built on a Uniswap v4 hook, with no curator, owner, or admin key. It is a total return swap (TRS) on the vault's LP return, defined as fees minus IL. The Fixed Side pays away that variable return and receives a fixed coupon. The Return Side receives the variable return, pays the coupon, and posts collateral that absorbs marked losses first. The hook itself picks the range, recenters it through permissionless keepers, enforces collateral ratios, accrues the fixed leg, and settles the two legs each epoch.

**How this paper is organized.** Sections 2 to 4 explain the idea and follow a worked example in plain terms. Sections 5 to 9 explain the financial mechanisms: the return model, collateral, range management, settlement, and fixed-rate pricing. Section 10 covers the Uniswap v4 implementation, Section 11 lists parameters and risks, and Section 12 compares LPTRX with prior work.

## 2. The Core Idea

### The problem

Some LPs want a known coupon. Others believe fee income will beat what the market expects and want leveraged exposure to it. Today there is no native v4 venue where the two can trade the LP return directly, and where transparent on-chain rules manage the position for both.

LPTRX lets conservative capital swap its uncertain fees-minus-IL result for a fixed coupon on its hold share, while risk-seeking capital takes the other side with leverage.

### What a total return swap means here

A total return swap is an agreement in which two parties exchange cash flows without moving the underlying asset. One party pays whatever the asset returns, and the other pays a fixed rate. In LPTRX, the underlying is the vault's LP position, and its return is fees minus IL.

**Example.** In one epoch, a vault earns $10,000 in fees and suffers $4,000 of IL. Its net LP return is $6,000. That $6,000 is the variable return that changes hands between the two sides.

### Why each side takes part

- **Fixed Side:** swaps fees-minus-IL for a coupon `K`. While Return Side equity is positive, its claim is exactly its hold share plus `K`. It is **not** delta-neutral: a price move still changes `H`, and therefore its payout. Extra vault value above `s_F · H + K` goes to the Return Side, not as a further residual to Fixed.
- **Return Side:** wants leveraged exposure to the fees-minus-IL spread. With a 20% share that is 5x leverage on `A − K`, plus 1x on 20% of hold. It is first loss **on marked NAV**: it is wiped before the Fixed Side's `s_F · H + K` is cut. A shortage of *numeraire cash* for withdrawals is not a marked-NAV loss and does not haircut Fixed while Return equity is still positive (Section 8).
- **Where the profit comes from:** the swap fees the position earns, minus the IL it takes.
- **When the position loses money:** the Return Side's marked claim absorbs the loss first. After that claim hits zero, further marked loss and unpaid costs hit the Fixed Side.
- **Why collateral is needed:** the coupon is only credible if live first-loss equity covers a stressed move from the **frozen** epoch-start mark. Section 6 defines that equity and the live triggers; the live trigger is **not** `s_live < s_min(b)`.

### Price exposure

**Design choice:** both sides share the vault's hold-portfolio delta pro rata to `s_F` and `s_R`. The hold portfolio is all non-escrow inventory assigned at epoch start, including leftover tokens not in the LP. Only the fees-minus-IL leg `A` is swapped. A −50% move that halves the base token still cuts the Fixed Side's hold share. A delta-neutral Fixed Side is possible later but needs a hedging venue.

## 3. How LPTRX Works

### Actors

- **Fixed Side (return payer):** pays away the vault's variable return and receives a fixed coupon on its hold share.
- **Return Side (return receiver):** receives the variable return, pays the coupon, and provides first-loss collateral.
- **Keeper:** anyone. Calls settlement and recentering when due and earns a small tip. Holds no permissions.
- **Hook:** the only decision-maker. It picks the range, recenters it, records price observations, and computes settlement. It has no owner.

&#91;embedded content: protocol architecture and money flow · 2 sides, 1 vault, 1 hook\]

Both sides deposit into one vault that holds a single Uniswap v4 LP position. The hook sets the range, checks collateral, and settles; a keeper only triggers it.

### Epoch lifecycle

Queued deposits sit in **numeraire escrow**, not in the LP position, and are excluded from `W_T` until the next boundary. The depositor may cancel that open batch and take the escrowed numeraire back; a cancelled deposit is not marked and is not admitted. Queued redemptions keep their side's economic exposure until that boundary (virtual supply includes queued redeem shares). The shareholder may cancel the open redeem and receive the burned shares back at the same cure index; virtual supply does not change, so the cancel itself does not reprice the side.

Every boundary, including early settlement, runs one ordered function (Section 8). In brief: burn the LP; mark and split `Φ`; liquidate only for cash needs; pay a **capped** keeper tip without reverting; process withdrawals and the cure; admit deposits; choose `c` and the range; rebalance; mint; then freeze the new epoch's `W_0`, `(x_0, y_0)`, and `P_m` from **post-rebalance** inventory.

During the epoch the position earns fees, the fixed leg accrues by time, and `afterSwap` may **flag** early settlement. The flag does not settle. A later permissionless `settleAndRecenter()` call does. Cooldown applies only to settlement whose sole reason is max epoch length (Section 8).

### Autonomy

There is no curator, owner, or admin key. The range, the fixed rate, and the collateral requirement are all computed on-chain from the Return Side's collateral and hook-stored tick observations. Anyone can trigger settlement and recentering.

## 4. A Worked Economic Example

This example follows $1,000,000 through two epochs. In each epoch the same three things happen. The position earns fees and suffers IL, which gives the net LP return. The Fixed Side receives its coupon on the hold share. The Return Side keeps what is left, or absorbs the shortfall with its collateral. Symbols are defined in Section 5, and Sections 5 to 8 give the equations behind each step.

**Simplifications (not the live hook):** `c = 5%` is **taken as given** (the Section 9 curve with Table 11 defaults would print a different `c` at this utilization). `T_stress` here is 30 days only; the live formula also adds the TWAP window, cooldown, and one `N_check` window, which slightly widens `P_stress`. Keeper tip is `τ_f · F_g` (the `g` floor and `τ_max` cap are omitted). `Δt = 30/365 ≈ 0.082192` years; the table uses `0.0822` so `K` is a round $3,288.

**Vault:** $1,000,000 total. Return Side $200,000 (20%), Fixed Side $800,000. The hook's range rule (Section 7) returns \[0.5·P\_0, 2·P\_0\] (b = ln 2), because 20% just covers the stress requirement of about 20% at that width.

Fixed leg owed: K = 0.05 × 800,000 × 0.0822 = **$3,288**.

|  | Busy month | Crash month |
| --- | --- | --- |
| Price move | +10% | −50% |
| Hold value H | $1,050,000 | $750,000 |
| Fees earned (gross) | $12,000 | $2,000 |
| Keeper tip (1% of gross) | $120 | $20 |
| IL | $4,067 | $146,447 |
| Net LP return (A = gross fees − tip − IL) | $7,813 | −$144,467 |
| Alpha A − K | +$4,525 | −$147,755 |
| Return Side payout Φ\_R | $214,525 | $2,245 |
| of which hold share s\_R · H | $210,000 | $150,000 |
| of which alpha A − K | +$4,525 (≈ 27.5% annualized on D\_R) | −$147,755 |
| Fixed Side payout Φ\_F | $843,288 | $603,288 |
| of which hold share s\_F · H | $840,000 | $600,000 |
| of which K | $3,288 | $3,288 |

Busy Φ\_R = 0.2 × 1,050,000 + 7,813 − 3,288. Crash Φ\_R = 0.2 × 750,000 − 144,467 − 3,288. W\_T = H + A. IL is exact V/H on \[0.5 P\_0, 2 P\_0\], not the κ approximation.

The Fixed Side's 5% is **a coupon on top of a declining hold share**, not a term guarantee of $800,000. In the crash it receives $603,288, not $800,000 + K. That $603,288 is 80% of H plus K only because Return Side equity did not hit zero. If the next boundary still has Φ\_R = $2,245 and s\_0 ≈ 6.4%, Section 8's cap is D\_F\_max ≈ $33,000, so about 95% of remaining Fixed Side is force-redeemed.

The ±2x range matches the 20% stress at that width. With 10% collateral the same rule chooses roughly 0.16x to 6.1x (about 0.15x to 7x). That wider LP range is **not** the frozen stress band. A 0.5x move can exhaust first-loss capital while the position is still in range. Section 8 therefore triggers on (i) TWAP leaving the **frozen** epoch-start stress band, (ii) TWAP leaving the LP range, and (iii) `s_live < s_0`. It does **not** trigger on `s_live < s_min(b)`: that test is hair-trigger once range selection has set `s_R ≈ s_min(b)` (at `P = 0.9 P_0`, `s_live ≈ 19.5%` already).

## 5. The Return Model

Everything is valued in the quote token (the numeraire). The formulas below make "fees" and "IL" from Section 2 precise.

### Notation

Subscripts are written with an underscore throughout (s\_R, P\_T, x\_0). A bar over a symbol is written as a suffix (a\_bar).

- P: price of the **base** token in the **quote** token (human units: quote per base). P\_0 is the epoch-start TWAP `P_m` and P\_T the epoch-end TWAP used as `P_mark`.
- (x\_0, y\_0): epoch-start **hold inventory**: all non-escrow base and quote the vault owns after mint, including idle leftovers, excluding fee tokens earned later.
- L, P\_a, P\_b: position liquidity and price range (in the same human P).
- D\_F, D\_R: Fixed Side and Return Side deposits after the boundary write-down (Section 8). W\_0 = D\_F + D\_R, s\_R = D\_R / W\_0, and s\_F = D\_F / W\_0 = 1 − s\_R.
- c: annualized fixed coupon. Δt\_max: max epoch length in years. Δt\_elapsed: time since epoch start, in years.

**Numeraire orientation.** Uniswap v4 stores `sqrtPriceX96 = sqrt(raw1/raw0) × 2^96` and ticks in **pool** space (token1 per token0). If the numeraire is currency1, pool ticks equal P-space ticks. If the numeraire is currency0, every P-space tick `t` maps to pool tick `−t`, and ranges `(lo_P, hi_P)` map to pool `(−hi_P, −lo_P)`. Liquidity `L` is invariant under inversion. Implementation values balances in **raw numeraire units** via `sqrtPriceX96`; the human `P` in this paper is `raw_quote / 10^{d_q}` per `raw_base / 10^{d_b}`.

### Position value

For a position with liquidity L over \[P\_a, P\_b\], the **curve-implied** value in the quote token, when quote is currency1, is:

```
In range (P_a ≤ P ≤ P_b):  V(P) = L · (2√P − P/√P_b − √P_a)
Below range (P < P_a):     V(P) = L · P · (1/√P_a − 1/√P_b)
Above range (P > P_b):     V(P) = L · (√P_b − √P_a)
```

If quote is currency0, compute the same formula on the inverted price `1/P` with inverted bounds, or value raw amounts with `sqrtPriceX96` as in Section 10. `V(P)` is the inventory the curve would hold **if last traded at P**. Uniswap inventory follows **spot**, not TWAP. Settlement never substitutes `V(P_TWAP)` for balances.

Let `P_mark` be the TWAP (the unit of account). Let `(x, y)` be the vault's actual token balances after removing the position, plus uncollected fees, **minus escrow**. Then:

```
W_T = x · P_mark + y
```

`V(P_mark)` is used for stress `λ` on a stated book, and for intuition. If spot ≠ TWAP, `W_T` generally ≠ `V(P_mark) + fees`.

### Hold benchmark

```
H(P) = x_0 · P + y_0
```

`(x_0, y_0)` is the post-mint hold inventory of Section 8, not escrow and not later fee tokens. Idle leftovers **are** in `(x_0, y_0)`, so their delta is shared pro rata and is **not** part of `A`.

### IL, fees, and net LP return

Let `(x_prin, y_prin)` be current non-escrow **principal** balances (hold inventory mutated by swaps, excluding uncollected/realized fees of this epoch).

```
IL_T = H(P_mark) − (x_prin · P_mark + y_prin)
λ_T  = IL_T / H(P_mark)               (if H = 0, treat λ as 0 and skip LP mint; see Section 10)
F_g  = gross fees earned in the epoch, valued at P_mark
tip  = min( τ_max · W_gross,  max( g, τ_f · F_g ), W_gross )
F_T  = F_g − min(tip, F_g)
A_T  = W_T − H(P_mark)                (net LP return, the swapped leg)
```

For an **in-range start** (`P_a ≤ P_0 ≤ P_b` and `(x_0, y_0)` equal to the curve inventory at `P_0`), `IL_T ≥ 0` at every later `P` (in range, `IL = L (√P − √P_0)^2 / √P_0`). If the epoch starts one-sided or out of range, that inequality need not hold; `A_T = W_T − H` remains the definition of the swapped leg.

`A_T = F_T − IL_T` holds when `W_T` is principal + net fees, marked at `P_mark`, and idle is inside `H` rather than `A`. If `tip > F_g`, the excess comes from principal and `A_T` falls by that excess.

The vault's total **marked** value at epoch end is `W_T = H(P_mark) + A_T`. That identity is in the unit of account. It is not a promise that quote tokens exist to pay withdrawals (Section 8).

For a full-range position starting with equal value in each token, V/H = 2√r / (1 + r) where r = P\_T / P\_0, so:

```
λ(r) = 1 − 2√r / (1 + r)       e.g. r = 2 or 0.5  →  λ ≈ 5.72%
                                    r = 4 or 0.25 →  λ = 20%
```

### Settlement waterfall

```
K   = D_F · (I_T − I_start)             (prorated coupon; equals c · D_F · Δt_elapsed if D_F is constant)
Φ_R = max(0, s_R · H(P_mark) + A_T − K) (Return Side marked claim)
Φ_F = W_T − Φ_R                         (Fixed Side marked claim)
```

While `Φ_R > 0`, the Fixed Side's marked claim is exactly `s_F · H(P_mark) + K`, and the Return Side receives its hold share plus everything above K. If `A_T` is so negative that `Φ_R` would drop below zero, the Return Side is wiped out and the Fixed Side takes the remainder, which may be less than `s_F · H + K`.

`Φ_F` and `Φ_R` are claims on **marked NAV**. Converting withdrawals to numeraire may require selling base. A cash shortfall scales **unfilled withdrawal payouts** only. It does not rewrite remaining NAV, and it does not cut Fixed marked claims while `Φ_R > 0` (Section 8).

### Live Return Side share

Epoch-start `s_R = D_R / W_0` is the deposit split used in `Φ`. Live first-loss equity is:

```
K_t      = D_F · (I_t − I_start)
W_live   = value(spot inventory of the position + uncollected fees + idle − escrow) at P_mark
Φ_R,live = max(0, W_live − s_F · H(P_mark) − K_t)
s_live   = Φ_R,live / H(P_mark)          (if H = 0, s_live = 0)
```

Inventory in `W_live` is the curve's **spot** amounts, marked at TWAP — not `V(P_mark)`. At a clean epoch start, `s_live = s_R`. `s_live` falls as IL accrues. **Do not** compare `s_live` to `s_min(b)`: that reuses the range-selection hurdle and fires after any small IL. Live use of `s_live` is the floor test `s_live < s_0` (Section 8).

### Return Side leverage

In annualized terms, with a = A\_T / (W\_0 · Δt\_elapsed) when Δt\_elapsed > 0:

```
r_R = [ a − c · (1 − s_R) ] / s_R
```

With s\_R = 20%, this is 5x leverage on the fees-minus-IL spread over the coupon. It is not `Φ_R / D_R`, which also includes the delta on `s_R · H`. If `s_R = 0`, no epoch is active.

## 6. Collateral and Leverage

### Why collateral exists

The Fixed Side is owed a coupon on capital that is exposed to IL. That coupon is only credible if something absorbs losses ahead of it. The Return Side's capital does that job. It must be large enough that a stressed move from the frozen epoch-start mark consumes Return equity before it reaches the Fixed Side's `s_F · H + K`.

### Solvency condition

The Return Side is solvent at settlement when `s_R · H + A − K ≥ 0`. Dividing by H and substituting `A = F − IL` gives:

```
s_R ≥ λ − f + k
k = K / H = c · s_F · (W_0 / H) · Δt_elapsed
f = F_T / H
```

Do not replace `k` with `c · Δt`. That drops `s_F` and `W_0 / H`. At the Section 4 crash, `k = 3,288 / 750,000 = 0.438%` while `c · Δt = 0.411%`.

### Stress test (range selection and capacity)

The hook sizes the range from a stress test that ignores fees (worst case on `f`) and uses the **rate ceiling** so the range does not depend on the realized `c`.

**Frozen mark.** At each successful boundary, store `P_m` = TWAP at that instant. All stress prices and the stress band for the **coming** epoch are centered on that frozen `P_m`, not on live TWAP. (Live TWAP is still `P_mark` for NAV.)

```
T_stress     = T_rem + T_TWAP + T_cooldown + N_check · T_block
T_rem        = max epoch length at range selection; remaining time until Δt_max for live band width
P_stress     = P_m · exp( ± z · σ · √T_stress )     (worse of the two sides)
H_stress     = x_book · P_stress + y_book
k_stress     = c_max · s_F · (W_ref / H_stress) · T_stress
s_min(b)     = max( s_floor,  λ_b(P_stress) + k_stress )
```

- `σ`: annualized realized volatility from the hook observation buffer (formula below). Until the buffer spans at least the TWAP window, use the immutable seed `σ_seed`.
- `z`: confidence multiplier, 3 by default.
- `(x_book, y_book)`: the book used for `λ` and `H_stress`. At range selection **before** mint, this is the curve inventory of the **candidate** range at `P_m` with a reference `L` (scale-free). After mint, live `λ` on the actual hold uses `(x_0, y_0)`.
- `W_ref`: at range selection, the post-boundary `W_0` about to be frozen; at live checks, that same frozen `W_0`.
- `λ_b(P_stress) = max(0, 1 − V_book(P_stress) / H_stress)`, exact from `V` and `H`, not `κ`. If `H_stress = 0`, `λ_b = 0`.
- Binary search over tick-spacing steps is valid because `λ_b` is non-increasing in `b` at fixed `P_stress`. If two widths round to the same ticks, take the smaller spacing count.

**Volatility estimator (normative).** Observations are one tick per timestamp (a second swap in the same timestamp overwrites the tick). For consecutive observations `i` with `dt_i > 0` still in the ring buffer:

```
dx_i  = (tick_i − tick_{i-1}) · ln(1.0001)
σ²    = YEAR · (Σ dx_i²) / (Σ dt_i)
σ     = √σ²
```

`YEAR = 365 days`. This is realized variance of log-price changes, not a TWAP of variance. It is conservative under microstructure noise and can be inflated by wash trades; `z` and `s_floor` exist for that reason.

**Example.** σ = 80%, T\_stress ≈ 30 days, z = 3. Then σ · √T ≈ 0.23 and the stress move is ±0.69 in log terms, so P\_stress ≈ 0.50·P\_m or 2.0·P\_m. A full-range vault with equal-value start at `r = 0.5` has `λ ≈ 5.72%` and `W_0/H_stress = 1/0.75`. With `s_F ≈ 0.94` and `c_max = 5%`, `k_stress ≈ 0.51%`, so `s_0 ≈ 6.2%` (about 6–7% at the Table 11 ceiling). A vault concentrated in \[0.5·P\_m, 2·P\_m\] has λ ≈ 19.5% at those edges, so s\_min ≈ 20% plus a small `k_stress`. This is why 20% is a sensible default for concentrated vaults.

`s_0` is `s_min` under the full usable tick range (using `λ_full` on that full-range book). It is the **capacity, cure floor, and live `s_live` trigger**. It is not compared to `s_min(b)` of the concentrated range.

### Live triggers (not the range-selection test)

These four conditions are not equivalent:

| Condition | Meaning | Settlement |
| --- | --- | --- |
| TWAP leaves `[P_a, P_b]` | Position earns no fees | Early settle; **bypasses cooldown** |
| TWAP leaves frozen stress band `[P_m e^{−zσ√T_rem}, P_m e^{+zσ√T_rem}]` | Move the coupon was sized for | Early settle; **bypasses cooldown** |
| `s_live < s_0` (current `σ`, remaining `T_stress`) | First-loss below full-range requirement | Early settle; **bypasses cooldown**; throttled in `afterSwap` only |
| `Φ_R = 0` and `Φ_F < s_F H + K` | Marked insolvency | Observed at a boundary; not a separate callable |

`T_rem` in the live band shrinks as the epoch elapses, so the frozen band **narrows** toward `P_m`. `σ` in the live band is the current estimator; `P_m` stays frozen. Because the band is around frozen `P_m`, live TWAP can leave it. A band around **live** TWAP would be tautological and is forbidden.

**Why not `s_live < s_min(b)`.** Range selection sets `s_R ≥ s_min(b)`, often tight. Then `s_live = s_R − λ_realized + f − k_t`. Any modest IL makes `s_live < s_min(b)` (Section 4: 10% down already). That is not a stress signal.

### Concentration raises collateral needs

Near the range center, concentration multiplies both fees and IL by roughly κ = 1 / (1 − (P\_a/P\_b)^(1/4)). A range with P\_b/P\_a = 4 gives κ ≈ 3.4. Tighter ranges therefore require a higher s\_min. Section 7 turns this around: the hook takes the collateral as given and solves for the tightest range that passes.

### Capacity

```
s_0     = max( s_floor,  λ_full(P_stress) + k_stress_full )
D_F_max = D_R · (1 − s_0) / s_0
u       = D_F / D_F_max            (utilization, 0 to 1; if D_F_max = 0, u = 1)
```

`k_stress_full` uses the full-range book at `P_stress` and the same `c_max`, `s_F`, `W_ref`, `T_stress`.

## 7. Autonomous Range Management

No curator, owner, or admin key exists. Every decision a manager would make is a rule the hook computes from on-chain state.

### Range selection

At each epoch start, after deposits and the post-rebalance write-down of `W_0`, the hook finds the tightest range, symmetric in log price around the **frozen** `P_m`, that the Return Side's collateral can cover:

```
range(b) = [ P_m · e^(−b),  P_m · e^(+b) ]
choose the smallest b ≥ b_min such that  s_R ≥ s_min(b)
```

with `s_min(b)` from Section 6 (including `k_stress`, not `c_max · Δt`). The test uses `c_max`, so the range does not depend on the realized `c`. The hook searches by binary search over tick-spacing steps (about a dozen evaluations), rounding widths up to the next spacing multiple. If even full range fails (`s_R < s_0`), the vault is undercollateralized and the cure in Section 8 applies, then the search is retried on the cured split.

### Collateral sets concentration

More Return Side capital buys a tighter range and more fees. Less capital forces a wider range. With the Section 6 inputs (30-day `T_stress`, `σ = 80%`, `z = 3`):

| Return Side share (s\_R) | Range the rule picks |
| --- | --- |
| 20% | about ±2x, or \[0.5·P\_m, 2·P\_m\] |
| 10% | roughly 0.16x to 6.1x |
| about 6 to 7% (s\_0) | full range |

### What is removed

There is no performance fee, no curator stake, no rebalance permission, and no pause or guardian key. The trade-off is that a fixed rule will not match a skilled manager's timing. The gain is a transparent, reproducible reference return for the swap and no discretionary actor to trust.

## 8. Epoch Settlement and Rebalancing

### When settlement happens

`settleAndRecenter()` is permissionless and is the **only** settlement path. `afterSwap` may set a flag; it never settles (the PoolManager is already unlocked).

Callable when any of:

1. Max epoch length has elapsed (**cooldown applies** if this is the only reason).
2. TWAP has left the **LP range** `[P_a, P_b]` (unthrottled, cooldown bypassed).
3. TWAP has left the **frozen stress band** `[P_m e^{-z σ √T_rem}, P_m e^{+z σ √T_rem}]` (unthrottled, cooldown bypassed). `P_m` is the epoch-start TWAP. The LP range can be wider than this band (low `s_R`) or tighter (high `s_R`).
4. `s_live < s_0` with current `σ` and remaining `T_stress` (throttled to once per `N_check` blocks in `afterSwap`; always fresh inside `settleAndRecenter()`; cooldown bypassed).

Called when none of these hold: revert. Insolvency is not a fifth callable; it is the `Φ` arithmetic at a boundary that is already due.

### Boundary order

One transaction, in this order:

1. Remove 100% of the vault LP (fees realize into balances). If liquidity is already 0, skip.
2. Mark `W_gross` from actual balances minus escrow at `P_mark`. `H` from `(x_0, y_0)` at `P_mark`. `K` from the index. Compute `tip*` from the formula below. `W_T = W_gross − min(tip*, W_gross)`. Split `Φ_F`, `Φ_R` on `W_T`. Update side NAVs. Update EWMA (`a_n` vs **previous** `a_bar`, then `a_bar`, then `v`) **before** the next epoch's `c_max`.
3. Size queued redemptions and the cure from those NAVs (a plan; no tokens move yet). Requests submitted in this transaction cannot join this batch (`nonReentrant`), and a request cannot be cancelled in this transaction either. Multiple requests from one user on one side in one epoch **aggregate**. Anything cancelled before this boundary is already gone from the queues, from escrow (deposits), and from the batch's requested total, so it is not sized, not filled, and not left as a claim.
4. **Liquidation for cash only:** let `need = planned_redemptions + planned_cure` (not remaining NAV). If numeraire on hand plus incoming deposits is short of `need + tip*`, sell base through the bounded swap. If spot is outside `ε` of TWAP, skip the swap (do **not** revert).
5. **Keeper tip:** pay `tip = min(tip*, numeraire_on_hand)` in numeraire. If `tip < tip*` or the transfer returns false / reverts, **catch**, pay nothing or the partial amount already sent only if the token is not in the allowlist; for the allowed numeraire, skip the tip and continue. Settlement must not revert because the keeper cannot be paid. Unpaid tip is forgiven, not a debt.
6. Fill queued **Fixed** withdrawals in full up to available numeraire after the tip, then **cure** cash, then **Return** withdrawals. Return fills stop so post-flow `s_R ≥ s_0` (partial fill). Unfilled redeem shares stay on that side (virtual supply). Cash shortfall reduces **this batch's unpaid withdrawal amounts** only. Remaining vault tokens keep their marked value; do not apply a `ρ` haircut to remaining NAV. Do not reduce Fixed NAV while `Φ_R > 0` merely because Return withdrawals cannot be paid in cash.
7. Count queued Return Side deposits toward `s_R` (claimable-but-unpulled shares already in `D_R` / virtual supply). If still `s_R < s_0`, force-redeem excess Fixed pro rata at current marked NAV, no extra penalty, until `D_F ≤ D_F_max`. New Fixed deposits stay blocked until `s_R ≥ s_0`.
8. Admit remaining deposits from escrow at that NAV (Return always; Fixed only if not blocked and the fill does not breach `D_F_max`). Unfilled Fixed deposit amount stays in escrow as a **refund** on claim. Dust that would mint 0 shares is refunded.
9. Read `σ`, `c_min` (on-chain source if it returns a rate in `(0, MAX_REF_RATE]`, else the immutable fallback), `c_max = max(c_min, a_bar − π)`, `s_0`, utilization, `c(u)`, then `b` from the range rule.
10. Rebalance if allowed (below); mint. Set `(x_0, y_0)` to **all** non-escrow balances after mint (LP amounts plus idle). Freeze `P_m` to the TWAP used in this transaction.
11. **Write down `W_0`:** let `W_act` be those balances marked at `P_mark`. Scale `D_F` and `D_R` pro rata so `D_F + D_R = W_act`. Rebalance slippage and dust then sit in both sides' starting NAV, not in the next epoch's `A`. Seed the index; start cooldown (does not block triggers 2–4).

Queued redeem shares **keep** that side's P&L until this boundary. Pending deposit assets **do not**. Claimable shares from a prior boundary that the user has not pulled **do** count in virtual supply and `D`.

### Recentering and the rebalancing swap

The pool is **open** to other LPs. The vault's position is protected by Uniswap ownership `(owner = hook, ticks, salt)`, not by blocking all `modifyLiquidity`.

After the burn, a same-pool swap has a counterparty only if **other** liquidity remains. Policy:

- If spot is within `ε` of TWAP, swap through this pool with a price limit at `ε + slippage`. A thin book **partial-fills**; it never takes a worse price.
- If spot is outside `ε`, or the pool cannot move inventory to the target split, **skip** the swap.
- Do not assume a 50/50 refill. Mint whatever the remaining balances support.
- After mint, `λ` and `s_min` for the **next** live epoch use actual `(x_0, y_0)` (including idle). A one-sided book usually fails a tight `b` and gets a wider range or a cure on a later boundary if `s_R < s_0`.

A dedicated external pool for the rebalance is a deployment option; this version does not require one.

### Undercollateralization cure

Widening the range lowers risk per price move, but it cannot lower leverage, and it stops at full range. Two cases follow at each epoch boundary:

- **s\_R ≥ s\_0:** no capacity breach. The range rule widens `b` until `s_min(b) ≤ s_R`. Fees and expected return fall, but nobody is forced out.
- **s\_R < s\_0:** no range can cover the requirement, so the hook must cut leverage. After a loss epoch this is the common case, because the Return Side absorbed the loss and its share shrank even if volatility did not change.

When s\_R < s\_0 after withdrawals and queued Return deposits, the hook still mints at full range if needed and force-redeems excess Fixed as in boundary step 7. Widening cannot cut leverage by itself; redemption can.

New Fixed Side deposits stay blocked until s\_R ≥ s\_0 again, and the rate curve pushes c toward c\_min to attract Return Side capital. Those steps help later epochs, not the just-closed one.

**Example.** Return Side $50,000 and Fixed Side $950,000 gives s\_R = 5%. With s\_0 = 6.4%, the cap is D\_F\_max = 50,000 × 0.936 / 0.064 ≈ $731,000. The excess is about $219,000, so each Fixed Side holder is redeemed about 23%.

**Why redemption, not a smaller K.** Scaling the coupon down would leave the Fixed Side's tail exposure in place. Redeeming cuts leverage itself.

Calm-vol `s_floor` can still allow high leverage at full range; when `σ` rises, `s_0` rises and the next boundary force-redeems Fixed. Return redemptions are capped by `s_0` (capacity), not by the old `s_min(b)`, because the same transaction remints the range for the new `s_R`.

### Keeper tip

```
tip* = min( τ_max · W_gross,  max( g, τ_f · F_g ), W_gross )
tip  = min( tip*, numeraire_on_hand )
```

`g` is a flat gas rebate in **raw numeraire units**, so a keeper has a reason to act when fees are zero. If `tip > F_g`, the excess comes from principal and therefore from both sides' NAV; if `Φ_R` is already 0, the Fixed Side pays it. `τ_max` caps the marked cost. Payment is step 5 and must not revert the boundary.

## 9. Fixed Rate Pricing

The coupon must sit between what the Fixed Side could earn elsewhere and what the Return Side can expect to earn.

### Bounds

```
c_min = r_f                       (a risk-free reference, e.g. a lending rate)
c_max = max( c_min,  a_bar − π )  (trailing annualized net LP return, minus a risk premium)
```

If the reference-rate source is unset, reverts, runs out of gas, or returns a rate outside `(0, MAX_REF_RATE]`, `c_min` is the immutable fallback (Section 11).

Close the epoch first, then:

- `Δt_obs = max(Δt_elapsed, Δt_min_obs)` with `Δt_min_obs` an immutable (typical: 1 day). If `W_0 = 0` or `Δt_elapsed = 0`, skip the EWMA update.
- `a_n = A_T / (W_0 · Δt_obs)` (annualized net LP return of the epoch that just closed).
- Residual vs the **previous** mean: `d_n = a_n − a_bar_{n-1}`.
- `a_bar_n = (1 − w) · a_bar_{n-1} + w · a_n`.
- `v_n = (1 − w) · v_{n-1} + w · d_n²`, `σ_a = √v_n`.
- `π = γ · σ_a`. If `a_bar − π < c_min`, the ceiling sits on the floor and `c(u) = c_min`.

Using `a_bar_n` inside `d_n` would shrink shocks by `(1 − w)` and understate `π`. The next epoch's `c_max` uses the **updated** `a_bar_n` and `v_n`.

### Utilization curve

```
c(u) = c_max − (c_max − c_min) · u^β        β > 1, integer
```

With β around 3, the rate stays near c\_max at low utilization and drops steeply as u approaches 1.

### Off-chain guidance

A depositor can estimate expected net return before depositing. For a full-range position, expected IL under GBM is about σ^2/8 per year, so a\_bar ≈ κ · (fee APR − σ^2/8) while the price stays in range. The hook only uses realized history, so this model helps depositors judge a vault but never feeds the on-chain rate.

The coupon is fixed at epoch start and applies for the whole epoch. Until the vault has realized history, a\_bar starts at an immutable seed `a_bar_0` and `v` at `σ_a,0²`.

## 10. Uniswap v4 Implementation

### Hook permissions

The hook address is mined so its permission bits match `getHookPermissions`. This version **must** enable:

- `afterInitialize` (`AFTER_INITIALIZE` bit): bind the single `PoolId`, seed the observation buffer. Revert if a different pool tries to initialize with this hook.
- `afterSwap` (`AFTER_SWAP` bit): record tick/timestamp; compare TWAP to the LP range and to the **frozen** stress band (unthrottled); maybe run the throttled `s_live` vs `s_0` check; set the early-settlement **flag**. Return the selector; take no delta.
- `beforeDonate` (`BEFORE_DONATE` bit): **revert**. Donations credit `feeGrowthGlobal` for every in-range LP and would inflate `A` and `a_bar`. The bit must be set in the mined address; a permissionless `donate` otherwise succeeds.

`beforeAddLiquidity` / `beforeRemoveLiquidity` are **off**. The vault position is keyed to `(owner = hook, tickLower, tickUpper, salt)`. Only the hook can `modifyLiquidity` on that key. Turning those flags on and reverting third parties would also block **other LPs**, which this design needs as rebalance counterparties. Permissionless **swaps** are unrestricted.

The hook's own `modifyLiquidity` / `swap` during settlement do not re-enter its callbacks (`noSelfCall`: PoolManager skips hook callbacks when `msg.sender == hook`, including `afterSwap`, which returns a zero delta). Settlement must record an observation manually after a self-swap. `settleAndRecenter` is `nonReentrant` against share requests and cancellations. Nested `unlock` from `afterSwap` reverts `AlreadyUnlocked`; that is why settlement is keeper-called.

v4 core has no built-in observation array. The TWAP and `σ` are **hook-local**.

### Collateral check throttle

The `s_live < s_0` check is the most expensive step in `afterSwap`, so it is throttled. The hook stores the block number of the last check and runs a new one only when at least `N_check` blocks have passed. A typical `N_check` is 50 blocks, about 10 minutes at 12-second blocks. TWAP vs LP range and TWAP vs frozen stress band are not throttled. `settleAndRecenter()` always runs a fresh `s_live` vs `s_0` check. `T_stress` includes one `N_check` window (Section 6).

### Fee accounting

Uniswap v4 tracks per-position fee growth. At settlement, the hook reads the position's fee growth inside its tick range and computes gross `F_g` (both tokens marked at `P_mark`) from the difference. There are no per-swap fee loops. Same-timestamp observation overwrites: a second swap in the same timestamp replaces the tick rather than adding a fake interval. Fee-growth counters are allowed to wrap; differences are computed `unchecked`.

### Fixed leg accrual

Use an index in WAD: `I_t = I_{t-1} + c · (t − t_last) / YEAR` with `YEAR = 365 days`, `c` in WAD, timestamps in seconds. Then `K = D_F · (I_T − I_start) / WAD`. Force-redemptions at a boundary mint no further index on redeemed capital. No per-block updates. If `t == t_last`, `K` does not change.

### Valuation price

`P_mark` is a time-weighted mean **tick** over a window (for example 30 minutes), converted with `TickMath.getSqrtPriceAtTick`, not spot, so that a single-block swap cannot rewrite NAV. Inventory is still whatever spot last printed. Round the mean tick toward negative infinity. A Chainlink-style feed is an optional cross-check for liquid pairs; it is not in the immutable core.

Raw numeraire value of amounts `(a0, a1)` at `sqrtP`:

```
if numeraire is currency1:  a1 + a0 · (sqrtP / 2^96)²
if numeraire is currency0:  a0 + a1 · (2^96 / sqrtP)²
```

All NAV, `H`, `W`, tips, and `g` are in **raw numeraire units** (no human-decimal conversion on-chain).

### Recenter execution

`settleAndRecenter()` is permissionless when due. In one `unlock` it follows the Section 8 boundary order. It is **not** callable from `afterSwap`. The flag window between `afterSwap` and the keeper tx is real; `T_stress` is sized for it. Range-exit and stress-band calls do not wait on cooldown.

### Vault shares and escrow

Each side issues its own share token, numeraire-denominated. This is **not** ERC-7540 (one vault, one `asset`) and **not** synchronous ERC-4626. It is an async, two-share, single-numeraire design. `previewDeposit` / `previewMint` revert. Share-token `convertToAssets` / `convertToShares` if exposed must be labeled as last-boundary NAV and must not be used as a 4626 preview.

- Users deposit the **numeraire** (quote token) only. The numeraire is an immutable allowlisted ERC-20: not fee-on-transfer, not rebasing, no callback that can reenter the hook. Measure `balanceOf` before and after `transferFrom`; credit the observed delta. Base is acquired only by the vault's LP and bounded swaps. Native ETH as currency0 is out of scope for this version.
- `requestDeposit` pulls numeraire into **escrow** (`depReq[side][batchId][user]` for the current `batchId`, which is `settleCount`). The same amount is added to `depositQueued[side]`, to `escrow`, and to `depRec[side][batchId].requested` (the later claim denominator). Escrow is subtracted from holdings used for `W_T`, `H`, and `s_live`.
- At the next successful boundary, pending deposits become claimable shares at that side's post-write-down NAV. Users **pull** `claimDeposit`. Unfilled amount is refunded from escrow. `settleCount` then advances, which closes the batch.
- `cancelDeposit(side, batchId)` is allowed only while `batchId == settleCount`. It deletes the caller's aggregated pending deposit, subtracts that numeraire from `depositQueued`, from `depRec.requested`, and from `escrow`, and transfers it back. Side NAV, share balances, virtual supply, and the Fixed coupon index do not change. The refunded numeraire is no longer reserved and is not admitted later. If it was the only queued Return deposit and no epoch is active, settlement is no longer eligible until a new Return deposit arrives. Any other batch id cannot be cancelled. That includes a settled batch (`batchId < settleCount`), which the user claims instead, and an id that was never opened. The claim record is left intact. A second cancel, a cancel of another account's request, or a cancel on a side the caller did not queue reverts because the caller's balance is zero. Only the caller's own slot is writable.
- `requestRedeem` moves shares into the queue for `batchId` (burn from the user, keep in virtual supply via `redeemQueued`). The burn accrues the holder's cure through the current `accPerShare` into `owed` and sets `userAcc` to that index. Those shares still ride that side's `Φ` until the boundary. After the boundary, numeraire is claimable; users **pull** `claimRedeem`. Unfilled shares are re-minted to the user at the batch's `accBefore` (partial fill vs `s_0` only), so they still receive that boundary's cure.
- `cancelRedeem(side, batchId)` is allowed only while `batchId == settleCount`. It deletes the caller's aggregated pending redeem, subtracts those shares from `redeemQueued` and from `redRec.requested`, and remints them with `mint(user, shares, userAcc)`. That index is the snapshot taken at the burn. Because `accPerShare` moves only in settlement, and settlement is what closes the batch, the remint's backdated index equals the live accumulator: cure already stored in `owed` is not paid again, and `userAcc` is not rewound. `unminted` is not changed (that bucket is only for shares filled at a boundary and not yet claimed). Minted supply rises by the same amount `redeemQueued` falls, so virtual supply is unchanged, per-share NAV is unchanged, and the shares keep their claim on the side. The global Fixed coupon index is not written. The same refusal rules as `cancelDeposit` apply: processed batches, double cancels, and other users' requests do not modify storage.
- A user may hold both a deposit request and a redeem request in the same batch; they are processed independently in the order of Section 8, and either may be cancelled without touching the other. Several `requestDeposit` or `requestRedeem` calls by one user on one side in one batch are one aggregated balance; one cancel clears that whole balance.
- Bootstrap: the first epoch does not start until `D_R > 0` after a boundary and `s_R ≥ s_0` would hold with the queued Fixed amount (otherwise Fixed stays in escrow / blocked). If `W_0 = 0` or `D_R = 0` after flows, no LP is minted, `P_m` is not frozen, and a keeper tip of 0 is paid. Anyone may call again when Return deposits exist.
- `H = 0` during an active epoch (mark failure): `s_live = 0`, which trips `s_live < s_0` if `s_0 > 0`.

### Rounding (normative)

WAD = 10^18. Use `mulDiv` / `mulWad`.

| Quantity | Direction |
| --- | --- |
| Share mint from assets, asset payout from shares | down (against claimant) |
| `W`, `H`, `W_live`, `Φ_R`, `Φ_F`, `tip` | down |
| `K` and index increment | down |
| `λ`, `s_min`, `s_0`, `k_stress`, `σ`, `σ_a` | up |
| Utilization `u` | up (so `c(u)` is not above the curve) |
| `c(u)` | down |
| Stress tick width `z σ √T / ln(1.0001)` | up |
| Mean TWAP tick | toward −∞ |

Overflow of `uint128` deposits or `uint64` rates reverts that boundary (no wrap). Fee-growth subtraction is `unchecked` wrap.

### Zero and failure cases

- Zero liquidity / no mint: skip pool ops; keep tokens idle as hold inventory if an epoch is nonetheless opened (`D_R > 0`); otherwise remain in bootstrap.
- Zero-fee epoch: `tip* = min(τ_max W_gross, g, W_gross)`; `A` includes `−tip`.
- Negative `A_T`: allowed; `Φ_R` floors at 0.
- Failed rebalancing or liquidation swap: skip; continue with balances on hand.
- Failed keeper payment: skip tip; continue.
- Stale observations: if `now ≤ oldest` or window is empty, TWAP equals the newest tick; `σ` stays at seed until `Σ dt` covers the TWAP window.
- Extreme ticks: clamp `P_stress` ticks to `TickMath` min/max usable for the spacing.

### Immutability

The pool, numeraire, Δt\_max, Δt\_min\_obs, z, b\_min, β, the tip constants, N\_check, block time, TWAP window, cooldown, ε, slippage cap, s\_floor, MAX\_REF\_RATE, σ\_seed, a\_bar\_0, and the reference-rate source are fixed at deployment. Different risk profiles ship as separate deployments from a few audited presets (conservative, standard, aggressive, differing mainly in z and b\_min). A wrong calibration cannot be patched: depositors withdraw and a new vault is deployed.

## 11. Parameters and Risk

### Parameter reference

| Parameter | Symbol | How it is decided | Typical value |
| --- | --- | --- | --- |
| Max epoch length | Δt\_max | Constant set at deployment. Longer epochs raise s\_min (stress grows with √T) but cost less gas. | 7 to 30 days |
| Min EWMA tenor | Δt\_min\_obs | Constant. Floor for annualizing `a_n`. | 1 day |
| Stress multiplier | z | Constant from the deployment preset. Higher is safer and gives wider ranges. | 2.5 to 3.5 |
| Collateral requirement | s\_min(b) | λ\_b(P\_stress) + k\_stress, with a floor. Range selection only. | 6 to 25% |
| Hard limit | s\_0 | s\_min under full range. Capacity, cure, and live `s_live` trigger. | about 6 to 7% |
| Share floor | s\_floor | Constant. | 5% |
| Range half-width | b | Smallest b ≥ b\_min with s\_R ≥ s\_min(b). | ln 2 at s\_R = 20% |
| Minimum half-width | b\_min | Constant. Prevents over-concentration. | 0.10 |
| Fixed coupon | c | Utilization curve, bounded by c\_min and c\_max. | 3 to 8% |
| Rate floor | c\_min | On-chain reference at epoch start, else immutable fallback. | 3 to 5% |
| Rate ceiling | c\_max | max(c\_min, a\_bar − γ σ\_a) after the EWMA update of the closed epoch. | 6 to 12% |
| Seed return | a\_bar\_0 | Constant for the first epochs. | about c\_min + 2% |
| Risk aversion | γ | Constant. | 1 |
| Curve steepness | β | Constant integer > 1. | 3 |
| EWMA weight | w | Constant. | 0.2 |
| Keeper tip | τ\_f, τ\_max, g | Share of fees, cap of vault, flat rebate in raw numeraire. | 1%, 0.05%, about gas cost |
| TWAP window | T\_TWAP | Constant. | 30 minutes |
| Collateral check window | N\_check | Constant. `s_live` vs `s_0` in `afterSwap` at most once per N\_check blocks. | 50 blocks (~10 minutes) |
| Swap deviation bound | ε | Recentering/liquidation swaps run only when spot is within ε of TWAP. | 0.5% |
| Recenter cooldown | T\_cooldown | Applies only when the sole settle reason is max epoch length. | 1 to 6 hours |
| Vol seed | σ\_seed | Used until the observation buffer covers T\_TWAP. | 50 to 80% |

**Governance split:** none. Every parameter is either a constant fixed in the constructor, usually one of a few audited presets, or computed on-chain from market state (s\_min, b, c, σ). There is no owner, upgrade proxy, or pause function.

### Risks and open questions

- **Collateral shortfall:** a jump beyond the frozen stress band, or a path that eats `s_live` inside a wide range between throttled checks, can wipe the Return Side and then the Fixed Side on marked NAV. Mitigated by z, unthrottled band and range flags, `s_live < s_0`, cooldown bypass on those flags, and `s_floor`. Not eliminated for gaps.
- **Oracle manipulation:** the hook TWAP resists single-block attacks but is weaker on thin pools and is not a v4-core oracle. A secondary oracle is optional, not consensus.
- **Recentering swap:** the vault does not assume it is the only LP. A thin leftover book partial-fills or skips; `(x_0, y_0)` may be one-sided; `λ` is recomputed on that book. Slippage is written into both sides' new `W_0`.
- **Keeper liveness:** if no one calls during a fast move, the vault stays out of range longer. The gas rebate is paid only if numeraire is on hand; unpaid tip does not block settlement. Expected delay is part of `T_stress`.
- **Check-window latency:** the throttled `s_live` vs `s_0` check can be up to `N_check` blocks old in `afterSwap`. Range-exit and frozen-band comparisons are not throttled.
- **Withdrawal runs:** Return Side exits are capped by `s_0`. After a loss epoch the Fixed Side can be redeemed pro rata, so the coupon is not a term guarantee of principal. Calm-vol `s_floor` can allow high leverage that is later cured.
- **Cash vs mark:** skipped liquidation can delay numeraire withdrawals without changing marked `Φ`. That is illiquidity, not insolvency.
- **Out-of-range periods:** the position earns no fees while out of range, so A turns sharply negative. Early settlement (cooldown bypass) addresses this.
- **Rule-based performance:** a fixed rule will not match a skilled manager's timing. This is accepted in exchange for transparency and no curator risk.
- **No pause key:** a bug cannot be halted. This calls for audits, conservative presets, and deposit caps at launch.
- **Immutable calibration:** parameters cannot be changed after deployment, so a miscalibrated vault is replaced, not patched.
- **Reference rate:** c\_min depends on an external rate unless it is set as a constant; failures fall back.
- **Price exposure:** this version passes hold delta through to both sides. A delta-neutral Fixed Side is a natural v2.
- **Vol pumping:** raw tick-change variance can be inflated by wash trades, widening ranges or forcing cures (griefing).
- **Smart contract risk:** the hook, vault, and PoolManager interactions all need audits.

## 12. Prior Art

Saffron (saffron.finance) offers fixed-yield vaults on Uniswap concentrated liquidity positions, matching LPs who want fixed yield with buyers of future fees. Public materials emphasize fee yield; whether the fixed side keeps IL is not restated here as a fact. LPTRX differs by (a) being native to a v4 hook, (b) swapping fees minus IL rather than fees alone, and (c) using pooled sides, live on-chain collateral, and a rule-based range and rebalance with no curator, owner, or admin key.
