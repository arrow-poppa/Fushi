# Twitch native client: FFI safety, lifecycle and validation (Milestone 1.5a)

Scope: `native/fushi_twitch` (Rust C ABI) and `packages/fushi_twitch` (pure-Dart `dart:ffi` bridge).
This page is the contract between the two sides, the audit trail for every `unsafe` block, and the
list of what is checked, how, and what is **not** proven.

> **Evidence status.** Everything below was implemented under a compile-in-CI-only rule: no
> `cargo build/test/clippy`, `flutter test` or `dart analyze` was run on the authoring machine. Every
> result is therefore `PENDING CI EXECUTION` (section 6). A statement such as "the harness asserts X"
> means the assertion is written, not that it has passed. Passing CI is evidence, not a proof of
> memory safety (section 5.3).

Milestone 1.5b (Criterion and Dart-to-Rust throughput benchmarks) is a separate piece of work and is
not part of this page.

## 1. ABI contract and ownership

Exactly six symbols are exported, and `native/fushi_twitch/verify_release_artifact.py` fails any
library that exports fewer, more, or any audit symbol.

| Symbol | Ownership | Pointer requirements | Null behaviour | Recoverable misuse | Undefined behaviour |
|---|---|---|---|---|---|
| `ftw_open() -> *mut Worker` | Returns an owned `Box<Worker>`; the caller owns it until `ftw_close` runs **once**. | Allocation is aligned by `Box`. The pointer is opaque: Dart keeps it as an address and never dereferences it. | Returns **null** when the runtime or core cannot be built. There is no error channel before a worker exists. | Calling it repeatedly (each call is independent). | None for the caller. |
| `ftw_call(worker, input) -> *mut c_char` | The returned `CString` is owned by the caller until `ftw_free`. `input` stays owned by the caller. | `worker` must come from `ftw_open` and `ftw_close` must not have been **entered** for it. `input` must be NUL-terminated, readable, and unmodified for the duration of the call. | `worker == null` or `input == null` returns a **heap error envelope** `{"error":"invalid_request"}`. The caller must free it. | Non-JSON or invalid UTF-8 inside a valid buffer (`invalid_request`), input over 8 MiB (`size`), a closing worker (`closed`), a panic in a command (`internal`). | A dangling or foreign `worker`; a call that *starts* after `ftw_close` was entered; `input` not NUL-terminated or unreadable; freeing the reply twice or with another allocator. |
| `ftw_poll_events(worker, max_events) -> *mut c_char` | Same as `ftw_call`: owned by the caller until `ftw_free`. | Same `worker` rules. May run on a different thread than `ftw_call`. | `worker == null`, a closing worker and a contained panic return **null**, not an envelope. | Polling a closing worker (null). | A dangling or foreign `worker`; polling after `ftw_close` was entered. |
| `ftw_cancel(id, generation)` | No pointers. | None. | Not applicable. | Any `id`, from any thread; an unknown or closed id is a no-op. | None. |
| `ftw_free(ptr)` | Takes ownership of a string returned by `ftw_call` or `ftw_poll_events`. | `ptr` must be null or such a pointer, not yet freed. | `null` is a no-op, so a possibly-null poll result may be freed unconditionally. | None. | Freeing a foreign pointer or the same pointer twice. |
| `ftw_close(worker)` | Consumes the worker. | `worker` must be null or from `ftw_open`, closed at most once, with no call or poll *starting* after the function was entered. Calls admitted earlier are waited for. | `null` is a no-op. | Closing while calls that started earlier are still running: they are waited for up to `CLOSE_GRACE` (2 s). | A second `ftw_close` of the same pointer; any use of the pointer afterwards; a new call racing the entry of `ftw_close`. |

### 1.1 The null asymmetry is deliberate

`ftw_call` always has an error channel, so a null argument is reported as a normal envelope and
`ftw_call` never returns null unless the allocation itself failed. `ftw_poll_events` has no error to
report: an empty or closing hub is a normal state, and the Dart poller maps `null` to "stop polling".
`ftw_free(null)` being a no-op lets both be released with one code path. The harnesses pin all three
behaviours (`tests/abi_safety.rs`, `tests/miri_abi.rs`, `verify_release_artifact.py --execute`).

### 1.2 What the library cannot detect

A call that starts after `ftw_close` was entered is a use after free that no in-process check can
see: the allocation may already be gone when the lifecycle word is read. The contract moves that
risk to the single owner of the handle, and the Dart bridge enforces it by construction (section 2.3).

## 2. Lifecycle and handle ownership

### 2.1 Rust: `Open -> Closing -> Closed`

```mermaid
stateDiagram-v2
    [*] --> Open: ftw_open
    Open --> Closing: ftw_close / Drop begins (CAS)
    Closing --> Closing: calls and polls refused (closed / null)
    Closing --> Closed: no operation in flight, runtime shut down
    Closed --> [*]: Box freed
    Closing --> Closing: operation still running after CLOSE_GRACE: worker leaked, unclean_drops += 1
```

* `src/lifecycle.rs` keeps the state (low two bits: `OPEN=0`, `CLOSING=1`, `CLOSED=2`) **and** the
  total in-flight operation count (`<< 2`) in one `AtomicUsize`. Admission is one `fetch_add` and
  `Open -> Closing` is a compare-and-swap loop on the same word, so there is no window between "check
  the state" and "count myself in". Two separate atomics (an `AtomicU8` state plus counters) would
  need a store-buffering argument (a `SeqCst` fence pair) that loom only approximates; the single word
  needs none. Separate `calls` / `polls` counters exist for diagnostics only. This deviates from the
  literal "AtomicU8 plus two AtomicUsize" layout on purpose.
* `InFlightGuard` releases its slot in `Drop`, so a panic unwinding through a command cannot leak a
  slot (unit test and loom model).
* `ftw_close` = `quiesce(CLOSE_GRACE)`: begin closing, drop the `CANCEL` sender (this wakes every
  in-flight cancellable read), shut down chat and resolvers (idempotent), wait up to 2 s for the count
  to reach zero. If it does, the worker is dropped. **If it does not, the worker is leaked on
  purpose** and counted (`unclean_drops`): freeing an allocation another thread is still inside would
  be a use after free, which is worse than a bounded leak.
* `Worker::drop` repeats every step idempotently, so a worker dropped any other way (a failed open, a
  unit test) tears down the same way.

### 2.2 Dart: `BridgeLifecycleState`

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> starting: start()
    starting --> open: hello (handle address) + init abi == 1
    starting --> closed: library or ftw_open failed (nothing to close)
    open --> closing: close() / dispose()
    closing --> closed: worker confirms ftw_close returned
    closing --> closing: grace expired (closeTimedOut = true), late confirmation still honoured
    open --> crashed: worker isolate exits or errors unexpectedly
    closing --> crashed: worker dies before confirming
    idle --> closed: close() without a handle
    closed --> [*]
    crashed --> [*]: initialize() starts a new bridge
```

### 2.3 Who owns the handle

| Isolate | May call | Must not |
|---|---|---|
| Worker isolate | `ftw_open`, `ftw_call`, `ftw_free` (for its replies), `ftw_close` | Anything else touches the handle's lifetime. |
| Main isolate | `ftw_poll_events` and `ftw_free` (for poll results) on the **borrowed** address, only while the state is `open`; `ftw_cancel` by id | `ftw_open`, `ftw_close`, any call after `close()` started. |

* `_Bridge.close()` clears `_handle`, `_poll`, `_sender`, `_signal` and `_id` first. That **blocks use**
  (no new call, no new poll); it never authorizes freeing and never hides a leak. The only thing that
  releases the handle is `ftw_close` in the worker, answered by an explicit confirmation message
  after the call returned.
* Polling is synchronous on the main isolate, so a poll can never be in flight while `close()` runs.
* None of the lookups is `isLeaf`: a leaf call cannot be interrupted at a safepoint and `ftw_call`
  can run for seconds. `test/lifecycle_stress_test.dart` fails if `isLeaf: true` ever appears in
  `bridge.dart`.
* `close()` / `dispose()` are idempotent: concurrent and repeated calls share one future.

### 2.4 Why a timeout never masks a leak or frees early

`close()` waits at most `closeGrace` (default 5 s; `TwitchClient(closeGrace: ...)`). If the worker is
stuck inside a native call that ignores cancellation (credential exchanges are deliberately not
cancellable), the close message waits in its mailbox behind that call. On timeout the bridge:

1. sets `closeTimedOut = true` and keeps `teardownConfirmed == false`;
2. stays in `closing` (it never claims `closed`) and keeps its port open;
3. fails the pending requests with `closed` so no caller hangs;
4. emits `TwitchEvent('worker', loading: false, error: 'close_timeout')`;
5. returns, so `dispose()` is bounded (about twice `closeGrace`: once for the last running command,
   once for the worker).

When the call finally returns, the worker handles the queued close, calls `ftw_close`, sends the
confirmation, and exits: the state becomes `closed`, `teardownConfirmed` becomes `true`, and
`closeTimedOut` stays `true`. Nothing is freed from another isolate in between.

### 2.5 Crash recovery (`open -> crashed`)

The bridge listens for both `onExit` and `onError` (`errorsAreFatal: true`). A `null` or exit message
while `closing` after a confirmation is expected; anything else is unexpected. On an unexpected end:

* pointers are cleared, `workerCrashed = true`, `teardownConfirmed` stays `false`;
* every pending request fails with `TwitchException('worker_crashed')` (fail-fast, never hangs);
* `TwitchClient` stops the poll timer, resets `_ready`, `_restored` and the chat session, emits
  `TwitchEvent('worker', error: 'worker_crashed')` and a synthetic `ChatSessionEvent(state: 'closed',
  detail: 'worker_crashed')` if chat was active; its public broadcast streams stay open;
* **the crashed worker's native handle is leaked on purpose.** Only the worker may call `ftw_close`,
  and it is gone. The leaked core keeps running unpolled until the process ends, so
  `teardownConfirmed` stays `false` for the client for good. A follow-up could add a supervised
  `ftw_close` from another isolate once the worker is known dead; it is not done here.
* `initialize()` after a crash spawns a **new bridge**: new worker isolate, new native handle, new
  worker id, generation counter back at 0 (the core also starts at 0), and no callback of the old one.

The error text of a crashed isolate is dropped; it can carry request data.

Diagnostics on `TwitchClient`: `bridgeState`, `closeTimedOut`, `teardownConfirmed`, `workerCrashed`,
`whenWorkerTerminated`, `workerExitedCleanly`, `workerId`. `debugTerminateWorkerForTest()` is
test-only: it forcefully terminates the worker isolate without calling `close()`.

## 3. `unsafe` audit inventory (`native/fushi_twitch/src/**`)

Crate-level lints (`src/lib.rs`): `#![deny(unsafe_op_in_unsafe_fn)]`,
`#![deny(clippy::undocumented_unsafe_blocks)]`, `#![deny(clippy::multiple_unsafe_ops_per_block)]`.
Every `unsafe` block carries a `// SAFETY:` comment and holds exactly one unsafe operation. CI runs
clippy with `-D warnings` for default features and for `--features ffi-audit`.

| # | Location | Operation | Invariant relied on | Violation cannot be reached from safe Rust? |
|---|---|---|---|---|
| 1 | `ftw_open`, `ftw_cancel` | `#[unsafe(no_mangle)]` only (no unsafe operation) | Exported names are unique. | The six-symbol gate in `verify_release_artifact.py` fails on any collision or extra export. |
| 2 | `ftw_call` | `&*worker` | Non-null (checked), from `ftw_open`, not closed (caller contract). Only a shared reference is formed. | No: contract with the caller (section 1.2). |
| 3 | `ftw_call` | `CStr::from_ptr(input)` | Non-null (checked), NUL-terminated, readable, not mutated during the call. Bytes are only read. | No: contract with the caller. |
| 4 | `ftw_poll_events` | `&*worker` | As 2. | No: contract with the caller. |
| 5 | `ftw_free` | `CString::from_raw(value)` | Non-null (checked); produced by `CString::into_raw` in `into_c`; freed once. | No: double free is UB (contract). |
| 6 | `ftw_close` | `&*worker` | Non-null (checked); from `ftw_open`; shared reference so threads still inside keep valid access while the worker drains. | No: contract. |
| 7 | `ftw_close` | `Box::from_raw(worker)` | Unique owner: quiescent (nothing in flight, new work refused) and closed once. If not quiescent the worker is leaked instead. | No: contract; the leak path removes the race the library *can* see. |
| 8 | `src/lib.rs` `#[cfg(test)]` | `unsafe impl Send/Sync for Handle` | The pointer is only used through the thread-safe ABI. | Test code only. |
| 9 | `src/lib.rs` `#[cfg(test)]` helpers and tests | calls to the six ABI functions, `CStr::from_ptr`, `&*ptr` in the test `Handle` | Handles come from `ftw_open` and are closed once by `Handle::drop`. | Test code only; not in the shipped library. |

Test and fuzz code with `unsafe` (not part of the artifact): `tests/abi_safety.rs` (the same ABI
calls plus a `Send/Sync` wrapper), `tests/miri_abi.rs` (null-path calls, `CString::into_raw` round
trips), `fuzz/fuzz_targets/fuzz_call_json.rs` (`ftw_call`/`ftw_free` on one leaked worker).

Not `unsafe`, but part of the same argument:

* `catch_unwind` + `AssertUnwindSafe` around every ABI body: a panic in a command becomes an
  `internal` envelope (or null for a poll) instead of unwinding into C. `panic = "unwind"` is set in
  the release profile for that reason.
* `CANCEL: LazyLock<Mutex<HashMap<u64, watch::Sender<u64>>>>`: removing the entry drops the sender and
  wakes every cancellable read.
* Orderings: every lifecycle atomic operation is `SeqCst`; none is relaxed.

## 4. Out-of-band `resyncRequired`

The hub keeps two queues (messages, drop-oldest; retained events, i.e. deletions, clears, notices,
session and health, shed oldest-first). EventSub does **not** replay missed events, so a dropped
deletion or clear cannot be recovered from the stream. Shedding therefore arms a **latch** that lives
outside both queues and cannot itself be shed.

Rules (`src/chat.rs`, `HubState`):

* `shed_retained()` (from `push_retained` and from `reconfigure` when the capacity shrinks) calls
  `arm_resync`. The first loss of a burst opens a new `resync_epoch` (monotonic for the worker's
  life); further losses before delivery only add to `resync_dropped_retained`.
* `is_ready()` is true while a resync or a terminal event is latched, so a poll is never idle while
  one is waiting.
* `poll()` emits the latched `resyncRequired` **first**, then drains the queues, then flushes the
  terminal `closed` event (only after every queued item of that session was delivered, and only if
  `max_events` leaves room). Delivery and reset of the latch happen under one lock.
* `end_session` stores the terminal `closed` event in `terminal_session` instead of the retained
  queue, so no amount of overflow can drop it. A new session discards both latches (the epoch keeps
  counting).
* Event shape: `{type: "resyncRequired", sessionId: "chat-<generation>", generation, epoch,
  reason: "retained_overflow", droppedRetained, replaySupported: false}`. Metrics gain `resyncEpochs`
  and `resyncRequired`. Unicode offsets and grapheme truncation of messages are untouched.
* Dart: `TwitchClient.chatResyncs` (`Stream<ChatResyncEvent>`), emitted only when the event's
  `sessionId` equals the active session (otherwise `staleEventsDropped` grows), closed at `dispose()`.

### 4.1 Recovery policy (what the application does on `ChatResyncEvent`)

1. Treat it as "retained state for this channel may be stale". `replaySupported` is always `false`.
2. Clear unapplied optimistic moderation and pending state for the channel (a delete or ban the UI
   assumed but never saw confirmed).
3. Keep the active EventSub socket when it is healthy; rejoin only if the session reports an error.
4. Refresh authoritative channel and stream metadata through Helix.
5. Show a non-destructive gap indicator in the chat list; never remove messages that were delivered.
6. Never block future delivery: the resync is a signal, not a barrier.

## 5. Verification

### 5.1 Toolchains and tools

| Item | Pinned version | Used by |
|---|---|---|
| Rust (stable) | 1.98.1 | all builds, clippy, tests, loom, stress |
| Rust (nightly) | `nightly-2026-12-14` (`miri`, `rust-src`) | Miri, sanitizers, `cargo-fuzz` |
| loom | 0.7.3 (`[target.'cfg(loom)'.dev-dependencies]` only) | `tests/loom_lifecycle.rs` |
| cargo-fuzz | 0.13.2 | `fuzz/` |
| libfuzzer-sys | 0.4.13 (own crate, own `[workspace]`, own `Cargo.lock`) | `fuzz/` |
| twitch-cli | v1.1.24 | EventSub WebSocket smoke test |
| Flutter | 3.50.0 | Dart tests |

No production dependency was added. `ffi-audit` is a non-default feature that only the validation
workflow builds, in separate target directories. The release scripts (`build_linux_so.sh`,
`build_android_so.sh`, `cargo build --release`) never enable it.

### 5.2 Harnesses and exact commands

Run these in CI. Locally they are heavy; the authoring machine deliberately built nothing.

| Harness | Command (from `native/fushi_twitch` unless noted) | Where it runs |
|---|---|---|
| Format | `cargo fmt --check` | `native-twitch.yml` |
| Clippy, default | `cargo clippy --all-targets --locked -- -D warnings` | `native-twitch.yml`, `twitch-validation.yml` |
| Clippy, audit | `cargo clippy --all-targets --locked --features ffi-audit -- -D warnings` | `twitch-validation.yml` |
| Unit tests | `cargo test --profile quick --locked --lib` | `native-twitch.yml` (Linux, macOS, Windows) |
| ABI harness (no audit ops) | `cargo test --profile quick --locked --test abi_safety` | `native-twitch.yml` |
| ABI harness (audit counters) | `cargo test --profile quick --locked --features ffi-audit --lib --test abi_safety` | `twitch-validation.yml` |
| Loom | `RUSTFLAGS="--cfg loom" cargo test --profile quick --locked --test loom_lifecycle` | `twitch-validation.yml` |
| Miri subset | `MIRIFLAGS=-Zmiri-strict-provenance cargo miri test --locked --test miri_abi` | `twitch-validation.yml` |
| ASan + LSan | `RUSTFLAGS="-Zsanitizer=address" cargo test -Zbuild-std --target x86_64-unknown-linux-gnu --features ffi-audit --lib --test abi_safety` | heavy job |
| TSan | same with `-Zsanitizer=thread` | heavy job |
| C ABI stress | `cargo test --release --locked --features ffi-audit --test abi_safety stress_10k_lifecycle_iterations -- --ignored --nocapture` | heavy job |
| Fuzz | `cargo fuzz run <target> -- -max_total_time=45` for `fuzz_call_json`, `fuzz_eventsub_frame`, `fuzz_hls_playlist`, `fuzz_resolver_input` | heavy job |
| Release gate | `python3 verify_release_artifact.py [--execute] <library>` | `native-twitch.yml` (Linux, macOS, Windows execute; Android static only), heavy job |
| Dart lifecycle | from `packages/fushi_twitch`: `FUSHI_TWITCH_LIBRARY=<lib> dart test -r expanded test/lifecycle_stress_test.dart` | `native-twitch.yml`, heavy job |
| Dart stress, heavy | the same with `FUSHI_TWITCH_STRESS_ITERS=1000`, `FUSHI_TWITCH_AUDIT_BUILD=1` and an audit-built library | heavy job |
| twitch-cli smoke | `twitch event websocket start-server` plus `FUSHI_TWITCH_CLI_WS_URL=ws://127.0.0.1:8080/ws dart test ... --name 'twitch-cli EventSub mock'` | heavy job |

Seeds: every pseudo-random choice derives from `FUSHI_TWITCH_SEED` (decimal or `0x` hex; default
`0x5EEDCAFE20260115`), printed at the start of each harness. Replay a failure by exporting the same
value. `FUSHI_TWITCH_STRESS_ITERS` sets the iteration count (Rust default 10,000; Dart default 100).
The audit leak counters are process-wide, so run the audit-aware Dart stress on its own, not next to
`client_test.dart`.

Audit-only commands (compiled only with `cfg(any(test, feature = "ffi-audit"))`): `__audit_stats`
(`liveWorkers`, `liveCstrings`, `totalOpens`, `totalCloses`, `totalAllocs`, `totalFrees`,
`maxInFlightCalls`, `maxInFlightPolls`, `uncleanDrops`), `__audit_panic` (panic injection) and
`__audit_flood` (saturates the real hub through the ABI so tests need no network). `__test_panic` is
`cfg(test)` only. A release build rejects all four with the generic `command` error, and
`verify_release_artifact.py` also fails a library that contains any of those names, `ffi-audit`, or
the simulated-failure messages.

### 5.3 Scope and limits

* **Miri covers a subset.** It runs `tests/miri_abi.rs`: C-string round trips, the null paths of the
  ABI, the lifecycle gate, the hub (resync, terminal, dedup), the playlist, frame and request-filter
  parsers and grapheme truncation. It does not run `ftw_open` (a Tokio runtime needs epoll and
  clocks, which Miri does not emulate), sockets, TLS, or Dart loading the cdylib.
* **Loom checks the lifecycle gate only** (`src/lifecycle.rs`, included verbatim into the test), not
  Tokio, the hub or the `CANCEL` map. It runs with a preemption bound of 3.
* **Sanitizers** instrument the Rust side. The Dart VM is not instrumented, so a bug on the Dart side
  of the boundary is invisible to them. ASan, LSan and ThreadSanitizer can report false positives
  around thread-local storage and uninstrumented C (ring, system libraries); the logs are uploaded and
  must be read, not just counted.
* **Fuzzing** is time-boxed (45 s per target in CI) and starts from a small seed corpus; it is a
  smoke-level search, not coverage.
* **twitch-cli** supplies the `session_welcome` frame and a WebSocket endpoint; its Helix side is not
  used (a local mock answers the subscription calls). It proves frame compatibility of the welcome
  path only.
* **Android** libraries are verified statically (exports, audit strings, ELF header) on CI. They are
  not executed on hardware: physical arm64 Android validation is **pending**.
* **A leak counter of zero is a statement about the counted resources** (workers, C strings), not
  about all memory.
* **Passing CI is not a proof of memory safety.** It is evidence from specific executions on specific
  platforms. The soundness of the ABI still rests on the caller contract in section 1.

## 6. Results and benchmarks

All entries are placeholders. No number below was measured.

| Check | Result |
|---|---|
| `cargo fmt --check`, clippy (default and `ffi-audit`) | PENDING CI EXECUTION |
| Rust unit tests and `abi_safety` (Linux, macOS, Windows) | PENDING CI EXECUTION |
| `abi_safety` with audit counters | PENDING CI EXECUTION |
| Loom lifecycle model | PENDING CI EXECUTION |
| Miri subset | PENDING CI EXECUTION |
| ASan + LSan, TSan | PENDING CI EXECUTION |
| C ABI stress, 10,000 iterations | PENDING CI EXECUTION |
| Dart lifecycle tests and 1,000-cycle stress | PENDING CI EXECUTION |
| Fuzz, four targets | PENDING CI EXECUTION |
| twitch-cli EventSub smoke test | PENDING CI EXECUTION |
| `verify_release_artifact.py` on Linux, macOS, Windows (executed) and Android (static) | PENDING CI EXECUTION |
| Physical Android arm64 run | PENDING (hardware) |
| Milestone 1.5b: Criterion benchmarks, Dart-to-Rust FFI throughput, polling-interval study, memory profile | PENDING (Milestone 1.5b, not started) |

## 7. Known limitations and follow-ups

* A crashed worker's native handle is leaked for the rest of the process (section 2.5).
* A command that ignores cancellation delays `ftw_close` until it returns; `dispose()` reports that
  honestly instead of waiting.
* `ftw_close` that finds an operation still running after `CLOSE_GRACE` leaks the worker rather than
  freeing it (counted as `unclean_drops` in audit builds).
* The first clippy run with `-D warnings` over this crate is expected to need fixes in code older
  than this milestone.
