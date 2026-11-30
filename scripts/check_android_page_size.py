"""Check native ELF and ZIP alignment of an Android APK for 16 KiB devices."""

import argparse
import struct
from pathlib import Path
from zipfile import ZIP_STORED, ZipFile

PAGE = 16384
PT_LOAD = 1
PT_GNU_RELRO = 0x6474E552


def elf_errors(library):
    header = library.read(64)
    if header[:6] != b"\x7fELF\x02\x01":
        return ["expected a 64-bit little-endian ELF library"]
    offset = struct.unpack_from("<Q", header, 32)[0]
    size, count = struct.unpack_from("<HH", header, 54)
    library.seek(offset)
    segments = [struct.unpack_from("<IIQQQQQQ", library.read(size)) for _ in range(count)]
    errors = []
    writable = []
    for kind, flags, offset, address, _, _, length, alignment in segments:
        if kind == PT_LOAD:
            if alignment < PAGE or (offset - address) % PAGE:
                errors.append(f"LOAD at {address:#x} has alignment {alignment:#x} or incongruent offset")
            if flags & 2:
                writable.append((address, address + length))
    for kind, _, _, address, _, _, length, _ in segments:
        end = address + length
        if kind == PT_GNU_RELRO and end % PAGE and any(start <= address < end < limit for start, limit in writable):
            errors.append(f"writable data shares the last RELRO page at {end:#x}")
    return errors


def verify(apk):
    checked = 0
    failures = []
    with ZipFile(apk) as archive, apk.open("rb") as raw:
        for info in archive.infolist():
            if not info.filename.startswith(("lib/arm64-v8a/", "lib/x86_64/")) or not info.filename.endswith(".so"):
                continue
            checked += 1
            with archive.open(info) as library:
                errors = elf_errors(library)
            if info.compress_type == ZIP_STORED:
                raw.seek(info.header_offset + 26)
                name_size, extra_size = struct.unpack("<HH", raw.read(4))
                if (info.header_offset + 30 + name_size + extra_size) % PAGE:
                    errors.append("uncompressed library is not page aligned inside the ZIP")
            failures.extend(f"{info.filename}: {error}" for error in errors)
    if not checked:
        failures.append("no arm64-v8a or x86_64 libraries found")
    if failures:
        raise SystemExit("\n".join(failures))
    print(f"{apk}: {checked} native libraries passed 16 KiB ELF and ZIP checks")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    verify(parser.parse_args().apk)
