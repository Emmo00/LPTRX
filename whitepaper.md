# LPTRX: An Autonomous Total Return Swap Vault for Uniswap v4

Draft v0.4

## 1. Introduction

Providing liquidity on Uniswap earns trading fees, but it also causes impermanent loss (IL): the value an LP loses compared with simply holding the same tokens. Fees and IL both move with the market, so an LP never knows what they will end up with.

LPTRX lets two kinds of depositors trade that uncertainty. One side gives up the unpredictable result of the LP position (fees minus IL) and receives a steady rate, say 8% a year. The other side takes the unpredictable result and pays the steady rate, betting that fees minus IL will beat it. The hook watches the LP position's fee counters and value, then settles the difference between the two sides. The first side gets predictability, and the second gets leveraged exposure to fee income.

In technical terms, LPTRX is an autonomous liquidity vault built on a Uniswap v4 hook, with no curator, owner, or admin key. It is a total return swap (TRS) on the vault's LP return, defined as fees minus IL. The Fixed Side pays away that variable return and receives a fixed rate. The Return Side receives the variable return, pays the fixed rate, and posts collateral that absorbs losses first. The hook itself picks the range, recenters it through permissionless keepers, enforces collateral ratios, accrues the fixed leg, and settles the two legs each epoch.

**How this paper is organized.** Sections 2 to 4 explain the idea and follow a worked example in plain terms. Sections 5 to 9 explain the financial mechanisms: the return model, collateral, range management, settlement, and fixed-rate pricing. Section 10 covers the Uniswap v4 implementation, Section 11 lists parameters and risks, and Section 12 compares LPTRX with prior work.

## 2. The Core Idea

### The problem

Some LPs want predictability. Others believe fee income will beat what the market expects and want leveraged exposure to it. Today there is no native v4 venue where the two can trade the LP return directly, and where transparent on-chain rules manage the position for both.

LPTRX lets conservative capital swap its uncertain fees-minus-IL result for a steady rate, while risk-seeking capital takes the other side with leverage.

### What a total return swap means here

A total return swap is an agreement in which two parties exchange cash flows without moving the underlying asset. One party pays whatever the asset returns, and the other pays a fixed rate. In LPTRX, the underlying is the vault's LP position, and its return is fees minus IL.

**Example.** In one epoch, a vault earns $10,000 in fees and suffers $4,000 of IL. Its net LP return is $6,000. That $6,000 is the variable return that changes hands between the two sides.

### Why each side takes part

- **Fixed Side:** wants the fees-minus-IL result swapped for a fixed rate. It is senior on residual vault NAV up to its hold share plus the accrued fixed leg, then residual. It is **not** delta-neutral: it still owns its deposit share of the hold portfolio.
- **Return Side:** wants leveraged exposure to the fees-minus-IL spread. With a 20% share that is 5x leverage on `A − K`, plus 1x on 20% of hold. It is first loss: it is wiped before the Fixed Side's residual claim is cut.
- **Where the profit comes from:** the swap fees the position earns, minus the IL it takes.
- **When the position loses money:** the Return Side's claim absorbs the loss first. After that claim hits zero, further loss and unpaid costs (tips, failed liquidation) hit the Fixed Side.
- **Why collateral is needed:** the Fixed Side's rate is only credible if live first-loss equity covers a stressed epoch. Section 6 defines that equity; it is not the epoch-start deposit ratio.

### Price exposure

**Design choice:** both sides share the position's price (delta) exposure pro rata to their deposits. Only the fees-minus-IL leg is swapped. A −50% move that halves the base token still cuts the Fixed Side's hold share. A delta-neutral Fixed Side is possible later but needs a hedging venue.

## 3. How LPTRX Works

### Actors

- **Fixed Side (return payer):** pays away the vault's variable return and receives a fixed rate.
- **Return Side (return receiver):** receives the variable return, pays the fixed rate, and provides first-loss collateral.
- **Keeper:** anyone. Calls settlement and recentering when due and earns a small tip. Holds no permissions.
- **Hook:** the only decision-maker. It picks the range, recenters it, records price observations, and computes settlement. It has no owner.

&#91;embedded content: protocol architecture and money flow · 2 sides, 1 vault, 1 hook\]

Both sides deposit into one vault that holds a single Uniswap v4 LP position. The hook sets the range, checks collateral, and settles; a keeper only triggers it.

### Epoch lifecycle

Queued deposits sit in **numeraire escrow**, not in the LP position, and are excluded from `W_T` until the next boundary. Queued redemptions keep their side's economic exposure until that boundary.

Every boundary, including early settlement, runs one ordered function (Section 8):

1. Remove the LP position; mark actual balances plus uncollected fees at the TWAP **unit of account**; split `Φ_F` and `Φ_R`.
2. Pay the keeper tip from vault NAV (fees first, then principal).
3. Process queued withdrawals, counting queued Return Side deposits toward collateral; force-redeem excess Fixed Side until `s_R ≥ s_0`.
4. Admit remaining deposits; set `c` and the range; rebalance if the book allows; mint the new position.

During the epoch the position earns fees, the fixed leg accrues by time, and `afterSwap` may **flag** early settlement. The flag does not settle. A later permissionless `settleAndRecenter()` call does, subject to cooldown.

### Autonomy

There is no curator, owner, or admin key. The range, the fixed rate, and the collateral requirement are all computed on-chain from the Return Side's collateral and TWAP-based volatility. Anyone can trigger settlement and recentering.

## 4. A Worked Economic Example

This example follows $1,000,000 through two epochs. In each epoch the same three things happen. The position earns fees and suffers IL, which gives the net LP return. The Fixed Side receives its fixed payment first. The Return Side keeps what is left, or absorbs the shortfall with its collateral. Symbols are defined in Section 5, and Sections 5 to 8 give the equations behind each step.

**Vault:** $1,000,000 total. Return Side $200,000 (20%), Fixed Side $800,000. The hook's range rule (Section 7) returns \[0.5·P\_0, 2·P\_0\] (b = ln 2), because 20% just covers the stress requirement of about 20% at that width. Fixed rate c = 5% is **taken as given** for this example (the Section 9 curve with the Table 11 defaults would print a different c at this utilization). Epoch = 30 days (Δt = 0.0822). Keeper tip = 1% of gross fees.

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

The Fixed Side's 5% is **on top of a declining hold share**. In the crash it receives $603,288, not $800,000 + K. That $603,288 is 80% of H plus K only because Return Side equity did not hit zero. If the next boundary still has Φ\_R = $2,245 and s\_0 ≈ 6.4%, Section 8's cap is D\_F\_max ≈ $33,000, so about 95% of remaining Fixed Side is force-redeemed. The rate is not a term guarantee.

The ±2x range matches the 20% stress at that width. With 10% collateral the same rule chooses roughly 0.15x to 7x. That wider LP range is **not** the stress band: a 0.5x move can exhaust first-loss capital while the position is still in range, which is why Section 8 triggers on the stress band and on live s\_min(b), not only on range exit.

## 5. The Return Model

Everything is valued in the quote token (the numeraire). The formulas below make "fees" and "IL" from Section 2 precise.

### Notation

Subscripts are written with an underscore throughout (s\_R, P\_T, x\_0). A bar over a symbol is written as a suffix (a\_bar).

- P: price of the base token in the quote token (the numeraire). P\_0 is the epoch-start price and P\_T the epoch-end price.
- (x\_0, y\_0): amounts of base and quote token in the position at epoch start.
- L, P\_a, P\_b: position liquidity and price range.
- D\_F, D\_R: Fixed Side and Return Side deposits. W\_0 = D\_F + D\_R, s\_R = D\_R / W\_0, and s\_F = D\_F / W\_0 = 1 − s\_R.
- c: annualized fixed rate. Δt: epoch length in years.

### Position value

For a position with liquidity L over \[P\_a, P\_b\], the **curve-implied** value in the quote token is:

```
In range (P_a ≤ P ≤ P_b):  V(P) = L · (2√P − P/√P_b − √P_a)
Below range (P < P_a):     V(P) = L · P · (1/√P_a − 1/√P_b)
Above range (P > P_b):     V(P) = L · (√P_b − √P_a)
```

`V(P)` is the value of the inventory the curve would hold **if last traded at P**. Uniswap inventory follows **spot**, not TWAP. Settlement never substitutes `V(P_TWAP)` for balances.

Let `P_mark` be the TWAP (the unit of account). Let `(x, y)` be the vault's actual token balances after removing the position, plus uncollected fees, **minus escrow**. Then:

```
W_T = x · P_mark + y
```

`V(P_mark)` is used only for stress `λ` and for intuition. If spot ≠ TWAP, `W_T` generally ≠ `V(P_mark) + fees`.

### Hold benchmark

The value of the epoch-start **principal** tokens left in a wallet, marked at the same unit of account:

```
H(P) = x_0 · P + y_0
```

`(x_0, y_0)` is the inventory assigned to the LP at epoch start (Section 8), not escrow and not fee tokens.

### IL, fees, and net LP return

```
IL_T = H(P_mark) − V_spot_marked
     = H(P_mark) − (x_prin · P_mark + y_prin)     (always ≥ 0 for in-range starts)
λ_T  = IL_T / H(P_mark)
F_g  = gross fees earned in the epoch, valued at P_mark
tip  = min( τ_max · W_gross,  max( g, τ_f · F_g ) )   capped at W_gross
F_T  = F_g − min(tip, F_g)     (fee remainder after tip; see Section 8 if tip > F_g)
A_T  = W_T − H(P_mark)         (net LP return, the swapped leg)
```

`A_T = F_T − IL_T` still holds when `W_T` is principal + net fees (and any idle non-escrow inventory) marked at `P_mark`. If `tip > F_g`, the excess is taken from principal and `A_T` falls by that excess.

The vault's total **marked** value at epoch end is `W_T = H(P_mark) + A_T`. That identity is in the unit of account. It is not a promise that quote tokens exist to pay `W_T` (Section 8 liquidation).

For a full-range position starting with equal value in each token, V/H = 2√r / (1 + r) where r = P\_T / P\_0, so:

```
λ(r) = 1 − 2√r / (1 + r)       e.g. r = 2 or 0.5  →  λ ≈ 5.7%
                                    r = 4 or 0.25 →  λ = 20%
```

### Settlement waterfall

```
K   = c · D_F · Δt                          (fixed leg owed to Fixed Side)
Φ_R = max(0, s_R · H(P_T) + A_T − K)        (Return Side payout)
Φ_F = W_T − Φ_R                             (Fixed Side payout)
```

While `Φ_R > 0`, the Fixed Side receives its share of H plus exactly K, and the Return Side receives its share of H plus everything above K. If `A_T` is so negative that `Φ_R` would drop below zero, the Return Side is wiped out and the Fixed Side takes the remainder, which may be less than `s_F · H + K`.

`Φ_F` and `Φ_R` are claims on marked NAV. Paying them in the numeraire may require selling base (Section 8). If liquidation falls short, both claims are scaled by `ρ = W_liquidated / W_T` (keeper tip still senior up to `τ_max`).

### Live Return Side share

Epoch-start `s_R = D_R / W_0` is a deposit split. Live first-loss equity is:

```
K_t      = D_F · (I_t − I_start)
W_live   = value(position inventory at spot + uncollected fees + idle − escrow) at P_mark
Φ_R,live = max(0, W_live − s_F · H(P_mark) − K_t)
s_live   = Φ_R,live / H(P_mark)
```

At a clean epoch start, `s_live = s_R`. `s_live` falls as IL accrues. Collateral checks use `s_live`, never stale `s_R`.

### Return Side leverage

In annualized terms, with a = A\_T / (W\_0 · Δt):

```
r_R = [ a − c · (1 − s_R) ] / s_R
```

With s\_R = 20%, this is 5x leverage on the fees-minus-IL spread over the fixed rate. It is not `Φ_R / D_R`, which also includes the delta on `s_R · H`.

## 6. Collateral and Leverage

### Why collateral exists

The Fixed Side is promised a fixed rate on capital that is exposed to IL. That promise is only credible if something absorbs losses ahead of it. The Return Side's capital does that job, so it works as collateral. It must be large enough that a stressed epoch consumes the Return Side's capital before it reaches the Fixed Side's payment.

### Solvency condition

The Return Side is solvent at settlement when `s_R · H + A − K ≥ 0`. Dividing by H and substituting `A = F − IL` gives:

```
s_R ≥ λ − f + k
k = K / H = c · s_F · (W_0 / H) · Δt_elapsed
f = F_T / H
```

Do not replace `k` with `c · Δt`. That drops `s_F` and `W_0 / H`. At the Section 4 crash, `k = 3,288 / 750,000 = 0.438%` while `c · Δt = 0.411%`.

### Stress test

The hook sets the minimum Return Side share from a stress test that ignores fees (worst case on `f`) and uses the **rate ceiling** so the range does not depend on the realized `c`:

```
s_min(b) = max( s_floor,  λ_b(P_stress) + c_max · Δt )
P_stress = P_m · exp( ± z · σ · √T_stress )     (take the worse side)
```

- σ: annualized volatility from the hook's TWAP observations.
- z: confidence multiplier, 3 by default.
- T\_stress: **remaining** epoch time, plus the TWAP window, plus the recenter cooldown, plus one `N_check` window. At epoch start, remaining time is the max epoch length.
- λ\_b(P\_stress): computed exactly from V and H on the candidate range's ticks. It is not approximated by `κ`.
- Early-settlement checks recompute `s_min` on the **current** range `b` with **current** `σ` and remaining `T_stress`.

**Example.** σ = 80%, remaining T\_stress ≈ 30 days, z = 3. Then σ · √T ≈ 0.23 and the stress move is ±0.69 in log terms, so P\_stress ≈ 0.50·P\_0 or 2.0·P\_0. A full-range vault needs s\_0 ≈ λ\_full + c\_max · Δt ≈ 6.1% at c\_max = 5% (about 6–7% at the Table 11 ceiling). A vault concentrated in \[0.5·P\_0, 2·P\_0\] has λ ≈ 19.5% at the edges, so s\_min ≈ 20%. This is why 20% is a sensible default for concentrated vaults.

`s_0` is `s_min` under the full usable tick range. It is the **capacity and cure floor**, not the live trigger for a concentrated vault. The live trigger is `s_live < s_min(b)` or a stress-band breach (Section 8).

### Concentration raises collateral needs

Near the range center, concentration multiplies both fees and IL by roughly κ = 1 / (1 − (P\_a/P\_b)^(1/4)). A range with P\_b/P\_a = 4 gives κ ≈ 3.4. Tighter ranges therefore require a higher s\_min. Section 7 turns this around: the hook takes the collateral as given and solves for the tightest range that passes.

### Capacity

The Fixed Side cap follows from s\_0, the requirement under full range (Section 7 tightens the range when collateral exceeds it):

```
s_0     = max( s_floor,  λ_full(P_stress) + c_max · Δt )
D_F_max = D_R · (1 − s_0) / s_0
u = D_F / D_F_max            (utilization, 0 to 1)
```

## 7. Autonomous Range Management

No curator, owner, or admin key exists. Every decision a manager would make is a rule the hook computes from on-chain state.

### Range selection

At each epoch start, the hook finds the tightest range, symmetric in log price around the TWAP price P\_m, that the Return Side's collateral can cover:

```
range(b) = [ P_m · e^(−b),  P_m · e^(+b) ]
choose the smallest b ≥ b_min such that  s_R ≥ s_min(b) = max(s_floor, λ_b(P_stress) + c_max · Δt)
```

The test uses c\_max, the highest rate the curve can set, so the range does not depend on the rate and the rate does not depend on the range. λ\_b is non-increasing in b, because a wider range means less concentration and less IL. The hook therefore finds b by binary search over tick-spacing steps (about a dozen evaluations). If even full range fails the test (s\_R < s\_0), the vault is undercollateralized and the cure in Section 8 applies.

### Collateral sets concentration

More Return Side capital buys a tighter range and more fees. Less capital forces a wider range. With the Section 6 inputs:

| Return Side share (s\_R) | Range the rule picks |
| --- | --- |
| 20% | about ±2x, or \[0.5·P\_m, 2·P\_m\] |
| 10% | roughly 0.15x to 7x |
| about 6 to 7% (s\_0) | full range |

### What is removed

There is no performance fee, no curator stake, no rebalance permission, and no pause or guardian key. The trade-off is that a fixed rule will not match a skilled manager's timing. The gain is a transparent, reproducible reference return for the swap and no discretionary actor to trust.

## 8. Epoch Settlement and Rebalancing

### When settlement happens

`settleAndRecenter()` is permissionless, subject to a cooldown, and is the **only** settlement path. `afterSwap` may set a flag; it never settles (the PoolManager is already unlocked).

Callable when any of:

1. Max epoch length has elapsed.
2. TWAP has left the **LP range** `[P_a, P_b]` (unthrottled).
3. TWAP has left the **stress band** `[P_m e^{-z σ √T_rem}, P_m e^{+z σ √T_rem}]` (unthrottled). The LP range can be wider than this band.
4. `s_live < s_min(b)` with current `σ` and remaining `T_stress` (throttled to once per `N_check` blocks in `afterSwap`; always fresh inside `settleAndRecenter()`).

These four are not the same. Range exit stops fees. Stress-band breach is the GBM move collateral was sized for. `s_live < s_min(b)` is live first-loss too small for the **current** range. Insolvency is `Φ_R = 0` and `Φ_F < s_F H + K`, or a liquidation haircut.

The hook settles using `P_mark = TWAP` as the unit of account, prorates K via the index, and starts a new epoch. Called too early (no flag, epoch not elapsed): revert.

### Boundary order

One transaction, in this order:

1. Remove 100% of the vault LP (fees realize into balances).
2. Mark `W_gross` from actual balances minus escrow at `P_mark`. `H` from `(x_0, y_0)` at `P_mark`. `K` from the index. `tip` from the Section 8 formula. `W_T = W_gross − tip`. Split `Φ_F`, `Φ_R` on `W_T`. Update side NAVs.
3. Size queued redemptions and the cure from those NAVs (steps 5–6 below, as a plan).
4. **Liquidation:** if numeraire on hand (plus incoming deposits) is short of tip + planned redemptions + cure, sell base through the bounded swap. If still short, scale redemption, cure, and remaining NAV by `ρ`. That is **economic insolvency** relative to the mark. Pay the keeper in numeraire; a failed transfer reverts the whole settlement.
5. Fill queued **Fixed** withdrawals in full (they raise `s_R`). Fill queued **Return** withdrawals only so post-flow `s_R ≥ s_0` (partial fill). Unfilled redeem shares remain on that side.
6. Count queued Return Side deposits toward `s_R`. If still `s_R < s_0`, force-redeem excess Fixed pro rata at the (possibly haircut) NAV, no extra penalty, until `D_F ≤ D_F_max`. New Fixed deposits stay blocked until `s_R ≥ s_0`.
7. Admit remaining deposits from escrow at that NAV (Return always; Fixed only if not blocked).
8. Read `σ`, `c_min`, `c_max = max(c_min, a_bar − π)`, `s_0`, utilization, `c(u)`, then `b` from the range rule.
9. Rebalance if allowed (below); mint. Set new `(x_0, y_0)` to the inventory **actually** deposited into the LP, even if single-sided. Seed the index; start cooldown.

Queued redeem shares **keep** that side's P&L until this boundary. Pending deposit assets **do not**.

### Recentering and the rebalancing swap

The pool is **open** to other LPs. The vault's position is protected by Uniswap ownership `(owner = hook, ticks, salt)`, not by blocking all `modifyLiquidity`.

After the burn, a same-pool swap has a counterparty only if **other** liquidity remains. Policy:

- If spot is within `ε` of TWAP, swap through this pool with a price limit at `ε + slippage`. A thin book **partial-fills**; it never takes a worse price.
- If spot is outside `ε`, or the pool cannot move inventory to the target split, **skip** the swap.
- Do not assume a 50/50 refill. Mint whatever the remaining balances support. The next epoch's `λ` and `s_min` use that actual `(x_0, y_0)`.
- Rebalance slippage is borne by the **new** epoch's starting `W_0` (both sides, pro rata to post-boundary NAV), not by the epoch that just settled. If the skip leaves a one-sided book, `λ` at `P_stress` is computed on that book, which usually forces a wider `b` or a cure.

A dedicated external pool for the rebalance is a deployment option; this version does not require one.

### Undercollateralization cure

Widening the range lowers risk per price move, but it cannot lower leverage, and it stops at full range. Two cases follow at each epoch boundary:

- **s\_R ≥ s\_0:** no breach. The range rule widens b until s\_min(b) ≤ s\_R. Fees and expected return fall, but nobody is forced out.
- **s\_R < s\_0:** no range can cover the requirement, so the hook must cut leverage. After a loss epoch this is the common case, because the Return Side absorbed the loss and its share shrank even if volatility did not change.

When s\_R < s\_0 after withdrawals and queued Return deposits, the hook still mints at full range if needed (the range rule returns infeasible / full range) and force-redeems excess Fixed as in boundary step 6. Widening cannot cut leverage by itself; redemption can.

New Fixed Side deposits stay blocked until s\_R ≥ s\_0 again, and the rate curve pushes c toward c\_min to attract Return Side capital. Those steps help later epochs, not the current boundary.

**Example.** Return Side $50,000 and Fixed Side $950,000 gives s\_R = 5%. With s\_0 = 6.4%, the cap is D\_F\_max = 50,000 × 0.936 / 0.064 ≈ $731,000. The excess is about $219,000, so each Fixed Side holder is redeemed about 23%.

**Why redemption, not a smaller K.** Scaling the fixed payment down would leave the Fixed Side's tail exposure in place. Redeeming cuts leverage itself.

### Keeper tip

The keeper who calls settlement receives a tip, taken from vault NAV **before** the `Φ` split, computed on **gross** fees `F_g` and pre-tip marked value `W_gross`:

```
tip = min( τ_max · W_gross,  max( g, τ_f · F_g ), W_gross )
```

`g` is a flat gas rebate, so a keeper has a reason to act when fees are zero. If `tip > F_g`, the excess comes from principal and therefore from both sides' NAV; if `Φ_R` is already 0, the Fixed Side pays it. `τ_max` caps the cost. The tip is paid in the numeraire in boundary step 4.

## 9. Fixed Rate Pricing

The fixed rate must sit between what the Fixed Side could earn elsewhere and what the Return Side can expect to earn.

### Bounds

```
c_min = r_f                       (a risk-free reference, e.g. a lending rate)
c_max = max( c_min,  a_bar − π )  (trailing annualized net LP return, minus a risk premium)
```

- `a_n = A_T / (W_0 · Δt_elapsed)` is the **annualized** net LP return of the epoch that just closed (Section 5).
- `a_bar_n = (1 − w) · a_bar_{n-1} + w · a_n`.
- `d_n = a_n − a_bar_n`, `v_n = (1 − w) · v_{n-1} + w · d_n²`, `σ_a = √v_n`.
- `π = γ · σ_a`. If `a_bar − π < c_min`, the ceiling sits on the floor and `c(u) = c_min`.
- Below `c_min`, the Fixed Side would simply lend elsewhere. At the floor, the Return Side is not offered a rate above the trailing estimate.

### Utilization curve

The rate falls as Fixed Side demand fills capacity. That attracts Return Side capital and discourages more Fixed Side deposits:

```
c(u) = c_max − (c_max − c_min) · u^β        β > 1
```

With β around 3, the rate stays near c\_max at low utilization and drops steeply as u approaches 1.

### Off-chain guidance

A depositor can estimate expected net return before depositing. For a full-range position, expected IL under GBM is about σ^2/8 per year, so a\_bar ≈ κ · (fee APR − σ^2/8) while the price stays in range. The hook only uses realized history, so this model helps depositors judge a vault but never feeds the on-chain rate.

The rate is fixed at epoch start and applies for the whole epoch. Until the vault has realized history, a\_bar starts at an immutable seed value a\_bar\_0.

## 10. Uniswap v4 Implementation

### Hook permissions

The hook address is mined so its permission bits match `getHookPermissions`. This version enables:

- `afterInitialize`: bind the single `PoolId`, seed the observation buffer. Revert if a different pool tries to initialize with this hook.
- `afterSwap`: record tick/timestamp; compare TWAP to the LP range and to the stress band (unthrottled); maybe run the throttled `s_live` vs `s_min(b)` check; set the early-settlement **flag**. Return the selector; take no delta.
- `beforeDonate`: revert. Donations would otherwise inflate `A` for the Return Side.

`beforeAddLiquidity` / `beforeRemoveLiquidity` are **off**. The vault position is keyed to `(owner = hook, tickLower, tickUpper, salt)`. Only the hook can `modifyLiquidity` on that key. Turning those flags on and reverting third parties would also block **other LPs**, which this design needs as rebalance counterparties. Permissionless **swaps** are unrestricted.

The hook's own `modifyLiquidity` / `swap` during settlement do not re-enter its callbacks (`noSelfCall` / `msg.sender == hook` in v4 `Hooks.sol`). Settlement must record an observation manually after a self-swap. `settleAndRecenter` is `nonReentrant` against share requests.

### Collateral check throttle

The `s_live < s_min(b)` check is the most expensive step in `afterSwap`, so it is throttled. The hook stores the block number of the last check and runs a new one only when at least `N_check` blocks have passed. A typical `N_check` is 50 blocks, about 10 minutes at 12-second blocks. TWAP vs LP range and TWAP vs stress band are not throttled. `settleAndRecenter()` always runs a fresh `s_live` check. `T_stress` includes one `N_check` window (Section 6).

### Fee accounting

Uniswap v4 already tracks per-position fee growth. At settlement, the hook reads the position's fee growth inside its tick range and computes gross `F_g` (both tokens marked at `P_mark`) from the difference. There are no per-swap fee loops. Same-block observation overwrites: a second swap in the same timestamp replaces the tick rather than adding a fake interval.

### Fixed leg accrual

Use an index in WAD: `I_t = I_{t-1} + c · (t − t_last) / YEAR` with `YEAR = 365 days`. Then `K = D_F · (I_T − I_start)`. Force-redemptions at a boundary mint no further index on redeemed capital. No per-block updates.

### Valuation price

`P_mark` is a TWAP over a window (for example 30 minutes), not spot, so that a single-block swap cannot rewrite NAV. Inventory is still whatever spot last printed. A Chainlink-style feed is an optional cross-check for liquid pairs; it is not in the immutable core.

### Recenter execution

`settleAndRecenter()` is permissionless when due. In one `unlock` it follows the Section 8 boundary order. It is **not** callable from `afterSwap` (nested `unlock` reverts `AlreadyUnlocked`). The flag window between `afterSwap` and the keeper tx is real; `T_stress` and the cooldown are sized for it. Called when not due: revert.

### Vault shares and escrow

Each side issues its own share token, numeraire-denominated. This is **not** ERC-7540 (one vault, one `asset`) and **not** synchronous ERC-4626. It is an async, two-share, single-numeraire design:

- Users deposit the **numeraire** (quote token) only. Fee-on-transfer and rebasing tokens are forbidden. Base is acquired only by the vault's LP and bounded swaps.
- `requestDeposit` pulls numeraire into **escrow** (`pendingDeposit[side][user]`). Escrow is subtracted from holdings used for `W_T`, `H`, and `s_live`.
- At the next successful boundary, pending deposits become claimable shares at that side's NAV. Users **pull** `deposit`/`mint` to receive shares. `previewDeposit` / `previewMint` revert.
- `requestRedeem` locks shares in the queue. Those shares still ride that side's `Φ` until the boundary. After the boundary, assets (numeraire) are claimable; users **pull** `redeem`. Unfilled Return Side shares are released back to the user (partial fill vs `s_0` only).
- Bootstrap: the first epoch does not start until `D_R > 0` after a boundary and `s_R ≥ s_0` would hold with the queued Fixed amount (otherwise Fixed stays in escrow / blocked). If `W_0 = 0` or `D_R = 0` after flows, no LP is minted.

Decimals: all formulas are in human units. Implementation uses `sqrtPriceX96` and token decimals; `P` in this paper is quote per base in those human units. Year length is 365 days. Rounding: value and shares round **down** against the claimant; `λ` and `s_min` round **up**.

### Numeraire

All values are expressed in the quote token. For volatile-volatile pairs the numeraire is fixed at deployment.

### Immutability

The pool, numeraire, Δt, z, b\_min, β, the tip constants, N\_check, TWAP window, cooldown, ε, slippage cap, s\_floor, and the reference-rate source are fixed at deployment. Different risk profiles ship as separate deployments from a few audited presets (conservative, standard, aggressive, differing mainly in z and b\_min), so liquidity does not fragment across arbitrary parameters. A wrong calibration cannot be patched: depositors withdraw and a new vault is deployed.

## 11. Parameters and Risk

### Parameter reference

| Parameter | Symbol | How it is decided | Typical value |
| --- | --- | --- | --- |
| Max epoch length | Δt | Constant set at deployment. Longer epochs raise s\_min (stress grows with √Δt) but cost less gas. | 7 to 30 days |
| Stress multiplier | z | Constant from the deployment preset. Higher is safer and gives wider ranges. | 2.5 to 3.5 |
| Collateral requirement | s\_min(b) | Computed by the hook for each candidate range: λ\_b(P\_stress) + c\_max · Δt, with a floor. | 6 to 25% |
| Hard limit | s\_0 | Computed by the hook: the requirement under full range. Sets the Fixed Side cap. | about 6 to 7% |
| Share floor | s\_floor | Constant. | 5% |
| Range half-width | b | Output of the range rule: the smallest b ≥ b\_min that the Return Side's collateral can cover. | ln 2 at s\_R = 20% |
| Minimum half-width | b\_min | Constant. Prevents over-concentration. | 0.10 |
| Fixed rate | c | Utilization curve, bounded by c\_min and c\_max. | 3 to 8% |
| Rate floor | c\_min | A reference risk-free rate read on-chain at epoch start, or an immutable constant. | 3 to 5% |
| Rate ceiling | c\_max | max(c\_min, a\_bar − γ σ\_a) with σ\_a from the EWMA variance in Section 9. | 6 to 12% |
| Seed return | a\_bar\_0 | Constant that stands in for realized history in the first epochs. | about c\_min + 2% |
| Risk aversion | γ | Constant. | 1 |
| Curve steepness | β | Constant. | 3 |
| EWMA weight | w | Constant. | 0.2 |
| Keeper tip | τ\_f, τ\_max, g | Constants: share of fees, cap as a share of vault value, flat gas rebate. | 1%, 0.05%, about gas cost |
| TWAP window |  | Constant. | 30 minutes |
| Collateral check window | N\_check | Constant. The collateral check runs at most once per N\_check blocks. | 50 blocks (about 10 minutes) |
| Swap deviation bound | ε | Constant. Recentering swaps run only when spot is within ε of the TWAP. | 0.5% |
| Recenter cooldown |  | Constant. | 1 to 6 hours |

**Governance split:** none. Every parameter is either a constant fixed in the constructor, usually one of a few audited presets, or computed on-chain from market state (s\_min, b, c, σ). There is no owner, upgrade proxy, or pause function.

### Risks and open questions

- **Collateral shortfall:** a jump beyond the stress band, or a path that eats `s_live` inside a wide range between throttled checks, can wipe the Return Side and haircut the Fixed Side. Mitigated by z, unthrottled stress-band flags, `s_live < s_min(b)`, and `s_floor`. Not eliminated for gaps.
- **Oracle manipulation:** the TWAP resists single-block attacks but is weaker on thin pools. A secondary oracle is optional, not consensus.
- **Recentering swap:** the vault does not assume it is the only LP. A thin leftover book partial-fills or skips; `(x_0, y_0)` may be one-sided; `λ` is recomputed. Slippage hits the **next** epoch's `W_0`.
- **Keeper liveness:** if no one calls during a fast move, the vault stays out of range longer. The gas rebate keeps a call profitable only if numeraire can be paid. Expected delay is part of `T_stress`.
- **Check-window latency:** the throttled `s_live` check can be up to `N_check` blocks old. Range-exit and stress-band comparisons are not throttled.
- **Withdrawal runs:** Return Side exits are capped by `s_0`, not by `s_min(b)`. After a loss epoch the Fixed Side can be redeemed pro rata, so the fixed rate is not a term guarantee. Calm-vol `s_floor` can allow high leverage that is later cured.
- **Out-of-range periods:** the position earns no fees while out of range, so A turns sharply negative. Early settlement and recentering address this.
- **Rule-based performance:** a fixed rule will not match a skilled manager's timing. This is accepted in exchange for transparency and no curator risk.
- **No pause key:** a bug cannot be halted. This calls for audits, conservative presets, and deposit caps at launch.
- **Immutable calibration:** parameters cannot be changed after deployment, so a miscalibrated vault is replaced, not patched.
- **Reference rate:** c\_min depends on an external rate unless it is set as a constant.
- **Price exposure:** this version passes delta through to both sides. A delta-neutral Fixed Side is a natural v2.
- **Smart contract risk:** the hook, vault, and position manager interactions all need audits.

## 12. Prior Art

Saffron (saffron.finance) offers fixed-yield vaults on Uniswap concentrated liquidity positions, matching LPs who want fixed yield with buyers of future fees. Public materials emphasize fee yield; whether the fixed side keeps IL is not restated here as a fact. LPTRX differs by (a) being native to a v4 hook, (b) swapping fees minus IL rather than fees alone, and (c) using pooled sides, live on-chain collateral, and a rule-based range and rebalance with no curator, owner, or admin key.
