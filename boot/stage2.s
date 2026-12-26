# Legacy BIOS stage-2 loader (loaded at 0000:8000 by boot_sector.s)
# Reads the flat kernel binary via INT 13h/42h into a low bounce buffer and copies it above 1 MiB using INT 15h/87h, collects the E820 memory map into
# RAM1 (0x74b0) and RAM2 (0x7c00), enables 32-bit protected mode, and jumps to KERN_ENTRY

.ifndef KERN_SECTORS
.set KERN_SECTORS, 1
.endif
.ifndef KERN_ENTRY
.set KERN_ENTRY, 0x100000
.endif
.ifndef STAGE2_SECTORS
.set STAGE2_SECTORS, 4
.endif

.code16
.globl stage2_start
stage2_start:
  cli
  xor %ax,%ax
  mov %ax,%ds
  mov %ax,%ss
  mov %ax,%es

  # Preserve the MBR sector at 0x7600 and record the BIOS boot media header
  cld
  mov $0x7c00,%si
  mov $0x7600,%di
  mov $256,%cx
  rep movsw
  movl $0x31424d42,0x7500 # "BMB1"
  movl 0x77b8,%eax
  movl %eax,0x7504
  movl $0,0x7510
  movl $0,0x7520          # Clear any stale UEFI ACPI tag
  movl $0,0x7530          # Clear any stale UEFI firmware tag

  mov $0x7a00,%sp
  movb 0x050f,%dl
  movl 0x0510,%eax
  mov $0x0800,%bx
  mov %bx,%ds
  movb %dl,drive
  movl %eax,primary_lba

  # Start reading the kernel immediately after stage 2.
  addl $STAGE2_SECTORS,%eax
  movl %eax,dap_lba
  movw $KERN_SECTORS,remaining
  movl $KERN_ENTRY,%edi

load_kernel:
  movw remaining,%ax
  cmp $32,%ax
  jbe 1f
  mov $32,%ax
1:movw %ax,chunk
  movw %ax,dap_count
  mov $dap,%si
  mov drive,%dl
  mov $0x42,%ah
  int $0x13
  jc disk_error

  # Copy the bounce buffer (0x10000) to EDI via INT 15h/87h.
  movw %di,move_dst+2
  movl %edi,%eax
  shrl $16,%eax
  movb %al,move_dst+4
  movb %ah,move_dst+7
  xor %ax,%ax
  mov %ax,%es
  mov $(move_gdt+0x8000),%si
  movw chunk,%cx
  shlw $8,%cx  # Word count = sectors * 256
  mov $0x8700,%ax
  int $0x15
  jc disk_error

  mov $0x0800,%ax
  mov %ax,%ds
  movw chunk,%ax
  movzwl %ax,%eax
  addl %eax,dap_lba
  shll $9,%eax
  addl %eax,%edi
  movw chunk,%ax
  subw %ax,remaining
  jnz load_kernel

  # Clear the boot info video block, the kernel performs VBE discovery itself
  xor %ax,%ax
  mov %ax,%es
  mov $0x7000,%di
  mov $128,%cx
  cld
  rep stosw
  call detect_ram

  # Switch to 32-bit protected mode and transfer control to KERN_ENTRY
  cli
  lgdt gd_desc
  mov %cr0,%eax
  or $1,%eax
  mov %eax,%cr0
  data32 ljmp $0x08,$(pm32+0x8000)

disk_error:
  mov $0x53,%al
  mov $0x3f8,%dx
  out %al,%dx
  cli
1:hlt
  jmp 1b

# Query INT 15h/E820 for usable RAM and publish:
#   0x74b0  "RAM1" magic
#   0x74b4  low identity map ceiling (4 MiB aligned, capped at 3 GiB)
#   0x74bc  full 64-bit usable RAM top
#   0x74c4  lowest >= 4 GiB base address
#   0x74cc  flags (bit 0: high RAM present, bit 1: RAM2 table populated)
#   0x7c00  "RAM2" magic + count + up to 32 (base_u64, length_u64) high spans
detect_ram:
  pusha
  push %es
  movl $0,ramlow
  movl $0,ramtop64
  movl $0,ramtop64+4
  movl $0,ramhighbase
  movl $0,ramhighbase+4
  movl $0,ramflags
  movl $0,ram2_count
  mov $0x0800,%ax
  mov %ax,%es
  xor %ebx,%ebx
  mov $128,%esi
1:
  movl $0xE820,%eax
  movl $0x534d4150,%edx
  movl $24,%ecx
  mov $e820buf,%di
  int $0x15
  jc 2f
  cmpl $0x534d4150,%eax
  jne 2f
  cmpl $1,16(%di) # Type 1 = usable RAM
  jne 3f
  movl (%di),%eax
  movl 4(%di),%edx
  addl 8(%di),%eax
  adcl 12(%di),%edx
  jc 3f
  test %edx,%edx
  jnz 10f
  cmpl $0x00800000,%eax # Ignore regions ending below 8 MiB
  jb 3f
10:
  # Cap at 52-bit physical address limit (4 PiB)
  cmpl $0x00100000,%edx
  jb 11f
  ja 12f
  test %eax,%eax
  jz 11f
12:
  movl $0x00100000,%edx
  xor %eax,%eax
11:
  cmpl ramtop64+4,%edx
  ja 13f
  jb 14f
  cmpl ramtop64,%eax
  jbe 14f
13:
  movl %eax,ramtop64
  movl %edx,ramtop64+4
14:
  pushl %eax
  pushl %edx
  # Ranges starting below 3 GiB, clamped at the 3 GiB PCI hole
  cmpl $0,4(%di)
  jne 15f
  movl (%di),%ecx
  cmpl $0xc0000000,%ecx
  jae 15f
  test %edx,%edx
  jnz 17f
  cmpl $0xc0000000,%eax
  jbe 18f
17:
  movl $0xc0000000,%eax
18:
  cmpl ramlow,%eax
  jbe 15f
  movl %eax,ramlow
15:
  popl %edx
  popl %eax
  # Record spans extending above 4 GiB
  cmpl $1,%edx
  jb 3f
  ja 19f
  test %eax,%eax
  jz 3f
19:
  movl (%di),%ecx
  movl 4(%di),%ebp
  test %ebp,%ebp
  jnz 21f
  xor %ecx,%ecx
  movl $1,%ebp
21:
  cmpl $0,ramflags
  je 20f
  cmpl ramhighbase+4,%ebp
  ja 22f
  jb 20f
  cmpl ramhighbase,%ecx
  jae 22f
20:
  movl %ecx,ramhighbase
  movl %ebp,ramhighbase+4
  movl $1,ramflags
22:
  subl %ecx,%eax
  sbbl %ebp,%edx
  jc 3f
  movl %eax,%edi
  orl %edx,%edi
  jz 3f
  movl ram2_count,%edi
  cmpl $32,%edi
  jae 3f
  shll $4,%edi
  addl $0x7c10,%edi
  push %es
  push %ax
  xor %ax,%ax
  mov %ax,%es
  pop %ax
  movl %ecx,%es:(%di)
  movl %ebp,%es:4(%di)
  movl %eax,%es:8(%di)
  movl %edx,%es:12(%di)
  pop %es
  incl ram2_count
3:
  test %ebx,%ebx
  jz 2f
  dec %esi
  jnz 1b
2:
  xor %ax,%ax
  mov %ax,%es
  movl $0x324d4152,%es:0x7c00 # "RAM2"
  movl ram2_count,%eax
  movl %eax,%es:0x7c04
  movl $0,%es:0x7c08
  movl $0,%es:0x7c0c
  test %eax,%eax
  jz 4f
  orl $2,ramflags
4:
  movl ramlow,%eax
  andl $0xffc00000,%eax # 4 MiB granularity for PSE identity mapping
  cmpl $0x00800000,%eax
  jb 5f
  movl $0x314d4152,%es:0x74b0 # "RAM1"
  movl %eax,%es:0x74b4
  movl ramtop64,%eax
  movl %eax,%es:0x74bc
  movl ramtop64+4,%eax
  movl %eax,%es:0x74c0
  movl ramhighbase,%eax
  movl %eax,%es:0x74c4
  movl ramhighbase+4,%eax
  movl %eax,%es:0x74c8
  movl ramflags,%eax
  movl %eax,%es:0x74cc
5:
  pop %es
  popa
  ret

.code32
pm32:
  mov $0x10,%ax
  mov %ax,%ds
  mov %ax,%es
  mov %ax,%ss
  ljmpl $0x08,$KERN_ENTRY

.code16
.align 4
dap:
  .byte 0x10,0
dap_count:
  .word 1
  .word 0
  .word 0x1000
dap_lba:
  .long 0
  .long 0
drive:
  .byte 0
remaining:
  .word 0
chunk:
  .word 0
.align 4
primary_lba:
  .long 0
.align 8
move_gdt:
  .quad 0
  .quad 0
move_src:
  .word 0xffff,0x0000
  .byte 1,0x93,0,0
move_dst:
  .word 0xffff,0
  .byte 0,0x93,0,0
  .quad 0
  .quad 0
.align 4
gd_desc:
  .word gde-gdt-1
  .long gdt+0x8000
gdt:
  .quad 0
  .quad 0x00cf9a000000ffff
  .quad 0x00cf92000000ffff
gde:
.align 4
e820buf:     .fill 24,1,0
ramlow:      .long 0
ramtop64:    .long 0,0
ramhighbase: .long 0,0
ramflags:    .long 0
ram2_count:  .long 0
