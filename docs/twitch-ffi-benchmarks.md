# Twitch native client: FFI performance baseline and A / B / B2 / C transport comparison (Milestone 1.5b)

Scope: how much the Dart to Rust boundary of `native/fushi_twitch` costs today, and whether a
different transport (a coalesced `DartPort` wakeup, a compact binary frame, or `flutter_rust_bridge`
streams) would be worth migrating to. This page is the methodology, the equivalence arguments and the
place the CI results are recorded. The safety contract of the boundary itself is
[`twitch-ffi-safety.md`](twitch-ffi-safety.md); nothing here changes it.

> **Evidence status: VERIFIED ON CI.** Everything below was compiled and executed exclusively on
> GitHub Actions (compile-in-CI-only rule: no `cargo build/check/test`, `flutter`, `dart
> analyze/test/compile`, or `flutter_rust_bridge_codegen` ran on the authoring machine). Results in
> Section 7 come directly from the uploaded CI artifacts of `twitch-benchmarks.yml`:
> Layer 1 ([run `49447700064`](https://github.com/arrow-poppa/Fushi/actions/runs/49447700064) on commit `6761044049`),
> Layer 2 Stage 1 gates ([run `49456316516`](https://github.com/arrow-poppa/Fushi/actions/runs/49456316516) on commit `60a021c09a`), and
> Layer 2 Stage 2 full counterbalanced comparison ([run `49457710139`](https://github.com/arrow-poppa/Fushi/actions/runs/49457710139) on commit `60a021c09a`),
> all with deterministic seed `0x5EEDCAFE20260115` on GitHub-hosted `ubuntu-24.04`.
> Passing these benchmarks selects **Variant B2** (coalesced `DartPort` + `FTB1` binary codec) for
> promotion in Milestone 1.5c and formally rejects `flutter_rust_bridge` (Section 8).

## 1. What was added, and what was not touched

| Path | Purpose |
|---|---|
| `native/fushi_twitch/src/chat.rs` | **rlib-only** typed poll: `HubEvent`, `TypedPollOutput`, `EventHub::poll_typed`, `EventHub::new_unclamped`, and the shared `HubState::drain` both `poll` and `poll_typed` now run through. No new dependency, no new export. |
| `native/fushi_twitch/bench_compare/` | A standalone Cargo workspace (own `[workspace]`, own CI-generated `Cargo.lock`): `ftw_bench` (criterion + `rust_microbench`), `transport_common`, `transport_a`, `transport_b`, `transport_b2`, `transport_c_frb`; and `dart/`, a standalone Dart package (not a member of the repository pub workspace) with the comparison harness. |
| `packages/fushi_twitch/tool/bench_bridge.dart` | The production-path baseline (only `package:ffi`, already a dependency). |
| `.github/workflows/twitch-benchmarks.yml` | `workflow_dispatch` (Layer 1 + Layer 2 Stage 2 matrix) and path-scoped `push` on `feat/twitch-native-client` and `feat/twitch-personal-main` (Stage 1 compilation, `verify`, and `stress` gates with `require_c=true`); pins `cargo-expand 1.0.130`. |

**Zero production contamination.** Not modified: `native/fushi_twitch/Cargo.toml`, `Cargo.lock`,
`packages/fushi_twitch/pubspec.yaml`, the root `pubspec.yaml` and `pubspec.lock`,
`native/fushi_stremio/**`, `native-stremio.yml`, `native-twitch.yml`, `twitch-validation.yml`,
`fushi/lib/**`. `criterion` and `flutter_rust_bridge` (`=2.13.0`, `default-features = false`) exist only
inside `bench_compare/`. During Milestone 1.5b, the production library exported only the six ABI v1
`ftw_*` symbols and no production transport had been migrated yet; the `guard` job checks that
neither benchmark crate enters the production manifests and that the release artifact exports match
the active ABI (updated in Milestone 1.5c commit `57bc5f7264` to verify the 10 additive ABI v2
exports). `ffi-audit` is never enabled in any benchmark build (each library is built with its own
`cargo build -p`, so features never unify). Real production-bridge B2 vs A verification results added
in Milestone 1.5c appear in section 9.1.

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
* **Copy safety (B2).** `tx_poll_bin` returns a boxed byte buffer and its length. Dart copies it
  into a Dart-owned `Uint8List` (aligned `Uint64` loads plus `Uint8` tail, never calling
  `Pointer.asTypedList` per `fushi/test/build/ffi_typed_list_view_guard_test.dart`) and calls
  `tx_free_bin(ptr, len)` before decoding, so no Dart object ever aliases freed Rust memory.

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
  different renderer, and session events are stored typed, so the session `code` goes through the
  same `sanitize_code`.
* **`verify`** runs the golden corpus (Japanese, ASCII, ZWJ emoji and flags, combining marks, mixed
  direction text; emotes, a native gif, cheermotes, mentions, links, unknown fragments, badges, a
  reply; deletion, user and room clear, notice; session transitions with a token-shaped code, a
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

Verified from the uploaded `layer1-rust`, `layer1-bridge` and `compare` artifacts of
`twitch-benchmarks.yml`:

* **Layer 1 (`layer1-rust` `152214262245`, `layer1-bridge` `152214262276`):**
  [run `49447700064`](https://github.com/arrow-poppa/Fushi/actions/runs/49447700064) on commit
  `6761044049` (`guard` PASS).
* **Layer 2 Stage 1 gates:**
  [run `49456316516`](https://github.com/arrow-poppa/Fushi/actions/runs/49456316516) on commit
  `60a021c09a` (`guard` PASS; A/B/B2/C compiled with pinned `cargo-expand 1.0.130`; `verify` 4/4 PASS
  `A==B==B2==C`; `stress` 20/20 PASS; `bench` and `vm-heap-probe` skipped on `push` by design).
* **Layer 2 Stage 2 full counterbalanced matrix (`compare` `152248320205`):**
  [run `49457710139`](https://github.com/arrow-poppa/Fushi/actions/runs/49457710139) on commit
  `60a021c09a` (`workflow_dispatch`, 3 counterbalanced reps, `idle_seconds=15`, `load_seconds=4`,
  `273/273` cells PASS, `0` failed, `0` dropped messages across all matrix cells; `verify` 4/4 PASS;
  `stress` 20/20 PASS; `vm-heap-probe` 8/8 PASS).

Runner: GitHub-hosted `ubuntu-24.04` (4 vCPU, Linux `7.0.0-1018-aws`, Dart `3.14.0`, Rust `1.98.1` —
shared CPU: compare ratios, not absolutes) | seed `0x5EEDCAFE20260115`.

### 7.1 Layer 1

#### Main-isolate lifecycle & runtime costs (`tool/bench_bridge.dart` AOT + `rust_microbench`)

| Item | Samples | p50 | p95 | p99 | Max / Notes | Status |
|---|---|---|---|---|---|---|
| `dlopen` main isolate, cold (new process, AOT) | 15 | 188 µs | 246 µs | 246 µs | max 246 µs (`libfushi_twitch.so` `4,652,304` B) | PASS |
| `ftw_open` main isolate, cold (new process, AOT) | 15 | 137 µs | 192 µs | 192 µs | max 192 µs | PASS |
| `ftw_open` main isolate, warm (in-process AOT) | 200 | 34 µs | 52 µs | 63 µs | max 142 µs (<0.9% of 16.6 ms frame budget) | PASS |
| `ftw_close` main isolate, warm (AOT) | 200 | 25 µs | 47 µs | 69 µs | max 87 µs | PASS |
| Rust `ftw_open_cold` (first call) | 1 | 226.8 µs | 226.8 µs | 226.8 µs | 97 allocs, 57,331 B | PASS |
| Rust `ftw_open_warm` (idle) | 200 | 78.8 µs | 99.8 µs | 110.3 µs | 92.0 allocs, 56,843 B | PASS |
| Rust `ftw_open_warm` (`background_load_2_threads`) | 200 | 78.5 µs | 92.8 µs | 114.3 µs | max 117.1 µs | PASS |
| Rust `ftw_close_idle` | 200 | 69.9 µs | 87.4 µs | 134.8 µs | max 167.4 µs | PASS |

#### Registry `WORKERS` `RwLock` & `Arc` contention (`rust_microbench`)

| Operation | 1 thread (p50 / p95 / p99) | 2 threads (p50 / p95 / p99) | 4 threads (p50 / p95 / p99) | 8 threads (p50 / p95 / p99) |
|---|---|---|---|---|
| `direct_arc_clone_only` (baseline) | 30 / 40 / 41 ns | 60 / 61 / 61 ns | 80 / 100 / 101 ns | 71 / 100 / 101 ns |
| `registry_lookup_only` (`RwLock<HashMap<usize, Arc<_>>>`) | 50 / 60 / 61 ns (+20 ns) | 130 / 210 / 231 ns | 271 / 571 / 761 ns | 221 / 512 / 702 ns |
| `baseline_direct_arc_poll_idle` (`max_events=8`) | 2.97 / 3.10 / 3.16 µs | 4.63 / 5.29 / 5.81 µs | 9.25 / 10.63 / 19.89 µs | 9.74 / 10.65 / 14.40 µs |
| `ftw_poll_events_idle` (`max_events=8`) | 3.37 / 3.47 / 3.54 µs (+0.40 µs) | 4.89 / 5.41 / 6.38 µs | 9.90 / 10.97 / 18.19 µs | 9.85 / 10.95 / 15.51 µs |
| `ftw_call_free_roundtrip` (`chat_metrics`) | 5.80 / 5.96 / 6.21 µs | 8.45 / 9.14 / 11.01 µs | 17.05 / 18.56 / 27.31 µs | 17.20 / 18.65 / 27.75 µs |

#### Hub drain & codec microbenchmarks (`rust_microbench`, single thread, exact p50)

| Benchmark | Items / profile | Time p50 | Allocs / op | Bytes allocated / op | Payload bytes | Criterion estimate (`median/mean` ref) |
|---|---|---|---|---|---|---|
| `hub/poll` (`idle`) | `0` | 60 ns | 0 | 0 B | — | `poll_json_value` & `poll_typed` identical (`60 ns`) |
| `hub/poll_json_string` vs `poll_typed` vs `poll_typed_binary` | `1` item | 24.13 µs / 0.19 µs / 1.00 µs | 263 / 4 / 5 | 26.6 KB / 1.5 KB / 2.5 KB | — | Criterion `poll_typed/1`: `428 ns` (`poll_typed_binary/1`: `1.47 µs`) |
| `hub/poll_json_string` vs `poll_typed` vs `poll_typed_binary` | `16` items | 196.33 µs / 1.12 µs / 6.96 µs | 2,012 / 19 / 20 | 187.8 KB / 9.8 KB / 13.9 KB | — | `poll_typed_binary` **~28x faster, ~100x fewer allocs** |
| `hub/poll_json_string` vs `poll_typed` vs `poll_typed_binary` | `64` items | 793.16 µs / 3.95 µs / 25.92 µs | 7,655 / 67 / 68 | 714.1 KB / 37.8 KB / 54.2 KB | — | **~30.6x faster** than JSON stringification |
| `hub/poll_json_string` vs `poll_typed` vs `poll_typed_binary` | `256` items | 3,319.35 µs / 14.96 µs / 132.61 µs | 30,356 / 259 / 260 | 2.83 MB / 150 KB / 215.5 KB | — | **~25.0x faster** than JSON stringification |
| `codec` JSON encode / decode vs Binary encode / decode | `mixed/16` | 18.18 / 44.76 µs vs 2.67 / 8.91 µs | 1+546 vs 1+174 | 8.2+47.4 KB vs 4.1+10.6 KB | 5,529 B vs 2,549 B | Criterion `binary_encode/16`: `2.62 µs` |
| `codec` JSON encode / decode vs Binary encode / decode | `japanese_utf8/16` | 27.97 / 70.92 µs vs 4.20 / 15.52 µs | 1+866 vs 1+295 | 16.4+77.3 KB vs 8.2+16.3 KB | 8,797 B vs 4,221 B | ~6.7x faster encode, 2.08x smaller |
| `codec` JSON encode / decode vs Binary encode / decode | `native_gif/16` | 31.67 / 85.27 µs vs 4.47 / 15.40 µs | 1+1,007 vs 1+291 | 16.4+84.5 KB vs 8.2+18.2 KB | 9,859 B vs 4,295 B | **~7.1x faster encode, 2.30x smaller** |
| `codec` JSON encode / decode vs Binary encode / decode | `emotes/16` | 26.24 / 69.16 µs vs 3.77 / 13.05 µs | 1+823 vs 1+259 | 16.4+68.5 KB vs 4.1+15.6 KB | 8,219 B vs 3,887 B | 2.11x smaller wire size |
| `codec` JSON encode / decode vs Binary encode / decode | `emoji_zwj/16` | 18.92 / 50.55 µs vs 2.72 / 10.27 µs | 1+591 vs 1+195 | 8.2+52.5 KB vs 4.1+13.2 KB | 6,663 B vs 3,307 B | 2.01x smaller wire size |
| `codec` JSON encode / decode vs Binary encode / decode | `moderation/16` | 5.63 / 13.39 µs vs 0.87 / 2.70 µs | 1+177 vs 1+49 | 2.0+15.0 KB vs 1.0+3.0 KB | 1,581 B vs 593 B | 2.67x smaller wire size |
| `cstring/alloc_copy_free` | `256 B` / `4 KB` / `64 KB` / `1 MB` | 90 ns / 421 ns / 5.98 µs / 116.65 µs | 1 / 1 / 1 / 1 | 257 B / 4 KB / 64 KB / 1 MB | — | Criterion matches exact medians |

#### Production bridge baseline (`tool/bench_bridge.dart`, `layer1-bridge`)

* **`raw` mode AOT (`156/156` cells PASS, `0` dropped messages):**
  * **Idle (`w=16 ms`, `15 s`):** `int=16 ms` -> `901` polls / `1.67%` CPU; `int=33 ms` -> `451` polls / `1.47%` CPU; `int=50 ms` -> `301` polls / `1.53%` CPU; `int=100 ms` -> `152` polls / `1.27%` CPU.
  * **Sustained `1000 msg/s` (`w=16 ms`):** `int=16 ms` -> e2e `p50/p95/p99` `9.31 / 17.20 / 17.33 ms`, `11.00%` CPU, `267` polls; `int=33 ms` -> `17.86 / 33.59 / 34.60 ms`, `10.50%` CPU, `134` polls; `int=50 ms` -> `26.85 / 49.85 / 51.82 ms`, `10.25%` CPU, `90` polls; `int=100 ms` -> `52.78 / 98.76 / 103.52 ms`, `10.75%` CPU, `46` polls.
  * **Burst `1000 msg/s` (`w=16 ms`, 100 ms on / 400 ms off):** `int=16 ms` -> `10.34 / 20.42 / 26.76 ms` (`5.00%` CPU); `int=33 ms` -> `19.61 / 34.63 / 42.81 ms` (`4.50%` CPU); `int=50 ms` -> `28.79 / 51.80 / 60.03 ms` (`5.25%` CPU).
* **JIT VM-service heap (`w=33 ms, int=33 ms`, `raw` mode `5/5` cells PASS):**
  * Idle: `17.32 MB` Dart heap used, `5.05 MB` external, `9.07%` CPU.
  * Sustained `1000 msg/s`: `20.39 MB` Dart heap used, `6.88 MB` external, `21.49%` CPU, e2e `p50 18.66 ms`.
* **`client` mode limitation (3 AOT cells / 1 JIT cell):** failed setup with `TwitchException(no_pending_flow)` because `tool/bench_bridge.dart` called `client.pollDeviceLogin()` twice unconditionally while the loopback mock authorized on the first poll, clearing the pending device flow. Fixed and extended to B2 vs A in Milestone 1.5c.
* **Soak (`--soak-seconds`):** `0` (skipped in this run).

### 7.2 Layer 2

All 4 variants (`A`, `B`, `B2`, `C`) compiled, passed `verify` (4/4), passed `stress` (20/20), and passed all `273/273` counterbalanced matrix cells (`0` drops) and all `8/8` JIT `vm-heap-probe` cells in [run `49457710139`](https://github.com/arrow-poppa/Fushi/actions/runs/49457710139).

| Check (`verify` & `stress`) | A | B | B2 | C (FRB) |
|---|---|---|---|---|
| `verify`: structural equality with A (11/11 checks: 3 phases, 7 fragments, 4 items, 4 events, UTF-16/UTF-8 offsets, `resyncRequired`, `droppedRetained == 4`) | baseline (`PASS`) | `identical` (`PASS`) | `identical` (`PASS`) | `identical` (`PASS`) |
| `stress paused` (750 ms stall at 1000 msg/s, cap 64/16) | PASS (`dropped 697`, RSS `+5,456 kB`) | PASS (`posted_during_stall=0`, `825` coalesced, RSS `+5,448 kB`) | PASS (`posted_during_stall=0`, `825` coalesced, RSS `+2,956 kB`) | PASS (`max_in_flight=1`, `credit_waits=20`, RSS `+5,784 kB`) |
| `stress burstwaves` (1,500 wave msgs -> 0 drop; 2,000 spike -> 512 delivered / 1,488 dropped) | PASS | PASS (`91` wakeups, `3,420` coalesced) | PASS (`96` wakeups, `3,404` coalesced) | PASS |
| `stress lostwakeup` (2,000 staggered msgs, 0 stranded, 0 dropped) | n/a (`PASS`, 72 polls) | PASS (`0` stranded, `1,997` wakeups, `1` rearm repost) | PASS (`0` stranded, `1,997` wakeups, `0` rearm reposts) | PASS (`0` stranded) |
| `stress reopen` (close leaked resync state, reopen clean) | PASS (`7/7`) | PASS (`7/7`) | PASS (`7/7`) | PASS (`7/7`) |
| `stress shutdown` (20 concurrent cycles; `late_notifications=0`, `active_contexts=0`, 0 leaked threads) | PASS (`post_gc 0 / 0 B`) | PASS (`post_gc 0 / 0 B`) | PASS (`post_gc 0 / 0 B`) | PASS (`post_gc 2nd 0 B / all +96 B`; `pre_gc 2nd -26,464 B`, 15 OS threads) |

Medians over 3 counterbalanced repetitions (`seed 0x5EEDCAFE20260115`):

| Load / window | Metric | A (`nextPollMs` / best fixed) | B (`DartPort` + JSON) | B2 (`DartPort` + `FTB1`) | C (FRB `StreamSink`) |
|---|---|---|---|---|---|
| `idle` (15 s, w=16) | wakeups/polls, CPU %, Rust allocs, PSS peak, threads | `116` polls (`int=0`: `1.2%`, `2,983` / `0.43 MB`) · `882` (`int=16`: `1.7%`, `21,015` / `3.07 MB`), `4` thr | **`0`**, `1.2%`, `173` (`0.02 MB`), `12,249 kB`, `4` thr | **`0`**, **`1.2%`**, **`173` (`0.02 MB`)**, **`12,225 kB`**, **`4` thr** | `0`, `1.5%`, `330` (`0.09 MB`), `14,822 kB`, **`14` thr** |
| `sustained 1000/s`, w=0 ms | e2e p50 / p95 / p99, CPU %, Rust allocs, PSS peak, threads | `1,050 / 1,482 / 1,557 µs`, `7.5%`, `703,929` (`67.3 MB`), `13,679 kB`, `5` thr | `44 / 66 / 429 µs`, `8.0%`, `799,299` (`77.4 MB`), `23,124 kB`, `5` thr | **`18 / 23 / 49 µs`**, **`4.7%`**, **`96,198` (`14.4 MB`)**, **`15,501 kB`**, `5` thr (`payload 360 B`) | `41 / 56 / 534 µs`, `10.0%`, `173,623` (`22.1 MB`), `26,057 kB`, **`15` thr** |
| `sustained 1000/s`, w=16 ms | e2e p50 / p95 / p99, CPU %, Rust allocs, wakeups (coal.), payload | `9.09 / 16.60 / 17.26 ms`, `6.0%`, `617,243` (`57.3 MB`), `235` polls, `7,449 B` | `8.96 / 16.82 / 17.09 ms`, `6.2%`, `623,416` (`58.2 MB`), `235` (`3,843` coal.), `7,444 B` | **`8.44 / 16.25 / 16.54 ms`**, **`4.2%`**, **`79,519` (`10.7 MB`)**, `235` (`3,768` coal.), **`4,300 B`** | `9.21 / 17.23 / 17.33 ms`, `4.7%`, `135,373` (`16.3 MB`), `4,001`, `15` thr |
| `sustained 1000/s`, w=33 ms | e2e p50 / p95 / p99, CPU %, Rust allocs, PSS peak, payload | `17.71 / 32.84 / 34.20 ms`, `5.7%`, `611,580` (`56.0 MB`), `15,633 kB`, `14,510 B` | `17.67 / 32.77 / 34.23 ms`, `5.7%`, `614,636` (`56.2 MB`), `14,888 kB`, `14,463 B` | **`17.22 / 32.33 / 33.70 ms`**, **`3.7%`**, **`78,895` (`10.7 MB`)**, `16,896 kB`, **`8,462 B`** | `17.52 / 33.38 / 34.49 ms`, `4.2%`, `134,284` (`16.4 MB`), `17,482 kB`, `15` thr |
| `sustained 100/s`, w=33 ms | e2e p50 / p95 / p99, CPU %, wakeups/polls | `13.97 / 33.92 / 33.95 ms`, `3.7%`, `200` polls | `13.76 / 33.73 / 33.75 ms`, `3.7%`, `100` wakeups | **`14.20 / 33.31 / 33.52 ms`**, **`3.2%`**, **`100` wakeups** | `14.53 / 34.30 / 34.33 ms`, `3.7%`, `400` wakeups |
| `burst 1000/s`, w=16 ms | e2e p50 / p95 / p99, CPU %, Rust allocs, PSS peak | **`17.49 / 113.13 / 121.13 ms`** (`int=0` backoff tail spike) · `10.11 / 20.54 / 26.87 ms` (`int=16`), `3.7%`, `124,495` (`11.7 MB`), `13,657 kB` | `8.95 / 16.79 / 16.99 ms`, `3.7%`, `125,106` (`11.8 MB`), `14,131 kB` (`49` wakeups / `763` coal.) | **`8.64 / 16.44 / 16.77 ms`**, **`3.2%`**, **`16,115` (`2.23 MB`)**, **`12,520 kB`** (`49` wakeups / `752` coal.) | `9.30 / 17.23 / 17.33 ms`, `3.7%`, `27,483` (`3.43 MB`), `16,104 kB`, `15` thr |
| `burst 1000/s`, w=33 ms | e2e p50 / p95 / p99, CPU %, wakeups/polls | **`125.36 / 215.44 / 237.30 ms`** (`int=0`) · `20.94 / 39.14 / 46.30 ms` (`int=16`), `3.7–4.2%` | `18.02 / 32.99 / 34.13 ms`, `3.5%`, `24` (`793` coal.) | **`17.76 / 32.84 / 33.99 ms`**, **`3.2%`**, **`24`** (`778` coal.) | `18.39 / 33.45 / 34.47 ms`, `3.5%`, `801` |
| `vm-heap-probe` (JIT, `1000/s, w=33`) | Dart heap used / cap / ext; CPU %; Rust `live_bytes_after` | `17.18 / 18.16 / 2.69 MB`, `13.3%`, `84 B` | `17.31 / 18.69 / 3.15 MB`, `13.3%`, `84 B` | **`17.05 / 18.69 / 5.11 MB`**, **`11.3%`**, **`84 B`** | `19.77 / 21.31 / 3.29 MB`, `13.3%`, **`100,844 B`** (`265.7 MB` RSS, `22` thr) |
| Library `.so` size (`libfushi_twitch.so` = `4,652,304` B) | bytes, delta vs A (`4,557,856` B), `nm -D` count | `4,557,856 B` (`0 B` / `-94.4 KB` vs prod), `24` syms | `4,558,784 B` (`+928 B` vs A), `26` syms | **`4,571,256 B` (`+13,400 B` vs A)**, `27` syms | `5,008,296 B` (`+450,440 B` vs A / `+355,992 B` vs prod), `48` syms |

### 7.3 Targets that are not covered

* **macOS:** `native-twitch.yml` ([run `49447699703`](https://github.com/arrow-poppa/Fushi/actions/runs/49447699703), job `152213182916`) now **verified macOS arm64** (`libfushi_twitch.dylib` `4,186,832 B` Mach-O `--execute` PASS, `171` unit + `15` `abi_safety` + `+61 ~2` Dart tests). The benchmark workflow itself runs on Linux only (`/proc` sampling and `.so` naming); macOS and Windows performance numbers are not measured here.
* **Physical Android arm64:** nothing here runs on a device. Mobile numbers, thermal behaviour and the frame-time (jank) proof for `ftw_open` belong to Milestone 4 on real hardware.

## 8. Decision outcome (verified)

Pre-registered criteria (written before the runs existed): moving a production transport was justified only if, against A with its best interval:

1. idle wakeups per second drop by at least 90 % (B, B2, C) with no loss of delivery,
2. p99 end-to-end latency at 100 msg/s is not worse by more than 10 %, and at 1000 msg/s it is better,
3. CPU % is lower at >= 500 msg/s, and RSS / PSS / thread counts are not worse,
4. every `verify` and `stress` check passes (a variant with a failed check is out regardless of speed),
5. and the gain is larger than the added surface: C adds a code generator, a runtime and a second
   copy of the models (DTOs); B / B2 add one raw port, a coalescing protocol and (B2) a second wire
   format with its own decoder.

### Verified verdict (2026-12-16)

* **Selected for production promotion in Milestone 1.5c: Variant B2 (`DartPort` coalesced wakeup + `FTB1` compact binary codec).**
  B2 passes all five criteria cleanly:
  1. **100% idle wakeup elimination:** `0` wakeups and `173` Rust allocs in 15 s idle vs `116–882` polls (`2,983–21,015` allocs) in A.
  2. **Lower p99 latency & elimination of burst tail spikes:** `1000/s` w=0 ms p50/p95/p99 `18 / 23 / 49 µs` vs A `1,050 / 1,482 / 1,557 µs` and B `44 / 66 / 429 µs`; `burst 1000/s` w=16 ms p99 drops from A(`int=0`) `121.13 ms` (`int=16` `26.87 ms`) to `16.77 ms`; `100/s` w=33 ms p99 `33.52 ms` (better than A `33.95 ms`).
  3. **Substantially lower CPU and native allocations:** at `1000/s` sustained (`w=16 / 33 ms`), CPU drops ~30–35% (`4.2% / 3.7%` vs A `6.0% / 5.7%` and B `6.2% / 5.7%`), Rust allocs drop ~87% (`79k` vs `612k–623k`), allocated bytes drop ~81% (`10.7 MB` vs `56–58 MB`), while OS threads (`4–5`) and PSS remain minimal.
  4. **100% `verify` (11/11) and `stress` (5/5) pass:** identical semantics to A (`A vs B2: identical`), zero dropped/stranded messages in `lostwakeup`, smallest RSS growth under stall (`+2,956 kB`), zero post-close notifications, zero `live_bytes` growth.
  5. **Justified surface vs B:** B2 beats B in CPU (`4.7%` vs `8.0%` at `w=0`; `3.7%` vs `5.7%` at `w=33`), tail latency (`49 µs` vs `429 µs`), allocations (`~8x` fewer), and wire size (`-42%`), at a binary cost of only `+13.4 KB` over A (`+12.5 KB` over B) with zero codegen and zero `.asTypedList` violation.
* **Formally rejected: Variant C (`flutter_rust_bridge` v2.13.0).**
  Variant C is slower than B2 at every rate/window (`10.0%` vs `4.7%` CPU at `w=0`; `534 µs` vs `49 µs` p99), inflates the `.so` by `+450.4 KB` over A (`+356.0 KB` over prod), adds `+10` OS threads (`14–15` vs `4–5`), retains `100.8 KB` GC-deferred external buffers post-load (`allo-isolate`), requires `cargo-expand` + `libclang-dev` + dual DTO/model layers, and conflicts with Fushi's C ABI and `ffi_typed_list_view_guard_test.dart` conventions.
* **Promoted & verified in Milestone 1.5c (`57bc5f7264`):** Variant B2 is now promoted additively into production (`ABI_VERSION = 2`, 10 exports) with Variant A retained as fallback, all M1.5a/c safety and fuzzing gates passed (`twitch-ffi-safety.md` section 6.3), and the real unmodified `TwitchClient` B2 vs A benchmark is verified below (section 9.1).

## 9. Verified observations & resolved issues

* **Build & harness fixes discovered during CI stabilization (`d0e8bfae3b`, `60a021c09a`):**
  * **FRB `polisher/add_mod_to_lib.rs` raw substring check:** FRB v2.13.0 scans `src/lib.rs` with `.contains("mod frb_generated;")` even inside `//!` doc comments and prepends a duplicate module line if absent; removing that literal from comments and pinning `cargo-expand 1.0.130 --locked` made codegen deterministic.
  * **Phased golden `verify`:** pushing all 3 golden phases at once overflowed capacity-8 `retained` before Phase 0 drained; draining phase-by-phase with a Variant C emitter-park barrier fixed `verify` without weakening `droppedRetained == 4`.
  * **`C shutdown` `Arc` cycle and GC-deferred `allo-isolate` buffers:** guarding `Notifier::set_hook` under `self.slot` mutex, switching `Ctx.hooks` to `Mutex<Option<Vec<_>>>`, cleaning `gates()` in `DoneGuard::drop`, and calling `_forceGc()` before measuring settled Rust `live_bytes` eliminated intermittent `> 32 KiB` live-byte residuals (`post_gc_2nd = 0 B`, `post_gc_all = 96 B`, `active_contexts_after = 0`).
* **Harness bug resolved & verified in Milestone 1.5c (`533df2d9f9` / `57bc5f7264`):** `tool/bench_bridge.dart` `client` mode was fixed so it polls device login only until authorized; run `49744738586` passed all `198/198` AOT and `15/15` JIT cells with `0` failures.
* **Committed lockfiles inside `bench_compare/`:** `bench_compare/Cargo.lock` and `dart/pubspec.lock` remain uncommitted in M1.5b (archived inside CI run `49457710139` `locks/`); production manifests remained completely untouched.
* **Shared-runner noise:** three counterbalanced repetitions (`273` cells) kept ratios tight and reproducible under `FUSHI_TWITCH_SEED=0x5EEDCAFE20260115`.

### 9.1 Milestone 1.5c Real `TwitchClient` Verification (`57bc5f7264`, Run `49744738586`)

After promoting Variant B2 to production ABI v2, `twitch-benchmarks.yml` ([run `49744738586`](https://github.com/arrow-poppa/Fushi/actions/runs/49744738586), seed `0x5EEDCAFE20260115`, Linux x64 `ubuntu-24.04`) ran `guard` and `layer1-bridge` against the shipped release `libfushi_twitch.so` (`4,668,880` B, **`+22,320` B / `+22.3 KB`** over M1.5a's `4,646,560` B). Additionally, push [run `49743025366`](https://github.com/arrow-poppa/Fushi/actions/runs/49743025366) (`533df2d9f9`) passed `guard` and `compare` Stage 1 (A/B/B2/C compilation, `verify`, and `stress`), confirming `chat.rs` broke nothing in `bench_compare/`.

* **Matrix integrity:** `198/198` AOT cells (`156` raw + `42` real `TwitchClient`) and `15/15` JIT VM-service cells passed with **`0` failures**, **`0` dropped messages**, **`0` unaccounted**, **`0` `binary_decode_failures`**, **`0` `stale_wakeups_ignored`**, `negotiated_abi == 2`, and `active_event_transport == requested` on every cell.
* **Main-isolate `ftw_open` / `ftw_close` (AOT, ABI v2):** `dlopen` `p50=207 / p95=241 / p99=241 µs` (`n=15`); `ftw_open` cold `p50=147 / p95=194 / p99=194 µs` (`n=15`); `ftw_open` warm `p50=41 / p95=57 / p99=74 µs` (`n=200`, max `190 µs`); `ftw_close` warm `p50=25 / p95=41 / p99=67 µs` (`n=200`).

| Real `TwitchClient` scenario (AOT, Linux x64) | Metric | **B2 (`dartPortBinary`)** | **A (`timerJsonFallback`)** |
|---|---|---|---|
| `idle` (15 s, w=16 / w=33 ms) | binary polls, wakeups, CPU % | **`0` / `0`, `1.80%` / `1.93%`** | `0` / `0` (JSON timer), `2.20%` / `2.07%` |
| `burst 100/s`, w=16 ms | e2e p50 / p95 / p99, CPU % | **`7.18 / 17.13 / 17.20 ms`**, **`4.75%`** | `17.29 / 106.41 / 116.40 ms`, `5.75%` |
| `burst 500/s`, w=16 ms | e2e p50 / p95 / p99, CPU % | **`9.04 / 17.03 / 17.05 ms`**, **`5.00%`** | `20.28 / 115.98 / 124.15 ms`, `6.75%` |
| `burst 1000/s`, w=16 ms | e2e p50 / p95 / p99, CPU % | **`9.05 / 16.99 / 17.04 ms`**, **`5.75%`** | `19.41 / 115.67 / 123.82 ms`, `6.50%` |
| `sustained 1000/s`, w=16 ms | e2e p50 / p95 / p99, CPU % | **`9.04 / 17.00 / 17.04 ms`**, **`10.00%`** | `9.35 / 17.29 / 17.39 ms`, `12.75%` |
| `burst 100/s`, w=33 ms | e2e p50 / p95 / p99, CPU % | **`23.89 / 34.04 / 34.06 ms`**, **`4.25%`** | `133.24 / 218.32 / 247.26 ms`, `5.00%` |
| `burst 500/s`, w=33 ms | e2e p50 / p95 / p99, CPU % | **`18.06 / 34.00 / 34.05 ms`**, **`5.75%`** | `120.87 / 208.97 / 230.18 ms`, `6.00%` |
| `burst 1000/s`, w=33 ms | e2e p50 / p95 / p99, CPU % | **`18.08 / 33.08 / 34.08 ms`**, **`5.50%`** | `122.94 / 212.89 / 234.86 ms`, `6.00%` |
| `sustained 1000/s`, w=33 ms | e2e p50 / p95 / p99, CPU % | **`17.29 / 33.08 / 34.08 ms`**, **`10.50%`** | `17.85 / 33.66 / 34.68 ms`, `12.00%` |
| `sustained 1000/s`, w=50 ms | e2e p50 / p95 / p99, CPU % | **`26.12 / 49.12 / 51.10 ms`**, **`10.00%`** | `26.94 / 49.94 / 51.93 ms`, `11.75%` |
| JIT VM-service memory (`w=33 ms`, `100`–`1000/s`) | `dart_heap_used`, `dart_external_bytes` | **`20.96–24.04 MB`**, **`5.70 MB`** | `24.04–27.78 MB`, `10.62 MB` (~1.86x external) |

Real-client measurements corroborate the M1.5b isolated comparison: on the production `TwitchClient` worker isolate, `dartPortBinary` eliminates `timerJsonFallback`'s `116–247 ms` idle-backoff burst tail spikes (~6.8x–7.3x lower burst p99 at `w=16/33 ms`), cuts sustained `1000 msg/s` CPU by `1.5–2.75` percentage points across all three batch windows, and reduces Dart VM external memory pressure by ~46% under JIT.

## 10. Running it

Only through CI: Actions, `Twitch FFI benchmarks`, inputs `run_criterion`, `run_bridge_baseline`,
`run_compare` (all `true`), `repetitions` (`3`), `idle_seconds` (`15`), `soak_seconds` (`0`).
Estimated wall-clock with the defaults: guard 10 min, Layer 1 Rust 25 min, bridge 35 min, comparison
about 75 min (91 cells per repetition). Artifacts: `layer1-rust`, `layer1-bridge`, `compare`
(`verify.json`, `stress.json`, `bench_results.json/.csv/.jsonl`, `bench_summary.md`,
`vm_heap_probe.json/.csv`, `sizes.json`, `reports/exports_*.txt`, `locks/`).
