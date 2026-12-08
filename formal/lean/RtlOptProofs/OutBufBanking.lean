import Std.Tactic.BVDecide

/-!
# `bil_softcpu_top.sv` 4-Bank Synchronous-Read `OUT_DEPTH` Bijection Proof

Models and proves the exact 4-bank BRAM addressing & byte-rotation logic in
`bil-softcpu-rtl/rtl/bil_softcpu_top.sv` (lines 116–132), which saved 6,135 LUT4s on
iCE40 HX8K:

```systemverilog
wire [BAW-1:0] row = rd_addr[AW-1:2] + BAW'(b < int'(rd_addr[1:0]));
...
outb_rdata[8*i +: 8] = ob_rd_q[2'(ob_rot_q + 2'(i))];
```

Proves (with 0 `sorry`, 0 custom axioms):
1. **Concrete Bit-Vector Proofs (`bv_decide`)** for all three `bil-softcpu-rtl` buffer sizes:
   - `OUT_DEPTH = 256` (`AW = 8`, BilISA synth)
   - `OUT_DEPTH = 2048` (`AW = 11`, SoftISA HX8K synth)
   - `OUT_DEPTH = 4096` (`AW = 12`, sim default)
2. **Parametric Proof (`omega`)** for ANY `BROWS ≥ 1` (`OUT_DEPTH = 4 * BROWS`), ANY address,
   and ANY byte lane `i < 4`.
3. **Write-Then-Read Coherence**: writing byte `v` at `waddr` updates bank `waddr % 4`,
   row `waddr / 4` and reads back `v` at `waddr` without clobbering any other byte.
-/

namespace RtlOptProofs.OutBufBanking

/-! ### 1. Exact RTL Bit-Vector Formula Verified via `bv_decide` -/

/-- Exact RTL row index for bank `b ∈ {0,1,2,3}` given `AW`-bit `rd_addr` (`BAW = AW - 2`). -/
def rtlRowBV {aw : Nat} (rdAddr : BitVec aw) (b : BitVec 2) : BitVec (aw - 2) :=
  let base : BitVec (aw - 2) := (rdAddr >>> 2).truncate (aw - 2)
  let rot  : BitVec 2        := rdAddr.truncate 2
  let carry : BitVec (aw - 2) := if b < rot then 1 else 0
  base + carry

/-- Exact RTL flat byte address reconstructed from bank `b_i = rot + i` and `rtlRowBV rdAddr b_i`. -/
def rtlReconstructedAddr {aw : Nat} (rdAddr : BitVec aw) (i : BitVec 2) : BitVec aw :=
  let rot : BitVec 2 := rdAddr.truncate 2
  let bank : BitVec 2 := rot + i
  let row : BitVec (aw - 2) := rtlRowBV rdAddr bank
  (row.zeroExtend aw <<< 2) ||| bank.zeroExtend aw

/-- `OUT_DEPTH = 256` (`AW = 8`, BilISA synth): exact 4-byte window match for all `rdAddr`, `i`. -/
theorem outbuf_banking_256 (rdAddr : BitVec 8) (i : BitVec 2) :
    rtlReconstructedAddr rdAddr i = rdAddr + i.zeroExtend 8 := by
  unfold rtlReconstructedAddr rtlRowBV
  bv_decide

/-- `OUT_DEPTH = 2048` (`AW = 11`, SoftISA HX8K synth): exact 4-byte window match. -/
theorem outbuf_banking_2048 (rdAddr : BitVec 11) (i : BitVec 2) :
    rtlReconstructedAddr rdAddr i = rdAddr + i.zeroExtend 11 := by
  unfold rtlReconstructedAddr rtlRowBV
  bv_decide

/-- `OUT_DEPTH = 4096` (`AW = 12`, sim default): exact 4-byte window match. -/
theorem outbuf_banking_4096 (rdAddr : BitVec 12) (i : BitVec 2) :
    rtlReconstructedAddr rdAddr i = rdAddr + i.zeroExtend 12 := by
  unfold rtlReconstructedAddr rtlRowBV
  bv_decide

/-! ### 2. Parametric Bijection & Write-Read Coherence for Arbitrary `OUT_DEPTH = 4 * brows` -/

/-- Parametric bank storage: 4 banks, each indexed by row `0 .. brows - 1`. -/
abbrev BankMem (brows : Nat) := Fin 4 → Fin brows → BitVec 8

/-- Parametric flat byte array of length `4 * brows`. -/
abbrev FlatMem (brows : Nat) := Fin (4 * brows) → BitVec 8

/-- Convert a flat byte array into its 4-bank layout (`bank b` holds `idx % 4 = b` at `idx / 4`). -/
def toBanks {brows : Nat} (flat : FlatMem brows) : BankMem brows :=
  fun b r => flat ⟨4 * r.val + b.val, by omega⟩

/-- Parametric RTL row calculation for bank `b` at address `rdAddr`. -/
def paramRow (brows : Nat) (rdAddr : Nat) (b : Nat) : Nat :=
  (rdAddr / 4 + if b < rdAddr % 4 then 1 else 0) % brows

/-- Parametric RTL read of byte lane `i` (`0..3`) in the 4-byte window starting at `rdAddr`. -/
def bankReadLane {brows : Nat} (hb : 0 < brows) (banks : BankMem brows)
    (rdAddr : Nat) (i : Nat) : BitVec 8 :=
  let b := (rdAddr % 4 + i) % 4
  let r := paramRow brows rdAddr b
  banks ⟨b, Nat.mod_lt _ (by decide)⟩ ⟨r, Nat.mod_lt _ hb⟩

/-- **Parametric Indexing Bijection**: for EVERY `brows > 0` (`OUT_DEPTH = 4 * brows`),
    EVERY `rdAddr`, and EVERY lane `i < 4`, the 4-bank sync-read formula reads the exact
    byte at `(rdAddr + i) % (4 * brows)` of the flat buffer. -/
theorem bankReadLane_eq_flat {brows : Nat} (hb : 0 < brows) (flat : FlatMem brows)
    (rdAddr : Nat) (i : Nat) (hi : i < 4) :
    bankReadLane hb (toBanks flat) rdAddr i =
      flat ⟨(rdAddr + i) % (4 * brows), Nat.mod_lt _ (by omega)⟩ := by
  unfold bankReadLane toBanks paramRow
  apply congrArg flat
  apply Fin.ext
  simp only
  have hcarry :
      rdAddr / 4 + (if (rdAddr % 4 + i) % 4 < rdAddr % 4 then 1 else 0) =
      (rdAddr + i) / 4 := by
    split <;> omega
  rw [hcarry]
  have hmod : (rdAddr % 4 + i) % 4 = (rdAddr + i) % 4 := by omega
  rw [hmod]
  have hdiv : 4 * (((rdAddr + i) / 4) % brows) + (rdAddr + i) % 4 =
      (rdAddr + i) % (4 * brows) := by
    have hq := Nat.div_add_mod ((rdAddr + i) / 4) brows
    have hlt : 4 * (((rdAddr + i) / 4) % brows) + (rdAddr + i) % 4 < 4 * brows := by
      have : ((rdAddr + i) / 4) % brows < brows := Nat.mod_lt _ hb
      omega
    have hdecomp : rdAddr + i =
        4 * brows * (((rdAddr + i) / 4) / brows) +
        (4 * (((rdAddr + i) / 4) % brows) + (rdAddr + i) % 4) := by
      calc rdAddr + i
          = 4 * ((rdAddr + i) / 4) + (rdAddr + i) % 4 := by omega
        _ = 4 * (brows * (((rdAddr + i) / 4) / brows) + ((rdAddr + i) / 4) % brows)
              + (rdAddr + i) % 4 := by rw [hq]
        _ = 4 * brows * (((rdAddr + i) / 4) / brows) +
              (4 * (((rdAddr + i) / 4) % brows) + (rdAddr + i) % 4) := by
            rw [Nat.mul_add, ← Nat.mul_assoc]
            omega
    calc 4 * (((rdAddr + i) / 4) % brows) + (rdAddr + i) % 4
        = (4 * brows * (((rdAddr + i) / 4) / brows) +
           (4 * (((rdAddr + i) / 4) % brows) + (rdAddr + i) % 4)) % (4 * brows) := by
            rw [Nat.mul_add_mod, Nat.mod_eq_of_lt hlt]
      _ = (rdAddr + i) % (4 * brows) := by rw [← hdecomp]
  exact hdiv

/-- Write byte `v` at `waddr` into the 4-bank array (`bil_softcpu_top.sv` line 122). -/
def bankWrite {brows : Nat} (_hb : 0 < brows) (banks : BankMem brows)
    (waddr : Fin (4 * brows)) (v : BitVec 8) : BankMem brows :=
  fun b r =>
    if b.val == waddr.val % 4 && r.val == waddr.val / 4 then v else banks b r

/-- Flat byte write at `waddr`. -/
def flatWrite {brows : Nat} (flat : FlatMem brows)
    (waddr : Fin (4 * brows)) (v : BitVec 8) : FlatMem brows :=
  fun idx => if idx == waddr then v else flat idx

/-- **Write-Through Coherence**: writing to the 4-bank BRAM array commutes with `toBanks`
    (no aliasing or clobbering of any other byte). -/
theorem bankWrite_commutes {brows : Nat} (hb : 0 < brows) (flat : FlatMem brows)
    (waddr : Fin (4 * brows)) (v : BitVec 8) :
    bankWrite hb (toBanks flat) waddr v = toBanks (flatWrite flat waddr v) := by
  funext b r
  unfold bankWrite toBanks flatWrite
  by_cases h : 4 * r.val + b.val = waddr.val
  · have hb_eq : b.val = waddr.val % 4 := by omega
    have hr_eq : r.val = waddr.val / 4 := by omega
    simp [hb_eq, hr_eq]
    intro hne
    exact absurd (Fin.ext (by simp; omega)) hne
  · have hneq : ¬ (b.val = waddr.val % 4 ∧ r.val = waddr.val / 4) := by omega
    have hfin : (⟨4 * r.val + b.val, by omega⟩ : Fin (4 * brows)) ≠ waddr := by
      intro heq; exact h (congrArg Fin.val heq)
    have hcond : (b.val == waddr.val % 4 && r.val == waddr.val / 4) = false := by
      cases h1 : (b.val == waddr.val % 4) <;> cases h2 : (r.val == waddr.val / 4) <;> simp_all
    have hcond2 : ((⟨4 * r.val + b.val, by omega⟩ : Fin (4 * brows)) == waddr) = false := by
      cases h3 : ((⟨4 * r.val + b.val, by omega⟩ : Fin (4 * brows)) == waddr)
      · rfl
      · simp at h3; exact absurd h3 hfin
    simp [hcond, hcond2]

end RtlOptProofs.OutBufBanking
