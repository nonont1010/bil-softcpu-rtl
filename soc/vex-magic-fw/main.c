/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Copyright (C) 2026 bil-softcpu-rtl contributors
 *
 * Bare-metal rv32i guest for the VexRiscv sim SoC (soc/litex_bil_vex.py): probe the SoftISA and
 * BilISA MAGIC words over Wishbone and report a compact result code through the sim mailbox.
 * No BIOS, no libc, no data/bss. Sim only (docs/litex-sim.md).
 *
 * Mailbox (0x9000_0000, soc/litex_bil_vex.py):
 *   +0x0 RESULT (write latches result + raises DONE)   +0x4 SOFT value seen   +0x8 BIL value seen
 *   +0xC MODE   (read-only, driven by the C++ harness; 1 = negative control)
 *
 * RESULT = 0xBE110000 | (bilisa_ok << 1) | softisa_ok     -> PASS iff 0xBE110003
 */
#define SOFT_BASE   0x80000000u
#define BILISA_BASE 0x80010000u
#define MBOX_BASE   0x90000000u

#define SOFT_MAGIC_EXPECT   0x314C4942u /* "BIL1" */
#define BILISA_MAGIC_EXPECT 0x42494C32u /* "BIL2" */

#define RESULT_TAG  0xBE110000u

static inline unsigned rd(unsigned a) { return *(volatile unsigned *)a; }
static inline void wr(unsigned a, unsigned v) { *(volatile unsigned *)a = v; }

int main(void)
{
    /* Negative control: the harness sets MODE=1 and expects FAIL (SoftISA expectation is
     * corrupted), proving the comparison is live and a wrong MAGIC cannot report PASS. */
    unsigned mode = rd(MBOX_BASE + 0xC);
    unsigned soft_expect = SOFT_MAGIC_EXPECT ^ (mode ? 1u : 0u);

    unsigned soft = rd(SOFT_BASE + 0x0);
    unsigned bil  = rd(BILISA_BASE + 0x0);
    wr(MBOX_BASE + 0x4, soft);
    wr(MBOX_BASE + 0x8, bil);

    unsigned res = RESULT_TAG | ((bil == BILISA_MAGIC_EXPECT) << 1) | (soft == soft_expect);
    wr(MBOX_BASE + 0x0, res);
    /* Read the verdict back before spinning. VexRiscv posts the store and keeps prefetching the
     * spin loop; on LiteX's shared (ibus+dbus) interconnect the ibus then never drops CYC and the
     * pending store is starved forever (observed). A dependent load stalls the pipeline until the
     * store has landed, which also proves the write reached the mailbox. */
    while (rd(MBOX_BASE + 0x0) != res) { }
    for (;;) { }
}
