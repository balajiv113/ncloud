"""Check all 64-bit Android native libraries in a release APK or AAB for 16 KB pages."""

import struct
import sys
import zipfile


def validate(archive):
    checked = 0
    with zipfile.ZipFile(archive) as bundle:
        for name in bundle.namelist():
            if not name.endswith('.so') or not {'arm64-v8a', 'x86_64'}.intersection(name.split('/')):
                continue
            with bundle.open(name) as lib:
                header = lib.read(64)
                if not header.startswith(b'\x7fELF\x02\x01'):
                    raise ValueError(f'{name}: expected little-endian ELF64')
                table, = struct.unpack_from('<Q', header, 32)
                stride, count = struct.unpack_from('<HH', header, 54)
                lib.seek(table)
                loads = 0
                for _ in range(count):
                    kind, _, offset, address, _, _, _, alignment = struct.unpack_from('<II6Q', lib.read(stride))
                    if kind != 1:  # PT_LOAD
                        continue
                    if alignment < 16384 or (address - offset) % 16384:
                        raise ValueError(f'{name}: incompatible 16 KB load alignment')
                    loads += 1
                if not loads:
                    raise ValueError(f'{name}: no load segments')
                checked += 1
    if not checked:
        raise ValueError('No Android 64-bit libraries found')
    print(f'{archive}: {checked} 64-bit native libraries aligned for 16 KB pages')


if __name__ == '__main__':
    for archive in sys.argv[1:]:
        validate(archive)
