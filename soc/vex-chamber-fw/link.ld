/* SPDX-License-Identifier: GPL-3.0-or-later */
/* ROM @0x0000_0000 (32 KiB, reset vector + goldens), SRAM @0x1000_0000 (8 KiB, stack only).
 * Must match `litex_bil_vex.py --rom-size 0x8000 --sram-size 0x2000`. The firmware has no
 * initialised or zeroed globals (no crt0 copy/clear), so .data/.bss must be empty: link fails
 * otherwise instead of silently discarding them. */
MEMORY {
    rom  (rx) : ORIGIN = 0x00000000, LENGTH = 0x8000
    sram (rw) : ORIGIN = 0x10000000, LENGTH = 0x2000
}
ENTRY(_start)
SECTIONS {
    .text : { *(.text.start) *(.text*) *(.rodata*) *(.srodata*) } > rom
    .data : { *(.data*) *(.sdata*) } > sram
    .bss  (NOLOAD) : { *(.bss*) *(.sbss*) *(COMMON) } > sram
    /DISCARD/ : { *(.comment) *(.riscv.attributes) }
}
ASSERT(SIZEOF(.data) == 0, "vex-chamber-fw: .data must be empty (no crt0 copy)")
ASSERT(SIZEOF(.bss) == 0, "vex-chamber-fw: .bss must be empty (no crt0 clear)")
_stack_top = ORIGIN(sram) + LENGTH(sram);
