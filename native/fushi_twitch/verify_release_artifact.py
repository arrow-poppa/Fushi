#!/usr/bin/env python3
"""Release gate for a built `fushi_twitch` library (stdlib only).

    python3 verify_release_artifact.py [--execute] [--nm NM] <library>

Works on a Linux/Android ELF `.so`, a macOS `.dylib` and a Windows `.dll`.

Static checks (always):
  * the library exports EXACTLY the ten ABI v2 symbols: the six of v1
    (ftw_open, ftw_call, ftw_poll_events, ftw_cancel, ftw_free, ftw_close) plus
    ftw_attach_port, ftw_rearm_events, ftw_poll_events_bin, ftw_free_bin
    (a missing one or any extra `ftw_*` fails);
  * none of the audit-only names or strings built by `--features ffi-audit` or
    `cfg(test)` is present anywhere in the file, exported or not.

Dynamic checks (`--execute`, only for a library built for the host):
  * the library is loaded with ctypes and driven through the public ABI:
    open, init (abi == 2 plus its capabilities), a pure-parser command, the
    audit-only commands (every one must be rejected with the generic `command`
    error), the JSON poll (ftw_poll_events + ftw_free) and the binary poll
    (ftw_poll_events_bin + ftw_free_bin: an idle FTB1 frame has the documented
    size and header), the doorbell (a fake Dart_PostCObject rings exactly once
    for a credential change and never after a detach), cancel, the documented
    null-pointer asymmetry of both poll lanes, free and close.

Exit status 0 when everything holds, 1 otherwise. Android libraries are checked
statically only: running them needs a device (see docs/twitch-ffi-safety.md).
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import struct
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import verify_pe_exports  # noqa: E402  (sibling module, PE export-table reader)

REQUIRED = verify_pe_exports.REQUIRED

# Audit and test instrumentation. None of these may reach an artifact that ships.
FORBIDDEN = (
    b"__audit_stats",
    b"__audit_panic",
    b"__audit_flood",
    b"__test_panic",
    b"ffi-audit",
    b"simulated audit failure",
    b"simulated command failure",
)

AUDIT_COMMANDS = ("__audit_stats", "__audit_panic", "__audit_flood", "__test_panic")


def fail(message: str) -> None:
    print(f"::error::{message}")


def kind_of(data: bytes) -> str:
    if data[:4] == b"\x7fELF":
        return "elf"
    if data[:2] == b"MZ":
        return "pe"
    if data[:4] in (
        b"\xfe\xed\xfa\xce",
        b"\xce\xfa\xed\xfe",
        b"\xfe\xed\xfa\xcf",
        b"\xcf\xfa\xed\xfe",
        b"\xca\xfe\xba\xbe",  # universal (fat) binary
        b"\xbe\xba\xfe\xca",
    ):
        return "macho"
    return "unknown"


def nm_names(path: str, nm: str, args: list[str], strip_underscore: bool) -> list[str]:
    """Defined exported symbol names reported by `nm` (GNU or LLVM)."""
    if shutil.which(nm) is None:
        raise RuntimeError(f"`{nm}` not found; pass --nm with an nm that reads this format")
    result = subprocess.run(
        [nm, *args, path], capture_output=True, text=True, check=False
    )
    if result.returncode != 0:
        raise RuntimeError(f"{nm} {' '.join(args)} failed: {result.stderr.strip()}")
    names = []
    for line in result.stdout.splitlines():
        fields = line.split()
        if not fields:
            continue
        # "<addr> <type> <name>"; undefined entries have no address and are skipped by
        # --defined-only / -U, but guard against a stray header line anyway.
        name = fields[-1]
        if strip_underscore and name.startswith("_"):
            name = name[1:]
        names.append(name)
    return names


def exported_names(path: str, data: bytes, nm: str) -> tuple[str, list[str]]:
    kind = kind_of(data)
    if kind == "pe":
        return kind, verify_pe_exports.exported_names(data)
    if kind == "elf":
        return kind, nm_names(path, nm, ["-D", "--defined-only"], False)
    if kind == "macho":
        return kind, nm_names(path, nm, ["-gU"], True)
    raise ValueError("not an ELF, Mach-O or PE file")


def static_checks(path: str, data: bytes, nm: str) -> tuple[bool, str]:
    ok = True
    try:
        kind, names = exported_names(path, data, nm)
    except (ValueError, struct.error, RuntimeError) as error:
        fail(f"cannot read the exports of {path}: {error}")
        return False, "unknown"

    ftw = sorted({name for name in names if name.startswith("ftw_")})
    print(f"{path}: {kind}, {len(data)} bytes, ftw_* = {', '.join(ftw) or 'none'}")
    missing = [name for name in REQUIRED if name not in ftw]
    extra = [name for name in ftw if name not in REQUIRED]
    if missing:
        fail(f"{path} does not export: {', '.join(missing)}")
        ok = False
    if extra:
        fail(f"{path} exports unexpected ftw_* symbols: {', '.join(extra)}")
        ok = False
    audit_exports = sorted(
        name for name in set(names) if "audit" in name.lower() or "__test" in name
    )
    if audit_exports:
        fail(f"{path} exports audit/test symbols: {', '.join(audit_exports)}")
        ok = False

    for needle in FORBIDDEN:
        count = data.count(needle)
        if count:
            fail(
                f"{path} contains the audit-only string {needle.decode()!r} "
                f"({count}x): built with --features ffi-audit or with test code?"
            )
            ok = False
    if ok:
        print(
            f"static checks passed: exactly {len(REQUIRED)} C ABI symbols, "
            f"none of {len(FORBIDDEN)} audit strings"
        )
    return ok, kind


# An FTB1 frame without events and without credentials (see native/fushi_twitch/src/codec.rs,
# `the_empty_frame_has_the_documented_minimum_size`).
IDLE_FRAME_BYTES = 122


def check_doorbell(lib, handle, call, check) -> None:
    """Attaches a fake `Dart_PostCObject` and watches one credential change ring it.

    An unusable vault record is cleared by `restore`, which marks the credentials dirty; that is
    the one doorbell source a release library can be driven to without a network. Reading the
    posted message through the raw pointer also pins the `Dart_CObject` layout from outside:
    `type` (int32 = 3, kInt64) at offset 0 and the int64 at offset 8.
    """
    import ctypes

    posts: list[tuple[int, int, int]] = []
    post_type = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_int64, ctypes.c_void_p)

    @post_type
    def post(port, message):
        kind = ctypes.c_int32.from_address(message).value
        value = ctypes.c_int64.from_address(message + 8).value
        posts.append((port, kind, value))
        return True

    post_address = ctypes.cast(post, ctypes.c_void_p)
    try:
        check(lib.ftw_attach_port(handle, post_address, 4242) == 1, "ftw_attach_port must answer 1")
        lib.ftw_rearm_events(handle)
        check(not posts, f"nothing is pending, yet the doorbell rang: {posts!r}")
        call(handle, {"op": "configure", "clientId": "verifyclient123"})
        call(handle, {"op": "restore", "record": {"v": 9}})
        check(
            posts == [(4242, 3, 1)],
            f"a credential change must ring exactly once as an int64: {posts!r}",
        )
        # Not acknowledged yet (no rearm): the next change is folded into the outstanding doorbell.
        call(handle, {"op": "restore", "record": {"v": 9}})
        check(len(posts) == 1, f"an unacknowledged doorbell must coalesce: {posts!r}")
        lib.ftw_rearm_events(handle)
        check(len(posts) == 1, f"the call already took the change, nothing is left: {posts!r}")
        call(handle, {"op": "restore", "record": {"v": 9}})
        check(len(posts) == 2, f"a rearmed doorbell rings again: {posts!r}")
        check(lib.ftw_attach_port(handle, None, 0) == 0, "a null post must detach")
        call(handle, {"op": "restore", "record": {"v": 9}})
        lib.ftw_rearm_events(handle)
        check(len(posts) == 2, f"nothing may be posted after a detach: {posts!r}")
    finally:
        lib.ftw_attach_port(handle, None, 0)


def run_execute(path: str) -> bool:
    import ctypes

    ok = True

    def check(condition: bool, message: str) -> None:
        nonlocal ok
        if not condition:
            fail(message)
            ok = False

    lib = ctypes.CDLL(os.path.abspath(path))
    lib.ftw_open.restype = ctypes.c_void_p
    lib.ftw_open.argtypes = []
    lib.ftw_call.restype = ctypes.c_void_p
    lib.ftw_call.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.ftw_poll_events.restype = ctypes.c_void_p
    lib.ftw_poll_events.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    lib.ftw_cancel.restype = None
    lib.ftw_cancel.argtypes = [ctypes.c_uint64, ctypes.c_uint64]
    lib.ftw_free.restype = None
    lib.ftw_free.argtypes = [ctypes.c_void_p]
    lib.ftw_close.restype = None
    lib.ftw_close.argtypes = [ctypes.c_void_p]
    # ABI v2. Pointers that the library allocates are read as `c_void_p` (an int), never as
    # `c_char_p`, which would copy the bytes and lose the pointer that has to be freed.
    lib.ftw_attach_port.restype = ctypes.c_uint32
    lib.ftw_attach_port.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int64]
    lib.ftw_rearm_events.restype = None
    lib.ftw_rearm_events.argtypes = [ctypes.c_void_p]
    lib.ftw_poll_events_bin.restype = ctypes.c_void_p
    lib.ftw_poll_events_bin.argtypes = [
        ctypes.c_void_p,
        ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_uint64),
    ]
    lib.ftw_free_bin.restype = None
    lib.ftw_free_bin.argtypes = [ctypes.c_void_p, ctypes.c_uint64]

    def take(pointer: int | None) -> dict:
        """Reads and frees one library-owned reply."""
        if not pointer:
            raise AssertionError("the library returned a null reply")
        try:
            raw = ctypes.string_at(pointer)
        finally:
            lib.ftw_free(pointer)
        return json.loads(raw.decode("utf-8"))

    def call(handle: int | None, request: dict) -> dict:
        return take(lib.ftw_call(handle, json.dumps(request).encode("utf-8")))

    def take_bin(handle: int | None) -> bytes:
        """One binary poll: copies the frame, then returns it to the library."""
        length = ctypes.c_uint64(0xDEADBEEF)  # poisoned: the library must overwrite it
        pointer = lib.ftw_poll_events_bin(handle, 8, ctypes.byref(length))
        if not pointer:
            raise AssertionError(f"ftw_poll_events_bin returned null (len {length.value})")
        try:
            return ctypes.string_at(pointer, length.value)
        finally:
            lib.ftw_free_bin(pointer, length.value)

    handle = lib.ftw_open()
    check(bool(handle), "ftw_open returned null")
    if not handle:
        return False
    try:
        init = call(handle, {"op": "init"})
        data = init.get("data") or {}
        check(data.get("abi") == 2, f"init: expected abi 2, got {init!r}")
        check(
            data.get("capabilities") == ["json_poll", "dart_port_v1", "ftb1_v1"],
            f"init: unexpected capabilities {init!r}",
        )
        check(data.get("ftb1Version") == 1, f"init: unexpected FTB1 version {init!r}")
        worker_id = data.get("id")
        check(isinstance(worker_id, int) and worker_id > 0, f"init: bad worker id {init!r}")

        playlist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nhttps://cdn.example/a.ts\n#EXT-X-ENDLIST\n"
        parsed = call(handle, {"op": "hls_parse", "text": playlist})
        check(
            (parsed.get("data") or {}).get("kind") == "media",
            f"hls_parse: expected a media playlist, got {parsed!r}",
        )
        bad = call(handle, {"op": "hls_parse", "text": "garbage"})
        check(bad.get("error") == "playlist_invalid", f"hls_parse(garbage): {bad!r}")

        for op in AUDIT_COMMANDS:
            reply = call(handle, {"op": op})
            check(
                reply.get("error") == "command" and "data" not in reply,
                f"{op} must be rejected with error 'command', got {reply!r}",
            )
        # A rejected command leaves the worker usable.
        again = call(handle, {"op": "init"})
        check((again.get("data") or {}).get("abi") == 2, "worker unusable after rejects")

        poll = take(lib.ftw_poll_events(handle, 8))
        check(
            isinstance(poll.get("events"), list) and "active" in poll,
            f"ftw_poll_events: unexpected envelope {poll!r}",
        )

        # The binary lane (variant B2): an idle poll is the smallest FTB1 frame, 122 bytes
        # (header 8, active 1, next poll 4, metrics 13 * 8 + 1, event count 4), with version 1,
        # no flags and a zero reserved field.
        frame = take_bin(handle)
        check(frame[:4] == b"FTB1", f"ftw_poll_events_bin: bad magic {frame[:4]!r}")
        check(len(frame) == IDLE_FRAME_BYTES, f"idle FTB1 frame: {len(frame)} bytes")
        check(frame[4:8] == b"\x01\x00\x00\x00", f"FTB1 header: {frame[:8]!r}")
        check(frame[8] == 0, "an idle worker must not be active")

        if isinstance(worker_id, int):
            lib.ftw_cancel(worker_id, 1)
            lib.ftw_cancel(2**64 - 1, 1)  # unknown worker id: ignored
        after_cancel = call(handle, {"op": "init"})
        check(
            (after_cancel.get("data") or {}).get("abi") == 2,
            "worker unusable after ftw_cancel",
        )

        if ctypes.sizeof(ctypes.c_void_p) == 8:
            check_doorbell(lib, handle, call, check)

        # Documented null-pointer asymmetry (recoverable, never UB).
        null_call = take(lib.ftw_call(None, b'{"op":"init"}'))
        check("error" in null_call, f"ftw_call(null, _) must return an error envelope: {null_call!r}")
        null_input = take(lib.ftw_call(handle, None))
        check("error" in null_input, f"ftw_call(_, null) must return an error envelope: {null_input!r}")
        check(not lib.ftw_poll_events(None, 8), "ftw_poll_events(null, _) must return null")
        lib.ftw_free(None)  # no-op

        # The same for the binary lane: null with a zero length, never a write through a null
        # `out_len`, and the made-up handle is only looked up, never dereferenced.
        bogus = ctypes.c_void_p(0xDEADBEEF)
        for label, worker in (("null", None), ("made-up", bogus)):
            length = ctypes.c_uint64(0xDEADBEEF)
            result = lib.ftw_poll_events_bin(worker, 8, ctypes.byref(length))
            check(not result, f"ftw_poll_events_bin({label}, _, _) must return null")
            check(length.value == 0, f"ftw_poll_events_bin({label}): len {length.value}")
        check(
            not lib.ftw_poll_events_bin(handle, 8, None),
            "ftw_poll_events_bin(_, _, null) must return null",
        )
        check(lib.ftw_attach_port(None, None, 0) == 0, "ftw_attach_port(null, ...) must be 0")
        check(lib.ftw_attach_port(bogus, None, 0) == 0, "ftw_attach_port(made-up, ...) must be 0")
        check(lib.ftw_attach_port(handle, None, 0) == 0, "a null post detaches and answers 0")
        lib.ftw_rearm_events(None)  # no-op
        lib.ftw_rearm_events(bogus)  # no-op
        lib.ftw_free_bin(None, 0)  # no-op
        lib.ftw_free_bin(None, 128)  # no-op
        # Still alive after all of that, and the JSON lane is untouched.
        final = call(handle, {"op": "init"})
        check((final.get("data") or {}).get("abi") == 2, "worker unusable after the null paths")
    except AssertionError as error:
        fail(str(error))
        ok = False
    finally:
        lib.ftw_close(handle)
    # Closing is final for the lanes too.
    length = ctypes.c_uint64(0xDEADBEEF)
    check(
        not lib.ftw_poll_events_bin(handle, 8, ctypes.byref(length)) and length.value == 0,
        "ftw_poll_events_bin after ftw_close must return null with a zero length",
    )
    check(lib.ftw_attach_port(handle, None, 0) == 0, "ftw_attach_port after ftw_close must be 0")
    lib.ftw_rearm_events(handle)  # no-op
    if ok:
        print(
            "execute checks passed: open, init, hls_parse, audit rejects, json poll, binary poll, "
            "doorbell, cancel, null paths, close"
        )
    return ok


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("library")
    parser.add_argument("--execute", action="store_true", help="load and drive the library (host builds only)")
    parser.add_argument("--nm", default="nm", help="nm for ELF/Mach-O (e.g. llvm-nm from the NDK)")
    args = parser.parse_args(argv[1:])

    with open(args.library, "rb") as handle:
        data = handle.read()
    ok, _kind = static_checks(args.library, data, args.nm)
    if args.execute:
        try:
            ok = run_execute(args.library) and ok
        except OSError as error:
            fail(f"cannot load {args.library}: {error}")
            ok = False
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
