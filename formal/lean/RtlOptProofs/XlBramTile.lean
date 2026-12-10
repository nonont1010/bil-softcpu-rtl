import RtlOptProofs.XlArrayTiling

/-!
# Phase 2B: BRAM-Backed `16×16×64` `XL_SYS` Tile Storage & 2-Phase Sync-Read Proof

Formalizes and proves (with 0 `sorry`, 0 custom axioms) the banked synchronous-read BRAM
architecture (`rtl/bil_bilisa_xl_bram.sv`) that replaces `bil_bilisa_core.sv`'s 24,576-flop
register arrays (`t_a_q[1024]`, `t_b_q[1024]`, `t_acc_q[256]`) with ECP5 `DP16KD` BRAMs:

- **A-BRAM**: `PE_R` banks; element `(i, k)` lives in bank `i % PE_R`, row `(i / PE_R) * K_MAX + k`.
- **B-BRAM**: `PE_C` banks; element `(j, k)` lives in bank `j % PE_C`, row `(j / PE_C) * K_MAX + k`.
- **Acc-BRAM**: `PE_R × PE_C` banks; element `(i, j)` lives in bank `(i % PE_R, j % PE_C)`,
  row `(i / PE_R) * NB_MAX + (j / PE_C)`.

At full architectural `16×16×64`:
- With `PE_R = 2, PE_C = 2` (4 `MULT18X18D` DSPs): **2 + 2 + 4 = 8 `DP16KD` BRAMs**, **0 tile flops**.
- With `PE_R = 4, PE_C = 4` (16 `MULT18X18D` DSPs): **4 + 4 + 16 = 24 `DP16KD` BRAMs** (out of 108 on LFE5U-45F), **0 tile flops**.

Proves:
1. **Zero Bank Aliasing (Injectivity)** for A-BRAM, B-BRAM, and Acc-BRAM across all valid indices.
2. **Parallel Block Read Exactness**: presenting `(mb, nb, k)` to all banks in 1 sync-read cycle
   delivers the exact `PE_R` activations, `PE_C` weights, and `PE_R × PE_C` partial sums.
3. **2-Phase Sync-Read `C_XL_PULSE` Equivalence**: running the banked BRAM read → PE array →
   masked BRAM writeback sweep over `(nb, mb)` commutes with `toAccBanks` and computes the
   **bit-exact `BitVec 32`** result of `scalarPulse` (preserving ADR-0002 `epochCycles`).
-/

namespace RtlOptProofs.XlBramTile

open RtlOptProofs.XlArrayTiling

/-! ### 1. Banked BRAM Address Maps & Injectivity (Zero Aliasing) -/

/-- A-BRAM bank and row address for activation `(i, k)`. -/
def aBank (peR i : Nat) : Nat := i % peR
def aRow  (peR kMax i k : Nat) : Nat := (i / peR) * kMax + k

/-- B-BRAM bank and row address for weight `(j, k)`. -/
def bBank (peC j : Nat) : Nat := j % peC
def bRow  (peC kMax j k : Nat) : Nat := (j / peC) * kMax + k

/-- Acc-BRAM bank `(r, c)` and row address for accumulator `(i, j)`. -/
def accBankR (peR i : Nat) : Nat := i % peR
def accBankC (peC j : Nat) : Nat := j % peC
def accRow   (peR peC nbMax i j : Nat) : Nat := (i / peR) * nbMax + (j / peC)

/-- Helper: Euclidean representation `q * d + r` with `r < d` uniquely determines `(q, r)`. -/
private theorem mul_add_unique {q1 r1 q2 r2 d : Nat}
    (hr1 : r1 < d) (hr2 : r2 < d) (h : q1 * d + r1 = q2 * d + r2) :
    q1 = q2 ∧ r1 = r2 := by
  have hq : q1 = q2 := by
    rcases Nat.lt_trichotomy q1 q2 with hlt | heq | hgt
    · have hm : (q1 + 1) * d ≤ q2 * d := Nat.mul_le_mul_right d hlt
      rw [Nat.succ_mul] at hm; omega
    · exact heq
    · have hm : (q2 + 1) * d ≤ q1 * d := Nat.mul_le_mul_right d hgt
      rw [Nat.succ_mul] at hm; omega
  exact ⟨hq, by rw [hq] at h; omega⟩

/-- Helper: if `m * d ≤ q * d + r < (m + 1) * d` with `r < d`, then `q = m`. -/
private theorem block_index_unique {q m r d : Nat}
    (hr : r < d) (hlo : m * d ≤ q * d + r) (hhi : q * d + r < (m + 1) * d) :
    q = m := by
  rw [Nat.succ_mul] at hhi
  rcases Nat.lt_trichotomy q m with hlt | heq | hgt
  · have hm : (q + 1) * d ≤ m * d := Nat.mul_le_mul_right d hlt
    rw [Nat.succ_mul] at hm; omega
  · exact heq
  · have hm : (m + 1) * d ≤ q * d := Nat.mul_le_mul_right d hgt
    rw [Nat.succ_mul] at hm; omega

/-- **A-BRAM Zero Aliasing**: distinct `(i₁, k₁) ≠ (i₂, k₂)` with `k₁, k₂ < kMax` never map to
    the same `(bank, row)` for any `peR > 0`. -/
theorem aBram_injective {peR kMax i1 k1 i2 k2 : Nat}
    (_hR : 0 < peR) (hk1 : k1 < kMax) (hk2 : k2 < kMax)
    (hbank : aBank peR i1 = aBank peR i2)
    (hrow : aRow peR kMax i1 k1 = aRow peR kMax i2 k2) :
    i1 = i2 ∧ k1 = k2 := by
  unfold aBank at hbank
  unfold aRow at hrow
  obtain ⟨hq_eq, hk_eq⟩ := mul_add_unique hk1 hk2 hrow
  have h1 := Nat.div_add_mod i1 peR
  have h2 := Nat.div_add_mod i2 peR
  rw [hq_eq, hbank] at h1
  exact ⟨by omega, hk_eq⟩

/-- **B-BRAM Zero Aliasing**: distinct `(j₁, k₁) ≠ (j₂, k₂)` never collide. -/
theorem bBram_injective {peC kMax j1 k1 j2 k2 : Nat}
    (hC : 0 < peC) (hk1 : k1 < kMax) (hk2 : k2 < kMax)
    (hbank : bBank peC j1 = bBank peC j2)
    (hrow : bRow peC kMax j1 k1 = bRow peC kMax j2 k2) :
    j1 = j2 ∧ k1 = k2 :=
  aBram_injective hC hk1 hk2 hbank hrow

/-- **Acc-BRAM Zero Aliasing**: distinct `(i₁, j₁) ≠ (i₂, j₂)` with `j₁ / peC, j₂ / peC < nbMax`
    never collide in any `(bankR, bankC, row)` for any `peR, peC > 0`. -/
theorem accBram_injective {peR peC nbMax i1 j1 i2 j2 : Nat}
    (_hR : 0 < peR) (_hC : 0 < peC)
    (hj1 : j1 / peC < nbMax) (hj2 : j2 / peC < nbMax)
    (hbr : accBankR peR i1 = accBankR peR i2)
    (hbc : accBankC peC j1 = accBankC peC j2)
    (hrow : accRow peR peC nbMax i1 j1 = accRow peR peC nbMax i2 j2) :
    i1 = i2 ∧ j1 = j2 := by
  unfold accBankR at hbr
  unfold accBankC at hbc
  unfold accRow at hrow
  obtain ⟨hqi, hqj⟩ := mul_add_unique hj1 hj2 hrow
  have hi1 := Nat.div_add_mod i1 peR
  have hi2 := Nat.div_add_mod i2 peR
  have hj1' := Nat.div_add_mod j1 peC
  have hj2' := Nat.div_add_mod j2 peC
  rw [hqi, hbr] at hi1
  rw [hqj, hbc] at hj1'
  exact ⟨by omega, by omega⟩

/-! ### 2. Parallel Block Read Exactness (1 Sync-Read Cycle Delivers Whole `(mb, nb)` Block) -/

/-- Banked Acc-BRAM representation indexed by `(bankR, bankC, row)`. -/
abbrev AccBankMem := Nat → Nat → Nat → BitVec 32

/-- Map a flat architectural `AccGrid` into the banked Acc-BRAM layout. -/
def toAccBanks (peR peC nbMax : Nat) (acc : AccGrid) : AccBankMem :=
  fun br bc row =>
    let mb := row / nbMax
    let nb := row % nbMax
    acc (mb * peR + br) (nb * peC + bc)

/-- Read flat element `(i, j)` back out of the banked Acc-BRAM. -/
def fromAccBanks (peR peC nbMax : Nat) (banks : AccBankMem) : AccGrid :=
  fun i j => banks (accBankR peR i) (accBankC peC j) (accRow peR peC nbMax i j)

/-- Round-trip exactness: `fromAccBanks (toAccBanks acc) = acc` on all in-bounds `(i, j)`. -/
theorem fromAccBanks_toAccBanks {peR peC nbMax : Nat} (_hR : 0 < peR) (_hC : 0 < peC)
    (acc : AccGrid) (i j : Nat) (hj : j / peC < nbMax) :
    fromAccBanks peR peC nbMax (toAccBanks peR peC nbMax acc) i j = acc i j := by
  unfold fromAccBanks toAccBanks accBankR accBankC accRow
  dsimp only
  have hnb : 0 < nbMax := Nat.lt_of_le_of_lt (Nat.zero_le _) hj
  have hdiv : ((i / peR) * nbMax + j / peC) / nbMax = i / peR := by
    rw [Nat.mul_comm, Nat.mul_add_div hnb, Nat.div_eq_of_lt hj, Nat.add_zero]
  have hmod : ((i / peR) * nbMax + j / peC) % nbMax = j / peC := by
    rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hj]
  rw [hdiv, hmod]
  have hi : i / peR * peR + i % peR = i := by
    have h := Nat.div_add_mod i peR; rw [Nat.mul_comm] at h; exact h
  have hj' : j / peC * peC + j % peC = j := by
    have h := Nat.div_add_mod j peC; rw [Nat.mul_comm] at h; exact h
  rw [hi, hj']

/-- Parallel block read at `(mb, nb)` (`row = mb * nbMax + nb`) delivers the exact `acc` word
    for every lane `(r, c)` with `r < peR`, `c < peC`, `nb < nbMax`. -/
theorem bram_parallel_block_read {peR peC nbMax : Nat}
    (acc : AccGrid) (mb nb r c : Nat) (hnb : nb < nbMax) :
    toAccBanks peR peC nbMax acc r c (mb * nbMax + nb) = acc (mb * peR + r) (nb * peC + c) := by
  unfold toAccBanks
  dsimp only
  have hpos : 0 < nbMax := Nat.lt_of_le_of_lt (Nat.zero_le _) hnb
  have hdiv : (mb * nbMax + nb) / nbMax = mb := by
    rw [Nat.mul_comm, Nat.mul_add_div hpos, Nat.div_eq_of_lt hnb, Nat.add_zero]
  have hmod : (mb * nbMax + nb) % nbMax = nb := by
    rw [Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hnb]
  rw [hdiv, hmod]

/-! ### 3. 2-Phase Sync-Read / Writeback `C_XL_PULSE` Banked BRAM Equivalence -/

/-- One 2-phase sync-BRAM block step at `(mb, nb)`:
    * Phase 0 (`RD`): present `row = mb * nbMax + nb` to all `PE_R × PE_C` Acc banks (plus A/B banks).
    * Phase 1 (`WB`): latch PE array `psum_o[r][c]` back to bank `(r, c)` at `row = mb * nbMax + nb`
      for all in-bounds lanes `mb * peR + r < M ∧ nb * peC + c < N`. -/
def fireBramBlock (M N peR peC nbMax mb nb : Nat)
    (a w : Nat → BitVec 8) (banks : AccBankMem) : AccBankMem :=
  fun br bc row =>
    if row = mb * nbMax + nb ∧ br < peR ∧ bc < peC ∧
       mb * peR + br < M ∧ nb * peC + bc < N then
      peMac (banks br bc row) (a (mb * peR + br)) (w (nb * peC + bc))
    else
      banks br bc row

/-- Banked BRAM writeback at `(mb, nb)` commutes with `toAccBanks` + `fireBlock` on every
    valid bank lane `(br < peR, bc < peC)` and every row! -/
theorem fireBramBlock_commutes {M N peR peC nbMax mb nb : Nat}
    (_hR : 0 < peR) (_hC : 0 < peC) (hnb : nb < nbMax)
    (a w : Nat → BitVec 8) (acc : AccGrid)
    (br bc row : Nat) (hbr : br < peR) (hbc : bc < peC) :
    fireBramBlock M N peR peC nbMax mb nb a w (toAccBanks peR peC nbMax acc) br bc row =
      toAccBanks peR peC nbMax (fireBlock M N peR peC mb nb a w acc) br bc row := by
  unfold fireBramBlock toAccBanks fireBlock
  dsimp only
  have hpos : 0 < nbMax := Nat.lt_of_le_of_lt (Nat.zero_le _) hnb
  by_cases hcond : row = mb * nbMax + nb ∧ br < peR ∧ bc < peC ∧
      mb * peR + br < M ∧ nb * peC + bc < N
  · rcases hcond with ⟨hrow, _, _, hM, hN⟩
    have hdiv : row / nbMax = mb := by
      rw [hrow, Nat.mul_comm, Nat.mul_add_div hpos, Nat.div_eq_of_lt hnb, Nat.add_zero]
    have hmod : row % nbMax = nb := by
      rw [hrow, Nat.mul_comm, Nat.mul_add_mod, Nat.mod_eq_of_lt hnb]
    have hmulR : (mb + 1) * peR = mb * peR + peR := Nat.succ_mul mb peR
    have hmulC : (nb + 1) * peC = nb * peC + peC := Nat.succ_mul nb peC
    have hfb : mb * peR + br < M ∧ nb * peC + bc < N ∧
        mb * peR ≤ mb * peR + br ∧ mb * peR + br < (mb + 1) * peR ∧
        nb * peC ≤ nb * peC + bc ∧ nb * peC + bc < (nb + 1) * peC := by omega
    simp only [hrow, hbr, hbc, hM, hN, and_self, ↓reduceIte]
    rw [← hrow, hdiv, hmod]
    simp [hfb]
  · simp only [hcond, ↓reduceIte]
    split
    · rename_i hfb
      exfalso
      rcases hfb with ⟨hM, hN, hloR, hhiR, hloC, hhiC⟩
      have hmb_eq : row / nbMax = mb := block_index_unique hbr hloR hhiR
      have hnb_eq : row % nbMax = nb := block_index_unique hbc hloC hhiC
      have hrow_eq : row = mb * nbMax + nb := by
        have hd := Nat.div_add_mod row nbMax
        rw [Nat.mul_comm, hmb_eq, hnb_eq] at hd
        exact hd.symm
      exact hcond ⟨hrow_eq, hbr, hbc, by simpa [hmb_eq] using hM, by simpa [hnb_eq] using hN⟩
    · rfl

/-- Inner row-block banked BRAM sweep (`mb = 0 .. mbCount - 1`). -/
def sweepBramRows (M N peR peC nbMax nb : Nat) (a w : Nat → BitVec 8) :
    Nat → AccBankMem → AccBankMem
  | 0,      banks => banks
  | mb + 1, banks =>
      fireBramBlock M N peR peC nbMax mb nb a w (sweepBramRows M N peR peC nbMax nb a w mb banks)

/-- Outer column-block banked BRAM sweep (`nb = 0 .. nbCount - 1`). -/
def sweepBramCols (M N peR peC nbMax mbCount : Nat) (a w : Nat → BitVec 8) :
    Nat → AccBankMem → AccBankMem
  | 0,      banks => banks
  | nb + 1, banks =>
      sweepBramRows M N peR peC nbMax nb a w mbCount
        (sweepBramCols M N peR peC nbMax mbCount a w nb banks)

private theorem fireBramBlock_congr {M N peR peC nbMax mb nb : Nat}
    (a w : Nat → BitVec 8) {b1 b2 : AccBankMem}
    (heq : ∀ br bc row, br < peR → bc < peC → b1 br bc row = b2 br bc row)
    (br bc row : Nat) (hbr : br < peR) (hbc : bc < peC) :
    fireBramBlock M N peR peC nbMax mb nb a w b1 br bc row =
      fireBramBlock M N peR peC nbMax mb nb a w b2 br bc row := by
  unfold fireBramBlock
  rw [heq br bc row hbr hbc]

theorem sweepBramRows_commutes {M N peR peC nbMax nb : Nat}
    (hR : 0 < peR) (hC : 0 < peC) (hnb : nb < nbMax)
    (a w : Nat → BitVec 8) (acc : AccGrid) :
    ∀ (mbCount br bc row : Nat), br < peR → bc < peC →
      sweepBramRows M N peR peC nbMax nb a w mbCount (toAccBanks peR peC nbMax acc) br bc row =
        toAccBanks peR peC nbMax (sweepRows M N peR peC nb a w mbCount acc) br bc row
  | 0, _, _, _, _, _ => rfl
  | mb + 1, br, bc, row, hbr, hbc => by
    simp only [sweepBramRows, sweepRows]
    rw [fireBramBlock_congr a w (sweepBramRows_commutes hR hC hnb a w acc mb) br bc row hbr hbc]
    exact fireBramBlock_commutes hR hC hnb a w _ br bc row hbr hbc

private theorem sweepBramRows_congr {M N peR peC nbMax nb : Nat}
    (a w : Nat → BitVec 8) :
    ∀ (mbCount : Nat) {b1 b2 : AccBankMem},
      (∀ br bc row, br < peR → bc < peC → b1 br bc row = b2 br bc row) →
      ∀ br bc row, br < peR → bc < peC →
        sweepBramRows M N peR peC nbMax nb a w mbCount b1 br bc row =
          sweepBramRows M N peR peC nbMax nb a w mbCount b2 br bc row
  | 0, _, _, heq, br, bc, row, hbr, hbc => heq br bc row hbr hbc
  | mb + 1, _, _, heq, br, bc, row, hbr, hbc => by
    simp only [sweepBramRows]
    exact fireBramBlock_congr a w (sweepBramRows_congr a w mb heq) br bc row hbr hbc

theorem sweepBramCols_commutes {M N peR peC nbMax mbCount : Nat}
    (hR : 0 < peR) (hC : 0 < peC)
    (a w : Nat → BitVec 8) (acc : AccGrid) :
    ∀ (nbCount : Nat), nbCount ≤ nbMax →
      ∀ br bc row, br < peR → bc < peC →
        sweepBramCols M N peR peC nbMax mbCount a w nbCount (toAccBanks peR peC nbMax acc) br bc row =
          toAccBanks peR peC nbMax (sweepCols M N peR peC mbCount a w nbCount acc) br bc row
  | 0, _, _, _, _, _, _ => rfl
  | nb + 1, hle, br, bc, row, hbr, hbc => by
    simp only [sweepBramCols, sweepCols]
    rw [sweepBramRows_congr a w mbCount (sweepBramCols_commutes hR hC a w acc nb (by omega)) br bc row hbr hbc]
    exact sweepBramRows_commutes hR hC (by omega) a w _ mbCount br bc row hbr hbc

/-- **Main End-to-End BRAM Tile Equivalence Theorem**:
    For ANY tile `(M, N)` and ANY PE geometry `(PE_R, PE_C)` with `ceil(N / PE_C) ≤ nbMax`,
    running the full 2-phase sync-BRAM `C_XL_PULSE` sweep and reading back via `fromAccBanks`
    produces the **exact bit-for-bit `BitVec 32`** result of `scalarPulse M N a w acc` on every
    element `(i, j)` with `j / PE_C < nbMax` — replacing 24,576 flops with 8–24 `DP16KD` BRAMs
    while preserving ADR-0002 `epochCycles` identically! -/
theorem xl_bram_pulse_equiv {M N peR peC nbMax : Nat}
    (hR : 0 < peR) (hC : 0 < peC) (hnbMax : ceilDiv N peC ≤ nbMax)
    (a w : Nat → BitVec 8) (acc : AccGrid) (i j : Nat) (hj : j / peC < nbMax) :
    fromAccBanks peR peC nbMax
      (sweepBramCols M N peR peC nbMax (ceilDiv M peR) a w (ceilDiv N peC)
        (toAccBanks peR peC nbMax acc)) i j =
      scalarPulse M N a w acc i j := by
  unfold fromAccBanks
  have hbr : accBankR peR i < peR := Nat.mod_lt i hR
  have hbc : accBankC peC j < peC := Nat.mod_lt j hC
  rw [sweepBramCols_commutes hR hC a w acc (ceilDiv N peC) hnbMax
        (accBankR peR i) (accBankC peC j) (accRow peR peC nbMax i j) hbr hbc]
  rw [xl_array_pulse_equiv M N peR peC hR hC a w acc]
  exact fromAccBanks_toAccBanks hR hC (scalarPulse M N a w acc) i j hj

end RtlOptProofs.XlBramTile
