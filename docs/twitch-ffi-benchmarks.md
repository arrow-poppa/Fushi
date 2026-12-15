# Twitch native client: FFI performance baseline and A / B / B2 / C transport comparison (Milestone 1.5b)

Scope: how much the Dart to Rust boundary of `native/fushi_twitch` costs today, and whether a
different transport (a coalesced `DartPort` wakeup, a compact binary frame, or `flutter_rust_bridge`
streams) would be worth migrating to. This page is the methodology, the equivalence arguments and the
place the CI results are recorded. The safety contract of the boundary itself is
[`twitch-ffi-safety.md`](twitch-ffi-safety.md); nothing here changes it.

> **Evidence status: PENDING CI EXECUTION.** Everything on this page was implemented under the
> compile-in-CI-only rule. **No benchmark, test, `cargo`, `flutter`, `dart` (other than `dart format`)
> or `flutter_rust_bridge_codegen` command was run on the authoring machine**; the only local checks
> were `cargo fmt --check`, `dart format --set-exit-if-changed`, a YAML parse and `git diff --check`.
> The code has therefore never been compiled. Every number table below says `PENDING CI EXECUTION`
> and must be filled from the workflow artifacts, not from this text. Section 9 lists what is most
> likely to need a fix on the first run.

## 1. What was added, and what was not touched

| Path | Purpose |
|---|---|
| `native/fushi_twitch/src/chat.rs` | **rlib-only** typed poll: `HubEvent`, `TypedPollOutput`, `EventHub::poll_typed`, `EventHub::new_unclamped`, and the shared `HubState::drain` both `poll` and `poll_typed` now run through. No new dependency, no new export. |
| `native/fushi_twitch/bench_compare/` | A standalone Cargo workspace (own `[workspace]`, own CI-generated `Cargo.lock`): `ftw_bench` (criterion + `rust_microbench`), `transport_common`, `transport_a`, `transport_b`, `transport_b2`, `transport_c_frb`; and `dart/`, a standalone Dart package (not a member of the repository pub workspace) with the comparison harness. |
| `packages/fushi_twitch/tool/bench_bridge.dart` | The production-path baseline (only `package:ffi`, already a dependency). |
| `.github/workflows/twitch-benchmarks.yml` | `workflow_dispatch` only. |

**Zero production contamination.** Not modified: `native/fushi_twitch/Cargo.toml`, `Cargo.lock`,
`packages/fushi_twitch/pubspec.yaml`, the root `pubspec.yaml` and `pubspec.lock`,
`native/fushi_stremio/**`, `native-stremio.yml`, `native-twitch.yml`, `twitch-validation.yml`,
`fushi/lib/**`. `criterion` and `flutter_rust_bridge` (`=2.13.0`, `default-features = false`) exist only
inside `bench_compare/`. The production library still exports exactly the six `ftw_*` symbols; the
`guard` job of the workflow checks that, that the manifests contain none of the benchmark names, that
the commit which introduced the workflow touched none of the protected paths, and that the plain
release library passes `verify_release_artifact.py --execute`. `ffi-audit` is never enabled in any
benchmark build (each library is built with its own `cargo build -p`, so features never unify).

No production transport was migrated. The comparison is evidence for a later decision (section 8).

## 2. Layer 1: what the boundary costs today

### 2.1 Rust side (`bench_compare/benches/ffi_hotpath.rs`, `src/bin/rust_microbench.rs`)

`rust_microbench` reports exact nearest-rank p50/p95/p99/min/max/mean (not estimated), a per-operation
allocation delta from a counting global allocator (installed once per binary), and writes
`rust_microbench.json` and `.csv`. Criterion covers the same groups for regression-style statistics.

| Group | What it answers (commitments of `twitch-ffi-safety.md` section 6.2) |
|---|---|
| `lifecycle` | `ftw_open` / `ftw_close` cold, warm and **under background load** (registry insert plus runtime and core construction). |
| `contention` | `ftw_call` / `ftw_poll_events` on an idle worker with 1, 2, 4, 8 threads, against two baselines: a direct `Arc` and an `RwLock` registry without the handle indirection, plus the lookup alone: the cost of the registry and the `Arc` clone/drop on the hot path. |
| `hub` | `poll` to `serde_json::Value`, `poll` to string, `poll_typed`, and `poll_typed` + binary encode, for 1..256 items and idle. |
| `codec` | Six payload profiles (ASCII, Japanese, ZWJ emoji, emotes, cheermotes/gif, mixed) x 1/16/64/256 items: JSON encode and decode, binary encode and decode, payload bytes. |
| `cstring` | `CString` allocation and `ftw_free` round trip. |

### 2.2 Dart side (`packages/fushi_twitch/tool/bench_bridge.dart`)

Everything goes through the shipped `libfushi_twitch`, the real EventSub client, normaliser and hub.
Only Twitch is replaced, by a loopback mock in its own isolate (the main isolate blocks inside
`ftw_call`, so the mock cannot share it). The library accepts that mock in release builds through
`allowLocalOverrides` + `oauthBaseUrl` / `helixBaseUrl` / `eventsubUrl` (`ws://127.0.0.1:...`).

* **`ftw_open` on the main isolate**: cold = the first call in a fresh process (one sample per
  spawned child, `--cold-runs`), warm = repeated open/close in-process (`--warm-opens`); p50/p95/p99.
  The frame-jank proof listed in section 6.2 of the safety page needs a Flutter UI and a device and
  is **not** produced here: only the latency to compare with the 16.6 ms frame budget is.
* **Polling interval x batching window matrix.** Dart interval 16 / 33 / 50 / 100 ms x Rust window
  16 / 33 / 50 ms x load {idle, sustained, burst} at 10 / 50 / 100 / 250 / 500 / 1000 msg/s.
  Sustained spaces messages evenly (deterministic schedule, see `due_count`); burst is 100 ms at the
  rate then 400 ms of silence. The window is changed with `configure` (the core reconfigures the
  hub in place). Messages carry their wall-clock send time in the id (`m<seq>_<sendUs>`), so latency
  is `time the Dart models were complete - embedded send time`; text is picked from a fixed corpus
  by a seeded generator (`FUSHI_TWITCH_SEED`, default `0x5EEDCAFE20260115`).
* **Unmodified `TwitchClient`** (`mode: client`): the production worker isolate, the
  `nextPollMs` timer and the production models, per window, for idle / 100 / max / burst.
* Recorded per cell: e2e latency, FFI call, string copy and JSON decode times, polls and empty polls,
  received vs sent vs dropped (`unaccounted` must be 0 unless something was lost silently), CPU user /
  system ms and percent, RSS before / after / peak, PSS, OS threads baseline / peak / after, and (JIT
  run only) `dart_heap_used_bytes`, `dart_heap_capacity_bytes`, `dart_external_bytes`.
* **AOT vs JIT.** The VM service does not exist in an AOT executable. The full matrix runs as an AOT
  executable (`dart compile exe`, how the app ships); a reduced matrix runs under
  `dart run --enable-vm-service=0` and reads `getMemoryUsage` over the VM service WebSocket.
* `--soak-seconds` appends a 100 msg/s soak with RSS / thread samples every 5 s and a first-quartile vs
  last-quartile RSS slope.

CPU figures include the mock isolate and, in layer 2, the native producer thread: they are
identical overhead in every cell and cancel out when variants are compared, not absolute costs of the
bridge.

## 3. Layer 2: the four transports, in isolation

All four sit on the **same** `EventHub` through the same `HubState::drain`, fed by the same producer
(a native thread with a deterministic schedule and seed), so only the transport differs. They live in
separate `cdylib`s; each statically contains the whole core, so library sizes are reported **as deltas
against the plain production library**, not as production estimates.

| | Wakeup | Data plane | Back-pressure |
|---|---|---|---|
| **A** | none; Dart timer, fixed interval 16 / 33 / 50 ms, or `0` = follow `nextPollMs` like production | `poll()` -> `to_json()` -> C string -> `jsonDecode` | the hub (bounded queues, drop-oldest, resync latch) |
| **B** | coalesced `Dart_PostCObject` int64 to a `ReceivePort` | same JSON drain | hub; at most one wakeup outstanding |
| **B2** | same coalesced wakeup | `poll_typed()` -> compact versioned binary (`FTB1`) -> Dart decode, native buffer copied **before** it is freed | hub; at most one wakeup outstanding |
| **C** | `flutter_rust_bridge` 2.13.0 `StreamSink<PollDto>` | `poll_typed()` -> flat DTOs | **credit gate**, `max_in_flight_batches = 1`, returned by `ack_batch()` |

### 3.1 B and B2: the coalesced wakeup state machine

`NativeApi.postCObject` is handed to Rust as a raw function pointer; **`NativeCallable.listener` is
not used** (BUG-5413). One `int64` (the benchmark clock in microseconds at post time, used for the
wakeup latency) is posted per wakeup.

```text
Rust notify()  (after every push)                 Dart, on a wakeup or a re-poll timer
  pending.swap(true, AcqRel)                        poll (JSON or binary)
  was false -> post ONE int64 (under port mutex)    hub still holds data, or the poll was full,
  was true  -> counted as coalesced, no post         or a resync is latched
                                                      -> Timer(nextPollMs), never rearm
Rust rearm()  (Dart found the hub empty)            hub empty
  pending.swap(false, AcqRel)   // clear FIRST        -> tx_rearm()
  has_pending() (depth > 0 || resync latch)
     -> notify() again if so
```

* **No lost wakeup.** The producer pushes (mutex release) and then does `swap(true)`. Dart does
  `swap(false)` and then re-checks the queue (mutex acquire). If the producer's swap comes first in
  the modification order of `pending`, its push happens-before Dart's re-check and the re-check
  re-notifies; if it comes second it reads `false` and posts. Both orders deliver. A spurious wakeup
  (empty poll) is possible and counted (`dart_empty_polls`); a lost one is not.
* **No spinning against the batching window.** Re-arming only when the hub is empty, and polling again
  by the hub's own `nextPollMs` while data is queued but not yet due, keeps wakeups at one per batch.
* **Shutdown.** The post happens under the same mutex that `Notifier::close()` takes to mark the port
  closed, so no wakeup can be posted after `bc_close` returns. The `shutdown` stress scenario checks it
  by comparing every received post time with the moment `bc_close` returned.
* **Copy safety (B2).** `tx_poll_bin` returns a heap buffer and its length. Dart copies it into a
  fresh `Uint8List` and calls `tx_free_bin(ptr, len)` before decoding; the `asTypedList` view never
  escapes the call, so no Dart object ever aliases freed Rust memory.

### 3.2 C: the credit gate

A `StreamSink` has no back-pressure: every `add` enqueues a message in the Dart event queue. An
emitter that simply loops on `poll_typed()` would therefore turn a stalled Dart consumer into an
unbounded buffer, which is **not** equivalent to A, B and B2 (where the hub sheds). The C emitter
acquires one credit (a `Semaphore(1)`) before each poll and emits at most one batch; Dart returns the
credit with the `#[frb(sync)] ack_batch` call after the consumer callback ran. While the credit is out
the emitter does not poll, so the hub sheds oldest messages and latches `resyncRequired` exactly as it
does for the other variants. The stream function returns immediately (the emitter is a task on a
shared runtime), stray acknowledgements are ignored, and `credit_waits` and `max_in_flight` are
reported (`max_in_flight` must be <= 1).

`RustLib.init` runs once per worker process (memoised: the `reopen` and `shutdown` scenarios create
many drivers, and every driver of a worker uses the same library path).

DTOs are flat (a `kind` tag plus the union of fields) so the generated Dart needs no `freezed` or
`build_runner`, and 64-bit counters are `i64` because `u64` becomes `BigInt` on the Dart side.

## 4. Backpressure equivalence

Claim: for a consumer that stops draining while the producer keeps pushing, A, B, B2 and C shed the
same data in the same way and hold a bounded amount of extra state.

1. The hub (`EventHub`) is identical in all four: `messages` is a bounded drop-oldest queue,
   `retained` is bounded, and `resync_pending` is a latch set only by retained overflow. None of this
   code depends on the transport; the transport only decides **when** `drain` runs.
2. While the consumer is stalled `drain` is not called more than the transport allows:
   A, no timer fires; B / B2, at most one `int64` waits in the mailbox (the rest is coalesced); C,
   the emitter is parked on the credit. So the producer pushes into a hub that nobody empties: the
   queue stays at its capacity, oldest messages are dropped and counted (`droppedMessages`), and
   retained overflow latches `resyncRequired`.
3. Extra state beyond the hub: A none; B / B2 one `int64`; C at most one in-flight batch
   (<= `MAX_BATCH_ITEMS` = 256 items). All bounded, so RSS / PSS stay flat.
4. On resume the first `drain` emits `resyncRequired` first (the latch is hub state), then the
   retained and message items; the backlog empties and later bursts that fit the queue are delivered
   without new drops.

The `stress` mode checks exactly this on every variant, with `queue_capacity = 64`,
`retained_capacity = 16` and a 750 ms synchronous stall of the Dart event loop at 1000 msg/s:
`dropped_messages > 0`, a delivered `resyncRequired`, bounded RSS / PSS growth, at most one wakeup
posted during the stall (B, B2) or `max_in_flight <= 1` and `credit_waits > 0` (C), a drained backlog
with the latch cleared, and 40 follow-up messages delivered without drops. Without the credit gate
the C check would fail by construction, which is why the gate is part of the variant and not an
option.

## 5. Codec and decoding equivalence

* **Structural, never byte-for-byte.** `HubEvent`'s `Serialize` is tested to equal `to_json()` as a
  `serde_json::Value` at every step of a mixed schedule (`poll_typed_serializes_exactly_like_poll_json`,
  small `max_events` polls, overflow runs, an idle stretch of an open session); key order and number
  formatting are not compared. The A and B JSON bytes and the B2 / C payloads are never byte-compared
  with each other.
* **Typed state, one drain.** `poll()` and `poll_typed()` call the same `HubState::drain` with a
  different renderer, and session events are stored typed, so the session `detail` goes through the
  same `sanitize`.
* **`verify`** runs the golden corpus (Japanese, ASCII, ZWJ emoji and flags, combining marks, mixed
  direction text; emotes, a native gif, cheermotes, mentions, links, unknown fragments, badges, a
  reply; deletion, user and room clear, notice; session transitions with a token-shaped detail, a
  retained overflow with `resyncRequired`, a health event, a terminal `closed`) through each variant's
  **real driver** (timer, port, stream) in its own process, and compares the decoded model sequences
  and the last metrics with a deep structural comparison. Any difference, a missing A, B or B2, or
  (with `--require-c`, which the workflow sets whenever C was built) a missing C is a non-zero exit;
  an unavailable C without `--require-c` is reported and skipped. The capture also contains, per message, the start
  and length of every fragment in UTF-16 code units and UTF-8 bytes, so a corrupted offset in one
  codec shows up as a difference.
* **Scoped text invariant.** `text == fragments.map(plainText).join()` is asserted for the corpus,
  which is built so that it holds (a native gif has no display text); it is not claimed for arbitrary
  Twitch messages.
* **Known, deliberate differences from the production models.** `received_at_ms` carries the
  benchmark clock in microseconds in the Layer 2 messages (end-to-end latency is `now - stamp`);
  the production `ChatBadge` has `setId`, `id`, `info` only (no `title`), so none is modelled; the
  harness uses its own models because the production ones are `part of` a workspace package.

## 6. Measurements and how latency is defined

| Metric | Definition |
|---|---|
| e2e latency | Layer 2: `bc_now_us()` when the decoded models were complete in Dart minus the stamp the native producer put in the message (one monotonic clock for both sides). Layer 1b: wall clock minus the send time embedded in the id. |
| `transport_us` | A / B / B2: the FFI call. C: Rust hand-over to the stream callback (DTO conversion, serialisation, port hop, Dart deserialisation). |
| `copy_us`, `decode_us` | String / buffer copy; JSON parse, binary decode, or (C) DTO to model mapping, a cost production would not pay when consuming the DTOs directly (compare `transport_us` alone for that view). |
| `poll_us`, `encode_us` | Rust: hub poll and JSON / binary / DTO encode, from per-poll samples (reported in microseconds). |
| `wakeup_latency_us` | B, B2: post time to Dart receive time. |
| `polls_or_wakeups_posted`, `wakeups_coalesced`, `wakeups_received` | A: timer polls; B, B2: posts; C: emitter wakeups. |
| CPU, memory, threads | `/proc/self`: `cpu_user_ms`, `cpu_sys_ms`, `cpu_pct`, `rss_kb_before/after`, `rss_peak_kb` (50 ms sampler), `pss_kb`, `os_threads_baseline/peak/after`. |
| Rust allocations | counting allocator: `rust_alloc_count`, `rust_bytes_allocated`, live and peak live bytes. |
| Dart heap | VM service, JIT pass only. |

**Design of the comparison.** Every cell runs in a fresh worker process (clean RSS / CPU / thread
numbers). Variants run in counterbalanced order per repetition (R1 A, B, B2, C; R2 C, B2, B, A; R3
B, C, A, B2) so drift in a shared runner does not favour one. Cells: windows 0 (unclamped, benchmark
only), 16, 33 ms; loads idle, 100, 500, 1000 msg/s sustained and 1000 msg/s in 100 ms waves; A at
intervals 16, 33, 50 ms and the `nextPollMs` mode. Reports are medians over repetitions
(`bench_summary.md`) next to the raw JSON / CSV. Variant C runs from its own executable
(`run_c`), and the workflow compiles `run_compare` (A, B, B2) as the required gate and C in a separate
`continue-on-error` step, so a code generation, Rust build or generated-name mismatch removes C and
nothing else (the other steps then run with `--skip-c`).

## 7. Results

All cells below are **PENDING CI EXECUTION**. Fill them from the `layer1-rust`, `layer1-bridge` and
`compare` artifacts of a `twitch-benchmarks.yml` run and record the run id and commit here.

Run: _PENDING_ | commit: _PENDING_ | runner: GitHub-hosted `ubuntu-24.04` (shared CPU: compare ratios,
do not quote absolutes) | seed `0x5EEDCAFE20260115`.

### 7.1 Layer 1

| Item | p50 | p95 | p99 | Status |
|---|---|---|---|---|
| `ftw_open` main isolate, cold (new process) | | | | PENDING CI EXECUTION |
| `ftw_open` main isolate, warm | | | | PENDING CI EXECUTION |
| `ftw_open` under background load (Rust) | | | | PENDING CI EXECUTION |
| `ftw_poll_events` idle, 1 / 2 / 4 / 8 threads, vs direct `Arc` and `RwLock` baselines | | | | PENDING CI EXECUTION |
| `poll()` JSON vs `poll_typed()` vs typed + binary (per batch size) | | | | PENDING CI EXECUTION |
| JSON vs binary encode / decode, payload bytes (per profile) | | | | PENDING CI EXECUTION |
| Production client, e2e latency per window and load | | | | PENDING CI EXECUTION |
| Raw matrix: interval x window, idle CPU % and wakeups/s | | | | PENDING CI EXECUTION |
| 100 msg/s soak RSS slope (only with `soak_seconds`) | | | | PENDING CI EXECUTION |

### 7.2 Layer 2

| Check | A | B | B2 | C |
|---|---|---|---|---|
| `verify`: structural equality with A | baseline | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| `stress paused` | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| `stress burstwaves` | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| `stress lostwakeup` (2000 messages, 100%, 0 stranded) | n/a | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| `stress reopen` | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| `stress shutdown` (20 cycles) | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |

| Load / window | Metric | A | B | B2 | C |
|---|---|---|---|---|---|
| idle | wakeups or polls per second, CPU % | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| 100 msg/s, 33 ms | e2e p50 / p95 / p99, CPU % | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| 1000 msg/s, 33 ms | e2e p50 / p95 / p99, CPU %, RSS peak | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| 1000 msg/s waves | drops, resync epochs, max queue depth | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| Dart heap (JIT) | used / capacity / external bytes | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |
| Library size | bytes, delta vs plain `libfushi_twitch.so`; `nm -D` export list | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION | PENDING CI EXECUTION |

### 7.3 Targets that are not covered

* **macOS**: not validated; hosted macOS arm64 capacity was unavailable for the earlier milestone
  (`twitch-ffi-safety.md` section 6.1). The benchmark workflow runs on Linux only. It does not block
  this milestone.
* **Physical Android arm64**: nothing here runs on a device. Mobile numbers, thermal behaviour and the
  frame-time (jank) proof for `ftw_open` belong to Milestone 4 on real hardware.
* **Windows**: not exercised (`/proc` sampling, `.so` names).

## 8. How a decision should be read (proposal, to be confirmed)

Chosen before the numbers exist, so that the data cannot pick its own criteria. Moving a production
transport is justified only if, against A with its best interval, on a stable run:

1. idle wakeups per second drop by at least 90 % (B, B2, C) with no loss of delivery,
2. p99 end-to-end latency at 100 msg/s is not worse by more than 10 %, and at 1000 msg/s it is better,
3. CPU % is lower at >= 500 msg/s, and RSS / PSS / thread counts are not worse,
4. every `verify` and `stress` check passes (a variant with a failed check is out regardless of speed),
5. and the gain is larger than the added surface: C adds a code generator, a runtime and a second
   copy of the models (DTOs); B / B2 add one raw port, a coalescing protocol and (B2) a second wire
   format with its own decoder.

Ties go to A (no new moving parts). If B2 beats B only in `decode_us`, compare it against the size of
the Dart decoder that must then be maintained next to the Rust one.

## 9. Known limitations and first-run risks

* **Nothing was compiled or executed locally.** Expect compile errors; fix them from the CI log.
* **flutter_rust_bridge 2.13.0 specifics are inferred, not verified**: the `flutter_rust_bridge.yaml`
  keys (`rust_input`, `rust_root`, `dart_output`, `dart_root`), the generated Dart names
  (`startStream({required ctx, required maxEvents})`, `ackBatch({required ctx})`,
  `stopStream({required ctx})`, `RustLib.init(externalLibrary: ExternalLibrary.open(path))`), the
  `use crate::frb_generated::StreamSink` import, and the explicit feature list
  (`anyhow`, `dart-opaque`, `log`, `portable-atomic`, `rust-async`, `thread-pool`, `user-utils`).
  `mod frb_generated;` is deliberately not committed (codegen injects it). The workflow isolates C so
  a failure here only drops C.
* **Shutdown accounting.** "No leaked threads" is asserted exactly for the threads this benchmark
  creates (`bench-producer`: 0 after the cycles; `bench-frb`, the shared bridge runtime of C:
  unchanged from the warm-up cycle). The total OS thread count includes Dart VM helper threads, so it
  is reported (`os_threads_baseline/after`, `named_threads_*`) and not asserted. "Settled
  `live_bytes`" is the growth over the second half of the 20 cycles (tolerance 32 KiB of allocator
  noise, so a leak of about 3 KiB per cycle or more fails); growth over all cycles is reported too.
* `unsafe` blocks inside `unsafe fn` and `#[unsafe(no_mangle)]` inside `macro_rules!` for the
  edition-2021 variant crates are untested; whether a variant library re-exports `ftw_*` from its
  statically linked core is unknown, and is why the `nm -D` lists are recorded.
* `bench_bridge` assumes that a `configure` patch carrying only `batchWindowMs` reconfigures the live
  hub, and that `oauth_device_poll` needs no wait between its two calls (`deviceMinPollMs: 0` is set).
* Shared-runner noise: use repetitions and compare ratios. The in-process mock and producer add CPU
  to every cell equally.
* Variant A at a fixed interval ignores the hub's `nextPollMs` hint (that is the point); the `0`
  interval is the production behaviour.
* The resync check needs retained overflow, so the stress producer interleaves deletions; message
  drops alone never raise `resyncRequired` (by design of the hub).
* Caching: `bench_compare/Cargo.lock` and `dart/pubspec.lock` are not committed. The ones CI resolved
  are uploaded as artifacts and should be committed (or pinned) before numbers are compared across
  runs.

## 10. Running it

Only through CI: Actions, `Twitch FFI benchmarks`, inputs `run_criterion`, `run_bridge_baseline`,
`run_compare` (all `true`), `repetitions` (`3`), `idle_seconds` (`15`), `soak_seconds` (`0`).
Estimated wall-clock with the defaults: guard 10 min, Layer 1 Rust 25 min, bridge 35 min, comparison
about 75 min (91 cells per repetition). Artifacts: `layer1-rust`, `layer1-bridge`, `compare`
(`verify.json`, `stress.json`, `bench_results.json/.csv/.jsonl`, `bench_summary.md`,
`vm_heap_probe.json/.csv`, `sizes.json`, `reports/exports_*.txt`, `locks/`).
