#!/usr/bin/env python3
"""Checks that a Windows DLL exports every `ftw_*` C ABI symbol.

Reads the PE export directory directly (no dumpbin / objdump, so no PATH assumptions):

    python3 verify_pe_exports.py target/release/fushi_twitch.dll

Exit status 0 when all required symbols are exported, 1 otherwise.
"""

import struct
import sys

# ABI v2: the six v1 functions plus the four of the DartPort + FTB1 event transport.
REQUIRED = (
    "ftw_open",
    "ftw_call",
    "ftw_poll_events",
    "ftw_cancel",
    "ftw_free",
    "ftw_close",
    "ftw_attach_port",
    "ftw_rearm_events",
    "ftw_poll_events_bin",
    "ftw_free_bin",
)


def exported_names(data: bytes) -> list[str]:
    if data[:2] != b"MZ":
        raise ValueError("not a PE file (no MZ header)")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe : pe + 4] != b"PE\0\0":
        raise ValueError("not a PE file (no PE signature)")
    coff = pe + 4
    _machine, sections, _stamp, _symtab, _nsyms, opt_size, _chars = struct.unpack_from(
        "<HHIIIHH", data, coff
    )
    opt = coff + 20
    magic = struct.unpack_from("<H", data, opt)[0]
    if magic not in (0x10B, 0x20B):
        raise ValueError(f"unknown optional header magic {magic:#x}")
    # The export table is the first data directory.
    directories = opt + (112 if magic == 0x20B else 96)
    export_rva, export_size = struct.unpack_from("<II", data, directories)
    if export_rva == 0 or export_size == 0:
        return []

    table = []
    section_table = opt + opt_size
    for index in range(sections):
        _name, virtual_size, virtual_address, raw_size, raw_pointer = struct.unpack_from(
            "<8sIIII", data, section_table + index * 40
        )
        table.append((virtual_address, max(virtual_size, raw_size), raw_pointer))

    def offset(rva: int) -> int:
        for address, size, pointer in table:
            if address <= rva < address + size:
                return rva - address + pointer
        raise ValueError(f"RVA {rva:#x} is outside every section")

    exports = offset(export_rva)
    (
        _characteristics,
        _stamp,
        _major,
        _minor,
        _name_rva,
        _base,
        _function_count,
        name_count,
        _functions,
        names_rva,
        _ordinals,
    ) = struct.unpack_from("<IIHHIIIIIII", data, exports)

    names = []
    names_offset = offset(names_rva)
    for index in range(name_count):
        name_rva = struct.unpack_from("<I", data, names_offset + index * 4)[0]
        start = offset(name_rva)
        end = data.index(b"\0", start)
        names.append(data[start:end].decode("ascii", "replace"))
    return names


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: verify_pe_exports.py <library.dll>", file=sys.stderr)
        return 2
    with open(argv[1], "rb") as handle:
        data = handle.read()
    try:
        names = exported_names(data)
    except (ValueError, struct.error) as error:
        print(f"::error::cannot read the export table of {argv[1]}: {error}")
        return 1
    ftw = sorted(name for name in names if name.startswith("ftw_"))
    print(f"{argv[1]}: {len(names)} exports; ftw_* = {', '.join(ftw) or 'none'}")
    missing = [symbol for symbol in REQUIRED if symbol not in names]
    if missing:
        print(f"::error::{argv[1]} does not export: {', '.join(missing)}")
        return 1
    print(f"all {len(REQUIRED)} C ABI symbols are exported ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
