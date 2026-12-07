#!/usr/bin/env python3
"""Combine arm64 and arm64e Mach-O dylibs into one universal binary.

ld64.lld emits the arm64e slice with cpusubtype 0, so the subtype is written
into the fat_arch entry here (0x80000002) instead of relying on the linker.
"""
import struct
import sys

ALIGN = 14


def main(arm64_path, arm64e_path, out_path):
    slices = [open(arm64_path, 'rb').read(), open(arm64e_path, 'rb').read()]
    offset = 0x4000
    offsets = []
    for blob in slices:
        offsets.append(offset)
        offset = (offset + len(blob) + (1 << ALIGN) - 1) & ~((1 << ALIGN) - 1)

    def s32(value):
        return value - 2 ** 32 if value >= 2 ** 31 else value

    header = struct.pack('>II', 0xcafebabe, 2)
    for cpu, subtype, blob, off in (
        (12, 0, slices[0], offsets[0]),
        (12, 0x80000002, slices[1], offsets[1]),
    ):
        header += struct.pack('>iiIII', cpu, s32(subtype), off, len(blob), ALIGN)

    out = bytearray(header)
    for blob, off in zip(slices, offsets):
        out += b'\0' * (off - len(out))
        out += blob
    open(out_path, 'wb').write(out)
    print('wrote %s (%d bytes)' % (out_path, len(out)))


if __name__ == '__main__':
    if len(sys.argv) != 4:
        sys.exit('usage: make_fat.py <arm64.dylib> <arm64e.dylib> <out>')
    main(*sys.argv[1:])
