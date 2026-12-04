/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Copyright (C) 2026 bil-softcpu-rtl contributors */
/* Minimal rv32i start: stack at top of on-chip SRAM, call main, spin. No traps, no BIOS. */
    .section .text.start
    .globl _start
_start:
    lui  sp, %hi(_stack_top)
    addi sp, sp, %lo(_stack_top)
    call main
1:  j    1b
