#!/usr/bin/env python3
"""Generates a tiny original public-domain synthetic Nintendo DS homebrew ROM (.nds + .zip)
for smoke testing melonDS under FreeBIOS without any copyrighted assets."""

from pathlib import Path
import struct
import sys
import zipfile


def crc16_modbus(data: bytes) -> int:
    crc = 0xFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ 0xA001
            else:
                crc >>= 1
    return crc & 0xFFFF


def build_nds_homebrew() -> bytes:
    rom = bytearray(0x1000)

    # Game title (12 bytes) + Game code "####" (homebrew marker) + Maker code "00"
    rom[0x00:0x0C] = b"GIZLET TEST\x00"
    rom[0x0C:0x10] = b"####"
    rom[0x10:0x12] = b"00"
    rom[0x12] = 0x00  # UnitCode: NDS
    rom[0x14] = 0x00  # Device capacity (128KB min header field)

    # ARM9 binary: offset 0x200 (< 0x4000 -> homebrew), entry/ram 0x02000000, size 0x100
    struct.pack_into("<IIII", rom, 0x20, 0x00000200, 0x02000000, 0x02000000, 0x00000100)
    # ARM7 binary: offset 0x300, entry/ram 0x02380000, size 0x100
    struct.pack_into("<IIII", rom, 0x30, 0x00000300, 0x02380000, 0x02380000, 0x00000100)

    # ROM size & header size
    struct.pack_into("<I", rom, 0x80, len(rom))
    struct.pack_into("<I", rom, 0x84, 0x00000200)

    # Header CRC16 over bytes 0x000..0x15D
    hdr_crc = crc16_modbus(bytes(rom[0x00:0x15E]))
    struct.pack_into("<H", rom, 0x15E, hdr_crc)

    # ARM9 & ARM7 minimal infinite idle loops: `b .` (ARM instruction 0xEAFFFFFE)
    for off in range(0x200, 0x400, 4):
        struct.pack_into("<I", rom, off, 0xEAFFFFFE)

    return bytes(rom)


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(f"usage: {sys.argv[0]} OUT_DIR")
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    nds_bytes = build_nds_homebrew()
    nds_path = out / "test.nds"
    nds_path.write_bytes(nds_bytes)

    zip_path = out / "test.zip"
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("test.nds", nds_bytes)


if __name__ == "__main__":
    main()
