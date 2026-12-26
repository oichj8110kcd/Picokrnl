#!/usr/bin/env python3
"""Build and install a 4 MiB FAT16 UEFI System Partition into a Picokrnl disk image."""

from __future__ import annotations

import os
import struct
import sys
from pathlib import Path

SECTOR_SIZE = 512
ESP_START_LBA = 16384
ESP_SECTOR_COUNT = 8192  # 4 MiB
RESERVED_SECTORS = 1
NUM_FATS = 2
SECTORS_PER_FAT = 32
ROOT_ENTRIES = 512
ROOT_SECTORS = (ROOT_ENTRIES * 32) // SECTOR_SIZE
DATA_START_SECTOR = RESERVED_SECTORS + NUM_FATS * SECTORS_PER_FAT + ROOT_SECTORS

ATTR_DIRECTORY = 0x10
ATTR_ARCHIVE = 0x20
MBR_PART_OFFSET = 0x1BE
MBR_ESP_SLOT = 1


def make_dir_entry(name_8_3: bytes, attr: int, first_cluster: int, size: int = 0) -> bytes:
    """Encode a 32-byte FAT16 short directory entry."""
    if len(name_8_3) != 11:
        raise ValueError(f"FAT 8.3 name must be 11 bytes, got {name_8_3!r}")
    entry = bytearray(32)
    entry[0:11] = name_8_3
    entry[11] = attr
    struct.pack_into("<H", entry, 26, first_cluster)
    struct.pack_into("<I", entry, 28, size)
    return bytes(entry)


def cluster_offset(cluster: int) -> int:
    """Byte offset of a 1-sector FAT16 cluster within the ESP image."""
    return (DATA_START_SECTOR + (cluster - 2)) * SECTOR_SIZE


def build_esp_filesystem(boot_files: list[tuple[bytes, bytes]]) -> bytearray:
    """Create a 4 MiB FAT16 filesystem containing /EFI/BOOT/<files>."""
    esp = bytearray(ESP_SECTOR_COUNT * SECTOR_SIZE)

    # Boot Sector / BIOS Parameter Block (FAT16)
    esp[0:3] = b"\xeb\x3c\x90"
    esp[3:11] = b"PICOKRNL"
    struct.pack_into("<H", esp, 11, SECTOR_SIZE)
    esp[13] = 1  # Sectors per cluster
    struct.pack_into("<H", esp, 14, RESERVED_SECTORS)
    esp[16] = NUM_FATS
    struct.pack_into("<H", esp, 17, ROOT_ENTRIES)
    struct.pack_into("<H", esp, 19, ESP_SECTOR_COUNT)
    esp[21] = 0xF8  # Fixed disk media descriptor
    struct.pack_into("<H", esp, 22, SECTORS_PER_FAT)
    struct.pack_into("<H", esp, 24, 63)  # Sectors per track
    struct.pack_into("<H", esp, 26, 255)  # Heads
    struct.pack_into("<I", esp, 28, ESP_START_LBA)
    esp[36] = 0x80  # BIOS drive number
    esp[38] = 0x29  # Extended boot signature
    struct.pack_into("<I", esp, 39, 0x504B524E)  # Volume serial ("PKRN")
    esp[43:54] = b"PICOKRNLEFI"
    esp[54:62] = b"FAT16   "
    esp[510:512] = b"\x55\xaa"

    # File Allocation Table: cluster 2 = /EFI, cluster 3 = /EFI/BOOT
    fat = bytearray(SECTORS_PER_FAT * SECTOR_SIZE)
    struct.pack_into("<HHHH", fat, 0, 0xFFF8, 0xFFFF, 0xFFFF, 0xFFFF)

    next_cluster = 4
    allocations: list[tuple[bytes, bytes, int]] = []
    for name, payload in boot_files:
        start_cluster = next_cluster
        cluster_count = max(1, (len(payload) + SECTOR_SIZE - 1) // SECTOR_SIZE)
        for c in range(start_cluster, start_cluster + cluster_count):
            nxt = 0xFFFF if c == start_cluster + cluster_count - 1 else c + 1
            struct.pack_into("<H", fat, c * 2, nxt)
        allocations.append((name, payload, start_cluster))
        next_cluster += cluster_count

    for fat_index in range(NUM_FATS):
        off = (RESERVED_SECTORS + fat_index * SECTORS_PER_FAT) * SECTOR_SIZE
        esp[off : off + len(fat)] = fat

    # Root directory: /EFI
    root_off = (RESERVED_SECTORS + NUM_FATS * SECTORS_PER_FAT) * SECTOR_SIZE
    esp[root_off : root_off + 32] = make_dir_entry(b"EFI        ", ATTR_DIRECTORY, 2)

    # /EFI directory (cluster 2)
    efi_off = cluster_offset(2)
    esp[efi_off : efi_off + 32] = make_dir_entry(b".          ", ATTR_DIRECTORY, 2)
    esp[efi_off + 32 : efi_off + 64] = make_dir_entry(b"..         ", ATTR_DIRECTORY, 0)
    esp[efi_off + 64 : efi_off + 96] = make_dir_entry(b"BOOT       ", ATTR_DIRECTORY, 3)

    # /EFI/BOOT directory (cluster 3)
    boot_off = cluster_offset(3)
    esp[boot_off : boot_off + 32] = make_dir_entry(b".          ", ATTR_DIRECTORY, 3)
    esp[boot_off + 32 : boot_off + 64] = make_dir_entry(b"..         ", ATTR_DIRECTORY, 2)

    for idx, (name, payload, start_cluster) in enumerate(allocations):
        dir_slot = boot_off + (idx + 2) * 32
        esp[dir_slot : dir_slot + 32] = make_dir_entry(name, ATTR_ARCHIVE, start_cluster, len(payload))
        data_off = cluster_offset(start_cluster)
        esp[data_off : data_off + len(payload)] = payload

    return esp


def write_esp_to_image(image_path: Path, esp: bytearray) -> None:
    """Write the ESP partition payload and register it in MBR slot 1 (type 0xEF)."""
    image_size = image_path.stat().st_size
    required_size = (ESP_START_LBA + ESP_SECTOR_COUNT) * SECTOR_SIZE
    if image_size < required_size:
        raise ValueError(f"Disk image ({image_size} bytes) is smaller than required ({required_size} bytes)")

    with image_path.open("r+b") as f:
        mbr = bytearray(f.read(SECTOR_SIZE))
        entry_off = MBR_PART_OFFSET + MBR_ESP_SLOT * 16
        mbr[entry_off : entry_off + 16] = (
            bytes([0x00, 0x00, 0x01, 0x00, 0xEF, 0xFE, 0x3F, 0xFF])
            + struct.pack("<II", ESP_START_LBA, ESP_SECTOR_COUNT)
        )
        f.seek(0)
        f.write(mbr)
        f.seek(ESP_START_LBA * SECTOR_SIZE)
        f.write(esp)


def main(argv: list[str]) -> int:
    if len(argv) != 4:
        print("usage: mk_esp.py <disk.img> <BOOTIA32.EFI> <BOOTX64.EFI>", file=sys.stderr)
        return 2

    image_path = Path(argv[1])
    boot_files = [
        (b"BOOTIA32EFI", Path(argv[2]).read_bytes()),
        (b"BOOTX64 EFI", Path(argv[3]).read_bytes()),
    ]
    esp = build_esp_filesystem(boot_files)
    write_esp_to_image(image_path, esp)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
