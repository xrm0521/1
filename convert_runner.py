#!/usr/bin/env python3
"""Convert the arm64 Mach-O executable Runner into a loadable dylib.

Edits the Mach-O header and load commands in place:
- filetype MH_EXECUTE -> MH_DYLIB, clear MH_PIE
- remove __PAGEZERO, LC_MAIN, LC_LOAD_DYLINKER
- add LC_ID_DYLIB @rpath/Runner.dylib and LC_RPATH @loader_path

CRITICAL: removing __PAGEZERO (segment index 0) shifts every other
segment index down by one. The dyld rebase/bind/weak/lazy opcode
streams in LC_DYLD_INFO_ONLY encode segment indices
(REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB 0x20,
 BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB 0x70), so those immediates
must be decremented too. Without this, opcodes that targeted __DATA
(index 3) land on __LINKEDIT (new index 3) and dyld aborts with
"REBASE_OPCODE_DO_REBASE_IMM_TIMES pointer rebase is in
non-writable segment '__LINKEDIT'".
All segment data, linkedit and symbol offsets stay untouched.
"""
import struct
import sys


def align8(n):
    return (n + 7) & ~7


def _uleb_len(data, off):
    n = 0
    while data[off + n] & 0x80:
        n += 1
    return n + 1


def _patch_rebase_stream(data, off, size, removed_index):
    i = off
    end = off + size
    patched = 0
    while i < end:
        op = data[i]
        opcode, imm = op & 0xF0, op & 0x0F
        i += 1
        if opcode == 0x00:  # DONE (lazy stream: entries are concatenated)
            continue
        elif opcode == 0x10:  # SET_TYPE_IMM
            pass
        elif opcode == 0x20:  # SET_SEGMENT_AND_OFFSET_ULEB
            if imm > removed_index:
                data[i - 1] = opcode | (imm - 1)
                patched += 1
            elif imm == removed_index:
                raise SystemExit("rebase opcode targets removed segment")
            i += _uleb_len(data, i)
        elif opcode == 0x30:  # ADD_ADDR_ULEB
            i += _uleb_len(data, i)
        elif opcode == 0x40:  # ADD_ADDR_IMM_SCALED
            pass
        elif opcode == 0x50:  # DO_REBASE_IMM_TIMES
            pass
        elif opcode == 0x60:  # DO_REBASE_ULEB_TIMES
            i += _uleb_len(data, i)
        elif opcode == 0x70:  # DO_REBASE_ADD_ADDR_ULEB
            i += _uleb_len(data, i)
        elif opcode == 0x80:  # DO_REBASE_ULEB_TIMES_SKIPPING_ULEB
            i += _uleb_len(data, i)
            i += _uleb_len(data, i)
        else:
            raise SystemExit(f"unknown rebase opcode {op:#x} at {i-1:#x}")
    return patched


def _patch_bind_stream(data, off, size, removed_index, label):
    i = off
    end = off + size
    patched = 0
    while i < end:
        op = data[i]
        opcode, imm = op & 0xF0, op & 0x0F
        i += 1
        if opcode == 0x00:  # DONE (lazy stream: entries are concatenated)
            continue
        elif opcode == 0x10:  # SET_DYLIB_ORDINAL_IMM
            pass
        elif opcode == 0x20:  # SET_DYLIB_ORDINAL_ULEB
            i += _uleb_len(data, i)
        elif opcode == 0x30:  # SET_DYLIB_SPECIAL_IMM
            pass
        elif opcode == 0x40:  # SET_SYMBOL_TRAILING_FLAGS_IMM + cstring
            while data[i] != 0:
                i += 1
            i += 1
        elif opcode == 0x50:  # SET_TYPE_IMM
            pass
        elif opcode == 0x60:  # SET_ADDEND_SLEB
            i += _uleb_len(data, i)
        elif opcode == 0x70:  # SET_SEGMENT_AND_OFFSET_ULEB
            if imm > removed_index:
                data[i - 1] = opcode | (imm - 1)
                patched += 1
            elif imm == removed_index:
                raise SystemExit(f"{label} opcode targets removed segment")
            i += _uleb_len(data, i)
        elif opcode == 0x80:  # ADD_ADDR_ULEB
            i += _uleb_len(data, i)
        elif opcode == 0x90:  # DO_BIND
            pass
        elif opcode == 0xA0:  # DO_BIND_ADD_ADDR_ULEB
            i += _uleb_len(data, i)
        elif opcode == 0xB0:  # DO_BIND_ADD_ADDR_IMM_SCALED
            pass
        elif opcode == 0xC0:  # DO_BIND_ULEB_TIMES_SKIPPING_ULEB
            i += _uleb_len(data, i)
            i += _uleb_len(data, i)
        elif opcode == 0xD0:  # THREADED
            if imm == 0:  # SET_BIND_ORDINAL_TABLE_SIZE_ULEB
                i += _uleb_len(data, i)
            elif imm == 1:  # APPLY
                pass
            else:
                raise SystemExit(f"unknown threaded bind sub-opcode {imm}")
        else:
            raise SystemExit(f"unknown {label} opcode {op:#x} at {i-1:#x}")
    return patched


def convert(src, dst):
    with open(src, "rb") as f:
        data = bytearray(f.read())

    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from(
        "<IIIIIIII", data, 0
    )
    if magic != 0xFEEDFACF:
        raise SystemExit("Not a 64-bit little-endian Mach-O file")
    if cputype != 0x0100000C:
        raise SystemExit("Not an arm64 Mach-O file")

    off = 32
    kept = []
    pagezero_index = None
    seg_index = -1
    dyld_info = None
    for _ in range(ncmds):
        if off + 8 > len(data):
            raise SystemExit("Truncated load commands")
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmdsize < 8 or off + cmdsize > len(data):
            raise SystemExit("Bad load command size")
        if cmd == 0x19:  # LC_SEGMENT_64
            seg_index += 1
            segname = bytes(data[off + 8:off + 24]).split(b"\0", 1)[0]
            if segname == b"__PAGEZERO":
                pagezero_index = seg_index
            else:
                kept.append(bytes(data[off:off + cmdsize]))
        elif cmd in (0x80000028, 0x0E):  # LC_MAIN, LC_LOAD_DYLINKER
            pass
        else:
            if cmd in (0x22, 0x80000022):  # LC_DYLD_INFO / _ONLY
                dyld_info = struct.unpack_from("<IIIIIIIIII", data, off + 8)
            if cmd == 0x80000034:  # LC_DYLD_CHAINED_FIXUPS
                raise SystemExit(
                    "LC_DYLD_CHAINED_FIXUPS present: segment indices in "
                    "chained fixups header also need patching, not handled"
                )
            kept.append(bytes(data[off:off + cmdsize]))
        off += cmdsize

    if off != 32 + sizeofcmds:
        raise SystemExit("Load command size mismatch")

    # Fix segment indices in dyld opcode streams for the removed segment.
    patched = {}
    if pagezero_index is not None and dyld_info is not None:
        (rebase_off, rebase_size, bind_off, bind_size,
         weak_off, weak_size, lazy_off, lazy_size,
         _export_off, _export_size) = dyld_info
        if rebase_size:
            patched["rebase"] = _patch_rebase_stream(
                data, rebase_off, rebase_size, pagezero_index)
        for label, o, s in (("bind", bind_off, bind_size),
                            ("weak", weak_off, weak_size),
                            ("lazy", lazy_off, lazy_size)):
            if s:
                patched[label] = _patch_bind_stream(
                    data, o, s, pagezero_index, label)

    name = b"@rpath/Runner.dylib\0"
    cmdsize = align8(24 + len(name))
    idcmd = struct.pack(
        "<IIIIII",
        0x0D,              # LC_ID_DYLIB
        cmdsize,
        24,                # name offset
        0,                 # timestamp
        0x00010000,        # current_version 1.0
        0x00010000,        # compatibility_version 1.0
    ) + name
    idcmd = idcmd.ljust(cmdsize, b"\0")
    kept.append(idcmd)

    rpath_name = b"@loader_path\0"
    rpath_cmdsize = align8(12 + len(rpath_name))
    rpath_cmd = struct.pack("<III", 0x8000001C, rpath_cmdsize, 12) + rpath_name
    rpath_cmd = rpath_cmd.ljust(rpath_cmdsize, b"\0")
    kept.append(rpath_cmd)

    blob = b"".join(kept)
    if 32 + len(blob) > 32 + sizeofcmds:
        raise SystemExit("Not enough space in original load command area")

    struct.pack_into(
        "<IIIIIIII", data, 0,
        magic, cputype, cpusubtype,
        6,                 # MH_DYLIB
        len(kept), len(blob),
        flags & ~0x00200000,  # clear MH_PIE (executable-only flag)
        reserved,
    )
    data[32:32 + len(blob)] = blob
    end = 32 + sizeofcmds
    data[32 + len(blob):end] = b"\0" * (end - 32 - len(blob))

    with open(dst, "wb") as f:
        f.write(data)
    print(
        f"Converted {src} -> {dst} ({len(data)} bytes), "
        f"commands={len(kept)}, pagezero_index={pagezero_index}, "
        f"segment-index patches={patched}"
    )


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: convert_runner.py <input Runner> <output Runner.dylib>")
    convert(sys.argv[1], sys.argv[2])
