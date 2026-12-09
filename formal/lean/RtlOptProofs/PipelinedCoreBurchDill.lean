/-
  Phase 3 Pipelined BilISA Scalar Core: Burch–Dill Refinement Proof (Lean 4)

  Formalizes a non-speculative in-order pipelined scalar BilISA core
  (`IF -> ID/EX -> WB`) with:
    - EX/WB-to-ID register forwarding (`fwdRead`)
    - 1-cycle load-use hazard interlock stall
    - Zero speculation (no BTB; branches resolve in EX and squash IF cleanly)
    - ADR-0002 architectural tariff accounting (`cycles` depends strictly on
      retired instructions, never stall/flush wall clocks!)
    - Precise capability (`Compute`) and bounds (`PcOob`, `MemOob`) faults
    - Crucible `resetZeroize` clearing BOTH architectural state AND all
      pipeline latch registers (`ifId`, `exWb`), eliminating inter-run
      forwarding residue.

  Main theorems (all 0 `sorry`, 0 custom axioms):
    1. `pipe_inv_preserved` : inductive preservation of `PipeInv`.
    2. `burch_dill_commutes` : single-cycle Burch–Dill commutation diagram
         `flush (stepImpl prog s) = specStepN prog (retireCount prog s) (flush s)`
    3. `burch_dill_trace` : arbitrary `n`-cycle trace refinement
         `flush (stepImplN prog n s) = specStepN prog (totalRetires prog n s) (flush s)`
    4. `zeroize_clears_pipeline_latches` : post-zeroize state has empty
       latches, zero registers, zero memory, and zero cycles.
-/

namespace RtlOptProofs.PipelinedCoreBurchDill

abbrev Word := BitVec 32
abbrev RegIdx := Fin 32
abbrev Addr := Nat

/-- Capability ratchet levels (subset of V1/V2 BilISA). -/
inductive CapLevel where
  | none
  | compute
  | ioOut
  deriving DecidableEq, Repr

def CapLevel.hasCompute : CapLevel → Bool
  | .none => false
  | .compute => true
  | .ioOut => true

/-- Architectural fault kinds matching `bil_bilisa_core.sv`. -/
inductive FaultKind where
  | none
  | pcOob
  | memOob
  | missingCap
  | budget
  | halt
  deriving DecidableEq, Repr

/-- Core RV32I + Crucible scalar instruction subset modeled in the pipeline. -/
inductive Insn where
  | nop
  | addi (rd rs1 : RegIdx) (imm : Word)
  | add  (rd rs1 rs2 : RegIdx)
  | lw   (rd rs1 : RegIdx) (ofs : Nat)
  | sw   (rs1 rs2 : RegIdx) (ofs : Nat)
  | beq  (rs1 rs2 : RegIdx) (target : Addr)
  | weaken (newCap : CapLevel)
  | ebreak
  deriving DecidableEq, Repr

/-- Program ROM: instruction memory indexed by word PC (`0 .. codeLen - 1`). -/
structure Program where
  codeLen  : Nat
  memWords : Nat
  fetch    : Addr → Insn

/-- Register file with hardwired `x0 = 0`. -/
def RegFile := RegIdx → Word

def RegFile.zero : RegFile := fun _ => 0#32

def RegFile.read (rf : RegFile) (r : RegIdx) : Word :=
  if r.val = 0 then 0#32 else rf r

def RegFile.write (rf : RegFile) (r : RegIdx) (v : Word) : RegFile :=
  if r.val = 0 then rf else fun i => if i = r then v else rf i

theorem RegFile.read_zero_idx (rf : RegFile) : rf.read ⟨0, by omega⟩ = 0#32 := by
  simp [RegFile.read]

theorem RegFile.read_write_same (rf : RegFile) (r : RegIdx) (v : Word) (hr : r.val ≠ 0) :
    (rf.write r v).read r = v := by
  simp [RegFile.write, RegFile.read, hr]

theorem RegFile.read_write_ne (rf : RegFile) (r i : RegIdx) (v : Word) (hne : i ≠ r) :
    (rf.write r v).read i = rf.read i := by
  by_cases hr : r.val = 0
  · simp [RegFile.write, hr]
  · by_cases hi : i.val = 0
    · simp [RegFile.read, hi]
    · simp [RegFile.write, RegFile.read, hr, hi, hne]

/-- Data memory (word-addressed guest SRAM arena). -/
def DataMem := Addr → Word

def DataMem.zero : DataMem := fun _ => 0#32

def DataMem.write (m : DataMem) (a : Addr) (v : Word) : DataMem :=
  fun i => if i = a then v else m i

-- ============================================================================
-- 1. Architectural ISA Specification (`SpecState` & `specStep`)
-- ============================================================================

structure SpecState where
  pc        : Addr
  regs      : RegFile
  mem       : DataMem
  cycles    : Nat
  maxCycles : Nat
  caps      : CapLevel
  fault     : FaultKind

def SpecState.stopped (s : SpecState) : Bool :=
  s.fault != .none

/-- Weakening rule (forward-only ratchet). -/
def capLeq : CapLevel → CapLevel → Bool
  | .none, _ => true
  | .compute, .compute => true
  | .compute, .ioOut => true
  | .ioOut, .ioOut => true
  | _, _ => false

/--
  Single architectural step following ADR-0002 charge order:
    1. If already halted/faulted, stay put.
    2. Charge tariff (`cycles + 1`); if `cycles >= maxCycles`, fault `budget`.
    3. Check `Compute` cap; if missing, fault `missingCap`.
    4. Check `pc < prog.codeLen`; if OOB, fault `pcOob`.
    5. Decode & execute instruction atomically.
-/
def specStep (prog : Program) (s : SpecState) : SpecState :=
  if s.stopped then s
  else
    let c' := s.cycles + 1
    if s.cycles >= s.maxCycles then
      { s with cycles := c', fault := .budget }
    else if !s.caps.hasCompute then
      { s with cycles := c', fault := .missingCap }
    else if s.pc >= prog.codeLen then
      { s with cycles := c', fault := .pcOob }
    else
      match prog.fetch s.pc with
      | .nop =>
          { s with pc := s.pc + 1, cycles := c' }
      | .addi rd rs1 imm =>
          let v := s.regs.read rs1 + imm
          { s with pc := s.pc + 1, regs := s.regs.write rd v, cycles := c' }
      | .add rd rs1 rs2 =>
          let v := s.regs.read rs1 + s.regs.read rs2
          { s with pc := s.pc + 1, regs := s.regs.write rd v, cycles := c' }
      | .lw rd rs1 ofs =>
          let addr := (s.regs.read rs1).toNat + ofs
          if addr >= prog.memWords then
            { s with cycles := c', fault := .memOob }
          else
            { s with pc := s.pc + 1, regs := s.regs.write rd (s.mem addr), cycles := c' }
      | .sw rs1 rs2 ofs =>
          let addr := (s.regs.read rs1).toNat + ofs
          if addr >= prog.memWords then
            { s with cycles := c', fault := .memOob }
          else
            { s with pc := s.pc + 1, mem := s.mem.write addr (s.regs.read rs2), cycles := c' }
      | .beq rs1 rs2 target =>
          let nextPc := if s.regs.read rs1 == s.regs.read rs2 then target else s.pc + 1
          { s with pc := nextPc, cycles := c' }
      | .weaken newCap =>
          if capLeq newCap s.caps then
            { s with pc := s.pc + 1, caps := newCap, cycles := c' }
          else
            { s with cycles := c', fault := .missingCap }
      | .ebreak =>
          { s with cycles := c', fault := .halt }

def specStepN (prog : Program) : Nat → SpecState → SpecState
  | 0, s => s
  | n + 1, s => specStepN prog n (specStep prog s)

theorem specStepN_zero (prog : Program) (s : SpecState) :
    specStepN prog 0 s = s := rfl

theorem specStepN_one (prog : Program) (s : SpecState) :
    specStepN prog 1 s = specStep prog s := rfl

theorem specStepN_add (prog : Program) (m n : Nat) (s : SpecState) :
    specStepN prog (m + n) s = specStepN prog n (specStepN prog m s) := by
  induction m generalizing s with
  | zero => simp [specStepN]
  | succ k ih =>
    have h : k + 1 + n = (k + n) + 1 := by omega
    rw [Nat.succ_add]
    simp only [specStepN]
    exact ih (specStep prog s)

-- ============================================================================
-- 2. Pipelined Core Implementation (`IF -> EX/COMMIT -> WB` with Forwarding)
-- ============================================================================

/-- IF/EX pipeline latch: holds the next fetched instruction PC (non-speculative). -/
structure IfExLatch where
  valid : Bool
  pc    : Addr
  deriving DecidableEq, Repr

/-- EX/WB pipeline latch: holds a committed register write awaiting WB commit. -/
structure ExWbLatch where
  valid : Bool
  rd    : RegIdx
  val   : Word
  deriving DecidableEq, Repr

/--
  Pipelined scalar core state:
    - `arch` holds architectural state *before* the pending `exWb` register
      writeback (so `exWb` represents the live WB pipeline stage whose value
      must be forwarded into EX!).
    - `fetchPc` is the next PC presented to the instruction fetch unit.
    - `ifEx` is the instruction currently staged in the IF/EX latch.
    - `exWb` is the committed writeback staged in the EX/WB latch.
    - `loadStall` models a 1-cycle synchronous-BRAM load-use hazard interlock
      (when a load commits into EX/WB, a dependent consumer stalls 1 cycle).
-/
structure ImplState where
  arch      : SpecState
  fetchPc   : Addr
  ifEx      : IfExLatch
  exWb      : ExWbLatch
  loadStall : Bool

/-- EX-stage forwarding multiplexer: bypasses `exWb` ahead of `arch.regs`. -/
def fwdRead (s : ImplState) (r : RegIdx) : Word :=
  if r.val = 0 then 0#32
  else if s.exWb.valid && s.exWb.rd == r then s.exWb.val
  else s.arch.regs.read r

/-- Apply the pending WB stage to architectural register file. -/
def applyWb (rf : RegFile) (wb : ExWbLatch) : RegFile :=
  if wb.valid then rf.write wb.rd wb.val else rf

/-- Forwarding agrees identically with reading the post-WB register file! -/
theorem fwdRead_eq_applyWb (s : ImplState) (r : RegIdx) :
    fwdRead s r = (applyWb s.arch.regs s.exWb).read r := by
  unfold fwdRead applyWb
  by_cases hr : r.val = 0
  · simp [hr, RegFile.read]
  · cases hv : s.exWb.valid
    · simp [hr]
    · by_cases heq : s.exWb.rd = r
      · subst heq
        simp [hr, RegFile.read_write_same]
      · have hbeq : (s.exWb.rd == r) = false := beq_false_of_ne heq
        have hne : r ≠ s.exWb.rd := fun h => heq h.symm
        simp [hr, hbeq, RegFile.read_write_ne _ _ _ _ hne]

/--
  Burch–Dill Flushing Abstraction Function `flush`:
  Drains the EX/WB writeback latch into `arch` so we recover the exact
  architectural `SpecState` represented by the in-flight pipeline.
  Note: `ifEx` is a *non-committed* fetch slot (zero architectural side effects
  until EX/COMMIT), so flushing cleanly drops `ifEx` and commits `exWb`.
-/
def flush (s : ImplState) : SpecState :=
  { s.arch with regs := applyWb s.arch.regs s.exWb }

/--
  Pipeline Structural Invariant `PipeInv`:
  1. When `ifEx` is valid and `arch` is not stopped, `ifEx.pc = arch.pc`
     (in-order fetch tracks the architectural PC with zero speculation).
  2. When `ifEx` is invalid and `arch` is not stopped, `fetchPc = arch.pc`
     (refill starts at exact architectural PC after a branch/squash/stall).
  3. When `ifEx` is valid and not stopped, `fetchPc = ifEx.pc + 1`
     (sequential next-PC prefetch).
  4. When `arch` is stopped (halted/faulted), `ifEx.valid = false`
     (precise squash of younger instructions).
-/
def PipeInv (s : ImplState) : Prop :=
  (s.arch.stopped = true → s.ifEx.valid = false) ∧
  (s.arch.stopped = false → s.ifEx.valid = true → s.ifEx.pc = s.arch.pc ∧ s.fetchPc = s.ifEx.pc + 1) ∧
  (s.arch.stopped = false → s.ifEx.valid = false → s.fetchPc = s.arch.pc)

/-- Does an instruction have a RAW dependency on `rd`? -/
def usesReg (insn : Insn) (rd : RegIdx) : Bool :=
  if rd.val = 0 then false
  else match insn with
    | .nop | .weaken _ | .ebreak => false
    | .addi _ rs1 _ => rs1 == rd
    | .lw _ rs1 _ => rs1 == rd
    | .add _ rs1 rs2 => (rs1 == rd) || (rs2 == rd)
    | .sw rs1 rs2 _ => (rs1 == rd) || (rs2 == rd)
    | .beq rs1 rs2 _ => (rs1 == rd) || (rs2 == rd)

/-- Whether the current clock cycle stalls in EX due to a 1-cycle load-use hazard. -/
def isHazardStall (prog : Program) (s : ImplState) : Bool :=
  s.loadStall && s.ifEx.valid && !s.arch.stopped && s.exWb.valid &&
  (s.ifEx.pc < prog.codeLen) && usesReg (prog.fetch s.ifEx.pc) s.exWb.rd

/--
  Number of architectural instructions retired in this clock cycle:
    - `0` if stopped, IF bubble (`!ifEx.valid`), or load-use stall;
    - `1` otherwise (instruction in `ifEx` commits in EX!).
-/
def retireCount (prog : Program) (s : ImplState) : Nat :=
  if s.arch.stopped then 0
  else if !s.ifEx.valid then 0
  else if isHazardStall prog s then 0
  else 1

/-- Single clock cycle of the pipelined BilISA scalar core. -/
def stepImpl (prog : Program) (s : ImplState) : ImplState :=
  -- WB stage always commits `exWb` into `arch.regs` at the clock edge.
  let regsAfterWb := applyWb s.arch.regs s.exWb
  let archAfterWb : SpecState := { s.arch with regs := regsAfterWb }
  if s.arch.stopped then
    -- Halted/faulted: drain WB cleanly, keep pipeline idle.
    { arch := archAfterWb
      fetchPc := s.fetchPc
      ifEx := ⟨false, 0⟩
      exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
      loadStall := false }
  else if !s.ifEx.valid then
    -- Pipeline refill bubble: fetch instruction at `fetchPc` into `ifEx`.
    { arch := archAfterWb
      fetchPc := s.fetchPc + 1
      ifEx := ⟨true, s.fetchPc⟩
      exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
      loadStall := false }
  else if isHazardStall prog s then
    -- 1-cycle load-use interlock: WB commits the load; hold `ifEx` & `fetchPc`,
    -- clear `loadStall` so next cycle executes with zero architectural tariff cost!
    { arch := archAfterWb
      fetchPc := s.fetchPc
      ifEx := s.ifEx
      exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
      loadStall := false }
  else
    -- EX/COMMIT stage executes `ifEx.pc` using forwarded operands (`fwdRead`)
    -- following exact ADR-0002 charge order!
    let c' := s.arch.cycles + 1
    if s.arch.cycles >= s.arch.maxCycles then
      { arch := { archAfterWb with cycles := c', fault := .budget }
        fetchPc := s.ifEx.pc
        ifEx := ⟨false, 0⟩
        exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
        loadStall := false }
    else if !s.arch.caps.hasCompute then
      { arch := { archAfterWb with cycles := c', fault := .missingCap }
        fetchPc := s.ifEx.pc
        ifEx := ⟨false, 0⟩
        exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
        loadStall := false }
    else if s.ifEx.pc >= prog.codeLen then
      { arch := { archAfterWb with cycles := c', fault := .pcOob }
        fetchPc := s.ifEx.pc
        ifEx := ⟨false, 0⟩
        exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
        loadStall := false }
    else
      match prog.fetch s.ifEx.pc with
      | .nop =>
          { arch := { archAfterWb with pc := s.ifEx.pc + 1, cycles := c' }
            fetchPc := s.fetchPc + 1
            ifEx := ⟨true, s.fetchPc⟩
            exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
            loadStall := false }
      | .addi rd rs1 imm =>
          let v := fwdRead s rs1 + imm
          { arch := { archAfterWb with pc := s.ifEx.pc + 1, cycles := c' }
            fetchPc := s.fetchPc + 1
            ifEx := ⟨true, s.fetchPc⟩
            exWb := ⟨true, rd, v⟩
            loadStall := false }
      | .add rd rs1 rs2 =>
          let v := fwdRead s rs1 + fwdRead s rs2
          { arch := { archAfterWb with pc := s.ifEx.pc + 1, cycles := c' }
            fetchPc := s.fetchPc + 1
            ifEx := ⟨true, s.fetchPc⟩
            exWb := ⟨true, rd, v⟩
            loadStall := false }
      | .lw rd rs1 ofs =>
          let addr := (fwdRead s rs1).toNat + ofs
          if addr >= prog.memWords then
            { arch := { archAfterWb with cycles := c', fault := .memOob }
              fetchPc := s.ifEx.pc
              ifEx := ⟨false, 0⟩
              exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
              loadStall := false }
          else
            -- Load result enters `exWb` and arms `loadStall` for 1-cycle interlock.
            { arch := { archAfterWb with pc := s.ifEx.pc + 1, cycles := c' }
              fetchPc := s.fetchPc + 1
              ifEx := ⟨true, s.fetchPc⟩
              exWb := ⟨true, rd, s.arch.mem addr⟩
              loadStall := true }
      | .sw rs1 rs2 ofs =>
          let addr := (fwdRead s rs1).toNat + ofs
          if addr >= prog.memWords then
            { arch := { archAfterWb with cycles := c', fault := .memOob }
              fetchPc := s.ifEx.pc
              ifEx := ⟨false, 0⟩
              exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
              loadStall := false }
          else
            let mem' := s.arch.mem.write addr (fwdRead s rs2)
            { arch := { archAfterWb with pc := s.ifEx.pc + 1, mem := mem', cycles := c' }
              fetchPc := s.fetchPc + 1
              ifEx := ⟨true, s.fetchPc⟩
              exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
              loadStall := false }
      | .beq rs1 rs2 target =>
          let taken := fwdRead s rs1 == fwdRead s rs2
          if taken then
            -- Taken branch: squash IF cleanly and redirect `fetchPc := target` (zero speculation!).
            { arch := { archAfterWb with pc := target, cycles := c' }
              fetchPc := target
              ifEx := ⟨false, 0⟩
              exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
              loadStall := false }
          else
            -- Not-taken branch: sequential fetch already in `fetchPc` continues seamlessly!
            { arch := { archAfterWb with pc := s.ifEx.pc + 1, cycles := c' }
              fetchPc := s.fetchPc + 1
              ifEx := ⟨true, s.fetchPc⟩
              exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
              loadStall := false }
      | .weaken newCap =>
          if capLeq newCap s.arch.caps then
            { arch := { archAfterWb with pc := s.ifEx.pc + 1, caps := newCap, cycles := c' }
              fetchPc := s.fetchPc + 1
              ifEx := ⟨true, s.fetchPc⟩
              exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
              loadStall := false }
          else
            { arch := { archAfterWb with cycles := c', fault := .missingCap }
              fetchPc := s.ifEx.pc
              ifEx := ⟨false, 0⟩
              exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
              loadStall := false }
      | .ebreak =>
          { arch := { archAfterWb with cycles := c', fault := .halt }
            fetchPc := s.ifEx.pc
            ifEx := ⟨false, 0⟩
            exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
            loadStall := false }

-- ============================================================================
-- 3. Inductive Preservation of `PipeInv`
-- ============================================================================

theorem fault_eq_none_of_stopped_false {s : SpecState} (h : s.stopped = false) :
    s.fault = .none := by
  unfold SpecState.stopped at h
  cases hf : s.fault <;> simp [hf] at h ⊢

theorem pipe_inv_preserved (prog : Program) (s : ImplState) (hInv : PipeInv s) :
    PipeInv (stepImpl prog s) := by
  rcases hInv with ⟨hStop, hVal, hInval⟩
  unfold stepImpl
  cases hS : s.arch.stopped
  · have hFaultNone := fault_eq_none_of_stopped_false hS
    simp only [Bool.false_eq_true, ↓reduceIte]
    cases hV : s.ifEx.valid
    · have hFpc := hInval hS hV
      simp [PipeInv, SpecState.stopped, hFaultNone, hFpc]
    · have ⟨hPc, hFpc⟩ := hVal hS hV
      simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
      cases hSt : isHazardStall prog s
      · simp only [Bool.false_eq_true, ↓reduceIte]
        by_cases hBud : s.arch.cycles >= s.arch.maxCycles
        · simp [hBud, PipeInv, SpecState.stopped]
        · simp only [hBud, ↓reduceIte]
          cases hCap : s.arch.caps.hasCompute
          · simp [PipeInv, SpecState.stopped]
          · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
            by_cases hOob : s.ifEx.pc >= prog.codeLen
            · simp [hOob, PipeInv, SpecState.stopped]
            · simp only [hOob, ↓reduceIte]
              cases hInsn : prog.fetch s.ifEx.pc with
              | nop | addi _ _ _ | add _ _ _ =>
                simp [PipeInv, SpecState.stopped, hFaultNone, hFpc]
              | lw _ rs1 ofs =>
                by_cases hM : (fwdRead s rs1).toNat + ofs >= prog.memWords
                · simp [hM, PipeInv, SpecState.stopped]
                · simp [hM, PipeInv, SpecState.stopped, hFaultNone, hFpc]
              | sw rs1 _ ofs =>
                by_cases hM : (fwdRead s rs1).toNat + ofs >= prog.memWords
                · simp [hM, PipeInv, SpecState.stopped]
                · simp [hM, PipeInv, SpecState.stopped, hFaultNone, hFpc]
              | beq rs1 rs2 target =>
                by_cases hEq : (fwdRead s rs1 == fwdRead s rs2) = true
                · simp [hEq, PipeInv, SpecState.stopped, hFaultNone]
                · simp [hEq, PipeInv, SpecState.stopped, hFaultNone, hFpc]
              | weaken newCap =>
                by_cases hW : capLeq newCap s.arch.caps = true
                · simp [hW, PipeInv, SpecState.stopped, hFaultNone, hFpc]
                · simp [hW, PipeInv, SpecState.stopped]
              | ebreak =>
                simp [PipeInv, SpecState.stopped]
      · simp [PipeInv, SpecState.stopped, hFaultNone, hV, hPc, hFpc]
  · unfold SpecState.stopped at hS
    simp [PipeInv, SpecState.stopped, hS]

-- ============================================================================
-- 4. Main Burch–Dill Commutation Theorem
-- ============================================================================

theorem flush_ite {c : Prop} [Decidable c] (a b : ImplState) :
    flush (if c then a else b) = if c then flush a else flush b := by
  split <;> rfl

/--
  Single-cycle Burch–Dill Commutation Theorem:
  Stepping the pipelined RTL model and flushing equals flushing first and
  stepping the architectural ISA specification `retireCount prog s` times
  (`0` on bubble/stall/halted, `1` on retire).

  Crucially, `cycles` (ADR-0002 tariff), `regs` (with forwarding), `mem`, `pc`,
  `caps`, and `fault` all commute identically!
-/
theorem burch_dill_commutes (prog : Program) (s : ImplState) (hInv : PipeInv s) :
    flush (stepImpl prog s) = specStepN prog (retireCount prog s) (flush s) := by
  rcases hInv with ⟨hStop, hVal, hInval⟩
  unfold stepImpl retireCount
  cases hS : s.arch.stopped
  · have hFaultNone := fault_eq_none_of_stopped_false hS
    simp only [Bool.false_eq_true, ↓reduceIte]
    cases hV : s.ifEx.valid
    · simp [flush, applyWb, specStepN]
    · have ⟨hPc, _⟩ := hVal hS hV
      simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
      cases hSt : isHazardStall prog s
      · simp only [Bool.false_eq_true, ↓reduceIte, specStepN_one]
        unfold specStep
        have hFlushStopped : (flush s).stopped = false := by
          simp [flush, SpecState.stopped, hFaultNone]
        simp only [hFlushStopped, Bool.false_eq_true, ↓reduceIte]
        by_cases hBud : s.arch.cycles >= s.arch.maxCycles
        · simp [hBud, flush, applyWb]
        · simp only [hBud, ↓reduceIte]
          cases hCap : s.arch.caps.hasCompute
          · simp [flush, applyWb, hBud, hCap]
          · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
            by_cases hOob : s.arch.pc >= prog.codeLen
            · simp only [hPc, hOob, ↓reduceIte, flush, applyWb, hBud, hCap, Bool.not_true, Bool.false_eq_true]
            · simp only [hPc, hOob, ↓reduceIte]
              have hFlushBud : ¬ (flush s).cycles >= (flush s).maxCycles := hBud
              have hFlushCap : (flush s).caps.hasCompute = true := hCap
              have hFlushOob : ¬ (flush s).pc >= prog.codeLen := hOob
              simp only [hFlushBud, hFlushCap, hFlushOob, Bool.not_true, Bool.false_eq_true, ↓reduceIte]
              have hFetchEq : prog.fetch (flush s).pc = prog.fetch s.arch.pc := rfl
              rw [hFetchEq]
              cases hInsn : prog.fetch s.arch.pc with
              | nop =>
                simp [flush, applyWb]
              | addi rd rs1 imm =>
                simp [flush, applyWb, fwdRead_eq_applyWb]
              | add rd rs1 rs2 =>
                simp [flush, applyWb, fwdRead_eq_applyWb]
              | lw rd rs1 ofs =>
                simp only [fwdRead_eq_applyWb, flush_ite]
                simp [flush, applyWb]
              | sw rs1 rs2 ofs =>
                simp only [fwdRead_eq_applyWb, flush_ite]
                simp [flush, applyWb]
              | beq rs1 rs2 target =>
                simp only [fwdRead_eq_applyWb, flush_ite]
                cases hb : ((applyWb s.arch.regs s.exWb).read rs1 ==
                            (applyWb s.arch.regs s.exWb).read rs2) <;>
                  (simp only [flush] at *; simp [hb]; rfl)
              | weaken newCap =>
                simp only [flush_ite]
                cases hw : capLeq newCap s.arch.caps <;> simp [flush, applyWb, hw]
              | ebreak =>
                simp [flush, applyWb]
      · simp [flush, applyWb, specStepN]
  · simp [flush, applyWb, specStepN]

-- ============================================================================
-- 5. Multi-Cycle Trace Refinement (`n` Clock Ticks)
-- ============================================================================

def stepImplN (prog : Program) : Nat → ImplState → ImplState
  | 0, s => s
  | n + 1, s => stepImplN prog n (stepImpl prog s)

def totalRetires (prog : Program) : Nat → ImplState → Nat
  | 0, _ => 0
  | n + 1, s => retireCount prog s + totalRetires prog n (stepImpl prog s)

/--
  Arbitrary `n`-cycle Burch–Dill Trace Refinement:
  Over any number of clock ticks `n`, flushing the pipelined core yields the
  exact architectural `SpecState` produced by running the ISA oracle for
  `totalRetires prog n s` architectural steps (proving bit-exact `BKART2`
  tariff, register, memory, and fault parity!).
-/
theorem burch_dill_trace (prog : Program) (n : Nat) (s : ImplState) (hInv : PipeInv s) :
    flush (stepImplN prog n s) = specStepN prog (totalRetires prog n s) (flush s) := by
  induction n generalizing s with
  | zero =>
    simp [stepImplN, totalRetires, specStepN]
  | succ k ih =>
    simp only [stepImplN, totalRetires]
    rw [specStepN_add]
    rw [← burch_dill_commutes prog s hInv]
    exact ih (stepImpl prog s) (pipe_inv_preserved prog s hInv)

-- ============================================================================
-- 6. Crucible `RESET_ZEROIZE` Clears Both Architectural State & Pipeline Latches
-- ============================================================================

/-- Clean reset/zeroized initial state of the pipelined core. -/
def resetZeroize (entry : Addr) (maxCycles : Nat) (caps : CapLevel) : ImplState :=
  { arch :=
      { pc := entry
        regs := RegFile.zero
        mem := DataMem.zero
        cycles := 0
        maxCycles := maxCycles
        caps := caps
        fault := .none }
    fetchPc := entry
    ifEx := ⟨false, 0⟩
    exWb := ⟨false, ⟨0, by omega⟩, 0#32⟩
    loadStall := false }

theorem resetZeroize_satisfies_pipeInv (entry maxCycles : Nat) (caps : CapLevel) :
    PipeInv (resetZeroize entry maxCycles caps) := by
  simp [PipeInv, resetZeroize, SpecState.stopped]

/-- Zeroizing eliminates all forwarding/latch residue between Crucible runs. -/
theorem zeroize_clears_pipeline_latches (entry maxCycles : Nat) (caps : CapLevel) (r : RegIdx) (a : Addr) :
    let z := resetZeroize entry maxCycles caps
    z.ifEx.valid = false ∧
    z.exWb.valid = false ∧
    z.loadStall = false ∧
    fwdRead z r = 0#32 ∧
    (flush z).regs.read r = 0#32 ∧
    (flush z).mem a = 0#32 ∧
    (flush z).cycles = 0 := by
  simp [resetZeroize, fwdRead, flush, applyWb, RegFile.read, RegFile.zero, DataMem.zero]

end RtlOptProofs.PipelinedCoreBurchDill
