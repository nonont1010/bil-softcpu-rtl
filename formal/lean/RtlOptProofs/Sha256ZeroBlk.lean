import Std.Tactic.BVDecide

/-!
# `bil_sha256.sv` Zero-`blk_q` Schedule Equivalence Proof

Proves bit-exact (`BitVec 32`) equivalence between:
1. **Original `bil_sha256.sv`** (`blk_q[0:63]` + `win_q[0:15]`, 1024 flops + 64:4 byte mux):
   bytes fill `blk_q[0..63]` during `S_IDLE`/`S_PAD`, then rounds `0..15` pack 4 bytes from
   `blk_q` into `win_q` while rounds `16..63` compute the SHA-256 message schedule recurrence.
2. **Optimized `win_q`-only FSM** (`0` bytes of `blk_q`, saving **512 flip-flops + 64:4 mux**):
   - During `S_IDLE`/`S_PAD`, incoming byte `cnt` (`0..63`):
     * when `cnt % 4 = 0`: shift `win_q[0..14] <= win_q[1..15]` and `win_q[15] <= zeroExtend byte`
     * when `cnt % 4 ≠ 0`: `win_q[15] <= (win_q[15] <<< 8) ||| zeroExtend byte`
   - During `S_COMP`:
     * rounds `0..15`: `wt = win_q[0]` and circularly rotate `win_q` left (`win_q[15] <= win_q[0]`)
     * rounds `16..63`: identical SHA-256 recurrence `ss1(win_q[14]) + win_q[9] + ss0(win_q[1]) + win_q[0]`.

Proved for **every** 64-byte block `blk : Fin 64 → BitVec 8`, **every** initial garbage
state `win0` of `win_q` before block ingest, and **every** round `r < 64`, with 0 `sorry`
and 0 custom axioms.
-/

namespace RtlOptProofs.Sha256ZeroBlk

abbrev Byte := BitVec 8
abbrev Word := BitVec 32
abbrev Win  := Fin 16 → Word

def rotr32 (x : Word) (n : Nat) : Word :=
  (x >>> n) ||| (x <<< (32 - n))

def ss0 (x : Word) : Word :=
  rotr32 x 7 ^^^ rotr32 x 18 ^^^ (x >>> 3)

def ss1 (x : Word) : Word :=
  rotr32 x 17 ^^^ rotr32 x 19 ^^^ (x >>> 10)

/-- Big-endian 4-byte packing `{b0, b1, b2, b3}` matching `bil_sha256.sv` line 144. -/
def packWord (b0 b1 b2 b3 : Byte) : Word :=
  b0 ++ b1 ++ b2 ++ b3

/-- Word `i` (`0..15`) of a 64-byte block. -/
def blockWord (blk : Fin 64 → Byte) (i : Fin 16) : Word :=
  packWord
    (blk ⟨4 * i.val,     by omega⟩)
    (blk ⟨4 * i.val + 1, by omega⟩)
    (blk ⟨4 * i.val + 2, by omega⟩)
    (blk ⟨4 * i.val + 3, by omega⟩)

/-- Shift `win[0..14] <= win[1..15]` and `win[15] <= w`. -/
def shiftIn (win : Win) (w : Word) : Win :=
  fun i => if h : i.val < 15 then win ⟨i.val + 1, by omega⟩ else w

/-- SHA-256 message schedule recurrence for rounds `16..63`. -/
def nextScheduleWord (win : Win) : Word :=
  ss1 (win ⟨14, by decide⟩) + win ⟨9, by decide⟩ + ss0 (win ⟨1, by decide⟩) + win ⟨0, by decide⟩

/-! ### 1. Original `bil_sha256.sv` schedule (`blk_q` + `win_q`) -/

def origWt (blk : Fin 64 → Byte) (r : Nat) (win : Win) : Word :=
  if h : r < 16 then blockWord blk ⟨r, h⟩ else nextScheduleWord win

def origStep (blk : Fin 64 → Byte) (r : Nat) (win : Win) : Win :=
  shiftIn win (origWt blk r win)

def origWinAfter (blk : Fin 64 → Byte) (win0 : Win) : Nat → Win
  | 0     => win0
  | r + 1 => origStep blk r (origWinAfter blk win0 r)

/-! ### 2. Optimized zero-`blk_q` schedule (byte ingest directly into `win_q`) -/

/-- One byte-ingest clock cycle into `win_q` (`S_IDLE` / `S_PAD`). -/
def ingestByte (win : Win) (cnt : Nat) (b : Byte) : Win :=
  if cnt % 4 == 0 then
    shiftIn win (b.zeroExtend 32)
  else
    fun i =>
      if i.val == 15 then (win ⟨15, by decide⟩ <<< 8) ||| b.zeroExtend 32
      else win i

/-- Ingest bytes `0, 1, ..., n-1` of `blk` sequentially into `win_q`. -/
def ingestPrefix (blk : Fin 64 → Byte) (win0 : Win) : (n : Nat) → n ≤ 64 → Win
  | 0,     _ => win0
  | n + 1, h => ingestByte (ingestPrefix blk win0 n (by omega)) n (blk ⟨n, by omega⟩)

/-- Full 64-byte ingest into `win_q` (starts from arbitrary stale `win0`). -/
def ingestBlock (blk : Fin 64 → Byte) (win0 : Win) : Win :=
  ingestPrefix blk win0 64 (Nat.le_refl 64)

/-- Optimized `S_COMP` round output `wt` (no `blk_q` read!). -/
def optWt (r : Nat) (win : Win) : Word :=
  if r < 16 then win ⟨0, by decide⟩ else nextScheduleWord win

def optStep (r : Nat) (win : Win) : Win :=
  shiftIn win (optWt r win)

def optWinAfter (blk : Fin 64 → Byte) (win0 : Win) : Nat → Win
  | 0     => ingestBlock blk win0
  | r + 1 => optStep r (optWinAfter blk win0 r)

/-! ### 3. Bit-level byte-shift packing lemma (`bv_decide`) -/

theorem shift4_eq_packWord (b0 b1 b2 b3 : Byte) :
    ((((((b0.zeroExtend 32) <<< 8) ||| b1.zeroExtend 32) <<< 8) ||| b2.zeroExtend 32) <<< 8)
      ||| b3.zeroExtend 32 = packWord b0 b1 b2 b3 := by
  unfold packWord
  bv_decide

/-! ### 4. Ingest phase exactness: after 64 bytes, `win_q[i] == W[i]` for all `i : Fin 16` -/

/-- Ingesting one 4-byte word `k` shifts `win` left by 1 and places `blockWord blk k` in slot 15. -/
theorem ingestPrefix_word (blk : Fin 64 → Byte) (win0 : Win) (k : Nat) (hk : k < 16) :
    ingestPrefix blk win0 (4 * k + 4) (by omega) =
      shiftIn (ingestPrefix blk win0 (4 * k) (by omega)) (blockWord blk ⟨k, hk⟩) := by
  have h0 : (4 * k) % 4 = 0 := by omega
  have h1 : (4 * k + 1) % 4 = 1 := by omega
  have h2 : (4 * k + 2) % 4 = 2 := by omega
  have h3 : (4 * k + 3) % 4 = 3 := by omega
  funext i
  simp only [ingestPrefix, ingestByte, h0, h1, h2, h3]
  by_cases hi : i.val < 15
  · have hi15 : (i.val == 15) = false := by
      cases h : (i.val == 15)
      · rfl
      · simp at h; omega
    simp [hi15, shiftIn, hi]
  · have hi15 : i.val = 15 := by omega
    simp [hi15, shiftIn, blockWord, shift4_eq_packWord]

/-- After ingesting `4 * m` bytes (`m ≤ 16`), the top `m` slots of `win_q` hold `W[0..m-1]`. -/
theorem ingestPrefix_top (blk : Fin 64 → Byte) (win0 : Win) :
    ∀ (m : Nat) (hm : m ≤ 16) (i : Fin 16),
      16 - m ≤ i.val →
      ingestPrefix blk win0 (4 * m) (by omega) i =
        blockWord blk ⟨i.val - (16 - m), by omega⟩
  | 0, _, i, hi => by omega
  | m + 1, hm, i, hi => by
    have hstep := ingestPrefix_word blk win0 m (by omega)
    have h4 : 4 * (m + 1) = 4 * m + 4 := by omega
    rw [show ingestPrefix blk win0 (4 * (m + 1)) (by omega) =
        ingestPrefix blk win0 (4 * m + 4) (by omega) from by congr 1]
    rw [hstep]
    unfold shiftIn
    by_cases hlt : i.val < 15
    · simp only [hlt, ↓reduceDIte]
      have ih := ingestPrefix_top blk win0 m (by omega) ⟨i.val + 1, by omega⟩ (by simp; omega)
      rw [ih]
      congr 1; apply Fin.ext; simp; omega
    · simp only [hlt, ↓reduceDIte]
      have hi15 : i.val = 15 := by omega
      congr 1; apply Fin.ext; simp; omega

/-- Main ingest theorem: regardless of stale `win0`, after 64 bytes `win_q` equals `blockWord blk`. -/
theorem ingestBlock_eq_blockWord (blk : Fin 64 → Byte) (win0 : Win) :
    ingestBlock blk win0 = blockWord blk := by
  funext i
  have h := ingestPrefix_top blk win0 16 (Nat.le_refl 16) i (by omega)
  simpa [ingestBlock] using h

/-! ### 5. Round-by-round equivalence across all 64 compression rounds -/

/-- During rounds `r ≤ 16`, `optWinAfter` is a cyclic left rotation of `blockWord blk` by `r`. -/
theorem optWinAfter_le16 (blk : Fin 64 → Byte) (win0 : Win) :
    ∀ r ≤ 16, ∀ i : Fin 16,
      optWinAfter blk win0 r i = blockWord blk ⟨(i.val + r) % 16, Nat.mod_lt _ (by decide)⟩
  | 0, _, i => by
    simp [optWinAfter, ingestBlock_eq_blockWord, Nat.mod_eq_of_lt i.isLt]
  | r + 1, hr, i => by
    simp only [optWinAfter, optStep, optWt, show r < 16 by omega, ↓reduceIte, shiftIn]
    by_cases hi : i.val < 15
    · simp only [hi, ↓reduceDIte]
      rw [optWinAfter_le16 blk win0 r (by omega) ⟨i.val + 1, by omega⟩]
      congr 1; apply Fin.ext; simp; omega
    · simp only [hi, ↓reduceDIte]
      rw [optWinAfter_le16 blk win0 r (by omega) ⟨0, by decide⟩]
      have hi15 : i.val = 15 := by omega
      congr 1; apply Fin.ext; simp [hi15]; omega

/-- During rounds `r ≤ 16`, the original schedule fills the top `r` slots of `win_q` with `W[0..r-1]`. -/
theorem origWinAfter_le16 (blk : Fin 64 → Byte) (win0 : Win) :
    ∀ r ≤ 16, ∀ i : Fin 16,
      16 - r ≤ i.val →
      origWinAfter blk win0 r i = blockWord blk ⟨i.val - (16 - r), by omega⟩
  | 0, _, i, hi => by omega
  | r + 1, hr, i, hi => by
    simp only [origWinAfter, origStep, origWt, show r < 16 by omega, ↓reduceDIte, shiftIn]
    by_cases hlt : i.val < 15
    · simp only [hlt, ↓reduceDIte]
      rw [origWinAfter_le16 blk win0 r (by omega) ⟨i.val + 1, by omega⟩ (by simp; omega)]
      congr 1; apply Fin.ext; simp; omega
    · simp only [hlt, ↓reduceDIte]
      have hi15 : i.val = 15 := by omega
      congr 1; apply Fin.ext; simp; omega

/-- At round 16, the optimized and original `win_q` shift registers are **identical** (`W[0..15]`). -/
theorem win_eq_at_round16 (blk : Fin 64 → Byte) (win0_orig win0_opt : Win) :
    optWinAfter blk win0_opt 16 = origWinAfter blk win0_orig 16 := by
  funext i
  rw [optWinAfter_le16 blk win0_opt 16 (Nat.le_refl 16) i]
  rw [origWinAfter_le16 blk win0_orig 16 (Nat.le_refl 16) i (by omega)]
  congr 1; apply Fin.ext
  simp [Nat.mod_eq_of_lt i.isLt]

/-- For every round `r ≥ 16`, the shift register states remain bit-for-bit identical. -/
theorem win_eq_ge16 (blk : Fin 64 → Byte) (win0_orig win0_opt : Win) :
    ∀ r, 16 ≤ r → optWinAfter blk win0_opt r = origWinAfter blk win0_orig r
  | 0, hr => by omega
  | r + 1, hr => by
    by_cases h16 : r + 1 = 16
    · rw [h16]; exact win_eq_at_round16 blk win0_orig win0_opt
    · have hr16 : 16 ≤ r := by omega
      have ih := win_eq_ge16 blk win0_orig win0_opt r hr16
      have hnot : ¬ (r < 16) := by omega
      simp [optWinAfter, origWinAfter, optStep, origStep, optWt, origWt, hnot, ih]

/-- **Main Theorem (`bil_sha256` Zero-`blk_q` Equivalence)**:
    For EVERY 64-byte block `blk`, arbitrary stale initial `win_q` states, and EVERY round `r < 64`,
    the round word `wt` fed into the SHA-256 compression datapath (`t1 = h + bs1 + ch + K[r] + wt`)
    by the zero-`blk_q` FSM is bit-for-bit identical to the original `bil_sha256.sv` FSM. -/
theorem sha256_zero_blk_wt_equiv (blk : Fin 64 → Byte) (win0_orig win0_opt : Win)
    (r : Nat) (_hr : r < 64) :
    optWt r (optWinAfter blk win0_opt r) = origWt blk r (origWinAfter blk win0_orig r) := by
  by_cases h16 : r < 16
  · simp only [optWt, origWt, h16, ↓reduceIte, ↓reduceDIte]
    rw [optWinAfter_le16 blk win0_opt r (by omega) ⟨0, by decide⟩]
    congr 1; apply Fin.ext
    simp [Nat.mod_eq_of_lt h16]
  · have hge : 16 ≤ r := by omega
    simp only [optWt, origWt, h16, ↓reduceIte, ↓reduceDIte]
    rw [win_eq_ge16 blk win0_orig win0_opt r hge]

end RtlOptProofs.Sha256ZeroBlk
