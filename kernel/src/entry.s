# 32-bit protected mode kernel entry (flat binary linked at 0x100000).
# Both the BIOS stage-2 loader and the UEFI loader transfer control here in 32-bit protected mode with interrupts disabled and paging off.
# This routine installs my GDT/TSS/IDT, probes VBE video on Legacy BIOS (skipped on UEFI), builds 4 MiB PSE identity page tables covering low RAM and the framebuffer,
# enables paging, switches to the kernel stack, and calls kstart()

.section .text
.code32
.globl picokrnl_entry
.globl _picokrnl_entry
picokrnl_entry:
_picokrnl_entry:
    cli
    lgdt gd_desc
    ljmp $0x08,$1f
1:
    mov $0x10,%ax
    mov %ax,%ds
    mov %ax,%es
    mov %ax,%fs
    mov %ax,%gs
    mov %ax,%ss
    mov $0x7c00,%esp

    # Probe VBE framebuffer on Legacy BIOS (returns immediately on UEFI)
    call _bios_video_init

    # Zero BSS (page directory, IDT, TSS, kernel stack)
    mov $bss_start,%edi
    mov $bss_end,%ecx
    sub %edi,%ecx
    xor %eax,%eax
    cld
    rep stosb

    # Populate and load the 32-bit TSS descriptor at selector 0x30.
    mov $tss,%eax
    movw $103,gd+0x30 # Limit bits 0..15
    mov %ax,gd+0x30+2 # Base bits 0..15
    shr $16,%eax
    mov %al,gd+0x30+4 # Base bits 16..23
    movb $0x89,gd+0x30+5 # Present, DPL 0, available 32-bit TSS
    movb $0x00,gd+0x30+6 # Byte granularity, limit bits 16..19 = 0
    mov %ah,gd+0x30+7 # Base bits 24..31
    movl $kstack+16384,tss+4 # ESP0
    movw $0x10,tss+8 # SS0
    mov $0x30,%ax
    ltr %ax

    # Populate all 256 IDT vectors with the default halt stub
    mov $idt,%edi
    mov $256,%ecx
2:
    mov $exc_stub,%eax
    mov %ax,(%edi) # Offset bits 0..15
    movw $0x08,2(%edi) # Kernel code selector
    movw $0x8e00,4(%edi) # Present, DPL 0, 32-bit interrupt gate
    shr $16,%eax
    mov %ax,6(%edi) # Offset bits 16..31
    add $8,%edi
    dec %ecx
    jnz 2b
    lidt idd

    # Identity-map usable low RAM in 4 MiB PSE pages (fallback: 76 MiB)
    mov $0x04c00000,%ebx
    cmpl $0x314d4152,0x74b0   # "RAM1"
    jne 3f
    mov 0x74b4,%ebx
    cmp $0x00800000,%ebx
    jb 3f
    cmp $0xc0000000,%ebx
    jbe 4f
    mov $0xc0000000,%ebx
4:
    and $0xffc00000,%ebx
    cmp $0x00800000,%ebx
    jae 3f
    mov $0x04c00000,%ebx
3:
    movl $0x314d4152,0x74b0
    mov %ebx,0x74b4

    mov $ptab,%edi
    mov %ebx,%ecx
    shr $22,%ecx
    xor %edx,%edx
5:
    mov %edx,%eax
    shl $22,%eax
    or $0x83,%eax             # P | RW | PSE (4 MiB)
    mov %eax,(%edi,%edx,4)
    inc %edx
    cmp %ecx,%edx
    jb 5b

    # Identity-map 20 MiB (5 x 4 MiB PSE pages) for an LFB above mapped RAM.
    testw $0x80,0x7000
    jz 6f
    mov 0x7028,%eax
    test %eax,%eax
    jz 6f
    and $0xffc00000,%eax
    cmp %ebx,%eax
    jb 6f
    mov %eax,%edx
    shr $22,%edx
    mov $5,%ecx
7:
    cmp $1024,%edx
    jae 6f
    mov %eax,%esi
    or $0x93,%esi # P | RW | PCD | PSE (4 MiB)
    mov %esi,ptab(,%edx,4)
    add $0x400000,%eax
    inc %edx
    dec %ecx
    jnz 7b
6:
    mov $ptab,%eax
    mov %eax,%cr3
    mov %cr4,%eax
    and $0xffffffdf,%eax # Clear PAE (bit 5)
    or $0x10,%eax # Enable PSE (bit 4)
    mov %eax,%cr4
    mov %cr0,%eax
    or $0x80000001,%eax # Enable PG (bit 31) and PE (bit 0)
    mov %eax,%cr0

    mov $kstack+16384,%esp
    call _kstart
    jmp _cpu_halt

.section .text
exc_stub:
    cli
1:  hlt
    jmp 1b

# Port I/O and halt helpers called from D via extern(C)
.globl _inp
_inp:
    movzwl 4(%esp),%edx
    xor %eax,%eax
    in %dx,%al
    ret

.globl _outp
_outp:
    movzwl 4(%esp),%edx
    movzbl 8(%esp),%eax
    out %al,%dx
    ret

.globl _cpu_halt
_cpu_halt:
    cli
1:  hlt
    jmp 1b

.globl __assert
__assert:
    ret

.section .data
.align 8
gd:
    .quad 0                   # 0x00: null
    .quad 0x00cf9a000000ffff  # 0x08: 32-bit kernel code
    .quad 0x00cf92000000ffff  # 0x10: 32-bit kernel data
    .quad 0x00cffa000000ffff  # 0x18: 32-bit user code
    .quad 0x00cff2000000ffff  # 0x20: 32-bit user data
    .quad 0                   # 0x28: unused
    .quad 0                   # 0x30: 32-bit TSS
    .quad 0x00009a008000ffff  # 0x38: 16-bit real-mode code (base 0x8000)
    .quad 0x000092000000ffff  # 0x40: 16-bit real-mode data (base 0x0000)
gde:
gd_desc:
    .word gde-gd-1
    .long gd

idd:
    .word ide-idt-1
    .long idt

.section .bss
.align 4096
bss_start:
ptab:
    .fill 1024,4,0 # 4 KiB page directory
.align 16
idt:
    .fill 256,8,0 # 256-entry IDT
ide:
tss:
    .fill 104,1,0 # 32-bit TSS
.align 16
kstack:
    .fill 16384,1,0 # 16 KiB kernel stack
bss_end:
