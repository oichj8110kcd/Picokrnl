/// Picokrnl
/// Author: Edmund Kavu
module picokrnl;

import font8x16;

// Boot info page (shared by the UEFI loader and BIOS stage2/VBE)

immutable uint BOOT_VIDEO_FLAGS = 0x7000;
immutable uint GOP_PITCH_ADDR   = 0x7010;
immutable uint GOP_WIDTH_ADDR   = 0x7012;
immutable uint GOP_HEIGHT_ADDR  = 0x7014;
immutable uint GOP_BPP_ADDR     = 0x7019;
immutable uint GOP_R_POS_ADDR   = 0x7020;
immutable uint GOP_G_POS_ADDR   = 0x7022;
immutable uint GOP_B_POS_ADDR   = 0x7024;
immutable uint GOP_FB_ADDR      = 0x7028;

immutable uint RAM1_MAGIC_ADDR  = 0x74b0;
immutable uint RAM1_LOW_ADDR    = 0x74b4;
immutable uint EFI_TAG_ADDR     = 0x7530;
immutable uint ACPI_TAG_ADDR    = 0x7520;

immutable uint RAM1_MAGIC       = 0x314d4152; // "RAM1"
immutable uint EFI1_MAGIC       = 0x31494645; // "EFI1"
immutable uint ACP1_MAGIC       = 0x31504341; // "ACP1"

// Low level I/O and CPU helpers (defined in entry.s)

extern(C) nothrow ubyte inp(ushort port);
extern(C) nothrow void outp(ushort port, ubyte val);
extern(C) nothrow void cpu_halt();

// Serial port COM1 (0x3F8, 115200 8N1)

void serial_init() @trusted nothrow {
    outp(0x3f9, 0x00); // Disable interrupts
    outp(0x3fb, 0x80); // Enable DLAB (set baud rate divisor)
    outp(0x3f8, 0x01); // Divisor low byte  = 1 (115200 baud)
    outp(0x3f9, 0x00); // Divisor high byte = 0
    outp(0x3fb, 0x03); // 8 bits, no parity, 1 stop bit (8N1)
    outp(0x3fa, 0xc7); // Enable FIFO, clear them, 14-byte threshold
    outp(0x3fc, 0x0b); // IRQs enabled, RTS/DSR set
}

void serial_char(char c) @trusted nothrow {
    while ((inp(0x3fd) & 0x20) == 0) {}
    outp(0x3f8, cast(ubyte)c);
}

void serial_str(const(char)[] s) @trusted nothrow {
    foreach (ch; s) serial_char(ch);
}

void serial_hex(uint v) @trusted nothrow {
    immutable char[16] digits = "0123456789ABCDEF";
    serial_str("0x");
    foreach (int i; 0 .. 8) {
        serial_char(digits[(v >> ((7 - i) * 4)) & 0xf]);
    }
}

void serial_dec(uint v) @trusted nothrow {
    char[12] buf = void;
    int idx = 0;
    if (v == 0) {
        serial_char('0');
        return;
    }
    while (v > 0 && idx < 12) {
        buf[idx++] = cast(char)('0' + (v % 10));
        v /= 10;
    }
    while (idx > 0) {
        serial_char(buf[--idx]);
    }
}

// Framebuffer

struct FbInfo {
    uint addr;
    ushort width;
    ushort height;
    ushort pitch;
    ubyte bpp;
    ubyte rShift;
    ubyte gShift;
    ubyte bShift;
}

FbInfo fb_read() @trusted nothrow {
    FbInfo f;
    ushort flags = *cast(ushort*)BOOT_VIDEO_FLAGS;
    if ((flags & 0x80) == 0) {
        return f;
    }
    f.addr   = *cast(uint*)GOP_FB_ADDR;
    f.width  = *cast(ushort*)GOP_WIDTH_ADDR;
    f.height = *cast(ushort*)GOP_HEIGHT_ADDR;
    f.pitch  = *cast(ushort*)GOP_PITCH_ADDR;
    f.bpp    = *cast(ubyte*)GOP_BPP_ADDR;
    f.rShift = *cast(ubyte*)GOP_R_POS_ADDR;
    f.gShift = *cast(ubyte*)GOP_G_POS_ADDR;
    f.bShift = *cast(ubyte*)GOP_B_POS_ADDR;

    if (f.addr == 0 || f.width == 0 || f.height == 0 || f.bpp != 32) {
        f.addr = 0;
        return f;
    }
    if (f.rShift == 0 && f.gShift == 0 && f.bShift == 0) {
        // BGRX layout
        f.rShift = 16;
        f.gShift = 8;
        f.bShift = 0;
    }
    return f;
}

uint fb_pack_rgb(const(FbInfo)* f, ubyte r, ubyte g, ubyte b) @trusted nothrow {
    return (cast(uint)r << f.rShift) | (cast(uint)g << f.gShift) | (cast(uint)b << f.bShift);
}

void fb_pixel(const(FbInfo)* f, uint x, uint y, uint pixel) @trusted nothrow {
    if (f.addr == 0 || x >= f.width || y >= f.height) return;
    uint off = y * f.pitch + x * 4;
    *cast(uint*)(f.addr + off) = pixel;
}

void fb_rect(const(FbInfo)* f, uint x0, uint y0, uint w, uint h, uint pixel) @trusted nothrow {
    if (f.addr == 0) return;
    uint x1 = x0 + w;
    uint y1 = y0 + h;
    if (x1 > f.width) x1 = f.width;
    if (y1 > f.height) y1 = f.height;
    for (uint y = y0; y < y1; y++) {
        uint* row = cast(uint*)(f.addr + y * f.pitch);
        for (uint x = x0; x < x1; x++) {
            row[x] = pixel;
        }
    }
}

void fb_char(const(FbInfo)* f, uint x, uint y, char c, uint fg, uint bg, uint scale) @trusted nothrow {
    if (f.addr == 0) return;
    uint idx = (c >= 0x20 && c <= 0x7E) ? cast(uint)(c - 0x20) : 0;
    for (uint row = 0; row < 16; row++) {
        ubyte bits = FONT_8X16[idx][row];
        for (uint col = 0; col < 8; col++) {
            uint color = ((bits & (0x80 >> col)) != 0) ? fg : bg;
            for (uint sy = 0; sy < scale; sy++) {
                for (uint sx = 0; sx < scale; sx++) {
                    fb_pixel(f, x + col * scale + sx, y + row * scale + sy, color);
                }
            }
        }
    }
}

void fb_str(const(FbInfo)* f, uint x, uint y, const(char)[] s, uint fg, uint bg, uint scale) @trusted nothrow {
    uint cx = x;
    foreach (ch; s) {
        fb_char(f, cx, y, ch, fg, bg, scale);
        cx += 8 * scale;
    }
}

void vga_text_str(uint row, uint col, const(char)[] s, ubyte attr) @trusted nothrow {
    ushort* vga = cast(ushort*)0xb8000;
    uint pos = row * 80 + col;
    foreach (ch; s) {
        if (pos >= 80 * 25) break;
        vga[pos++] = cast(ushort)(cast(ubyte)ch | (cast(ushort)attr << 8));
    }
}

// Kernel entry point (called from entry.s)

extern(C) nothrow void kstart() @trusted {
    serial_init();

    bool isUefi = (*cast(uint*)EFI_TAG_ADDR == EFI1_MAGIC) ||
                  (*cast(uint*)ACPI_TAG_ADDR == ACP1_MAGIC);
    uint ramMagic = *cast(uint*)RAM1_MAGIC_ADDR;
    uint ramLow   = *cast(uint*)RAM1_LOW_ADDR;
    FbInfo fb     = fb_read();

    // Primary banner on serial console (COM1)
    serial_str("\r\nPicokrnl - Made by Edmund Kavu\r\n");
    serial_str("Firmware: ");
    serial_str(isUefi ? "UEFI\r\n" : "BIOS\r\n");
    serial_str("RAM1: magic=");
    serial_hex(ramMagic);
    serial_str(" low_ceiling=");
    serial_dec(ramLow >> 20);
    serial_str(" MiB\r\n");

    if (fb.addr != 0) {
        serial_str("Framebuffer: ");
        serial_dec(fb.width);
        serial_str("x");
        serial_dec(fb.height);
        serial_str("x32 @ ");
        serial_hex(fb.addr);
        serial_str("\r\n");

        uint bg     = fb_pack_rgb(&fb, 0x10, 0x16, 0x24);
        uint panel  = fb_pack_rgb(&fb, 0x18, 0x22, 0x36);
        uint border = fb_pack_rgb(&fb, 0x38, 0x8b, 0xfd);
        uint accent = fb_pack_rgb(&fb, 0x79, 0xc0, 0xff);
        uint fg     = fb_pack_rgb(&fb, 0xf0, 0xf6, 0xfc);
        uint muted  = fb_pack_rgb(&fb, 0x8b, 0x94, 0x9e);

        fb_rect(&fb, 0, 0, fb.width, fb.height, bg);

        // Centered card visible on boot
        uint scale = (fb.width >= 800) ? 2 : 1;
        immutable char[] title = "Picokrnl - Made by Edmund Kavu";
        uint titleW = cast(uint)title.length * 8 * scale;
        uint cardW = titleW + 64;
        if (cardW > fb.width - 32) cardW = fb.width - 32;
        uint cardH = (scale == 2) ? 180 : 120;
        uint cardX = (fb.width > cardW) ? (fb.width - cardW) / 2 : 0;
        uint cardY = (fb.height > cardH) ? (fb.height - cardH) / 2 : 0;

        fb_rect(&fb, cardX, cardY, cardW, cardH, border);
        fb_rect(&fb, cardX + 2, cardY + 2, cardW - 4, cardH - 4, panel);
        fb_rect(&fb, cardX + 2, cardY + 2, cardW - 4, 6, border);

        uint titleX = cardX + (cardW > titleW ? (cardW - titleW) / 2 : 16);
        uint titleY = cardY + 32;
        fb_str(&fb, titleX, titleY, title, fg, panel, scale);

        uint infoY = titleY + 16 * scale + 24;
        uint infoX = cardX + 32;
        fb_str(&fb, infoX, infoY, "Arch:     x86 32-bit Protected Mode (PSE Paging)", accent, panel, 1);
        fb_str(&fb, infoX, infoY + 22, isUefi ? "Firmware: UEFI (GOP Linear Framebuffer)" : "Firmware: Legacy BIOS (VBE Linear Framebuffer)", muted, panel, 1);
        fb_str(&fb, infoX, infoY + 44, "Status:   Kernel booted and halted cleanly.", muted, panel, 1);
    } else {
        serial_str("Framebuffer: none (VGA text fallback)\r\n");
        vga_text_str(0, 0, "Picokrnl - Made by Edmund Kavu", 0x0f);
        vga_text_str(2, 0, isUefi ? "Firmware: UEFI" : "Firmware: BIOS", 0x07);
    }

    cpu_halt();
}
