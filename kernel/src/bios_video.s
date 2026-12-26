# Legacy BIOS VBE video discovery helper.
# Returns immediately on UEFI boots (ACP1 or EFI1 tag present). On Legacy BIOS it drops briefly to 16-bit real mode, queries VBE and EDID, selects the highest
# 32-bit direct color linear framebuffer mode up to 1920x1080, populates the shared boot info block at 0x7000, and returns to 32-bit protected mode.

.text
.code32
.globl _bios_video_init
_bios_video_init:
  cmpl $0x31504341,0x7520 # "ACP1" (UEFI ACPI handoff)
  je 9f
  cmpl $0x31494645,0x7530 # "EFI1" (UEFI boot marker)
  je 9f
  mov %esp,0x75a4
  sgdt 0x7580
  mov $bios_blob,%esi
  mov $0x8000,%edi
  mov $(bios_blob_end-bios_blob),%ecx
  cld
  rep movsb
  ljmp $0x38,$0
9:ret

.code16
bios_blob:
  mov $0x40,%ax
  mov %ax,%ds
  mov %ax,%es
  mov %ax,%ss
  mov $0x7a00,%sp
  mov %cr0,%eax
  and $0xfffffffe,%eax
  mov %eax,%cr0
  ljmp $0x0800,$(bios_real-bios_blob)

bios_real:
  mov $0x0800,%ax
  mov %ax,%ds
  xor %ax,%ax
  mov %ax,%es
  mov %ax,%ss
  mov $0x7a00,%sp
  lidt (bios_ivt-bios_blob)
  sti
  cld
  mov $0x7000,%di
  mov $576,%cx
  rep stosw

  # Query VBE controller info
  movl $0x32454256,%es:0x7200 # "VBE2"
  mov $0x7200,%di
  mov $0x4f00,%ax
  call bios_int10
  cmp $0x004f,%ax
  jne bios_vga
  cmpl $0x41534556,%es:0x7200 # "VESA"
  jne bios_vga

  # Query EDID preferred timing (clamped to 640x400..1920x1080)
  mov $0x7400,%di
  mov $0x4f15,%ax
  mov $1,%bx
  xor %cx,%cx
  xor %dx,%dx
  call bios_int10
  cmp $0x004f,%ax
  jne bios_modes
  cmpl $0xffffff00,%es:0x7400
  jne bios_modes
  cmpl $0x00ffffff,%es:0x7404
  jne bios_modes
  xor %ax,%ax
  mov $0x7400,%di
  mov $128,%cx
1:addb %es:(%di),%al
  inc %di
  loop 1b
  test %al,%al
  jnz bios_modes
  cmpw $0,%es:0x7436
  je bios_modes
  movzbw %es:0x7438,%ax
  movzbw %es:0x743a,%dx
  and $0xf0,%dx
  shl $4,%dx
  or %dx,%ax
  cmp $640,%ax
  jb bios_modes
  cmp $1920,%ax
  ja bios_modes
  mov %ax,(panel_w-bios_blob)
  movzbw %es:0x743b,%ax
  movzbw %es:0x743d,%dx
  and $0xf0,%dx
  shl $4,%dx
  or %dx,%ax
  cmp $400,%ax
  jb bios_modes
  cmp $1080,%ax
  ja bios_modes
  mov %ax,(panel_h-bios_blob)

bios_modes:
  movw %es:0x720e,%si
  movw %es:0x7210,%ax
  mov %ax,%fs
  movw $512,(mode_left-bios_blob)
bios_mode_next:
  cmpw $0,(mode_left-bios_blob)
  je bios_select
  decw (mode_left-bios_blob)
  mov %fs:(%si),%cx
  add $2,%si
  cmp $0xffff,%cx
  je bios_select
  mov %cx,(current_mode-bios_blob)
  mov $0x7000,%di
  mov $0x4f01,%ax
  call bios_int10
  cmp $0x004f,%ax
  jne bios_mode_next
  mov %es:0x7000,%ax
  and $0x91,%ax # Supported, graphics, linear framebuffer
  cmp $0x91,%ax
  jne bios_mode_next
  cmpb $6,%es:0x701b # Direct color
  jne bios_mode_next
  cmpb $1,%es:0x7018 # Single memory plane
  jne bios_mode_next
  movzbw %es:0x7019,%bx
  cmp $32,%bx # 32 bpp only
  jne bios_mode_next
  mov %es:0x7012,%ax
  cmp $640,%ax
  jb bios_mode_next
  cmp (panel_w-bios_blob),%ax
  ja bios_mode_next
  mov %es:0x7014,%dx
  cmp $400,%dx
  jb bios_mode_next
  cmp (panel_h-bios_blob),%dx
  ja bios_mode_next
  cmpl $0,%es:0x7028
  je bios_mode_next
  movzwl %ax,%eax
  movzwl %dx,%edx
  imul %edx,%eax
  cmp (best_area-bios_blob),%eax
  jb bios_mode_next
  ja 2f
  cmp (best_bpp-bios_blob),%bx
  jbe bios_mode_next
2:mov %eax,(best_area-bios_blob)
  mov %bx,(best_bpp-bios_blob)
  mov (current_mode-bios_blob),%cx
  mov %cx,(best_mode-bios_blob)
  jmp bios_mode_next

bios_select:
  mov (best_mode-bios_blob),%bx
  cmp $0xffff,%bx
  je bios_vga
  or $0x4000,%bx # Enable linear framebuffer
  mov $0x4f02,%ax
  call bios_int10
  cmp $0x004f,%ax
  jne bios_vga
  mov (best_mode-bios_blob),%cx
  mov $0x7000,%di
  mov $0x4f01,%ax
  call bios_int10
  cmp $0x004f,%ax
  jne bios_vga
  # Copy VBE 3.0 linear pitch and color masks into the standard VBE 2.0 slots
  cmpw $0x0300,%es:0x7204
  jb bios_finish
  cmpw $0,%es:0x7032
  je bios_finish
  cmpb $0,%es:0x7036
  je bios_finish
  mov %es:0x7032,%ax
  mov %ax,%es:0x7010
  movl %es:0x7036,%eax
  movl %eax,%es:0x701f
  movl %es:0x703a,%eax
  movl %eax,%es:0x7023
  jmp bios_finish

bios_vga:
  mov $3,%ax # Fallback to 80x25 VGA text mode
  call bios_int10
  xor %ax,%ax
  mov $0x7000,%di
  mov $128,%cx
  cld
  rep stosw

bios_finish:
  cli
  lgdt %es:0x7580
  mov %cr0,%eax
  or $1,%eax
  mov %eax,%cr0
  data32 ljmp $0x08,$_bios_video_return

bios_int10:
  push %ds
  push %es
  push %fs
  push %gs
  push %si
  push %di
  push %bp
  push %bx
  push %cx
  push %dx
  int $0x10
  pop %dx
  pop %cx
  pop %bx
  pop %bp
  pop %di
  pop %si
  pop %gs
  pop %fs
  pop %es
  pop %ds
  ret

.balign 4
bios_ivt:     .word 1023; .long 0
panel_w:      .word 1920
panel_h:      .word 1080
mode_left:    .word 0
current_mode: .word 0
best_mode:    .word 0xffff
best_bpp:     .word 0
best_area:    .long 0
bios_blob_end:

.code32
_bios_video_return:
  mov $0x10,%ax
  mov %ax,%ds
  mov %ax,%es
  mov %ax,%fs
  mov %ax,%gs
  mov %ax,%ss
  mov 0x75a4,%esp
  cld
  ret
