# Legacy BIOS MBR boot sector (stage 1).
# Loads stage 2 from LBA 1 (or the active MBR partition) to 0000:8000 and passes the BIOS drive number and starting LBA in low memory

.ifndef KERN_SECTORS
.set KERN_SECTORS, 4
.endif
.ifndef KERN_ENTRY
.set KERN_ENTRY, 0x8000
.endif

.code16
.globl start
start:
  cli
  xor %ax,%ax
  mov %ax,%ss
  mov $0x7c00,%sp
  mov $0x07c0,%ax
  mov %ax,%ds
  mov %dl,drv
  jmp start_code

  .align 4
dap:
  .byte 0x10,0
  .word 1
dap_off:
  .word 0
dap_seg:
  .word 0x0800
dap_lba:
  .long 1
  .long 0
drv:
  .byte 0

start_code:
  # Enable A20 via the Fast A20 port
  in $0x92,%al
  or $0x02,%al
  out %al,$0x92

  mov $0x07c0,%ax
  mov %ax,%ds

  # Use the active MBR partition (0x80) if present, otherwise default to LBA 1
  mov $0x1be,%si
  mov $4,%cx
findpart:
  cmpb $0x80,(%si)
  jne next_part
  movl 8(%si),%eax
  jmp part_found
next_part:
  add $16,%si
  dec %cx
  jnz findpart
  xor %eax,%eax
  inc %eax
part_found:
  movl %eax,dap_lba

  # Hand off boot drive (0x050f) and primary LBA (0x0510) to stage 2
  pushl %eax
  xor %ax,%ax
  mov %ax,%ds
  popl %eax
  movb %dl,0x050f
  movl %eax,0x0510
  mov $0x07c0,%ax
  mov %ax,%ds

  mov $KERN_SECTORS,%cx
load:
  push %cx
  mov $dap,%si
  mov drv,%dl
  mov $0x42,%ah
  int $0x13
  jc disk_err
  addw $0x20,dap_seg
  addl $1,dap_lba
  pop %cx
  loop load

  ljmp $0x0000,$KERN_ENTRY

disk_err:
  mov $0x45,%al
  mov $0x3f8,%dx
  out %al,%dx
  cli
1:
  hlt
  jmp 1b

.org 440
.long 0 # MBR disk signature (stamped by build.ps1)
.word 0
.fill 64,1,0
.word 0xaa55
