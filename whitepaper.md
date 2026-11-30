# LPTRX: An Autonomous Total Return Swap Vault for Uniswap v4

Draft v0.3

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

- **Fixed Side:** wants predictability. It pays away the variable return and receives a fixed rate, paid first.
- **Return Side:** wants leveraged exposure to fee income. It keeps whatever net LP return exceeds the fixed payment, and with a 20% share of the vault that is 5x leverage on the spread. It loses when the net return falls below the fixed payment.
- **Where the profit comes from:** the swap fees the position earns, minus the IL it takes.
- **When the position loses money:** the Return Side's capital absorbs the loss first.
- **Why collateral is needed:** the Fixed Side's rate is only credible if something absorbs losses ahead of it. The Return Side's capital does that job, and Section 6 explains how much is required.

### Price exposure

**Design choice:** both sides share the position's price (delta) exposure pro rata to their deposits. Only the fees-minus-IL leg is swapped. A delta-neutral Fixed Side is possible later but needs a hedging venue.

## 3. How LPTRX Works

### Actors

- **Fixed Side (return payer):** pays away the vault's variable return and receives a fixed rate.
- **Return Side (return receiver):** receives the variable return, pays the fixed rate, and provides first-loss collateral.
- **Keeper:** anyone. Calls settlement and recentering when due and earns a small tip. Holds no permissions.
- **Hook:** the only decision-maker. It picks the range, recenters it, records price observations, and computes settlement. It has no owner.

&#91;embedded content: protocol architecture and money flow · 2 sides, 1 vault, 1 hook\]

Both sides deposit into one vault that holds a single Uniswap v4 LP position. The hook sets the range, checks collateral, and settles; a keeper only triggers it.

### Epoch lifecycle

1. Deposits and withdrawal requests queue during the epoch.
2. At epoch start, the hook sets the fixed rate, solves for the tightest range the Return Side's collateral can cover, and checks the collateral ratio.
3. During the epoch, the position earns fees and the fixed leg accrues by time.
4. At epoch end, or earlier if the TWAP leaves the range, any keeper calls `settleAndRecenter()`. The hook values the position at a TWAP price, nets the two legs, pays out, and starts the next epoch.

&#91;embedded content: epoch lifecycle · 4 steps, 1 trigger check\]

Settlement runs the same function whether the epoch ended on time or a trigger fired early.

### Autonomy

There is no curator, owner, or admin key. The range, the fixed rate, and the collateral requirement are all computed on-chain from the Return Side's collateral and TWAP-based volatility. Anyone can trigger settlement and recentering.

## 4. A Worked Economic Example

This example follows $1,000,000 through two epochs. In each epoch the same three things happen. The position earns fees and suffers IL, which gives the net LP return. The Fixed Side receives its fixed payment first. The Return Side keeps what is left, or absorbs the shortfall with its collateral. Symbols are defined in Section 5, and Sections 5 to 8 give the equations behind each step.

**Vault:** $1,000,000 total. Return Side $200,000 (20%), Fixed Side $800,000. The hook's range rule (Section 7) returns \[0.5·P\_0, 2·P\_0\] (b = ln 2), because 20% just covers the stress requirement of about 20% at that width. Fixed rate c = 5% (taken as given from the rate curve). Epoch = 30 days (Δt = 0.0822). Keeper tip = 1% of fees.

Fixed leg owed: K = 0.05 × 800,000 × 0.0822 = **$3,288**.

|  | Busy month | Crash month |
| --- | --- | --- |
| Price move | +10% | −50% |
| Fees earned | $12,000 | $2,000 |
| Keeper tip (1%) | $120 | $20 |
| IL | $4,060 | $146,450 |
| Net LP return (A = fees − tip − IL) | $7,820 | −$144,470 |
| A − K | $4,532 | −$147,758 |
| Return Side net (alpha leg) | +$4,532 (≈ 27.6% annualized) | Near wipeout: payout $2,242 |
| Fixed Side | Receives K = $3,288 (5% annualized) | Receives K = $3,288, principal share intact |

In the busy month, the Return Side earns $4,532 on $200,000 of capital while the Fixed Side receives exactly its 5%.

In the crash month, the Return Side's payout is s\_R · H + A − K = 0.2 × 750,000 − 144,470 − 3,288 = **$2,242**. The Fixed Side receives W\_T − 2,242 = 603,288, which is its 80% share of H (600,000) plus K. The hook chose the ±2x range because the 20% collateral covers the stress at that width, so the Fixed Side is protected right up to the edge of the stress band. With only 10% collateral, the same rule would choose a range of roughly 0.15x to 7x and earn fewer fees.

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

For a position with liquidity L over \[P\_a, P\_b\], value in the quote token is:

```
In range (P_a ≤ P ≤ P_b):  V(P) = L · (2√P − P/√P_b − √P_a)
Below range (P < P_a):     V(P) = L · P · (1/√P_a − 1/√P_b)
Above range (P > P_b):     V(P) = L · (√P_b − √P_a)
```

### Hold benchmark

The value of the epoch-start tokens left in a wallet:

```
H(P) = x_0 · P + y_0
```

### IL, fees, and net LP return

```
IL_T = H(P_T) − V(P_T)        (always ≥ 0)
λ_T  = IL_T / H(P_T)          (IL as a fraction of hold value)
F_T  = fees earned in the epoch, net of the keeper tip (valued at P_T)
A_T  = F_T − IL_T             (net LP return, the swapped leg)
```

The vault's total value at epoch end is W\_T = V(P\_T) + F\_T = H(P\_T) + A\_T.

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

In a normal epoch, the Fixed Side receives its share of H plus exactly K, and the Return Side receives its share of H plus everything above K. If A\_T is so negative that Φ\_R would drop below zero, the Return Side is wiped out and the Fixed Side takes the remainder.

### Return Side leverage

In annualized terms, with a = A\_T / (W\_0 · Δt):

```
r_R = [ a − c · (1 − s_R) ] / s_R
```

With s\_R = 20%, this is 5x leverage on the fees-minus-IL spread over the fixed rate.

## 6. Collateral and Leverage

### Why collateral exists

The Fixed Side is promised a fixed rate on capital that is exposed to IL. That promise is only credible if something absorbs losses ahead of it. The Return Side's capital does that job, so it works as collateral. It must be large enough that a stressed epoch consumes the Return Side's capital before it reaches the Fixed Side's payment.

### Solvency condition

The Return Side is solvent at settlement when s\_R · H + A − K ≥ 0. Dividing by H and substituting A = F − IL gives the condition:

```
s_R ≥ λ − f + k       where f = F/H, k = K/H ≈ c · Δt
```

### Stress test

The hook sets the minimum Return Side share from a stress test that ignores fees, which is the worst case:

```
s_min = max( s_floor,  λ(P_stress) + c · Δt )
P_stress = P_0 · exp( ± z · σ · √T_stress )     (take the worse side)
```

- σ: annualized volatility from the hook's TWAP observations.
- z: confidence multiplier, 3 by default.
- T\_stress: epoch length plus the longest expected keeper delay and one collateral-check window (N\_check blocks, Section 10).
- λ(P\_stress): computed exactly from the V and H formulas above, using the candidate range's ticks. It is not approximated.

**Example.** σ = 80%, epoch = 30 days, z = 3. Then σ · √T ≈ 0.23 and the stress move is ±0.69 in log terms, so P\_stress ≈ 0.50·P\_0 or 2.0·P\_0. A full-range vault needs s\_min ≈ 6%. A vault concentrated in \[0.5·P\_0, 2·P\_0\] has λ ≈ 19.5% at the edges, so s\_min ≈ 20%. This is why 20% is a sensible default for concentrated vaults.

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
choose the smallest b ≥ b_min such that  s_R ≥ λ_b(P_stress) + c_max · Δt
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

The range resets in two ways:

- At the end of the epoch.
- Early, when the TWAP leaves the range or when s\_0, recomputed with the current volatility estimate, exceeds s\_R. Anyone can call `settleAndRecenter()`, subject to a cooldown. The hook settles at the TWAP, prorates the fixed leg by elapsed time, and starts a new epoch.

**Early settlement.** If the TWAP price leaves the vault's range or the stress band mid-epoch, or when s\_0 recomputed with the current volatility estimate exceeds s\_R, anyone can call `settleAndRecenter()`. Return Side withdrawals stay locked until the next boundary, and no address can touch the position except through the hook's own rule. This limits the damage from a fast crash. The collateral check behind the second trigger is throttled to once per N\_check blocks (Section 10).

### Recentering and the rebalancing swap

Recentering realizes IL and pays out the swap. The new hold baseline (x\_0, y\_0) is the vault's holdings at the TWAP. After a large move the holdings are skewed, so the new range needs a rebalancing swap. It runs through the same pool, only when spot is within ε of the TWAP, with a slippage cap, and its cost reduces A for that epoch.

### Undercollateralization cure

Widening the range lowers risk per price move, but it cannot lower leverage, and it stops at full range. Two cases follow at each epoch boundary:

- **s\_R ≥ s\_0:** no breach. The range rule widens b until s\_min(b) ≤ s\_R. Fees and expected return fall, but nobody is forced out.
- **s\_R < s\_0:** no range can cover the requirement, so the hook must cut leverage. After a loss epoch this is the common case, because the Return Side absorbed the loss and its share shrank even if volatility did not change.

When s\_R < s\_0, the hook runs this ladder in order:

1. Count queued Return Side deposits toward s\_R.
2. Widen the range to full range.
3. If s\_R is still below s\_0, redeem the excess Fixed Side pro rata at the TWAP-settled value, with no penalty, until D\_F ≤ D\_F\_max.

New Fixed Side deposits stay blocked until s\_R ≥ s\_0 again, and the rate curve pushes c toward c\_min to attract Return Side capital. Those steps help later epochs, not the current boundary.

**Example.** Return Side $50,000 and Fixed Side $950,000 gives s\_R = 5%. With s\_0 = 6.4%, the cap is D\_F\_max = 50,000 × 0.936 / 0.064 ≈ $731,000. The excess is about $219,000, so each Fixed Side holder is redeemed about 23%.

**Why redemption, not a smaller K.** Scaling the fixed payment down would leave the Fixed Side's tail exposure in place. Redeeming cuts leverage itself.

### Keeper tip

The keeper who calls settlement receives a tip, deducted from fees before the waterfall:

```
tip = min( τ_max · W,  max( g, τ_f · F ) )
```

g is a flat gas rebate, so a keeper has a reason to act when fees are zero. τ\_f is a share of fees (1% typical), and τ\_max caps the cost to depositors.

## 9. Fixed Rate Pricing

The fixed rate must sit between what the Fixed Side could earn elsewhere and what the Return Side can expect to earn.

### Bounds

```
c_min = r_f                       (a risk-free reference, e.g. a lending rate)
c_max = a_bar − π                 (expected net LP return, minus a risk premium)
```

- a\_bar is an EWMA of realized net LP return per epoch: a\_bar\_n = (1 − w) · a\_bar\_(n-1) + w · a\_n.
- π = γ · σ\_a, where σ\_a is the EWMA standard deviation of epoch returns and γ is a risk-aversion parameter.
- Below c\_min, the Fixed Side would simply lend elsewhere. Above c\_max, the Return Side expects to lose money.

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

- `beforeAddLiquidity` / `beforeRemoveLiquidity`: only the vault's own settle-and-recenter logic may change the vault's position. No address has any other path to it.
- `afterSwap`: writes a price observation (tick and timestamp) to a ring buffer for the TWAP and volatility estimate. It sets an early-settlement flag when the TWAP leaves the range, or when the throttled collateral check fails, which makes `settleAndRecenter()` callable early.

### Collateral check throttle

The collateral check (recomputing σ and s\_0 against s\_R) is the most expensive step in `afterSwap`, so it is throttled. The hook stores the block number of the last check and runs a new one only when at least N\_check blocks have passed, so most swaps skip it. A typical N\_check is 50 blocks, about 10 minutes at 12-second blocks. The cheaper TWAP range-exit comparison is not throttled. `settleAndRecenter()` always runs a fresh check regardless of the throttle. Because a check can be up to N\_check blocks old, that delay is included in T\_stress (Section 6).

### Fee accounting

Uniswap v4 already tracks per-position fee growth. At settlement, the hook reads the position's fee growth inside its tick range and computes F from the difference. There are no per-swap fee loops.

### Fixed leg accrual

Use an index: I\_t = I\_(t-1) + c · (t − t\_last) / year. Fixed Side claims are computed from the index, so no per-block updates are needed.

### Valuation price

Settlement and stress checks use a TWAP over a window (for example 30 minutes), not the spot price, to resist single-block manipulation. A Chainlink-style feed can cross-check the TWAP for liquid pairs.

### Recenter execution

`settleAndRecenter()` is permissionless. In one transaction it reads the TWAP, settles the epoch, removes the position, solves for the new range with the binary search, executes any rebalancing swap within the ε and slippage bounds, mints the new position, and pays the keeper tip. Doing it all at once leaves no intermediate state to exploit.

### Vault shares

Each side issues its own share token (ERC-4626 style). Deposits join at the next epoch start. Withdrawals go through a queue and are processed at epoch end, and any Return Side withdrawal that would push s\_R below s\_min is partially filled.

### Numeraire

All values are expressed in the quote token. For volatile-volatile pairs the numeraire is fixed at deployment.

### Immutability

The pool, numeraire, Δt, z, b\_min, β, the tip constants, N\_check, and the reference-rate source are fixed at deployment. Different risk profiles ship as separate deployments from a few audited presets (conservative, standard, aggressive, differing mainly in z and b\_min), so liquidity does not fragment across arbitrary parameters. A wrong calibration cannot be patched: depositors withdraw and a new vault is deployed.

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
| Rate ceiling | c\_max | Trailing realized net LP return minus a risk premium (π = γ · σ\_a). | 6 to 12% |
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

- **Collateral shortfall:** a move beyond the stress band can wipe out the Return Side and reach the Fixed Side. Mitigated by z, early settlement, and the collateral floor.
- **Oracle manipulation:** the TWAP resists single-block attacks but is weaker on thin pools. Consider a secondary oracle.
- **Recentering swap:** skewed holdings need a swap through the same pool. The ε and slippage bounds limit manipulation, but the vault bears the cost and A falls by that amount.
- **Keeper liveness:** if no one calls during a fast move, the vault stays out of range longer. The gas rebate keeps a call profitable, and expected keeper delay is part of T\_stress.
- **Check-window latency:** the throttled collateral check can be up to N\_check blocks old, so that delay is included in T\_stress.
- **Withdrawal runs:** handled through epoch queues and partial fills, but a stressed market could delay Fixed Side exits. Conversely, after a loss epoch the Fixed Side can be redeemed pro rata, so the fixed rate is not guaranteed for a full term.
- **Out-of-range periods:** the position earns no fees while out of range, so A turns sharply negative. Early settlement and recentering address this.
- **Rule-based performance:** a fixed rule will not match a skilled manager's timing. This is accepted in exchange for transparency and no curator risk.
- **No pause key:** a bug cannot be halted. This calls for audits, conservative presets, and deposit caps at launch.
- **Immutable calibration:** parameters cannot be changed after deployment, so a miscalibrated vault is replaced, not patched.
- **Reference rate:** c\_min depends on an external rate unless it is set as a constant.
- **Price exposure:** this version passes delta through to both sides. A delta-neutral Fixed Side is a natural v2.
- **Smart contract risk:** the hook, vault, and position manager interactions all need audits.

## 12. Prior Art

Saffron (saffron.finance) offers fixed-yield vaults on Uniswap concentrated liquidity positions, matching LPs who want fixed yield with buyers of future fees. It appears to focus on fee yield only, with the fixed side keeping its principal and therefore its IL (to be verified against Saffron's documentation). LPTRX differs by (a) being native to a v4 hook, (b) swapping fees minus IL rather than fees alone, and (c) using pooled sides, an on-chain collateral ratio, and a rule-based range and rebalance with no curator, owner, or admin key.
