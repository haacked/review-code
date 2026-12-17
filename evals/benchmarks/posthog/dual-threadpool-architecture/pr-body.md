## Problem

The feature-flags service experiences periodic P99 latency spikes where connection acquire time jumps from ~5ms to 500-3000ms, despite flat request rates and healthy RDS metrics. Investigation revealed the root cause might be **internal thread over-subscription under CFS CPU quotas**.

### Root cause

When multiple concurrent requests enter the rayon parallel flag evaluation path simultaneously:

1. Rayon's global thread pool defaults to `num_cpus` (8-16 on host), not the container's 6-core CFS quota
2. Combined rayon + tokio threads exceed the CFS quota
3. CFS throttles ALL threads in the cgroup
4. Tokio async runtime starves, stalling connection pool operations
5. Self-reinforcing feedback loop until rayon work completes
6. Sharp recovery once threads free up

Key evidence from investigation:
- 1.0x traffic change produced 780x amplification in connection acquire time
- Both database pools (separate RDS instances) spike simultaneously, proving client-side issue
- CFS throttle ratio perfectly correlates with every spike (0.5% baseline → 7-14% during spikes)
- Pool utilization peaks at 0.54, not 1.0, confirming runtime starvation, not pool exhaustion

## Changes

### 1. Dedicated rayon thread pool (`src/rayon_pool.rs`)

Created a right-sized rayon pool separate from the global pool:

```rust
static EVAL_POOL: LazyLock<rayon::ThreadPool> = LazyLock::new(|| {
    rayon::ThreadPoolBuilder::new()
        .num_threads(env::var("EVAL_NUM_THREADS").unwrap_or(3))
        .build()
});
```

### 2. Proper tokio/rayon bridge (`eval_parallel()`)

```rust
pub fn eval_parallel<F, R>(f: F) -> R {
    tokio::task::block_in_place(|| EVAL_POOL.install(f))
}
```

- `block_in_place`: Signals tokio that this thread will block, allowing it to compensate
- `EVAL_POOL.install`: Routes parallel work to the dedicated pool instead of the oversized global pool
- No `'static` requirement: Borrows work because `block_in_place` runs in-place

### 3. Disabled `test_before_acquire` (`src/config.rs`)

Changed default from `true` to `false`. Under CPU throttling, the `SELECT 1` health check on every connection acquisition adds latency because the async I/O needs a tokio worker thread—the same threads being starved by rayon.

### 4. Updated flag evaluation (`src/flags/flag_matching.rs`)

Wrapped the `par_iter()` call with `eval_parallel()`:

```rust
let results = eval_parallel(|| {
    flags_to_evaluate.par_iter().map(|flag| /* ... */).collect()
});
```

## Design decisions

### Why `block_in_place` + dedicated pool vs channels?

We evaluated a channel-based worker pool approach but chose the current design because:

| Criterion | Our approach | Channel-based |
|-----------|--------------|---------------|
| Memory | Zero-copy (borrows) | Must clone FeatureFlagMatcher + all flags per request |
| Latency | ~100-500ns overhead | ~3-5μs channel overhead |
| Parallelism | Rayon work-stealing built-in | Would need rayon inside workers anyway |
| Code complexity | ~40 lines | ~150+ lines with lifecycle management |

The work is purely CPU-bound (no async I/O inside evaluation), so `block_in_place` is safe and efficient.

### Why not `spawn_blocking`?

Requires `'static + Send` bounds, which would force cloning the entire `FeatureFlagMatcher` (contains `PgPool`, `CohortCacheManager`, caches) plus all flag data for every evaluation—excessive allocation at 10k req/s.

### Thread budget

With 8-core CFS quota (after charts PR [#8171](https://github.com/PostHog/charts/pull/8171)):

| Pool | Threads | Configuration |
|------|---------|---------------|
| Tokio workers | 8 | `TOKIO_WORKER_THREADS=8` |
| Rayon eval | 3-4 | `EVAL_NUM_THREADS=4` |

Not all threads are CPU-hot simultaneously—tokio threads mostly wait on I/O, rayon threads only run during `eval_parallel()` calls.

## How did you test this code?

1. **Unit tests**: `cargo test --package feature-flags`
2. **Compilation check**: `cargo check --package feature-flags`
3. **Format check**: `cargo fmt --package feature-flags`

Production validation should monitor:
- `container_cpu_cfs_throttled_periods_total` — should decrease
- P99 connection acquire time — should stabilize around ~1-5ms
- No regression in P50/P99 flag evaluation latency

## Infrastructure changes required

This PR should be deployed alongside [charts PR #8171](https://github.com/PostHog/charts/pull/8171) which increases CPU from 6→8 cores.

Add to Helm values:
```yaml
env:
  TOKIO_WORKER_THREADS: "8"   # Must match CFS quota
  EVAL_NUM_THREADS: "4"       # Optional: defaults to 3
```

## Rollout strategy

This change affects the critical path for feature flag evaluation at ~10k req/s. A phased canary rollout could be applied to validate the fix and catch any regressions.

### Phase 1: Single canary pod (1-2 hours)

1. Deploy to a single pod in prod-US with the new code + env vars:
   ```yaml
   env:
     TOKIO_WORKER_THREADS: "8"
     EVAL_NUM_THREADS: "4"
   ```

2. Monitor for 1-2 hours comparing canary vs fleet:
   - **Primary**: `container_cpu_cfs_throttled_periods_total` (should decrease)
   - **Primary**: `flags_db_connection_time_bucket{quantile="0.99"}` (should stabilize)
   - **Safety**: Error rate, 5xx responses (should not increase)
   - **Safety**: P50/P99 evaluation latency (should not regress)

3. **Rollback trigger**: Any increase in error rate or P99 latency regression >20%

### Phase 2: 10% canary (2-4 hours)

1. Scale to 5 pods (10% of 50-pod fleet)
2. Monitor same metrics, now with statistical significance
3. Validate that CFS throttling spikes stop occurring on canary pods
4. Compare connection acquire P99 between canary and control groups

### Phase 3: Regional rollout - prod-EU (4-8 hours)

1. Deploy to all prod-EU pods (smaller region, lower risk)
2. Monitor through at least one historical spike window
3. Confirm no spikes occur in EU while US (control) may still spike

### Phase 4: Full rollout - prod-US (24 hours observation)

1. Deploy to all prod-US pods
2. Monitor for 24 hours to cover all traffic patterns
3. Verify CFS throttling returns to baseline across fleet

## Publish to changelog?

No - internal performance optimization, no user-facing changes.
