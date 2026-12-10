/-!
# Async Poll/IRQ + `RESET_ZEROIZE` Stuttering Refinement Proof

Parameterized over **arbitrary** `maxCycles : Nat` and `zeroizeSteps : Nat` (lifting the
bounded 211-state `host_bus_zeroize.bil` model to unbounded page counts and cycle budgets).

Proves (with 0 `sorry`, 0 custom axioms):
1. `init_inv` & `step_preserves_inv` & `reachable_inv`: `AsyncDevice` satisfies `AsyncInv`
   at initialization and across every reachable step of arbitrary length (including
   `RatifyAfterZeroize`, `ZeroVerifiedImpliesClean`, `BusyMatchesActivePhase`).
2. `stuttering_refinement`: under abstraction `abs : AsyncDevice → SyncDevice`, every async
   Poll/IRQ transition either stutters (`abs s' = abs s`: internal tick, busy poll, IRQ ack)
   OR matches an atomic `SyncStep (abs s) (abs s')`.
3. `zeroize_terminates`: from `Zeroizing k` (for ANY `k : Nat`, e.g. `~25,000` clocks on
   2-page HX8K or `~196,608` clocks on 16-page ECP5), strictly `k + 1` steps (`k` ticks +
   finish) reach `ZeroVerified` with `zeroVerified = true ∧ memZero = true`.
-/

namespace BusIrqRefinement

inductive ExitKind where
  | none | halt | budget | fault
  deriving Repr, DecidableEq

/-! ### 1. Abstract Synchronous `DEVICE.md` Contract -/

inductive SyncPhase where
  | idle | loading | ready | done | zeroVerified
  deriving Repr, DecidableEq

structure SyncDevice where
  phase        : SyncPhase
  exitKind     : ExitKind
  memZero      : Bool
  zeroVerified : Bool
  resultRead   : Bool
  ratified     : Bool
  deriving Repr, DecidableEq

def SyncDevice.init : SyncDevice :=
  { phase := .idle, exitKind := .none, memZero := true,
    zeroVerified := true, resultRead := false, ratified := false }

inductive SyncStep : SyncDevice → SyncDevice → Prop where
  | beginLoad (s : SyncDevice)
      (h : s.phase = .idle ∧ s.zeroVerified = true ∧ s.memZero = true) :
      SyncStep s { phase := .loading, exitKind := .none, memZero := false,
                   zeroVerified := false, resultRead := false, ratified := false }
  | commitLoad (s : SyncDevice) (h : s.phase = .loading) :
      SyncStep s { s with phase := .ready }
  | runAtomic (s : SyncDevice) (ek : ExitKind)
      (h : s.phase = .ready ∧ ek ≠ .none) :
      SyncStep s { s with phase := .done, exitKind := ek }
  | readResult (s : SyncDevice)
      (h : s.phase = .done ∧ s.exitKind ≠ .none) :
      SyncStep s { s with resultRead := true }
  | zeroizeAtomic (s : SyncDevice)
      (h : s.phase = .done ∨ s.phase = .ready) :
      SyncStep s { s with phase := .zeroVerified, memZero := true, zeroVerified := true }
  | ratify (s : SyncDevice)
      (h : s.phase = .zeroVerified ∧ s.zeroVerified = true ∧ s.memZero = true ∧ s.exitKind ≠ .none) :
      SyncStep s { s with ratified := true }
  | resetIdle (s : SyncDevice) (h : s.phase = .zeroVerified) :
      SyncStep s SyncDevice.init

/-! ### 2. Concrete Async Poll/IRQ Device (Unbounded `maxCycles`, `zeroizeSteps`) -/

inductive AsyncPhase where
  | idle
  | loading
  | ready
  | running (remCycles : Nat)
  | done
  | zeroizing (remTicks : Nat)
  | zeroVerified
  deriving Repr, DecidableEq

def AsyncPhase.isBusy : AsyncPhase → Bool
  | .loading | .running _ | .zeroizing _ => true
  | _ => false

structure AsyncDevice where
  phase        : AsyncPhase
  exitKind     : ExitKind
  busy         : Bool
  irqPending   : Bool
  memZero      : Bool
  zeroVerified : Bool
  resultRead   : Bool
  ratified     : Bool
  deriving Repr, DecidableEq

def AsyncDevice.init : AsyncDevice :=
  { phase := .idle, exitKind := .none, busy := false, irqPending := false,
    memZero := true, zeroVerified := true, resultRead := false, ratified := false }

/-- Safety invariant matching `host_bus_zeroize.bil` lifted to unbounded counters. -/
def AsyncInv (s : AsyncDevice) : Prop :=
  s.busy = s.phase.isBusy ∧
  (s.zeroVerified = true → s.memZero = true ∧ s.busy = false) ∧
  (s.ratified = true →
    s.phase = .zeroVerified ∧ s.zeroVerified = true ∧ s.memZero = true ∧ s.exitKind ≠ .none) ∧
  (s.resultRead = true →
    (s.phase = .done ∨ (∃ k, s.phase = .zeroizing k) ∨ s.phase = .zeroVerified) ∧ s.exitKind ≠ .none) ∧
  (s.phase = .idle →
    s.zeroVerified = true ∧ s.memZero = true ∧ s.ratified = false ∧ s.resultRead = false ∧ s.exitKind = .none) ∧
  (s.phase = .loading →
    s.zeroVerified = false ∧ s.memZero = false ∧ s.ratified = false ∧ s.resultRead = false ∧ s.exitKind = .none) ∧
  (s.phase = .ready →
    s.zeroVerified = false ∧ s.memZero = false ∧ s.ratified = false ∧ s.resultRead = false ∧ s.exitKind = .none) ∧
  (∀ k, s.phase = .running k →
    s.zeroVerified = false ∧ s.memZero = false ∧ s.ratified = false ∧ s.resultRead = false ∧ s.exitKind = .none) ∧
  (s.phase = .done →
    s.zeroVerified = false ∧ s.memZero = false ∧ s.exitKind ≠ .none ∧ s.ratified = false) ∧
  (∀ k, s.phase = .zeroizing k →
    s.zeroVerified = false ∧ s.memZero = false ∧ s.ratified = false)

/-- Parameterized async Poll/IRQ step relation for ANY `maxCycles` and `zeroizeSteps`. -/
inductive AsyncStep (maxCycles zeroizeSteps : Nat) : AsyncDevice → AsyncDevice → Prop where
  | beginLoad (s : AsyncDevice)
      (h : s.phase = .idle ∧ s.busy = false ∧ s.zeroVerified = true ∧
           s.memZero = true ∧ s.irqPending = false) :
      AsyncStep maxCycles zeroizeSteps s
        { phase := .loading, exitKind := .none, busy := true, irqPending := false,
          memZero := false, zeroVerified := false, resultRead := false, ratified := false }
  | commitLoad (s : AsyncDevice) (h : s.phase = .loading) :
      AsyncStep maxCycles zeroizeSteps s { s with phase := .ready, busy := false }
  | startRun (s : AsyncDevice) (h : s.phase = .ready ∧ s.busy = false) :
      AsyncStep maxCycles zeroizeSteps s
        { s with phase := .running maxCycles, busy := true }
  | runTick (s : AsyncDevice) (k : Nat) (h : s.phase = .running (k + 1)) :
      AsyncStep maxCycles zeroizeSteps s { s with phase := .running k }
  | runFinish (s : AsyncDevice) (k : Nat) (ek : ExitKind)
      (h : s.phase = .running k ∧ ek ≠ .none) :
      AsyncStep maxCycles zeroizeSteps s
        { s with phase := .done, busy := false, exitKind := ek, irqPending := true }
  | readResult (s : AsyncDevice)
      (h : s.phase = .done ∧ s.busy = false ∧ s.exitKind ≠ .none) :
      AsyncStep maxCycles zeroizeSteps s { s with resultRead := true }
  | startZeroize (s : AsyncDevice)
      (h : (s.phase = .done ∨ s.phase = .ready) ∧ s.busy = false) :
      AsyncStep maxCycles zeroizeSteps s
        { s with phase := .zeroizing zeroizeSteps, busy := true,
                 memZero := false, zeroVerified := false }
  | zeroizeTick (s : AsyncDevice) (k : Nat) (h : s.phase = .zeroizing (k + 1)) :
      AsyncStep maxCycles zeroizeSteps s { s with phase := .zeroizing k }
  | zeroizeFinish (s : AsyncDevice) (h : s.phase = .zeroizing 0) :
      AsyncStep maxCycles zeroizeSteps s
        { s with phase := .zeroVerified, busy := false, memZero := true,
                 zeroVerified := true, irqPending := true }
  | ackIrq (s : AsyncDevice) (h : s.irqPending = true) :
      AsyncStep maxCycles zeroizeSteps s { s with irqPending := false }
  | pollBusy (s : AsyncDevice) (h : s.busy = true) :
      AsyncStep maxCycles zeroizeSteps s s
  | ratify (s : AsyncDevice)
      (h : s.phase = .zeroVerified ∧ s.busy = false ∧ s.zeroVerified = true ∧
           s.memZero = true ∧ s.exitKind ≠ .none) :
      AsyncStep maxCycles zeroizeSteps s { s with ratified := true }
  | resetIdle (s : AsyncDevice)
      (h : s.phase = .zeroVerified ∧ s.busy = false ∧ s.irqPending = false) :
      AsyncStep maxCycles zeroizeSteps s AsyncDevice.init

/-- Multi-step reachability (reflexive-transitive closure of `AsyncStep`). -/
inductive AsyncReachable (maxCycles zeroizeSteps : Nat) : AsyncDevice → Prop where
  | init : AsyncReachable maxCycles zeroizeSteps AsyncDevice.init
  | step {s s' : AsyncDevice} :
      AsyncReachable maxCycles zeroizeSteps s →
      AsyncStep maxCycles zeroizeSteps s s' →
      AsyncReachable maxCycles zeroizeSteps s'

/-! ### 3. Abstraction Function & Stuttering Refinement Theorems -/

/-- Abstraction mapping concrete async states to the synchronous `DEVICE.md` contract.
    * `running _` abstracts to `ready` (run becomes observable atomically at `runFinish`).
    * `zeroizing _` abstracts to `done` if an exit occurred, else `ready` (becomes
      `zeroVerified` atomically at `zeroizeFinish`). -/
def abs (s : AsyncDevice) : SyncDevice :=
  match s.phase with
  | .idle =>
      { phase := .idle, exitKind := s.exitKind, memZero := s.memZero,
        zeroVerified := s.zeroVerified, resultRead := s.resultRead, ratified := s.ratified }
  | .loading =>
      { phase := .loading, exitKind := s.exitKind, memZero := s.memZero,
        zeroVerified := s.zeroVerified, resultRead := s.resultRead, ratified := s.ratified }
  | .ready =>
      { phase := .ready, exitKind := s.exitKind, memZero := s.memZero,
        zeroVerified := s.zeroVerified, resultRead := s.resultRead, ratified := s.ratified }
  | .running _ =>
      { phase := .ready, exitKind := s.exitKind, memZero := s.memZero,
        zeroVerified := s.zeroVerified, resultRead := s.resultRead, ratified := s.ratified }
  | .done =>
      { phase := .done, exitKind := s.exitKind, memZero := s.memZero,
        zeroVerified := s.zeroVerified, resultRead := s.resultRead, ratified := s.ratified }
  | .zeroizing _ =>
      { phase := if s.exitKind == .none then .ready else .done,
        exitKind := s.exitKind, memZero := s.memZero,
        zeroVerified := s.zeroVerified, resultRead := s.resultRead, ratified := s.ratified }
  | .zeroVerified =>
      { phase := .zeroVerified, exitKind := s.exitKind, memZero := s.memZero,
        zeroVerified := s.zeroVerified, resultRead := s.resultRead, ratified := s.ratified }

theorem init_inv : AsyncInv AsyncDevice.init := by
  simp [AsyncInv, AsyncDevice.init, AsyncPhase.isBusy]

theorem init_refines : abs AsyncDevice.init = SyncDevice.init := rfl

/-- Every transition of the unbounded async Poll/IRQ device preserves `AsyncInv`. -/
theorem step_preserves_inv {maxCycles zeroizeSteps : Nat} {s s' : AsyncDevice}
    (hinv : AsyncInv s) (hstep : AsyncStep maxCycles zeroizeSteps s s') :
    AsyncInv s' := by
  rcases hinv with ⟨hbusy, hzv, hrat, hrr, hidle, hload, hready, hrun, hdone, hzero⟩
  cases hstep with
  | beginLoad h =>
    simp [AsyncInv, AsyncPhase.isBusy]
  | commitLoad h =>
    have hl := hload h
    simp_all [AsyncInv, AsyncPhase.isBusy]
  | startRun h =>
    have hr := hready h.1
    simp_all [AsyncInv, AsyncPhase.isBusy]
  | runTick k h =>
    have hr := hrun (k + 1) h
    simp_all [AsyncInv, AsyncPhase.isBusy]
  | runFinish k ek h =>
    have hr := hrun k h.1
    simp_all [AsyncInv, AsyncPhase.isBusy]
  | readResult h =>
    have hd := hdone h.1
    simp_all [AsyncInv, AsyncPhase.isBusy]
  | startZeroize h =>
    rcases h.1 with hd | hr
    · have hdi := hdone hd
      simp_all [AsyncInv, AsyncPhase.isBusy]
    · have hri := hready hr
      simp_all [AsyncInv, AsyncPhase.isBusy]
  | zeroizeTick k h =>
    have hz := hzero (k + 1) h
    simp_all [AsyncInv, AsyncPhase.isBusy]
  | zeroizeFinish h =>
    have hz := hzero 0 h
    simp_all [AsyncInv, AsyncPhase.isBusy]
  | ackIrq h =>
    exact ⟨hbusy, hzv, hrat, hrr, hidle, hload, hready, hrun, hdone, hzero⟩
  | pollBusy h =>
    exact ⟨hbusy, hzv, hrat, hrr, hidle, hload, hready, hrun, hdone, hzero⟩
  | ratify h =>
    simp_all [AsyncInv, AsyncPhase.isBusy]
  | resetIdle h =>
    exact init_inv

/-- Inductive safety: `AsyncInv` holds for EVERY reachable state (unbounded traces). -/
theorem reachable_inv {maxCycles zeroizeSteps : Nat} {s : AsyncDevice}
    (hr : AsyncReachable maxCycles zeroizeSteps s) : AsyncInv s := by
  induction hr with
  | init => exact init_inv
  | step _ hstep ih => exact step_preserves_inv ih hstep

/-- **Main Stuttering Refinement Theorem**:
    For ANY `maxCycles`, ANY `zeroizeSteps`, and ANY invariant-preserving async step `s → s'`,
    either `abs s' = abs s` (stutter step: internal tick, busy poll, IRQ ack, run/zeroize start)
    OR `SyncStep (abs s) (abs s')` (exact atomic `DEVICE.md` step). -/
theorem stuttering_refinement {maxCycles zeroizeSteps : Nat} {s s' : AsyncDevice}
    (hinv : AsyncInv s) (hstep : AsyncStep maxCycles zeroizeSteps s s') :
    abs s' = abs s ∨ SyncStep (abs s) (abs s') := by
  rcases hinv with ⟨hbusy, hzv, hrat, hrr, hidle, hload, hready, hrun, hdone, hzero⟩
  cases hstep with
  | beginLoad h =>
    right
    have hi := hidle h.1
    simpa [abs, h.1, hi] using SyncStep.beginLoad (abs s) (by simp [abs, h.1, h.2.2.1, h.2.2.2.1])
  | commitLoad h =>
    right
    simpa [abs, h] using SyncStep.commitLoad (abs s) (by simp [abs, h])
  | startRun h =>
    left; simp [abs, h.1]
  | runTick k h =>
    left; simp [abs, h]
  | runFinish k ek h =>
    right
    simpa [abs, h.1] using SyncStep.runAtomic (abs s) ek (by simp [abs, h.1, h.2])
  | readResult h =>
    right
    simpa [abs, h.1] using SyncStep.readResult (abs s) (by simp [abs, h.1, h.2.2])
  | startZeroize h =>
    left
    rcases h.1 with hd | hr
    · have hdi := hdone hd
      have hne : (s.exitKind == .none) = false := by
        cases h0 : (s.exitKind == .none)
        · rfl
        · simp at h0; exact absurd h0 hdi.2.2.1
      simp [abs, hd, hdi.1, hdi.2.1, hne]
    · have hri := hready hr
      simp [abs, hr, hri.1, hri.2.1, hri.2.2.2.2]
  | zeroizeTick k h =>
    left; simp [abs, h]
  | zeroizeFinish h =>
    right
    have hph : (abs s).phase = .done ∨ (abs s).phase = .ready := by
      simp only [abs, h]
      cases (s.exitKind == .none) <;> simp
    simpa [abs, h] using SyncStep.zeroizeAtomic (abs s) hph
  | ackIrq h =>
    left; cases hph : s.phase <;> simp [abs, hph]
  | pollBusy h =>
    left; rfl
  | ratify h =>
    right
    simpa [abs, h.1] using SyncStep.ratify (abs s) (by simp [abs, h.1, h.2.2.1, h.2.2.2.1, h.2.2.2.2])
  | resetIdle h =>
    right
    rw [init_refines]
    exact SyncStep.resetIdle (abs s) (by simp [abs, h.1])

/-! ### 4. Unbounded `RESET_ZEROIZE` Termination (Exact Step Bound `k + 1`) -/

/-- Multi-step transition relation indexed by exact step count `n`. -/
inductive AsyncSteps (maxCycles zeroizeSteps : Nat) : Nat → AsyncDevice → AsyncDevice → Prop where
  | zero (s : AsyncDevice) : AsyncSteps maxCycles zeroizeSteps 0 s s
  | succ {n : Nat} {s s1 s2 : AsyncDevice} :
      AsyncStep maxCycles zeroizeSteps s s1 →
      AsyncSteps maxCycles zeroizeSteps n s1 s2 →
      AsyncSteps maxCycles zeroizeSteps (n + 1) s s2

/-- **Unbounded Zeroize Termination Theorem**:
    From ANY `Zeroizing k` state (for arbitrary `k : Nat`), there is a deterministic `k + 1`-step
    execution (`k` zeroize ticks + `zeroizeFinish`) landing in `ZeroVerified` with
    `zeroVerified = true ∧ memZero = true ∧ busy = false`. -/
theorem zeroize_terminates (maxCycles zeroizeSteps : Nat) :
    ∀ (k : Nat) (s : AsyncDevice),
      s.phase = .zeroizing k →
      ∃ s', AsyncSteps maxCycles zeroizeSteps (k + 1) s s' ∧
            s'.phase = .zeroVerified ∧ s'.zeroVerified = true ∧
            s'.memZero = true ∧ s'.busy = false
  | 0, s, h =>
    ⟨{ s with phase := .zeroVerified, busy := false, memZero := true,
              zeroVerified := true, irqPending := true },
     AsyncSteps.succ (AsyncStep.zeroizeFinish s h) (AsyncSteps.zero _),
     rfl, rfl, rfl, rfl⟩
  | k + 1, s, h => by
    let s1 : AsyncDevice := { s with phase := .zeroizing k }
    have hstep : AsyncStep maxCycles zeroizeSteps s s1 := AsyncStep.zeroizeTick s k h
    obtain ⟨s', hsteps, hph, hzv, hmz, hb⟩ := zeroize_terminates maxCycles zeroizeSteps k s1 rfl
    exact ⟨s', AsyncSteps.succ hstep hsteps, hph, hzv, hmz, hb⟩

end BusIrqRefinement
