# Picokrnl

Picokrnl is a minimal 32-bit x86 picokernel written by me in D (`-betterC`), x86 assembly, and `no_std` Rust.

It builds into a single hybrid raw disk image (`build/picokrnl.img`) that boots on Legacy BIOS, 32-bit UEFI (`BOOTIA32.EFI`), and 64-bit UEFI (`BOOTX64.EFI`). On Legacy BIOS, a two stage assembly bootloader in `boot/` enables A20, queries E820 memory maps, loads the kernel above 1 MiB, and transitions into 32-bit protected mode. On UEFI, the `no_std` Rust loader in `uefi/` discovers the GOP framebuffer and memory map, exits boot services, drops out of long mode on x86_64, and jumps straight to the same 32-bit kernel entry point.

The kernel itself is roughly 6.5 KiB flat binary compiled with zero runtime or garbage collector. Its assembly entry in `kernel/src/entry.s` sets up a self-contained GDT, TSS, IDT, and 4 MiB PSE identity page tables, while `kernel/src/bios_video.s` handles VBE framebuffer discovery on Legacy BIOS systems. From there, `kernel/src/picokrnl.d` initializes COM1 serial output (`115200 8N1`) and renders a boot screen to the linear framebuffer using an embedded 8×16 bitmap font (`kernel/src/font8x16.d`), falling back to VGA text mode if no framebuffer is available. A small Python script in `tools/mk_esp.py` generates the FAT16 UEFI System Partition inside the final disk image.

## What is this for?

I wrote it as a test of my own skills, however you are free to use and expand on it by the terms dictated in the MIT LICENSE, which is attached to this project.

## Building and Running

Building requires `dmd` (with `lld-link`), GNU binutils (`as`, `objcopy`, `objdump`), Rust with the `i686-unknown-uefi` and `x86_64-unknown-uefi` targets, Python 3, and QEMU. Run `build.ps1` to produce the hybrid disk image and `run.ps1` to boot it under QEMU:

```powershell
.\build.ps1
.\run.ps1 -Firmware uefi -Architecture x86_64
.\run.ps1 -Firmware uefi -Architecture x86
.\run.ps1 -Firmware bios
```
