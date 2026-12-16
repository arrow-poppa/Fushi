# Twitch native client: FFI safety, lifecycle and validation (Milestone 1.5a)

Scope: `native/fushi_twitch` (Rust C ABI) and `packages/fushi_twitch` (pure-Dart `dart:ffi` bridge).
This page is the contract between the two sides, the audit trail for every `unsafe` block, and the
list of what is checked, how, and what is **not** proven. It describes the state after the
independent-audit remediation (opaque handle registry, strict Dart shutdown confirmation, crash
reaper, isolated loom crate, a scoped TSan suppression) **and** the final hardening batch that
followed it: the handle is opened on the main isolate before the worker is spawned (no pre-hello
leak, spawn failures are reclaimed), runtime teardown is counted honestly, handle tokens never wrap,
and the Dart client tracks retired bridges in a bounded list.

> **Evidence status.** Everything below was implemented under a compile-in-CI-only rule: no
> `cargo build/test/clippy`, `flutter test` or `dart analyze` was run on the authoring machine. All
> **Linux, Windows, macOS arm64**, Android static-ABI, audit, Miri, loom, ASan/LSan, TSan (with the
> single documented suppression in section 5.3), 10k/50-cycle stress, fuzz, and `twitch-cli` suites
> are **VERIFIED ON CI**:
> * Commit `d179449b3d`: `native-twitch.yml` [run `49433697877`](https://github.com/arrow-poppa/Fushi/actions/runs/49433697877)
>   and `twitch-validation.yml` [run `49433706072`](https://github.com/arrow-poppa/Fushi/actions/runs/49433706072)
>   (seed `0x5EEDCAFE20260115`, section 6).
> * Commit `6761044049`: `native-twitch.yml` [run `49447699703`](https://github.com/arrow-poppa/Fushi/actions/runs/49447699703)
>   passed 5/5 jobs including `native (macos)` (`152213182916`, resolving the earlier macOS runner
>   capacity outage).
>
> Only **physical Android arm64** hardware execution remains **PENDING** (deferred to Milestone 4).
> Passing CI is evidence, not a proof of memory safety (section 5.3).

Milestone 1.5b (Criterion, main-isolate `ftw_open`, registry contention, and isolated A / B / B2 / C
transport benchmarks) is **VERIFIED ON CI** in [`twitch-ffi-benchmarks.md`](twitch-ffi-benchmarks.md),
selecting **Variant B2** (coalesced `DartPort` + `FTB1` compact binary codec) for promotion in
**Milestone 1.5c** (next, before Milestone 2) while preserving all guarantees on this page.

## 1. ABI contract and ownership

Exactly six symbols are exported, and `native/fushi_twitch/verify_release_artifact.py` fails any
library that exports fewer, more, or any audit symbol.

| Symbol | Ownership | Pointer requirements | Null behaviour | Recoverable misuse | Undefined behaviour |
|---|---|---|---|---|---|
| `ftw_open() -> *mut Worker` | Returns an **opaque handle token** (a non-zero integer without provenance, minted with `without_provenance_mut`, allocated monotonically and **never reused or wrapped** for the life of the process); the registry owns the `Arc<Worker>` behind it until `ftw_close`. | None: the value is never dereferenced, so alignment and validity do not apply. Dart keeps it as an address. | Returns **null** when the runtime or core cannot be built, and (fail closed, theoretical) when the token space is exhausted. There is no error channel before a worker exists. | Calling it repeatedly (each call is independent). | None for the caller. |
| `ftw_call(worker, input) -> *mut c_char` | The returned `CString` is owned by the caller until `ftw_free`. `input` stays owned by the caller. | `worker` may be **any value**: it is only looked up in the registry. `input` must be NUL-terminated, readable, and unmodified for the duration of the call. | `worker == null` or `input == null` returns a **heap error envelope** `{"error":"invalid_request"}`. The caller must free it. | Non-JSON or invalid UTF-8 inside a valid buffer (`invalid_request`), input over 8 MiB (`size`), a closing, closed, repeated or made-up `worker` (`closed`), a panic in a command (`internal`). | `input` not NUL-terminated or unreadable; freeing the reply twice or with another allocator. |
| `ftw_poll_events(worker, max_events) -> *mut c_char` | Same as `ftw_call`: owned by the caller until `ftw_free`. | Same `worker` rules (any value). May run on a different thread than `ftw_call`, also while another thread closes the worker. | `worker == null`, a closing, closed or made-up worker and a contained panic return **null**, not an envelope. | Polling a closing or closed worker (null). | Freeing the reply twice or with another allocator. |
| `ftw_cancel(id, generation)` | No pointers. | None. | Not applicable. | Any `id`, from any thread; an unknown or closed id is a no-op. | None. |
| `ftw_free(ptr)` | Takes ownership of a string returned by `ftw_call` or `ftw_poll_events`. | `ptr` must be null or such a pointer, not yet freed. | `null` is a no-op, so a possibly-null poll result may be freed unconditionally. | None. | Freeing a foreign pointer or the same pointer twice. |
| `ftw_close(worker)` | Removes the registry entry and releases its reference; the worker is torn down when the last reference (an operation still inside it) goes away. | `worker` may be **any value**. Calls and polls admitted earlier are waited for, together with the references they hold, for up to `CLOSE_GRACE` (2 s). | `null` is a no-op. | Closing a closed, repeated, concurrently closed or made-up handle (no-op); closing while calls that started earlier are still running (waited for, then returns; the late operation finishes the teardown). | None. |

### 1.1 The null asymmetry is deliberate

`ftw_call` always has an error channel, so a null argument is reported as a normal envelope and
`ftw_call` never returns null unless the allocation itself failed. `ftw_poll_events` has no error to
report: an empty or closing hub is a normal state, and the Dart poller maps `null` to "stop polling".
`ftw_free(null)` being a no-op lets both be released with one code path. The harnesses pin all three
behaviours (`tests/abi_safety.rs`, `tests/miri_abi.rs`, `verify_release_artifact.py --execute`).

### 1.2 What the library cannot detect

Only two caller preconditions are left, both about *buffers*: an `input` that is not a valid
NUL-terminated string readable for the whole call, and a string that is freed twice or was not
allocated by this library. Both are inherent to a C string API and cannot be checked in process.

Worker handles are no longer a precondition. Before the registry, a stale handle was a dangling `Box`
pointer: a call that started after `ftw_close` was entered, a second `ftw_close`, or a made-up pointer
was a use after free that no in-process check could see (the allocation might be gone when the
lifecycle word was read). A handle is now an integer token that every entry point resolves in a
process-wide `RwLock<HashMap<usize, Arc<Worker>>>` *before* it touches anything: an unknown token (never
issued, already closed, closed concurrently) answers `closed` / `null` / no-op as data. A call or poll
clones the `Arc` out of the registry and holds it for its whole duration, so `ftw_close` can remove the
entry at any time without freeing memory under a running operation.

## 2. Lifecycle and handle ownership

### 2.1 Rust: registry, `Open -> Closing -> Closed`

```mermaid
stateDiagram-v2
    [*] --> Open: ftw_open (token registered)
    Open --> Closing: ftw_close (token unregistered) / Drop begins (CAS)
    Closing --> Closing: calls and polls refused (closed / null)
    Closing --> Closed: last Arc released, runtime shut down
    Closed --> [*]: Worker dropped
    Closing --> Closing: operation still running after CLOSE_GRACE: ftw_close returns, unclean_drops += 1, the operation finishes the teardown
```

* `src/lib.rs` owns `static WORKERS: LazyLock<RwLock<HashMap<usize, Arc<Worker>>>>` and
  `static NEXT_HANDLE: AtomicUsize` (starts at 1; `0` is the null handle). `register_worker` first
  takes its token from `allocate_token_from(&NEXT_HANDLE)`, which is a `fetch_update` with
  `checked_add(1)`: the counter only moves forward and, once it reaches `usize::MAX`, answers `None`
  **forever** instead of wrapping to `0` (the null handle) or to a token that a long-closed worker
  once had. The token is taken *before* the registry lock, so a refused registration drops its worker
  outside the lock. With a token, `register_worker` wraps the worker in an `Arc`, takes the write lock,
  inserts it and returns `std::ptr::without_provenance_mut::<Worker>(token)`. When no token is left
  it **fails closed**: the worker is dropped (its runtime is shut down and counted, its `CANCEL` entry
  is removed, it is never counted as open) and `ftw_open` returns null. Because tokens are never
  reused, the former "skip a token that is still present" probe is gone. Helpers: `lookup_worker`
  (null returns `None` before any lock; otherwise read lock and clone the `Arc`) and `remove_worker`
  (null returns `None`; otherwise write lock and remove; a successful removal is the *invalidation*
  of the handle). Lock poisoning is ignored on purpose (`unwrap_or_else(PoisonError::into_inner)`):
  the map is always consistent. Unit tests: `allocate_token_from(&AtomicUsize::new(usize::MAX - 1))`
  yields `Some(usize::MAX - 1)` and then `None` for good, and a registration with an exhausted
  counter returns null and leaves no `CANCEL` entry behind.
* `src/lifecycle.rs` keeps the state (low two bits: `OPEN=0`, `CLOSING=1`, `CLOSED=2`) **and** the
  total in-flight operation count (`<< 2`) in one `AtomicUsize`. Admission is one `fetch_add` and
  `Open -> Closing` is a compare-and-swap loop on the same word, so there is no window between "check
  the state" and "count myself in". Two separate atomics (an `AtomicU8` state plus counters) would
  need a store-buffering argument (a `SeqCst` fence pair) that loom only approximates; the single word
  needs none. Separate `calls` / `polls` counters exist for diagnostics only. This deviates from the
  literal "AtomicU8 plus two AtomicUsize" layout on purpose.
* `InFlightGuard` releases its slot in `Drop`, so a panic unwinding through a command cannot leak a
  slot (unit test and loom model). In `ftw_call` / `ftw_poll_events` the `Arc<Worker>` is declared
  before the guard, so the slot is released first and the reference last.
* `ftw_close(handle)`: `remove_worker` (from this instant no new reference can exist, so the strong
  count only decreases), then `start_closing` (begin closing, drop the `CANCEL` sender to wake every
  in-flight cancellable read, shut down chat and resolvers; idempotent), then wait **within one
  `CLOSE_GRACE` deadline** for both `in_flight() == 0` and `Arc::strong_count == 1`. Then the
  reference is dropped.
  * Normal case: that was the last reference and `Worker::drop` runs synchronously inside
    `ftw_close`.
  * Grace expired (an operation is stuck): `audit::unclean_drop()` is counted, the reference is
    **still dropped** and `ftw_close` returns. Nothing is leaked and nothing is freed under the slow
    operation: when it returns it drops its own `Arc`, the worker tears down on that thread, and
    `Worker::drop` calls `audit::closed()` (so `liveWorkers` returns to its baseline; only
    `uncleanDrops` remembers the late teardown).
* `Worker::drop` runs when the last reference goes away: it repeats `start_closing` idempotently, shuts
  the runtime down and finishes the gate. A Tokio runtime must not be dropped or blocked on inside an
  async context, and the last reference may be released from one, so when
  `Handle::try_current()` succeeds the `shutdown_timeout(CLOSE_GRACE)` is handed to a short-lived
  `fushi-twitch-rt-drop` thread that is not joined (falling back to `shutdown_background` if no thread
  can be spawned); otherwise it is a plain synchronous `shutdown_timeout`. It only calls
  `audit::closed()` for a worker that `register_worker` counted as open (`Worker.registered`), so a
  worker that was refused a token cannot unbalance the counters.

#### 2.1.1 Honest runtime teardown accounting

Returning from `Runtime::shutdown_timeout(grace)` (or from `shutdown_background()`) is **not** proof
that a runtime is gone: `shutdown_timeout` returns both when everything stopped and when the grace ran
out with tasks or blocking threads still alive, and `shutdown_background` returns without waiting for
anything. The audit build therefore counts runtime *threads* instead of trusting the call:
`Worker::new` installs `on_thread_start` / `on_thread_stop` hooks on its runtime that move a
per-worker gauge and the process-wide `liveRuntimeThreads` (audit builds wait, bounded, until the two
worker threads are counted, so the gauges are exact from the first reading; a production build
compiles all of it to nothing). Each shutdown then gets one verdict (`Shutdown`):

| Verdict | When | Counters |
|---|---|---|
| `Completed` | `shutdown_timeout(grace)` returned **inside** `grace` and every runtime thread of that worker is stopped (a bounded settle of up to 150 ms polls the gauge) | `totalRuntimeShutdownCompleted` |
| `Unconfirmed` | the call took the whole grace, or a runtime thread was still alive afterwards | `totalRuntimeShutdownUnconfirmed` |
| `Background` | `shutdown_background()` was the only option (no offload thread could be spawned) | `backgroundRuntimeDrops` **and** `totalRuntimeShutdownUnconfirmed`, never `Completed` |

The stages of one worker are separately observable through `__audit_stats` (names as in the JSON):
`registeredHandles` (current registry size) and `totalInvalidations` (handles removed by `ftw_close`);
`drainingWorkers` (`liveWorkers - registeredHandles`: removed from the registry but not torn down,
because an admitted operation still holds the worker); `totalRuntimesBuilt`;
`totalRuntimeShutdownRequested` (`Worker::drop` asked the runtime to stop); then `Completed` or
`Unconfirmed`/`Background`; and `liveRuntimeThreads`. Every requested shutdown ends in exactly one
verdict, which `abi_safety` asserts for every audited scenario. `tests/abi_safety.rs` also pins the
three lifecycle stages explicitly with a non-cancellable `oauth_device_start` held by a local socket:
while the call runs after `ftw_close` removed the handle, `registeredHandles` has dropped,
`ftw_call` answers `closed`, `drainingWorkers` and `liveRuntimeThreads` are above the baseline and no
shutdown has been requested; once the call returns, everything is back at the baseline, the shutdown was
requested and completed once, and `Unconfirmed` did not move. The outcome-to-counter mapping and the
"busy past a short grace is `Unconfirmed`, never `Completed`" case are unit-tested on private
`ShutdownCounters` instances so parallel tests cannot disturb them.

### 2.2 Dart: `BridgeLifecycleState`

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> starting: start() (ftw_open on the main isolate, then Isolate.spawn)
    starting --> open: hello (the worker's SendPort) + init abi == 1
    starting --> closed: library or ftw_open failed (nothing to close), or Isolate.spawn failed and the handle was reclaimed
    starting --> crashed: worker dies before its hello (also paused at its first instruction)
    starting --> closing: close() before init completed (the hello's worker is told to close)
    open --> closing: close() / dispose()
    closing --> closed: worker confirmed ftw_close AND its isolate exited
    closing --> closing: grace expired (closeTimedOut = true), late confirmation or exit still honoured
    open --> crashed: worker isolate exits or errors unexpectedly
    closing --> crashed: worker dies before confirming
    idle --> closed: close() without a handle
    closed --> [*]
    crashed --> [*]: initialize() starts a new bridge
```

### 2.3 Who owns the handle

| Isolate | May call | Must not |
|---|---|---|
| Main isolate | `ftw_open` (once per bridge, in `start()`, **before** the worker is spawned), `ftw_poll_events` and `ftw_free` (for poll results) on the **borrowed** address, only while the state is `open`; `ftw_cancel` by id | `ftw_close` while a worker lives, any call after `close()` started. |
| Worker isolate | `ftw_call`, `ftw_free` (for its replies), `ftw_close` on the token it was given | Anything else touches the handle's lifetime while it lives. It never opens a handle. |
| Reaper isolate (`Isolate.run`) | `ftw_close` on the token of a worker that is **already gone** (section 2.5), or of a handle whose worker could never be spawned; nothing else | Running while the worker isolate may still be alive. |

* `_Bridge.close()` clears `_handle`, `_poll`, `_sender`, `_signal` and `_id` first. That **blocks use**
  (no new call, no new poll); it never authorizes freeing and never hides a leak. While the worker
  lives, the only thing that releases the handle is `ftw_close` in the worker, answered by an explicit
  confirmation message after the call returned. If `ftw_close` throws, nothing is confirmed.
* The state becomes `closed` (and `teardownConfirmed` becomes `true`) only when **both** proofs are in:
  the confirmation (`ftw_closed`) **and** the isolate exit. Either may arrive first, also after a
  timeout. `close()` waits for both within one `closeGrace` budget.
* **Pre-hello ownership.** `start()` resolves all six entry points (so a library that lacks one is
  rejected before a handle exists), calls `ftw_open()` **on the main isolate** and records
  `_openedHandleAddress = handle.address` synchronously, before anything awaits and before any
  isolate exists. `ftw_open` is a registry insert plus a runtime build, not a blocking operation; its
  main-isolate latency is a Milestone 1.5b measurement (section 6.2). The address, not the worker's
  hello, is what a close, a crash or the reaper relies on, so there is **no window** in which a handle
  exists and nobody knows it. `_poll`, `_free` and `_signal` are cached at that point, while
  `_handle` stays null until the state is `open`, so `poll()` can never run while `starting`.
  The worker receives `(SendPort, library path, handle address)`, looks up `ftw_call`, `ftw_free` and
  `ftw_close`, and its hello is just its own `SendPort`.
* **Spawn failure.** If `Isolate.spawn` throws (or the test hook injects that), no worker exists to
  close the handle, so `start()` consumes `_openedHandleAddress`, reclaims it off the UI isolate with
  `_reapInIsolate` (and, only when even a throw-away isolate cannot be started, with a direct
  `ftw_close` of that never-used, idle handle, which returns at once), then settles the bridge as
  `closed` with `_confirmed = reclaimed` and `_exited = true`, releases the port, fails pending work
  with `closed`, completes the teardown and termination futures and throws `native`. Nothing is
  leaked, and `teardownConfirmed` is `true` exactly when the reclamation succeeded.
* A worker that cannot even start listening (library or lookup failure before `input.listen`) exits
  **without** sending `ftw_closed`. The bridge observes an unconfirmed exit and reaps the handle it
  opened, idempotently, like after any crash; the start fails with `worker_crashed`.
* `_closeRequested` / `_closeSent` make the close request go out exactly once whichever of `start()`
  and `close()` sees the hello first. `start()` re-checks `_closeRequested` right after the hello and
  again after `init`, so a close that raced the start wins and no id is published for a handle that is
  being torn down.
* Polling is synchronous on the main isolate, so a poll can never be in flight while `close()` runs.
* None of the lookups is `isLeaf`: a leaf call cannot be interrupted at a safepoint and `ftw_call`
  can run for seconds. `test/lifecycle_stress_test.dart` fails if `isLeaf: true` ever appears in
  `bridge.dart`.
* `close()` / `dispose()` are idempotent: concurrent and repeated calls share one future.

### 2.4 Why a timeout never masks a leak or frees early

`close()` waits at most `closeGrace` (default 5 s; `TwitchClient(closeGrace: ...)`) for the
confirmation and the exit together. If the worker is stuck inside a native call that ignores
cancellation (credential exchanges are deliberately not cancellable), the close message waits in its
mailbox behind that call. On timeout the bridge:

1. sets `closeTimedOut = true` and keeps `teardownConfirmed == false`;
2. stays in `closing` (it never claims `closed`) and keeps its port open;
3. fails the pending requests with `closed` so no caller hangs;
4. emits `TwitchEvent('worker', loading: false, error: 'close_timeout')`;
5. returns, so `dispose()` is bounded (about twice `closeGrace`: once for the last running command,
   once for the worker).

When the call finally returns, the worker handles the queued close, calls `ftw_close`, sends the
confirmation, and exits: the state becomes `closed`, `teardownConfirmed` becomes `true`, and
`closeTimedOut` stays `true`. Nothing is freed from another isolate in between. A `close()` that
times out while still `starting` behaves the same way: the late hello makes `start()` send the close
request, and the worker closes the handle it had just opened.

### 2.5 Crash recovery (`open -> crashed`) and the reaper

The bridge listens for both `onExit` and `onError` (`errorsAreFatal: true`). A `null` or exit message
while `closing` after a confirmation is expected; anything else is unexpected. On an unexpected end:

* the native side is cancelled cooperatively (`ftw_cancel` on the saved worker id with a bumped
  generation), pointers are cleared, `workerCrashed = true`, `teardownConfirmed` stays `false`;
* every pending request fails with `TwitchException('worker_crashed')` (fail-fast, never hangs);
* `TwitchClient` stops the poll timer, resets `_ready`, `_restored` and the chat session, emits
  `TwitchEvent('worker', error: 'worker_crashed')` and a synthetic `ChatSessionEvent(state: 'closed',
  detail: 'worker_crashed')` if chat was active; its public broadcast streams stay open;
* the bridge keeps its port open until the **exit** is observed (also after `onError`, which can
  arrive first). Only then is the worker known to hold no native frame, and, if it never confirmed
  `ftw_close` and the bridge had opened a handle (always: `start()` records it before the spawn), the
  **reaper** runs: `Isolate.run` opens the
  library in a throw-away isolate and calls `ftw_close` on that integer token, off the UI isolate.
  This is sound because of the registry: a token is only a number, and closing a token that is already
  closed (or never existed) is a no-op, so reaping a worker that had in fact closed is harmless.
  The reaper never runs while the worker may still be alive.
* The result is reported separately and never masks the crash: `crashReclaimed` (per bridge and on
  `TwitchClient`) is `true` once the handle was closed, while `workerCrashed` stays `true`,
  `teardownConfirmed` stays `false` (nobody confirmed anything) and `workerExitedCleanly` is `false`.
  `whenWorkerTerminated` completes after the reaper finished. `TwitchClient` accounts for every crashed
  bridge (settled ones in sticky counters, unsettled ones in the bounded in-flight list, section 2.6), so
  `crashReclaimed` is `true` only if **every** crashed bridge was reclaimed and is `false` when nothing
  crashed.
* In audit builds the effect is observable: after a crash, recovery and `dispose()`, `liveWorkers` and
  `uncleanDrops` return to their baseline (`test/lifecycle_stress_test.dart`), and the dead worker's
  EventSub socket is closed.
* **The pre-hello window is eliminated.** Before the final hardening batch the worker opened the handle
  and the bridge learned its address from the hello, so a worker that died between `ftw_open`
  returning and the hello being sent leaked a handle nobody knew. Now `ftw_open` runs on the main
  isolate before the spawn (section 2.3): a worker killed at its very first instruction (the test
  spawns it `paused: true` and kills it before `_worker` runs a line), or one that never starts, is
  reaped like any other unconfirmed exit, `initialize()` fails with `worker_crashed`, `workerCrashed`
  and `crashReclaimed` are `true` and `teardownConfirmed` stays `false`.
* `initialize()` after a crash spawns a **new bridge**: new worker isolate, new native handle, new
  worker id, generation counter back at 0 (the core also starts at 0), and no callback of the old one.

The error text of a crashed isolate is dropped; it can carry request data.

### 2.6 Bounded retirement of bridges

A bridge that is replaced (after a crash, a failed start, or a close that timed out) may still own a
native runtime and an isolate until its teardown settles, so `TwitchClient` must not keep an unbounded
number of them. `TwitchClient` therefore keeps:

* `static const int maxInFlightRetired = 16` and `final _inFlightRetired = <_Bridge>[]`: only retired
  bridges whose worker has **not terminated** yet (a hung close, or a crash whose handle is still being
  reclaimed). `_retire` skips an `idle` bridge, folds `closeTimedOut`, and folds a bridge that already
  terminated straight into the sticky counters; otherwise it appends it and, when its
  `whenWorkerTerminated` completes, removes and folds it.
* sticky O(1) state: `_everTimedOut`, `_crashCount`, `_reclaimedCrashCount`,
  `_unreclaimedCrashCount`, `_anyUnconfirmedTeardown`, `_overflowedRetiredCount`. `_foldSettled`
  records what a settled bridge proved (crash, whether it was reclaimed, whether its teardown was
  confirmed), so the diagnostics stay honest for the life of the client without keeping the bridge.
  A bridge sits in exactly one place (folded, in the list, or current), so nothing is counted twice.
* **Fail closed at the cap.** `initialize()` throws `TwitchException('busy')` before it replaces the
  bridge or opens a handle when `_inFlightRetired.length >= maxInFlightRetired`; hung teardowns cannot
  pile up runtimes and isolates, and the client recovers by itself when they finish. If the list is
  nevertheless full when a bridge must be retired (only reachable when teardowns hang), the oldest
  entry is folded **conservatively** (unconfirmed, and an unreclaimed crash if it crashed) and
  `overflowedRetiredBridges` counts it; it is never reported as healthy.

Diagnostics on `TwitchClient`: `bridgeState`, `closeTimedOut`, `teardownConfirmed`, `workerCrashed`,
`crashCount`, `reclaimedCrashCount`, `crashReclaimed`, `pendingRetiredBridges`,
`overflowedRetiredBridges`, `whenWorkerTerminated`, `workerExitedCleanly`, `workerId`.
Test-only hooks: `debugTerminateWorkerForTest()` (forcefully terminates the worker isolate, while it is
`starting` or `open`, without calling `close()`), `debugCloseBridgeForTest()` (closes the bridge
outside the command queue, to race `initialize`), `debugPauseNextWorkerBeforeHelloForTest()` (spawns
the next worker `paused: true` so it can be killed before it ran a line),
`debugFailNextSpawnForTest()` (makes the next `Isolate.spawn` fail after the handle was opened) and
`debugWaitForWorkerSpawnedForTest()` (completes once that isolate exists).

## 3. `unsafe` audit inventory (`native/fushi_twitch/src/**`)

Crate-level lints (`src/lib.rs`): `#![deny(unsafe_op_in_unsafe_fn)]`,
`#![deny(clippy::undocumented_unsafe_blocks)]`, `#![deny(clippy::multiple_unsafe_ops_per_block)]`.
Every `unsafe` block carries a `// SAFETY:` comment and holds exactly one unsafe operation. CI runs
clippy with `-D warnings` for default features and for `--features ffi-audit`.

| # | Location | Operation | Invariant relied on | Violation cannot be reached from safe Rust? |
|---|---|---|---|---|
| 1 | `ftw_open`, `ftw_cancel` | `#[unsafe(no_mangle)]` only (no unsafe operation) | Exported names are unique. | The six-symbol gate in `verify_release_artifact.py` fails on any collision or extra export. |
| 2 | `ftw_call` | `CStr::from_ptr(input)` | Non-null (checked), NUL-terminated, readable, not mutated during the call. Bytes are only read. | No: contract with the caller. |
| 3 | `ftw_free` | `CString::from_raw(value)` | Non-null (checked); produced by `CString::into_raw` in `into_c`; freed once. | No: double free is UB (contract). |
| 4 | `src/lib.rs` `#[cfg(test)]` | `unsafe impl Send/Sync for Handle` | The handle is an integer token that is only used through the thread-safe ABI. | Test code only. |
| 5 | `src/lib.rs` `#[cfg(test)]` helpers and tests | calls to the six ABI functions, `CStr::from_ptr` | Handles come from `ftw_open`; closing is idempotent. | Test code only; not in the shipped library. |

The shipped library therefore has **two** `unsafe` blocks (rows 2 and 3, both about C strings). The
worker handle path has none: the former `&*worker` and `Box::from_raw` (and the leak branch that
protected the latter) were replaced by the registry (section 2.1), and the `unsafe extern "C"`
signatures stay only to keep the exported ABI and its call sites unchanged. `ftw_free`, `ftw_close` and
the others still wrap their bodies in `catch_unwind`.

Test and fuzz code with `unsafe` (not part of the artifact): `tests/abi_safety.rs` (the same ABI
calls plus a `Send/Sync` wrapper), `tests/miri_abi.rs` (null-path calls, made-up tokens built with
`without_provenance`, `CString::into_raw` round trips), `fuzz/fuzz_targets/fuzz_call_json.rs`
(`ftw_call`/`ftw_free` on one leaked worker).

Not `unsafe`, but part of the same argument:

* `catch_unwind` + `AssertUnwindSafe` around every ABI body: a panic in a command becomes an
  `internal` envelope (or null for a poll) instead of unwinding into C. `panic = "unwind"` is set in
  the release profile for that reason.
* `CANCEL: LazyLock<Mutex<HashMap<u64, watch::Sender<u64>>>>`: removing the entry drops the sender and
  wakes every cancellable read.
* `WORKERS: LazyLock<RwLock<HashMap<usize, Arc<Worker>>>>`: the handle registry (section 2.1).
  `NEXT_HANDLE` advances with a `SeqCst` `fetch_update` + `checked_add`, so a token is unique because
  it is never handed out twice, not because of a re-check under the lock.
* Orderings: every atomic operation of the lifecycle gate (`src/lifecycle.rs`), the token counter and
  the audit counters is `SeqCst`; none is relaxed. The only relaxed atomic is the worker id counter
  (`NEXT_WORKER`).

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
| loom | 0.7.3, only in the standalone `native/fushi_twitch/loom_check` crate (own `[workspace]`, own `Cargo.lock`); not a dependency of `fushi_twitch`, so it is absent from the production `Cargo.lock` | `loom_check/tests/loom_lifecycle.rs` |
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
| Loom (isolated crate) | from `native/fushi_twitch/loom_check`: `RUSTFLAGS="--cfg loom" cargo test --release --locked --test loom_lifecycle -- --nocapture` | `twitch-validation.yml` |
| Miri subset | `MIRIFLAGS=-Zmiri-strict-provenance cargo miri test --locked --test miri_abi` | `twitch-validation.yml` |
| ASan + LSan | `RUSTFLAGS="-Zsanitizer=address -Cforce-frame-pointers=yes" cargo test -Zbuild-std --target x86_64-unknown-linux-gnu --features ffi-audit --lib`, then the same with `--test abi_safety` (two invocations, two logs) | heavy job |
| TSan | the same two invocations with `-Zsanitizer=thread` and `TSAN_OPTIONS="halt_on_error=1:second_deadlock_stack=1:suppressions=$PWD/tsan.supp:print_suppressions=1"` | heavy job |
| C ABI stress | `cargo test --release --locked --features ffi-audit --test abi_safety stress_10k_lifecycle_iterations -- --ignored --nocapture` | heavy job |
| Fuzz | `cargo fuzz run --target x86_64-unknown-linux-gnu <target> -- -max_total_time=45` for `fuzz_call_json`, `fuzz_eventsub_frame`, `fuzz_hls_playlist`, `fuzz_resolver_input` (the explicit target matters: the prebuilt `cargo-fuzz` binary is musl-hosted and would otherwise build for musl) | heavy job |
| Release gate | `python3 verify_release_artifact.py [--execute] <library>` | `native-twitch.yml` (Linux, macOS, Windows execute; Android static only), heavy job |
| Dart lifecycle | from `packages/fushi_twitch`: `FUSHI_TWITCH_LIBRARY=<lib> dart test -r expanded test/lifecycle_stress_test.dart` | `native-twitch.yml`, heavy job |
| Dart stress, heavy | the same with `FUSHI_TWITCH_STRESS_ITERS=1000`, `FUSHI_TWITCH_CRASH_STRESS_ITERS=50`, `FUSHI_TWITCH_AUDIT_BUILD=1` and an audit-built library | heavy job |
| twitch-cli smoke | `twitch event websocket start-server` plus `FUSHI_TWITCH_CLI_WS_URL=ws://127.0.0.1:8080/ws dart test ... --name 'twitch-cli EventSub mock'` | heavy job |

Seeds: every pseudo-random choice derives from `FUSHI_TWITCH_SEED` (decimal or `0x` hex; default
`0x5EEDCAFE20260115`), printed at the start of each harness. Replay a failure by exporting the same
value. `FUSHI_TWITCH_STRESS_ITERS` sets the iteration count (Rust default 10,000; Dart default 100);
`FUSHI_TWITCH_CRASH_STRESS_ITERS` sets the cycles of the Dart crash stress (default 20, 50 with an audit
build).
The audit leak counters are process-wide, so run the audit-aware Dart stress on its own, not next to
`client_test.dart`.

Audit-only commands (compiled only with `cfg(any(test, feature = "ffi-audit"))`): `__audit_stats`
(`liveWorkers`, `liveCstrings`, `totalOpens`, `totalCloses`, `totalAllocs`, `totalFrees`,
`maxInFlightCalls`, `maxInFlightPolls`, `uncleanDrops`, and the lifecycle counters of section 2.1.1:
`registeredHandles`, `drainingWorkers`, `totalInvalidations`, `totalRuntimesBuilt`,
`totalRuntimeShutdownRequested`, `totalRuntimeShutdownCompleted`, `totalRuntimeShutdownUnconfirmed`,
`backgroundRuntimeDrops`, `liveRuntimeThreads`), `__audit_panic` (panic injection) and
`__audit_flood` (saturates the real hub through the ABI so tests need no network). `__test_panic` is
`cfg(test)` only. A release build rejects all four with the generic `command` error, and
`verify_release_artifact.py` also fails a library that contains any of those names, `ffi-audit`, or
the simulated-failure messages.

### 5.3 Scope and limits

* **Miri covers a subset.** It runs `tests/miri_abi.rs` with `-Zmiri-strict-provenance`: C-string
  round trips, the null paths of the ABI, calls, polls and closes with a made-up handle token built by
  `without_provenance` (any dereference would be reported), the lifecycle gate, the hub (resync,
  terminal, dedup), the playlist, frame and request-filter parsers and grapheme truncation. It does
  not run `ftw_open` (a Tokio runtime needs epoll and clocks, which Miri does not emulate), so it never
  exercises a live registry entry, sockets, TLS, or Dart loading the cdylib; the live registry is
  covered by `abi_safety` and the sanitizers.
* **Loom checks the lifecycle gate only** (`src/lifecycle.rs`, included verbatim into the test), not
  Tokio, the hub, the `CANCEL` map or the handle registry. It runs with a preemption bound of 3, in
  the isolated `loom_check` crate so loom never enters the production dependency graph or lockfile.
  The registry's `Arc` / strong-count handshake is *not* model-checked; it is covered by the
  `abi_safety` race tests (calls and polls still running while `ftw_close` runs, an in-flight read
  woken by the close) under the sanitizers.
* **Sanitizers** instrument the Rust side. The Dart VM is not instrumented, so a bug on the Dart side
  of the boundary is invisible to them. ASan, LSan and ThreadSanitizer can report false positives
  around thread-local storage and uninstrumented C (ring, system libraries); the logs are uploaded and
  must be read, not just counted. The unit tests and the ABI harness run as two separate invocations
  with their own logs (`<name>-lib.log`, `<name>-abi-safety.log`).
* **TSan suppression scope.** `native/fushi_twitch/tsan.supp` holds exactly one rule,
  `race:tokio::runtime::io::driver::dispatch_event`. Linux ThreadSanitizer does not model the kernel
  happens-before edge between `epoll_ctl` (`RegistrationSet::allocate`) and `epoll_wait`
  (`driver::dispatch_event` -> `ScheduledIo::set_readiness`) in tokio 1.54.2, which it reports as a
  race that cannot be fixed from this crate. The rule matches only a stack that contains that tokio
  frame; it never names a `fushi_twitch` frame, so a race in this crate's own code is still reported,
  and `print_suppressions=1` lists in the log what the rule hid. Revisit it when tokio is upgraded.
* **Fuzzing** is time-boxed (45 s per target in CI) and starts from a small seed corpus; it is a
  smoke-level search, not coverage.
* **twitch-cli** supplies the `session_welcome` frame and a WebSocket endpoint; its Helix side is not
  used (a local mock answers the subscription calls). It proves frame compatibility of the welcome
  path only.
* **Android** libraries are verified statically (exports, audit strings, ELF header) on CI. They are
  not executed on hardware: physical arm64 Android validation is **pending**.
* **A leak counter of zero is a statement about the counted resources** (workers, C strings, runtime
  threads of this library's own runtimes), not about all memory. `liveRuntimeThreads` counts the threads
  that Tokio reports through its start and stop hooks (worker and blocking-pool threads); it does not
  see other threads of the process. The Dart crash stress additionally samples the process' OS thread
  count (Linux `/proc/self/status`, asserting a bounded trend after warm-up) and RSS
  (`ProcessInfo.currentRss`, asserting growth under 64 MiB); those are trend checks that tolerate
  allocator and thread-pool noise, not exact accounting.
* **Passing CI is not a proof of memory safety.** It is evidence from specific executions on specific
  platforms. The soundness of the ABI still rests on the caller contract in section 1.

## 6. Results and benchmarks

Recorded from GitHub Actions runs on commit `d179449b3d` (`native-twitch.yml` run `49433697877` and `twitch-validation.yml` run `49433706072`), commit `6761044049` (`native-twitch.yml` run `49447699703` including macOS arm64; `twitch-benchmarks.yml` run `49447700064`), and commit `60a021c09a` (`twitch-benchmarks.yml` runs `49456316516` and `49457710139`), all with deterministic seed `0x5EEDCAFE20260115`. These runs demonstrate behaviour under the covered harnesses on CI runners; they are not an absolute proof of memory safety (section 5.3).

| Check | Result |
|---|---|
| `guards` (`152165053218`, `152213182535`) | PASS (Twitch-scoped workspace & worktree-root guards clean) |
| `cargo fmt --check`, clippy (default and `ffi-audit`) | Format clean; default clippy (`1.78s`) & `--features ffi-audit` (`1.55s`) `-D warnings` clean (`clippy-audit` `152165293391`, `native (linux)` `152165053789`, `152213183220`) |
| Rust unit tests and `abi_safety` (Linux, Windows, macOS) | Linux (`152165053789`): `167` unit (`2.03s`) + `15` `abi_safety` (`2` ignored, `0.66s`) + `11` `miri_abi` PASS; Windows (`152165053709`): `167` unit (`2.10s`) + `15` `abi_safety` (`2` ignored, `0.68s`) PASS; macOS arm64 (`49447699703` / `152213182916`, `6761044049`): `171` unit (`2.06s`) + `15` `abi_safety` (`2` ignored, `0.80s`) PASS |
| `abi_safety` with audit counters (`abi-audit` `152165293142`) | `--lib`: `167 passed; 0 failed` (`2.05s`); `abi_safety`: `21 passed; 0 failed; 2 ignored` (`0.94s`) PASS (including token exhaustion, fail-closed registration, shutdown classification, and 3-stage close visibility) |
| Loom lifecycle model (`loom` `152165293401`, `loom_check/`) | `5 passed; 0 failed` (`0.13s`, preemption bound 3) |
| Miri subset (`miri` `152165293690`, `-Zmiri-strict-provenance`) | `11 passed; 0 failed` (`16.69s`, including non-provenance token rejection) |
| ASan + LSan, TSan (`152165293509`, `152165293388`) | ASan+LSan: `167` unit (`2.47s`) + `21` `abi_safety` (`2` ignored, `4.15s`) PASS, 0 UAF / 0 leaks; TSan (`tsan.supp`): `167` unit (`7.52s`, `220` matched suppressions on `race:tokio::runtime::io::driver::dispatch_event`) + `21` `abi_safety` (`2` ignored, `12.97s`, `6` suppressions on `dispatch_event`) PASS, 0 `fushi_twitch` races |
| C ABI stress, 10,000 iterations (`stress-10k` `152165293375`) | `10,000` iterations (`2,245` opens / `2,245` closes, `2.71s`) PASS, `liveWorkers = 0`, `registeredHandles = 0`, `drainingWorkers = 0`, `uncleanDrops = 0`, `totalRuntimeShutdownUnconfirmed = 0` |
| Dart lifecycle tests and stress (`152165053789`, `152165053709`, `152213182916`, `152165293375`) | `dart analyze` `No issues found!`; Linux `+61 ~2` PASS (`20` crash iters: `30` crashes, `21` sockets, `stillOpen=0`, OS threads `warmup=27 end=25`, RSS `227.5 MiB`, `+0.1 MiB`); Windows `+61 ~2` PASS (`20` crash iters: `30` crashes, `21` sockets, `stillOpen=0`, RSS `220.8 -> 220.5 MiB`, `-0.3 MiB`); macOS arm64 (`152213182916`) `+61 ~2` PASS (`20` crash iters: `30` crashes, `21` sockets, `stillOpen=0`, RSS `213.1 -> 214.1 MiB`, `+1.0 MiB`); `stress-10k` plain `+17 ~2` (`186.4 -> 187.4 MiB`, `+1.0 MiB`) & audit 1,000-cycle + 50-crash-cycle `+17 ~2` (`75` crashes, `51` sockets, `stillOpen=0`, threads `30 -> 26`, RSS `198.0 -> 199.2 MiB`, `+1.2 MiB`, zero audit leaks) PASS |
| Fuzz, four targets (`fuzz` `152165293346`, `--target x86_64-unknown-linux-gnu`) | `8,296,826` total runs (~46 s/target, 0 crashes): `fuzz_call_json` `868,797` (`533` MB peak RSS), `fuzz_eventsub_frame` `4,637,300` (`536` MB), `fuzz_hls_playlist` `956,173` (`575` MB), `fuzz_resolver_input` `1,834,556` (`593` MB) |
| twitch-cli EventSub smoke test (`twitch-cli-eventsub` `152165293532`) | `twitch-cli v1.1.24` (SHA-256 verified) live WebSocket `session_welcome`, `+2` PASS |
| `verify_release_artifact.py` (Linux, Windows, macOS, Android) | Linux `libfushi_twitch.so` (`4,646,560` B, `--execute`) PASS; Windows `fushi_twitch.dll` (`4,623,872` B, `--execute`) PASS; macOS arm64 `libfushi_twitch.dylib` (`4,186,832` B Mach-O, exact 6 exports, `--execute` `152213182916`) PASS; Android arm64 `libfushi_twitch.so` (`4,270,504` B, static 6 exports + 0 audit strings) PASS; audit `.so` (`4,656,200` B) rejected (`simulated audit failure`) |
| Physical Android arm64 run | PENDING (hardware, Milestone 4) |
| Milestone 1.5b: Criterion benchmarks, Dart-to-Rust FFI throughput, polling-interval vs batching study, isolated A/B/B2/C transport comparison (coalesced `DartPort` & FRB v2), memory profile | **VERIFIED ON CI** (`49447700064`, `49456316516`, `49457710139`; [`twitch-ffi-benchmarks.md`](twitch-ffi-benchmarks.md)): `273/273` matrix cells (`0` failed, `0` drops), `verify` `4/4`, `stress` `20/20`, `vm-heap-probe` `8/8`. **Variant B2** selected for M1.5c promotion; FRB (Variant C) formally rejected. |

### 6.1 Pending targets & external runner status

* **`native (macos, macos-latest)` — RESOLVED:** after earlier hosted macOS arm64 capacity cancellations (`49425817674`, `152165053747`), [run `49447699703`](https://github.com/arrow-poppa/Fushi/actions/runs/49447699703) (`6761044049`, job `152213182916`) acquired `macos-latest` and passed all Rust unit (`171`), `abi_safety` (`15`), release-gate Mach-O `--execute` (`4,186,832` B), `dart analyze`, and Dart lifecycle/crash tests (`+61 ~2`, `20`-iter/`30`-crash stress RSS `+1.0 MiB`).
* **Physical Android arm64 hardware (sole remaining pending target):** CI only validates cross-compiled ELF AArch64 headers, 6 `ftw_*` symbols, and absence of audit strings (`4,270,504` B). Runtime execution and end-to-end device benchmarks run later on real hardware (Milestone 4).

### 6.2 Milestone 1.5b commitments (verified)

All three architectural measurements triggered by M1.5a have been completed on CI in [`twitch-ffi-benchmarks.md`](twitch-ffi-benchmarks.md) (`49447700064`, `49457710139`):

* **`ftw_open` main-isolate latency — VERIFIED:** Dart AOT cold (`15` processes) `p50 137 / p95 192 / p99 192 µs`; Dart AOT warm (`200` runs) `p50 34 / p95 52 / p99 63 µs` (`max 142 µs`); Rust warm idle `p50 78.8 / p95 99.8 / p99 110.3 µs`; Rust warm under 2-thread background load `p50 78.5 / p95 92.8 / p99 114.3 µs` (<0.2 ms; mobile frame-pacing check stays M4).
* **Registry contention and `Arc` overhead — VERIFIED:** `WORKERS` `RwLock` lookup adds `+20 ns` (`50 ns` vs `30 ns` p50) single-threaded and `+0.40 µs` on idle `ftw_poll_events` (`3.37 µs` vs `2.97 µs`), remaining negligible relative to JSON serialization (`24–3,319 µs`).
* **Isolated transport comparison (A / B / B2 / C) — VERIFIED:** All four transports passed `verify` (`A==B==B2==C`, `11/11`) and `stress` (`20/20`). Variant **B2** (`DartPort` coalesced wakeup + `FTB1` binary codec) won cleanly on idle wakeups (`0` vs `116–882`), sustained/burst tail latency (`49 µs` at w=0; eliminates A's `113–237 ms` burst spikes), CPU (`3.7–4.2%` vs `5.7–6.0%`), Rust allocs (`-87%`), and binary footprint (`+13.4 KB` vs A). Variant **C** (FRB v2.13.0) was rejected (`10.0%` CPU at w=0, `+450.4 KB` vs A, `14–15` OS threads, `100.8 KB` GC-deferred residuals). **Milestone 1.5c** promotes B2 next while keeping Variant A temporarily as fallback and preserving every M1.5a guarantee.

## 7. Known limitations and follow-ups

* A crashed worker's handle is reclaimed by the reaper once its isolate has exited. The former
  pre-hello window (a worker that dies between `ftw_open` and sending its hello) is eliminated
  because `ftw_open` runs on the main isolate before the spawn, and a failed `Isolate.spawn` reclaims
  its handle (sections 2.3 and 2.5); the cost is that `ftw_open` now runs on the UI isolate, which
  Milestone 1.5b has to measure (section 6.2).
* Runtime teardown is only reported as `Completed` when the shutdown returned inside its grace and
  every counted runtime thread stopped; a runtime that outlives `CLOSE_GRACE`, or that could only be
  stopped in the background, stays `Unconfirmed` for the life of the process and is visible in the
  audit counters (section 2.1.1). Production builds do not count threads, so only audit builds can
  tell the two apart.
* Handle tokens are never reused and never wrap. After `usize::MAX - 1` opens in one process
  `ftw_open` returns null for good instead of reissuing a token (unreachable in practice on 64-bit
  targets; on a 32-bit target about four billion opens in one process is the theoretical limit).
* `TwitchClient` tracks at most `maxInFlightRetired` (16) retired bridges that have not terminated.
  At the cap `initialize()` answers `busy` until a hung teardown finishes; if a bridge ever had to be
  given up on it is counted (`overflowedRetiredBridges`) and reported as unconfirmed, never as clean.
* A command that ignores cancellation delays `ftw_close` in the worker until it returns; `dispose()`
  reports that honestly instead of waiting.
* `ftw_close` that finds an operation still running after `CLOSE_GRACE` returns anyway, counts an
  unclean drop in audit builds and leaves the teardown to that operation (its `Arc` is the last
  reference). A slow native call therefore delays freeing the worker but can no longer leak it or be
  freed under.
* The registry is a process-wide `RwLock`: every call and poll takes its read lock briefly. Contention
  is negligible next to a command, but it is a shared lock on the hot path that Milestone 1.5b should
  measure.
* The handle-registry race (`Arc` count versus in-flight count) is checked by tests and sanitizers,
  not by a loom model.
