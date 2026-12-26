//! Picokrnl UEFI bootloader (i686-unknown-uefi and x86_64-unknown-uefi).
//!
//! Copies the embedded 32-bit flat kernel binary to its linked load address,
//! populates the shared low-memory boot-info page at 0x7000 (GOP framebuffer,
//! ACPI RSDP, RAM1/RAM2 memory ceilings), exits UEFI Boot Services, and
//! transfers control to the 32-bit protected-mode kernel entry point.

#![no_std]
#![no_main]

use core::ffi::c_void;
use core::panic::PanicInfo;
use core::ptr;

type Handle = *mut c_void;
type Status = usize;

const EFI_SUCCESS: Status = 0;
const ALLOCATE_ADDRESS: u32 = 2;
const LOADER_DATA: u32 = 2;

const BOOTINFO_BASE: u64 = 0x7000;
const KERNEL_ALLOC_PAGES: usize = 512; // 2 MiB reservation for kernel + BSS
const MAX_PAE_ADDR: u64 = 1u64 << 52;
const HIGH_RAM_BASE: u64 = 0x1_0000_0000;
const RAM2_MAX_REGIONS: usize = 32;

const KERNEL: &[u8] = include_bytes!(env!("PICO_KERNEL_BIN"));
const KERNEL_ENTRY: u32 = parse_hex_u32(env!("PICO_KERNEL_ENTRY"));

const fn parse_hex_u32(s: &str) -> u32 {
    let bytes = s.as_bytes();
    let mut i = 0;
    let mut val = 0u32;
    while i < bytes.len() {
        let digit = match bytes[i] {
            b'0'..=b'9' => (bytes[i] - b'0') as u32,
            b'a'..=b'f' => (bytes[i] - b'a' + 10) as u32,
            b'A'..=b'F' => (bytes[i] - b'A' + 10) as u32,
            _ => panic!("PICO_KERNEL_ENTRY must be plain hexadecimal without 0x prefix"),
        };
        val = (val << 4) | digit;
        i += 1;
    }
    val
}

// Minimal UEFI ABI definitions

#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq)]
struct Guid {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [u8; 8],
}

const GOP_GUID: Guid = Guid {
    data1: 0x9042_a9de,
    data2: 0x23dc,
    data3: 0x4a38,
    data4: [0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a],
};

const ACPI_20_GUID: Guid = Guid {
    data1: 0x8868_e871,
    data2: 0xe4f1,
    data3: 0x11d3,
    data4: [0xbc, 0x22, 0x00, 0x80, 0xc7, 0x3c, 0x88, 0x81],
};

const ACPI_10_GUID: Guid = Guid {
    data1: 0xeb9d_2d30,
    data2: 0x2d88,
    data3: 0x11d3,
    data4: [0x9a, 0x16, 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d],
};

#[repr(C)]
struct TableHeader {
    signature: u64,
    revision: u32,
    header_size: u32,
    crc32: u32,
    reserved: u32,
}

#[repr(C)]
struct ConfigTable {
    vendor_guid: Guid,
    vendor_table: Handle,
}

#[repr(C)]
struct SystemTable {
    hdr: TableHeader,
    firmware_vendor: *mut u16,
    firmware_revision: u32,
    console_in_handle: Handle,
    con_in: Handle,
    console_out_handle: Handle,
    con_out: Handle,
    stderr_handle: Handle,
    stderr: Handle,
    runtime_services: Handle,
    boot_services: *mut BootServices,
    number_of_table_entries: usize,
    configuration_table: *const ConfigTable,
}

#[repr(C)]
struct BootServices {
    hdr: TableHeader,
    raise_tpl: usize,
    restore_tpl: usize,
    allocate_pages: extern "efiapi" fn(u32, u32, usize, *mut u64) -> Status,
    free_pages: usize,
    get_memory_map: extern "efiapi" fn(*mut usize, *mut u8, *mut usize, *mut usize, *mut u32) -> Status,
    allocate_pool: extern "efiapi" fn(u32, usize, *mut *mut u8) -> Status,
    free_pool: extern "efiapi" fn(*mut u8) -> Status,
    create_event: usize,
    set_timer: usize,
    wait_for_event: usize,
    signal_event: usize,
    close_event: usize,
    check_event: usize,
    install_protocol: usize,
    reinstall_protocol: usize,
    uninstall_protocol: usize,
    handle_protocol: usize,
    reserved: usize,
    register_notify: usize,
    locate_handle: usize,
    locate_device_path: usize,
    install_configuration: usize,
    load_image: usize,
    start_image: usize,
    exit: usize,
    unload_image: usize,
    exit_boot_services: extern "efiapi" fn(Handle, usize) -> Status,
    get_next_monotonic_count: usize,
    stall: usize,
    set_watchdog_timer: usize,
    connect_controller: usize,
    disconnect_controller: usize,
    open_protocol: usize,
    close_protocol: usize,
    open_protocol_info: usize,
    protocols_per_handle: usize,
    locate_handle_buffer: usize,
    locate_protocol: extern "efiapi" fn(*const Guid, *mut c_void, *mut Handle) -> Status,
}

#[repr(C)]
struct MemoryDescriptor {
    ty: u32,
    pad: u32,
    physical_start: u64,
    virtual_start: u64,
    number_of_pages: u64,
    attribute: u64,
}

#[repr(C)]
struct GopInfo {
    version: u32,
    width: u32,
    height: u32,
    pixel_format: u32,
    masks: [u32; 4],
    pixels_per_scanline: u32,
}

#[repr(C)]
struct GopMode {
    max_mode: u32,
    mode: u32,
    info: *mut GopInfo,
    info_size: usize,
    framebuffer_base: u64,
    framebuffer_size: usize,
}

#[repr(C)]
struct Gop {
    query_mode: usize,
    set_mode: usize,
    blt: usize,
    mode: *mut GopMode,
}

// Boot info discovery helpers

/// Publish the ACPI RSDP pointer at 0x7520 ("ACP1") if it lies below 4 GiB 
unsafe fn record_acpi(st: &SystemTable) {
    if st.configuration_table.is_null() {
        return;
    }
    let count = st.number_of_table_entries.min(128);
    for target in [ACPI_20_GUID, ACPI_10_GUID] {
        for i in 0..count {
            let entry = &*st.configuration_table.add(i);
            let addr = entry.vendor_table as usize;
            if entry.vendor_guid == target && addr > 0 && (addr as u64) <= u32::MAX as u64 {
                ptr::write_unaligned(0x7520 as *mut u32, 0x3150_4341); // "ACP1"
                ptr::write_unaligned(0x7524 as *mut u32, addr as u32);
                return;
            }
        }
    }
}

/// Query UEFI GOP and populate the VBE-compatible video header at 0x7000
unsafe fn record_framebuffer(bs: &BootServices) {
    let mut proto: Handle = ptr::null_mut();
    if (bs.locate_protocol)(&GOP_GUID, ptr::null_mut(), &mut proto) != EFI_SUCCESS || proto.is_null() {
        return;
    }

    let gop = &*(proto as *const Gop);
    if gop.mode.is_null() || (*gop.mode).info.is_null() {
        return;
    }
    let mode = &*gop.mode;
    let info = &*mode.info;

    if mode.framebuffer_base > u32::MAX as u64
        || info.width == 0
        || info.width > 4096
        || info.height == 0
        || info.height > 2160
        || info.pixels_per_scanline < info.width
        || info.pixels_per_scanline > 16383
    {
        return;
    }

    let masks = match info.pixel_format {
        0 => [0x0000_00ff, 0x0000_ff00, 0x00ff_0000], // RGBX
        1 => [0x00ff_0000, 0x0000_ff00, 0x0000_00ff], // BGRX
        2 => [info.masks[0], info.masks[1], info.masks[2]],
        _ => return,
    };

    let mut used = 0u32;
    let mut fields = [0u8; 6];
    for ch in 0..3 {
        let mask = masks[ch];
        let bits = mask.count_ones();
        let shift = mask.trailing_zeros();
        if bits == 0 || bits > 8 || (mask & used) != 0 || (mask >> shift) != (1u32 << bits) - 1 {
            return;
        }
        used |= mask;
        fields[ch * 2] = bits as u8;
        fields[ch * 2 + 1] = shift as u8;
    }

    ptr::write_volatile(0x7000 as *mut u16, 0x0081); // Linear framebuffer present
    ptr::write_volatile(0x7010 as *mut u16, (info.pixels_per_scanline * 4) as u16);
    ptr::write_volatile(0x7012 as *mut u16, info.width as u16);
    ptr::write_volatile(0x7014 as *mut u16, info.height as u16);
    ptr::write_volatile(0x7019 as *mut u8, 32); // 32 bpp
    ptr::write_volatile(0x701b as *mut u8, 6);  // Direct color
    ptr::copy_nonoverlapping(fields.as_ptr(), 0x701f as *mut u8, 6);
    ptr::write_volatile(0x7028 as *mut u32, mode.framebuffer_base as u32);
}

fn add_high_region(
    regions: &mut [(u64, u64); RAM2_MAX_REGIONS],
    count: &mut usize,
    mut start: u64,
    mut end: u64,
) {
    start = start.max(HIGH_RAM_BASE);
    end = end.min(MAX_PAE_ADDR);
    if end <= start {
        return;
    }

    // Coalesce overlapping or adjacent spans
    let mut i = 0;
    while i < *count {
        let (rs, re) = regions[i];
        if start <= re && rs <= end {
            start = start.min(rs);
            end = end.max(re);
            let last = *count - 1;
            for j in i..last {
                regions[j] = regions[j + 1];
            }
            regions[last] = (0, 0);
            *count -= 1;
        } else {
            i += 1;
        }
    }

    let pos = regions[..*count].iter().position(|r| r.0 > start).unwrap_or(*count);
    if *count < RAM2_MAX_REGIONS {
        for j in (pos..*count).rev() {
            regions[j + 1] = regions[j];
        }
        regions[pos] = (start, end);
        *count += 1;
    } else if pos < RAM2_MAX_REGIONS {
        for j in (pos..RAM2_MAX_REGIONS - 1).rev() {
            regions[j + 1] = regions[j];
        }
        regions[pos] = (start, end);
    }
}

/// Snapshot UEFI memory descriptors and publish RAM1 (0x74b0) and RAM2 (0x7c00)
unsafe fn record_memory_map(bs: &BootServices) {
    let (mut map_size, mut map_key, mut desc_size, mut desc_ver) = (0usize, 0usize, 0usize, 0u32);
    let _ = (bs.get_memory_map)(&mut map_size, ptr::null_mut(), &mut map_key, &mut desc_size, &mut desc_ver);
    if desc_size < core::mem::size_of::<MemoryDescriptor>() {
        return;
    }

    let alloc_size = map_size.saturating_add(desc_size * 8);
    let mut map_buf: *mut u8 = ptr::null_mut();
    if (bs.allocate_pool)(LOADER_DATA, alloc_size, &mut map_buf) != EFI_SUCCESS {
        return;
    }

    map_size = alloc_size;
    if (bs.get_memory_map)(&mut map_size, map_buf, &mut map_key, &mut desc_size, &mut desc_ver) != EFI_SUCCESS {
        let _ = (bs.free_pool)(map_buf);
        return;
    }

    let mut top = 0u64;
    let mut low = 0u64;
    let mut high_min = 0u64;
    let mut high_seen = false;
    let mut regions = [(0u64, 0u64); RAM2_MAX_REGIONS];
    let mut region_count = 0usize;

    for i in 0..(map_size / desc_size) {
        let desc = &*(map_buf.add(i * desc_size) as *const MemoryDescriptor);
        // Usable memory types: LoaderCode/Data, BootServicesCode/Data, Conventional, ACPIReclaim
        if matches!(desc.ty, 1 | 2 | 3 | 4 | 7 | 9) {
            let start = desc.physical_start;
            let end = start.saturating_add(desc.number_of_pages.saturating_mul(4096));
            if end > top {
                top = end.min(MAX_PAE_ADDR);
            }
            if start < 0xc000_0000 {
                low = low.max(end.min(0xc000_0000));
            }
            if end > HIGH_RAM_BASE {
                add_high_region(&mut regions, &mut region_count, start, end);
                let hstart = start.max(HIGH_RAM_BASE);
                if !high_seen || hstart < high_min {
                    high_min = hstart;
                    high_seen = true;
                }
            }
        }
    }

    let _ = (bs.free_pool)(map_buf);

    ptr::write_unaligned(0x7c00 as *mut u32, 0x324d_4152); // "RAM2"
    ptr::write_unaligned(0x7c04 as *mut u32, region_count as u32);
    ptr::write_unaligned(0x7c08 as *mut u32, 0);
    ptr::write_unaligned(0x7c0c as *mut u32, 0);
    for (i, &(rs, re)) in regions[..region_count].iter().enumerate() {
        let slot = 0x7c10 + i * 16;
        ptr::write_unaligned(slot as *mut u64, rs);
        ptr::write_unaligned((slot + 8) as *mut u64, re.saturating_sub(rs));
    }

    let low_aligned = low & !0x003f_ffff;
    if low_aligned >= 0x0080_0000 {
        let flags = (if high_seen { 1 } else { 0 }) | (if region_count > 0 { 2 } else { 0 });
        ptr::write_unaligned(0x74b0 as *mut u32, 0x314d_4152); // "RAM1"
        ptr::write_unaligned(0x74b4 as *mut u32, low_aligned as u32);
        ptr::write_unaligned(0x74bc as *mut u32, top as u32);
        ptr::write_unaligned(0x74c0 as *mut u32, (top >> 32) as u32);
        ptr::write_unaligned(0x74c4 as *mut u32, high_min as u32);
        ptr::write_unaligned(0x74c8 as *mut u32, (high_min >> 32) as u32);
        ptr::write_unaligned(0x74cc as *mut u32, flags);
    }
}

/// Exit UEFI Boot Services, retrying once if the memory map key changes
unsafe fn exit_boot_services(image: Handle, bs: &BootServices) -> bool {
    let (mut map_size, mut map_key, mut desc_size, mut desc_ver) = (0usize, 0usize, 0usize, 0u32);
    let _ = (bs.get_memory_map)(&mut map_size, ptr::null_mut(), &mut map_key, &mut desc_size, &mut desc_ver);
    let alloc_size = map_size.saturating_add(desc_size * 8);
    let mut map_buf: *mut u8 = ptr::null_mut();
    if (bs.allocate_pool)(LOADER_DATA, alloc_size, &mut map_buf) != EFI_SUCCESS {
        return false;
    }

    for _ in 0..4 {
        map_size = alloc_size;
        if (bs.get_memory_map)(&mut map_size, map_buf, &mut map_key, &mut desc_size, &mut desc_ver) != EFI_SUCCESS {
            return false;
        }
        if (bs.exit_boot_services)(image, map_key) == EFI_SUCCESS {
            return true;
        }
    }
    false
}

// Kernel handoff (x86 direct jump / x86_64 long-to-protected trampoline)

#[cfg(target_arch = "x86")]
unsafe fn jump_to_kernel() -> ! {
    core::arch::asm!(
        "cli",
        "jmp {entry}",
        entry = in(reg) KERNEL_ENTRY,
        options(noreturn)
    );
}

#[cfg(target_arch = "x86_64")]
core::arch::global_asm!(
    r#"
.section .text
.global uefi_jump32
uefi_jump32:
    cli
    lgdt [rip + gdt64_desc]
    push 0x08
    mov eax, 0x7100
    push rax
    retfq
.align 8
gdt64:
    .quad 0
    .quad 0x00cf9a000000ffff
    .quad 0x00cf92000000ffff
gdt64_end:
gdt64_desc:
    .word gdt64_end - gdt64 - 1
    .quad gdt64
.code64
"#
);

/// Staging a 32-bit compat mode trampoline at 0x7100 (identity mapped low memory) that disables paging, clears PAE and EFER.LME, and jumps to ENTRY
#[cfg(target_arch = "x86_64")]
unsafe fn stage_compat_trampoline() {
    let mut stub: [u8; 43] = [
        0x0f, 0x20, 0xc0,                         // mov eax, cr0
        0x25, 0xff, 0xff, 0xff, 0x7f,             // and eax, 0x7fffffff (clear PG)
        0x0f, 0x22, 0xc0,                         // mov cr0, eax
        0x0f, 0x20, 0xe0,                         // mov eax, cr4
        0x25, 0xdf, 0xff, 0xff, 0xff,             // and eax, 0xffffffdf (clear PAE)
        0x0f, 0x22, 0xe0,                         // mov cr4, eax
        0xb9, 0x80, 0x00, 0x00, 0xc0,             // mov ecx, 0xc0000080 (IA32_EFER)
        0x0f, 0x32,                               // rdmsr
        0x25, 0xff, 0xfe, 0xff, 0xff,             // and eax, 0xfffffeff (clear LME)
        0x0f, 0x30,                               // wrmsr
        0xb8, 0x00, 0x00, 0x00, 0x00,             // mov eax, KERNEL_ENTRY
        0xff, 0xe0,                               // jmp eax
    ];
    stub[37..41].copy_from_slice(&KERNEL_ENTRY.to_le_bytes());
    ptr::copy_nonoverlapping(stub.as_ptr(), 0x7100 as *mut u8, stub.len());
}

#[cfg(target_arch = "x86_64")]
unsafe fn jump_to_kernel() -> ! {
    extern "C" {
        fn uefi_jump32() -> !;
    }
    uefi_jump32()
}

// UEFI entry point

#[no_mangle]
pub extern "efiapi" fn efi_main(image: Handle, st: *mut SystemTable) -> Status {
    unsafe {
        if st.is_null() || (*st).boot_services.is_null() {
            return 1;
        }
        let bs = &*(*st).boot_services;

        let mut bootinfo = BOOTINFO_BASE;
        if (bs.allocate_pages)(ALLOCATE_ADDRESS, LOADER_DATA, 1, &mut bootinfo) != EFI_SUCCESS {
            return 2;
        }
        ptr::write_bytes(BOOTINFO_BASE as *mut u8, 0, 4096);
        ptr::write_volatile(0x7530 as *mut u32, 0x3149_4645); // "EFI1"

        let mut kernel_base = (KERNEL_ENTRY & !4095) as u64;
        if (bs.allocate_pages)(ALLOCATE_ADDRESS, LOADER_DATA, KERNEL_ALLOC_PAGES, &mut kernel_base) != EFI_SUCCESS {
            return 2;
        }
        ptr::copy_nonoverlapping(KERNEL.as_ptr(), KERNEL_ENTRY as *mut u8, KERNEL.len());

        record_acpi(&*st);
        record_framebuffer(bs);
        record_memory_map(bs);

        #[cfg(target_arch = "x86_64")]
        stage_compat_trampoline();

        if !exit_boot_services(image, bs) {
            return 3;
        }
        jump_to_kernel()
    }
}

#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    loop {
        unsafe {
            core::arch::asm!("hlt");
        }
    }
}
