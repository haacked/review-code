rust/feature-flags/src/handler/canonical_log.rs:365 — important — A new counter is lost on the parallel path unless this method is extended too.
  The sequential path still reports it.
- `rust/feature-flags/src/flags/flag_matching.rs:1017` — nit — The comment names the wrong channel — the delta is in the tuple.
