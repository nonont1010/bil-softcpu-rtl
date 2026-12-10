# Formal Lean 4 Proofs for `bil-softcpu-rtl`

Zero-dependency Lean 4.36.0 proofs (`lake build`) covering RTL area optimizations and host-bus contracts:

- `RtlOptProofs/Sha256ZeroBlk.lean` — Bit-exact (`BitVec 32`) equivalence of the `blk_q`-free `rtl/bil_sha256.sv` unified-window schedule (eliminating 512 flip-flops + 64:4 byte mux).
- `RtlOptProofs/OutBufBanking.lean` — `bv_decide` (`OUT_DEPTH ∈ {256, 2048, 4096}`) and parametric bijection + write-coherence proofs for `rtl/bil_softcpu_top.sv`'s 4-bank sync-read output buffer.
- `RtlOptProofs/XlArrayTiling.lean` — Parametric `(PE_R, PE_C)` `C_XL_PULSE` equivalence (`rtl/bil_bilisa_core.sv` + `rtl/bil_bilisa_xl_array.sv`), signed `i32` no-overflow (`K ≤ 64 ⇒ |acc| ≤ 2^20`), ADR-0002 tariff invariance, `CapPoset` algebra, and `bilisa64` non-truncating bounds.
- `RtlOptProofs/XlBramTile.lean` — Zero-aliasing injectivity, parallel block read exactness, and end-to-end 2-phase sync-BRAM `C_XL_PULSE` equivalence for `rtl/bil_bilisa_xl_bram.sv` (replacing 24,576 tile flops at `16×16×64` with 8–24 ECP5 `DP16KD` BRAMs).
- `RtlOptProofs/PipelinedCoreBurchDill.lean` — Phase 3 non-speculative pipelined scalar BilISA core (`IF -> EX/COMMIT -> WB` with EX/WB forwarding, load-use interlock, zero-speculation branch squash, ADR-0002 tariff invariance, single-cycle & multi-cycle Burch–Dill refinement, and `RESET_ZEROIZE` pipeline-latch clearing).
- `BusIrqRefinement.lean` — Unbounded stuttering refinement + `k + 1`-step zeroize termination proving an async Poll/IRQ host-bus contract refines the synchronous `DEVICE.md` contract.

## Verify

```bash
lake build
```
