/* SPDX-License-Identifier: GPL-3.0-or-later */
/* ROM @0x0000_0000 (4 KiB, reset vector), SRAM @0x1000_0000 (4 KiB, stack). Must match soc/litex_bil_vex.py. */
MEMORY {
    rom  (rx) : ORIGIN = 0x00000000, LENGTH = 0x1000
    sram (rw) : ORIGIN = 0x10000000, LENGTH = 0x1000
}
ENTRY(_start)
SECTIONS {
    .text : { *(.text.start) *(.text*) *(.rodata*) } > rom
    /DISCARD/ : { *(.data*) *(.bss*) *(.comment) *(.riscv.attributes) }
}
_stack_top = ORIGIN(sram) + LENGTH(sram);
