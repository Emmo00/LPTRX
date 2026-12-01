// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { FixedPointMathLib } from "solady/utils/FixedPointMathLib.sol";

/// @notice Tick observation ring buffer used for the hook's TWAP and volatility estimate.
/// @dev One observation per timestamp: a second swap in the same block overwrites the tick of the
///      newest observation, so intra-block round trips net out instead of inflating volatility.
///
///      Volatility is the time-normalized realized variance of log-price changes between
///      consecutive observations:
///          sigma^2 = sum(dx_i^2) / sum(dt_i)      with dx_i = dTick_i * ln(1.0001)
///      kept as running sums over the buffer so every update is O(1). The oldest observation's own
///      interval is excluded (its predecessor has been evicted), so the sums always cover exactly
///      the intervals between observations that are still in the buffer.
/// @dev The read/write entry points are `public`, so this library is deployed separately and linked
///      into the hook (delegatecall on the hook's own storage). That keeps its bytecode out of the hook,
///      which is otherwise over the 24,576-byte contract size limit.
library OracleLib {
    uint16 internal constant CAP = 256;

    uint256 private constant WAD = 1e18;
    uint256 private constant YEAR = 365 days;
    /// ln(1.0001) * 1e18
    uint256 private constant LN_TICK_WAD = 99_995_000_333_308;

    struct Obs {
        uint32 ts;
        int24 tick;
        int56 cum; // sum of tick * dt up to ts
        uint32 dt; // seconds since the previous observation (0 for the oldest)
        uint48 dTickSq; // (tick - previous tick)^2 (0 for the oldest)
    }

    struct State {
        uint16 head; // index of the newest observation
        uint16 count;
        uint64 sumDt;
        uint128 sumSq;
    }

    struct Oracle {
        State s;
        Obs[CAP] obs;
    }

    // ---------------------------------------------------------------- write

    function record(Oracle storage o, int24 tick) public {
        State memory s = o.s;
        uint32 ts = uint32(block.timestamp);

        if (s.count == 0) {
            o.obs[0] = Obs(ts, tick, 0, 0, 0);
            s.count = 1;
            o.s = s;
            return;
        }

        Obs memory last = o.obs[s.head];

        // Same timestamp: overwrite the newest tick and recompute its squared move.
        if (last.ts == ts) {
            if (s.count > 1) {
                Obs memory prev = o.obs[s.head == 0 ? CAP - 1 : s.head - 1];
                uint48 nsq = _sq(tick, prev.tick);
                s.sumSq = s.sumSq - last.dTickSq + nsq;
                last.dTickSq = nsq;
            }
            last.tick = tick;
            o.obs[s.head] = last;
            o.s = s;
            return;
        }

        uint32 dt = ts - last.ts;
        int56 cum = last.cum + int56(last.tick) * int56(uint56(dt));
        uint48 sq = _sq(tick, last.tick);
        uint16 next = (s.head + 1) % CAP;

        if (s.count == CAP) {
            // `next` is the oldest slot and is about to be overwritten. The observation after it
            // becomes the oldest, so its interval (which pointed at the evicted one) is dropped.
            uint16 newOldest = (next + 1) % CAP;
            Obs memory o2 = o.obs[newOldest];
            s.sumSq -= o2.dTickSq;
            s.sumDt -= uint64(o2.dt);
            o2.dTickSq = 0;
            o2.dt = 0;
            o.obs[newOldest] = o2;
        } else {
            s.count++;
        }

        o.obs[next] = Obs(ts, tick, cum, dt, sq);
        s.sumSq += sq;
        s.sumDt += dt;
        s.head = next;
        o.s = s;
    }

    // ----------------------------------------------------------------- read

    /// @notice Mean tick over the last `window` seconds (clamped to the available history).
    function twapTick(Oracle storage o, uint32 nowTs, uint32 window) public view returns (int24) {
        State memory s = o.s;
        Obs memory newest = o.obs[s.head];
        uint16 oldestIdx = s.count == CAP ? (s.head + 1) % CAP : 0;
        uint32 oldestTs = o.obs[oldestIdx].ts;

        uint32 start = nowTs > window ? nowTs - window : 0;
        if (start < oldestTs) start = oldestTs;
        if (nowTs <= start) return newest.tick;

        int56 c1 = newest.cum + int56(newest.tick) * int56(uint56(nowTs - newest.ts));
        int56 c0 = _cumAt(o, s, oldestIdx, start);
        int56 w = int56(uint56(nowTs - start));
        int56 d = c1 - c0;
        int56 t = d / w;
        if (d < 0 && d % w != 0) t--; // round toward negative infinity
        return int24(t);
    }

    /// @notice Annualized volatility (WAD). Returns `seed` until at least `minTime` seconds of
    ///         intervals are in the buffer.
    function sigmaAnnual(Oracle storage o, uint256 seed, uint256 minTime) public view returns (uint256) {
        State memory s = o.s;
        if (s.sumDt == 0 || s.sumDt < minTime) return seed;
        // variance per second in WAD: sumSq * ln^2 / sumDt  (ln^2 in WAD = LN^2 / 1e18)
        uint256 varPerSec = (uint256(s.sumSq) * LN_TICK_WAD * LN_TICK_WAD / WAD) / s.sumDt;
        uint256 varAnnual = varPerSec * YEAR;
        uint256 sigma = FixedPointMathLib.sqrtWad(varAnnual);
        // Spec rounds σ up.
        if (FixedPointMathLib.mulWad(sigma, sigma) < varAnnual) sigma += 1;
        return sigma;
    }

    function newestTick(Oracle storage o) public view returns (int24) {
        return o.obs[o.s.head].tick;
    }

    // ------------------------------------------------------------- internals

    /// @dev Cumulative tick at `target`, which lies inside the buffer's history or after it.
    function _cumAt(Oracle storage o, State memory s, uint16 oldestIdx, uint32 target) private view returns (int56) {
        Obs memory newest = o.obs[s.head];
        if (target >= newest.ts) {
            return newest.cum + int56(newest.tick) * int56(uint56(target - newest.ts));
        }
        Obs memory oldest = o.obs[oldestIdx];
        if (target <= oldest.ts) return oldest.cum;

        // Invariant: ts(lo) <= target < ts(hi), in logical order from the oldest observation.
        uint256 lo = 0;
        uint256 hi = uint256(s.count) - 1;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (o.obs[(oldestIdx + mid) % CAP].ts <= target) lo = mid;
            else hi = mid;
        }
        Obs memory a = o.obs[(oldestIdx + lo) % CAP];
        return a.cum + int56(a.tick) * int56(uint56(target - a.ts));
    }

    function _sq(int24 a, int24 b) private pure returns (uint48) {
        int256 d = int256(a) - int256(b);
        return uint48(uint256(d * d));
    }
}
