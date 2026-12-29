# Pull Request Review: canonical log lines in the parallel path

## Correctness Review

From reading the code, counters from a completed batch reach the request's log once each. A batch that panics drops its counters along with its results. `evaluate_single_flag` makes no rayon calls of its own, so each rayon thread finishes one flag before it starts the next. One suggestion follows.

#### `rust/feature-flags/src/flags/flag_matching.rs:1025`

```text
`suggestion`: On the parallel path, the device_id bucketing warning logs empty `lib` and `lib_version`, because the log installed here is a bare `FlagsCanonicalLogLine::default()`. I think each per-flag log should start with the request's `lib` and `lib_version`, captured once on the tokio side before dispatch.
```

Confidence: 80%. The warning at `flag_matching.rs:1178-1186` reads `log.lib` and `log.lib_version`. It only fires when a request has at least `PARALLEL_EVAL_THRESHOLD` (default 100) flags. Proposed fix: capture `(log.lib, log.lib_version.clone())` with `with_canonical_log` before building `work`, and pass both values to `install_rayon_canonical_log`, which installs `FlagsCanonicalLogLine { lib, lib_version, ..Default::default() }`. `merge_rayon_delta` ignores both fields, so the merge does not change.

## Testing Review

The new tests cover the helpers in `canonical_log.rs`, and the call site in `evaluate_batch_parallel` still lacks one. One blocking item, one suggestion, and one nit follow.

#### `rust/feature-flags/src/flags/flag_matching.rs:1062`

```text
`blocking`: The rayon counter merge isn't tested, so removing it or the install and take calls leaves the suite green. Extend `test_parallel_path_matches_sequential_results` to run both paths inside `run_with_canonical_log` with a person property filter, and assert both logs report the same nonzero property cache counters.
```

Confidence: 80%. A finding validator confirmed it. The test is at `src/handler/tests.rs:1438`. Right now it opens no canonical log scope, and its flags use `properties: Some(vec![])`, so every counter is 0 on both paths. Proposed assertions: `sequential_log.property_cache_hits + sequential_log.property_cache_misses > 0`, then `assert_eq!` on `property_cache_hits`, `property_cache_misses`, and `cohorts_evaluated` across the two logs. The first assertion fails against the current flags, so add a flag with a person property filter.

#### `rust/feature-flags/src/handler/canonical_log.rs:52`

```text
`suggestion`: This `Drop` cleanup isn't tested, so an empty `drop` body would pass even though the docstring promises cleanup on panic. Mind adding tests that drop the guard without a take and that panic with the guard alive, each asserting `take_rayon_canonical_log()` is `None`?
```

Confidence: 60%. Sketch:

```rust
#[test]
fn test_guard_clears_thread_local_on_drop() {
    drop(install_rayon_canonical_log());
    assert!(take_rayon_canonical_log().is_none());
}

#[test]
fn test_guard_clears_thread_local_on_panic() {
    let _ = std::panic::catch_unwind(|| {
        let _guard = install_rayon_canonical_log();
        panic!("eval failed");
    });
    assert!(take_rayon_canonical_log().is_none());
}
```

#### `rust/feature-flags/src/handler/canonical_log.rs:948`

````text
`nit`: This test has no assertion, so it would still pass if the thread-local branch ran the closure with no log installed. Recording whether the closure ran would make it check that:

```rust
let mut called = false;
with_canonical_log(|_| called = true);
assert!(!called);
```
````

Confidence: 45%.

Also checked: `test_rayon_threads_are_isolated` waits on a two-party barrier from two `rayon::spawn` jobs, so it would hang on a one-thread rayon pool. CI uses 4-core runners with the default pool size, so the test passes there.

## Maintainability Review

The new tests cover the helpers in `canonical_log.rs`, and the call site in `evaluate_batch_parallel` still lacks one. One blocking item, one suggestion, and one nit follow.

#### `rust/feature-flags/src/flags/flag_matching.rs:1062`

```text
`blocking`: The rayon counter merge isn't tested, so removing it or the install and take calls leaves the suite green. Extend `test_parallel_path_matches_sequential_results` to run both paths inside `run_with_canonical_log` with a person property filter, and assert both logs report the same nonzero property cache counters.
```

Confidence: 80%. A finding validator confirmed it. The test is at `src/handler/tests.rs:1438`. Right now it opens no canonical log scope, and its flags use `properties: Some(vec![])`, so every counter is 0 on both paths. Proposed assertions: `sequential_log.property_cache_hits + sequential_log.property_cache_misses > 0`, then `assert_eq!` on `property_cache_hits`, `property_cache_misses`, and `cohorts_evaluated` across the two logs. The first assertion fails against the current flags, so add a flag with a person property filter.

## Withheld from draft

#### `rust/feature-flags/src/handler/canonical_log.rs:359`

```text
`blocking`: This body failed the wording checks, so the skill does not post it.
```
