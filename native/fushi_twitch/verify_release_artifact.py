#!/usr/bin/env python3
"""Release gate for a built `fushi_twitch` library (stdlib only).

    python3 verify_release_artifact.py [--execute] [--nm NM] <library>

Works on a Linux/Android ELF `.so`, a macOS `.dylib` and a Windows `.dll`.

Static checks (always):
  * the library exports EXACTLY the six C ABI symbols
    ftw_open, ftw_call, ftw_poll_events, ftw_cancel, ftw_free, ftw_close
    (a missing one or any extra `ftw_*` fails);
  * none of the audit-only names or strings built by `--features ffi-audit` or
    `cfg(test)` is present anywhere in the file, exported or not.

Dynamic checks (`--execute`, only for a library built for the host):
  * the library is loaded with ctypes and driven through the public ABI:
    open, init (abi == 1), a pure-parser command, the audit-only commands
    (every one must be rejected with the generic `command` error), poll,
    cancel, the documented null-pointer asymmetry, free and close.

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

    handle = lib.ftw_open()
    check(bool(handle), "ftw_open returned null")
    if not handle:
        return False
    try:
        init = call(handle, {"op": "init"})
        data = init.get("data") or {}
        check(data.get("abi") == 1, f"init: expected abi 1, got {init!r}")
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
        check((again.get("data") or {}).get("abi") == 1, "worker unusable after rejects")

        poll = take(lib.ftw_poll_events(handle, 8))
        check(
            isinstance(poll.get("events"), list) and "active" in poll,
            f"ftw_poll_events: unexpected envelope {poll!r}",
        )

        if isinstance(worker_id, int):
            lib.ftw_cancel(worker_id, 1)
            lib.ftw_cancel(2**64 - 1, 1)  # unknown worker id: ignored
        after_cancel = call(handle, {"op": "init"})
        check(
            (after_cancel.get("data") or {}).get("abi") == 1,
            "worker unusable after ftw_cancel",
        )

        # Documented null-pointer asymmetry (recoverable, never UB).
        null_call = take(lib.ftw_call(None, b'{"op":"init"}'))
        check("error" in null_call, f"ftw_call(null, _) must return an error envelope: {null_call!r}")
        null_input = take(lib.ftw_call(handle, None))
        check("error" in null_input, f"ftw_call(_, null) must return an error envelope: {null_input!r}")
        check(not lib.ftw_poll_events(None, 8), "ftw_poll_events(null, _) must return null")
        lib.ftw_free(None)  # no-op
    except AssertionError as error:
        fail(str(error))
        ok = False
    finally:
        lib.ftw_close(handle)
    if ok:
        print("execute checks passed: open, init, hls_parse, audit rejects, poll, cancel, null paths, close")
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
