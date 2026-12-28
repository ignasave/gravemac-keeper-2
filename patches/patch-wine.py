#!/usr/bin/env python3
"""Patch GPTK's Wine 7.7 DLLs so the current Windows Steam client can run.

usage: patch-wine.py <wine dir>   (a copy, never the one in /Applications)

bcrypt.dll      BCryptGenRandom() dereferences the BCRYPT_RNG_ALG_HANDLE
                pseudo-handle (0x81) and crashes steam.exe. Accept it.
kernelbase.dll  QueryUnbiasedInterruptTimePrecise() is missing, which aborts
                steamwebhelper.exe. Export it as an alias of
                QueryUnbiasedInterruptTime() (same signature and units).

Stops without writing anything if the DLLs are not the expected build.
"""
import struct
import sys
from pathlib import Path


def patch_bcrypt(data):
    # cmp [rsi],'ALG0'; jne fail; cmp [rsi+4],BCRYPT_RNG_ALG; jne fail
    old = bytes.fromhex("813e30474c41 0f8532010000 837e0410 0f8528010000")
    # cmp rsi,0x81; je ok; cmp [rsi],'ALG0'; jne fail; nop
    new = bytes.fromhex("4881fe81000000 740d 813e30474c41 0f8529010000 90")
    assert len(old) == len(new)
    if data.count(old) != 1:
        sys.exit("bcrypt.dll: unexpected build, not patching")
    return data.replace(old, new)


def add_export_alias(data, new, existing):
    """Export `new` at the address of `existing`, with tables in a new section."""
    d = bytearray(data)
    u16 = lambda o: struct.unpack_from("<H", d, o)[0]
    u32 = lambda o: struct.unpack_from("<I", d, o)[0]
    align = lambda x, a: (x + a - 1) // a * a

    pe = u32(60)
    nsec, opt = u16(pe + 6), pe + 24
    if u16(opt) != 0x20B:
        sys.exit("kernelbase.dll: not a 64-bit DLL")
    headers = opt + u16(pe + 20)
    # name, virtual size, rva, raw size, raw offset
    sections = [struct.unpack_from("<8sIIII", d, headers + 40 * i) for i in range(nsec)]

    def off(rva):
        for _, _, va, rawsize, raw in sections:
            if va <= rva < va + rawsize:
                return rva - va + raw
        sys.exit("kernelbase.dll: unexpected layout")

    def text(rva):
        o = off(rva)
        return bytes(d[o:d.index(0, o)])

    # The directory stays where it is: its range is how forwarders are recognised.
    directory = off(u32(opt + 112))
    nfuncs, nnames, funcs, names, ords = struct.unpack_from("<5I", d, directory + 20)
    functions = [u32(off(funcs + 4 * i)) for i in range(nfuncs)]
    entries = []
    for i in range(nnames):
        rva = u32(off(names + 4 * i))
        entries.append((text(rva), rva, u16(off(ords + 2 * i))))
    by_name = {name: functions[o] for name, _, o in entries}
    if new in by_name or existing not in by_name:
        sys.exit("kernelbase.dll: unexpected exports, not patching")

    salign, falign = struct.unpack_from("<II", d, opt + 32)
    va = align(max(s[2] + max(s[1], s[3]) for s in sections), salign)
    raw = align(len(d), falign)
    functions.append(by_name[existing])
    names_at = 4 * len(functions)
    ords_at = names_at + 4 * (nnames + 1)
    text_at = ords_at + 2 * (nnames + 1)
    entries.append((new, va + text_at, nfuncs))
    entries.sort()  # the loader does a binary search
    body = struct.pack(f"<{len(functions)}I", *functions)
    body += struct.pack(f"<{len(entries)}I", *(e[1] for e in entries))
    body += struct.pack(f"<{len(entries)}H", *(e[2] for e in entries))
    body += new + b"\0"

    header, rawsize = headers + 40 * nsec, align(len(body), falign)
    if any(d[header:header + 40]):
        sys.exit("kernelbase.dll: no room for another section")
    struct.pack_into("<5I", d, directory + 20,
                     nfuncs + 1, nnames + 1, va, va + names_at, va + ords_at)
    struct.pack_into("<8sIIIIIIHHI", d, header, b".edat2",
                     len(body), va, rawsize, raw, 0, 0, 0, 0, 0x40000040)
    struct.pack_into("<H", d, pe + 6, nsec + 1)
    struct.pack_into("<I", d, opt + 56, va + align(len(body), salign))
    return bytes(d) + bytes(raw - len(d)) + body + bytes(rawsize - len(body))


dlls = Path(sys.argv[1]) / "lib/wine/x86_64-windows"
bcrypt, kernelbase = dlls / "bcrypt.dll", dlls / "kernelbase.dll"
patched = [
    (bcrypt, patch_bcrypt(bcrypt.read_bytes())),
    (kernelbase, add_export_alias(kernelbase.read_bytes(),
                                  b"QueryUnbiasedInterruptTimePrecise",
                                  b"QueryUnbiasedInterruptTime")),
]
for path, data in patched:
    path.write_bytes(data)
    print("patched", path.name)
