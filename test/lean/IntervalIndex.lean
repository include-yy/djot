-- SPDX-License-Identifier: MIT
import Std

/-!
FV4. Deferred-offset interval index algebra in djot-incremental.el.
Models djot--edit-locate, djot--edit-shift, djot--edit-containing,
djot--edit-expand-offsets, djot--edit-localize, djot--edit-overwrite,
and djot--edit-resize over the shared implicit binary partition tree
mid = (lo + hi) / 2. Also covers end-only adjustments made by
djot--edit-trim-tail and djot--edit-after-local for borrowed line feeds.
-/

namespace Djot.IntervalIndex

structure Node where
  beg : Int
  stop : Int
  shift : Int
  deriving Repr, DecidableEq

structure Interval where
  beg : Int
  stop : Int
  deriving Repr, DecidableEq

/-! ### Offset expansion over the implicit binary partition tree -/

-- Exact per-slot cumulative shift along the root-to-i path in [lo, hi).
def expandOff (nodes : Nat → Node) (lo hi : Nat) (acc : Int) (i : Nat) : Int :=
  if _ : lo < hi then
    let mid := (lo + hi) / 2
    if i = mid then acc
    else if i < mid then expandOff nodes lo mid acc i
    else expandOff nodes (mid + 1) hi (acc + (nodes mid).shift) i
  else acc
termination_by hi - lo

-- Literal recursive fill matching djot--edit-expand-offsets.
def expandOffsets (nodes : Nat → Node) (lo hi : Nat) (acc : Int)
    (out : Nat → Int) : Nat → Int :=
  if _ : lo < hi then
    let mid := (lo + hi) / 2
    let shift := (nodes mid).shift
    let out1 := fun k => if k = mid then acc else out k
    let out2 := expandOffsets nodes lo mid acc out1
    expandOffsets nodes (mid + 1) hi (acc + shift) out2
  else out
termination_by hi - lo

def realAt (nodes : Nat → Node) (n i : Nat) : Interval :=
  let off := expandOff nodes 0 n 0 i
  { beg := off + (nodes i).beg, stop := off + (nodes i).stop }

def realAtIn (nodes : Nat → Node) (lo hi : Nat) (acc : Int) (i : Nat) : Interval :=
  let off := expandOff nodes lo hi acc i
  { beg := off + (nodes i).beg, stop := off + (nodes i).stop }

-- Recurse on either half of a partition, keeping the original bounds in
-- the goal. Callers generalize only the data that changes on descent.
private theorem intervalInduction {motive : Nat → Nat → Prop} (lo hi : Nat)
    (step : ∀ lo hi, (∀ l h, h - l < hi - lo → motive l h) → motive lo hi) :
    motive lo hi := by
  apply step
  intro l h smaller
  exact intervalInduction l h step
termination_by hi - lo

theorem expandOff_add_acc (nodes : Nat → Node) (lo hi : Nat) (acc d : Int) (i : Nat) :
    expandOff nodes lo hi (acc + d) i = expandOff nodes lo hi acc i + d := by
  induction lo, hi using intervalInduction generalizing acc with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [expandOff, expandOff, dif_pos hlt, dif_pos hlt]
      by_cases hmid : i = (lo + hi) / 2
      · rw [if_pos hmid, if_pos hmid]
      · rw [if_neg hmid, if_neg hmid]
        by_cases hilt : i < (lo + hi) / 2
        · rw [if_pos hilt, if_pos hilt]
          exact ih lo ((lo + hi) / 2) (by omega) acc
        · rw [if_neg hilt, if_neg hilt]
          have hacc : acc + d + (nodes ((lo + hi) / 2)).shift =
              acc + (nodes ((lo + hi) / 2)).shift + d := by omega
          rw [hacc]
          exact ih ((lo + hi) / 2 + 1) hi (by omega)
            (acc + (nodes ((lo + hi) / 2)).shift)
    · rw [expandOff, expandOff, dif_neg hlt, dif_neg hlt]

theorem expandOff_shift_only (n1 n2 : Nat → Node) (lo hi : Nat) (acc : Int) (i : Nat)
    (hs : ∀ k, lo ≤ k → k < hi → (n1 k).shift = (n2 k).shift) :
    expandOff n1 lo hi acc i = expandOff n2 lo hi acc i := by
  induction lo, hi using intervalInduction generalizing acc with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [expandOff, expandOff, dif_pos hlt, dif_pos hlt]
      by_cases hmid : i = (lo + hi) / 2
      · rw [if_pos hmid, if_pos hmid]
      · rw [if_neg hmid, if_neg hmid]
        by_cases hilt : i < (lo + hi) / 2
        · rw [if_pos hilt, if_pos hilt]
          exact ih lo ((lo + hi) / 2) (by omega) acc
            fun k h1 h2 => hs k h1 (by omega)
        · rw [if_neg hilt, if_neg hilt]
          rw [hs ((lo + hi) / 2) (by omega) (by omega)]
          exact ih ((lo + hi) / 2 + 1) hi (by omega)
            (acc + (n2 ((lo + hi) / 2)).shift)
            fun k h1 h2 => hs k (by omega) h2
    · rw [expandOff, expandOff, dif_neg hlt, dif_neg hlt]

theorem expandOff_congr (n1 n2 : Nat → Node) (lo hi : Nat) (acc : Int) (i : Nat)
    (heq : ∀ k, lo ≤ k → k < hi → n1 k = n2 k) :
    expandOff n1 lo hi acc i = expandOff n2 lo hi acc i :=
  expandOff_shift_only n1 n2 lo hi acc i fun k h1 h2 => by rw [heq k h1 h2]

theorem expandOff_zero_shifts (nodes : Nat → Node) (lo hi : Nat) (acc : Int) (i : Nat)
    (hz : ∀ k, lo ≤ k → k < hi → (nodes k).shift = 0) :
    expandOff nodes lo hi acc i = acc := by
  induction lo, hi using intervalInduction generalizing acc with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [expandOff, dif_pos hlt]
      by_cases hmid : i = (lo + hi) / 2
      · rw [if_pos hmid]
      · rw [if_neg hmid]
        by_cases hilt : i < (lo + hi) / 2
        · rw [if_pos hilt]
          exact ih lo ((lo + hi) / 2) (by omega) acc
            fun k h1 h2 => hz k h1 (by omega)
        · rw [if_neg hilt]
          rw [hz ((lo + hi) / 2) (by omega) (by omega), Int.add_zero]
          exact ih ((lo + hi) / 2 + 1) hi (by omega) acc
            fun k h1 h2 => hz k (by omega) h2
    · rw [expandOff, dif_neg hlt]

theorem expandOffsets_outside (nodes : Nat → Node) (lo hi : Nat) (acc : Int)
    (out : Nat → Int) (i : Nat) (hout : i < lo ∨ hi ≤ i) :
    expandOffsets nodes lo hi acc out i = out i := by
  induction lo, hi using intervalInduction generalizing acc out with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [expandOffsets, dif_pos hlt]
      have h2 := ih ((lo + hi) / 2 + 1) hi (by omega)
        (acc + (nodes ((lo + hi) / 2)).shift)
        (expandOffsets nodes lo ((lo + hi) / 2) acc
          (fun k => if k = (lo + hi) / 2 then acc else out k))
        (by omega)
      have h1 := ih lo ((lo + hi) / 2) (by omega) acc
        (fun k => if k = (lo + hi) / 2 then acc else out k)
        (by omega)
      rw [h2, h1]
      have hne : i ≠ (lo + hi) / 2 := by omega
      dsimp only
      rw [if_neg hne]
    · rw [expandOffsets, dif_neg hlt]

theorem expandOffsets_eq_expandOff (nodes : Nat → Node) (lo hi : Nat) (acc : Int)
    (out : Nat → Int) (i : Nat) (h1 : lo ≤ i) (h2 : i < hi) :
    expandOffsets nodes lo hi acc out i = expandOff nodes lo hi acc i := by
  induction lo, hi using intervalInduction generalizing acc out with
  | step lo hi ih =>
    have hlt : lo < hi := by omega
    rw [expandOffsets, dif_pos hlt, expandOff, dif_pos hlt]
    by_cases hmid : i = (lo + hi) / 2
    · rw [if_pos hmid]
      rw [expandOffsets_outside _ _ _ _ _ _ (by omega)]
      rw [expandOffsets_outside _ _ _ _ _ _ (by omega)]
      rw [if_pos hmid]
    · rw [if_neg hmid]
      by_cases hilt : i < (lo + hi) / 2
      · rw [if_pos hilt]
        rw [expandOffsets_outside _ _ _ _ _ _ (by omega)]
        exact ih lo ((lo + hi) / 2) (by omega) acc _ h1 hilt
      · rw [if_neg hilt]
        exact ih ((lo + hi) / 2 + 1) hi (by omega)
          (acc + (nodes ((lo + hi) / 2)).shift) _
          (by omega) h2

/-! ### Deferred shift vs eager per-entry shift -/

def eagerShiftAt (iv : Interval) (slot : Nat) (delta : Int) (i : Nat) : Interval :=
  if i < slot then iv
  else if i = slot then { iv with stop := iv.stop + delta }
  else { beg := iv.beg + delta, stop := iv.stop + delta }

def eagerShift (ivs : Nat → Interval) (slot : Nat) (delta : Int) : Nat → Interval :=
  fun i => eagerShiftAt (ivs i) slot delta i

-- Literal model of djot--edit-shift with visited-node count.
def shiftLoop (nodes : Nat → Node) (slot : Nat) (delta : Int)
    (lo hi : Nat) : (Nat → Node) × Nat :=
  if _ : lo < hi then
    let mid := (lo + hi) / 2
    if mid < slot then
      let r := shiftLoop nodes slot delta (mid + 1) hi
      (r.1, r.2 + 1)
    else
      let old := nodes mid
      let updated :=
        if mid = slot then
          { old with stop := old.stop + delta, shift := old.shift + delta }
        else
          { old with beg := old.beg + delta, stop := old.stop + delta,
                     shift := old.shift + delta }
      let nodes' := fun k => if k = mid then updated else nodes k
      if mid = slot then
        (nodes', 1)
      else
        let r := shiftLoop nodes' slot delta lo mid
        (r.1, r.2 + 1)
  else (nodes, 0)
termination_by hi - lo

def editShift (nodes : Nat → Node) (n slot : Nat) (delta : Int) : Nat → Node :=
  (shiftLoop nodes slot delta 0 n).1

def editShiftSteps (nodes : Nat → Node) (n slot : Nat) (delta : Int) : Nat :=
  (shiftLoop nodes slot delta 0 n).2

theorem shiftLoop_outside (nodes : Nat → Node) (slot : Nat) (delta : Int)
    (lo hi k : Nat) (hout : k < lo ∨ hi ≤ k) :
    (shiftLoop nodes slot delta lo hi).1 k = nodes k := by
  induction lo, hi using intervalInduction generalizing nodes with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [shiftLoop, dif_pos hlt]
      by_cases hmlt : (lo + hi) / 2 < slot
      · rw [if_pos hmlt]
        exact ih ((lo + hi) / 2 + 1) hi (by omega) nodes (by omega)
      · rw [if_neg hmlt]
        by_cases hmeq : (lo + hi) / 2 = slot
        · rw [if_pos hmeq, if_pos hmeq]
          have hne : k ≠ (lo + hi) / 2 := by omega
          simp [hne]
        · rw [if_neg hmeq, if_neg hmeq]
          have hrec := ih lo ((lo + hi) / 2) (by omega)
            (fun j => if j = (lo + hi) / 2 then
              { beg := (nodes ((lo + hi) / 2)).beg + delta,
                stop := (nodes ((lo + hi) / 2)).stop + delta,
                shift := (nodes ((lo + hi) / 2)).shift + delta }
              else nodes j)
            (by omega)
          rw [hrec]
          have hne : k ≠ (lo + hi) / 2 := by omega
          simp [hne]
    · rw [shiftLoop, dif_neg hlt]

theorem shiftLoop_expand_commute (nodes : Nat → Node) (slot : Nat) (delta : Int)
    (lo hi : Nat) (hs1 : lo ≤ slot) (hs2 : slot < hi) :
    ∀ (acc : Int) (i : Nat), lo ≤ i → i < hi →
      realAtIn (shiftLoop nodes slot delta lo hi).1 lo hi acc i =
        eagerShiftAt (realAtIn nodes lo hi acc i) slot delta i := by
  induction lo, hi using intervalInduction generalizing nodes with
  | step lo hi ih =>
    intro acc i hi1 hi2
    have hlt : lo < hi := by omega
    by_cases hmlt : (lo + hi) / 2 < slot
    · rw [shiftLoop, dif_pos hlt, if_pos hmlt]
      dsimp only [realAtIn]
      rw [expandOff, expandOff, dif_pos hlt, dif_pos hlt]
      by_cases him : i = (lo + hi) / 2
      · rw [if_pos him, if_pos him]
        have hout := shiftLoop_outside nodes slot delta ((lo + hi) / 2 + 1) hi i (by omega)
        rw [hout]
        simp [eagerShiftAt, show i < slot by omega]
      · rw [if_neg him, if_neg him]
        by_cases hilt : i < (lo + hi) / 2
        · rw [if_pos hilt, if_pos hilt]
          have hout := shiftLoop_outside nodes slot delta ((lo + hi) / 2 + 1) hi i (by omega)
          have hcongr := expandOff_congr _ nodes lo ((lo + hi) / 2) acc i fun k _ hk2 =>
            shiftLoop_outside nodes slot delta ((lo + hi) / 2 + 1) hi k (by omega)
          rw [hout, hcongr]
          simp [eagerShiftAt, show i < slot by omega]
        · rw [if_neg hilt, if_neg hilt]
          have hmo := shiftLoop_outside nodes slot delta ((lo + hi) / 2 + 1) hi
            ((lo + hi) / 2) (by omega)
          rw [hmo]
          exact ih ((lo + hi) / 2 + 1) hi (by omega) nodes (by omega) hs2
            (acc + (nodes ((lo + hi) / 2)).shift) i (by omega) hi2
    · by_cases hmeq : (lo + hi) / 2 = slot
      · rw [shiftLoop, dif_pos hlt, if_neg hmlt]
        dsimp only [realAtIn]
        rw [if_pos hmeq, if_pos hmeq]
        rw [expandOff, expandOff, dif_pos hlt, dif_pos hlt]
        by_cases him : i = (lo + hi) / 2
        · rw [if_pos him, if_pos him]
          simp only [him, if_true, eagerShiftAt, hmeq]
          have hnotlt : ¬ (slot < slot) := Nat.lt_irrefl _
          rw [if_neg hnotlt]
          congr 1 <;> omega
        · rw [if_neg him, if_neg him]
          by_cases hilt : i < (lo + hi) / 2
          · rw [if_pos hilt, if_pos hilt]
            have hcongr :
                expandOff (fun k => if k = (lo + hi) / 2 then
                  { beg := (nodes ((lo + hi) / 2)).beg,
                    stop := (nodes ((lo + hi) / 2)).stop + delta,
                    shift := (nodes ((lo + hi) / 2)).shift + delta }
                  else nodes k) lo ((lo + hi) / 2) acc i =
                expandOff nodes lo ((lo + hi) / 2) acc i :=
              expandOff_congr _ _ lo ((lo + hi) / 2) acc i fun k _ hk2 => by
                simp [show k ≠ (lo + hi) / 2 by omega]
            rw [hcongr]
            simp [him, eagerShiftAt, show i < slot by omega]
          · rw [if_neg hilt, if_neg hilt]
            simp only [if_true, him, if_false]
            have hcongr :
                expandOff (fun k => if k = (lo + hi) / 2 then
                  { beg := (nodes ((lo + hi) / 2)).beg,
                    stop := (nodes ((lo + hi) / 2)).stop + delta,
                    shift := (nodes ((lo + hi) / 2)).shift + delta }
                  else nodes k) ((lo + hi) / 2 + 1) hi
                  (acc + ((nodes ((lo + hi) / 2)).shift + delta)) i =
                expandOff nodes ((lo + hi) / 2 + 1) hi
                  (acc + (nodes ((lo + hi) / 2)).shift + delta) i := by
              have ha : acc + ((nodes ((lo + hi) / 2)).shift + delta) =
                  acc + (nodes ((lo + hi) / 2)).shift + delta := by omega
              rw [ha]
              exact expandOff_congr _ _ _ _ _ i fun k hk1 _ => by
                simp [show k ≠ (lo + hi) / 2 by omega]
            rw [hcongr, expandOff_add_acc]
            have hgt : ¬ (i < slot) ∧ ¬ (i = slot) := by omega
            simp only [eagerShiftAt, if_neg hgt.1, if_neg hgt.2]
            congr 1 <;> omega
      · rw [shiftLoop, dif_pos hlt, if_neg hmlt]
        dsimp only [realAtIn]
        rw [if_neg hmeq, if_neg hmeq]
        rw [expandOff, expandOff, dif_pos hlt, dif_pos hlt]
        let updated : Node :=
          { beg := (nodes ((lo + hi) / 2)).beg + delta,
            stop := (nodes ((lo + hi) / 2)).stop + delta,
            shift := (nodes ((lo + hi) / 2)).shift + delta }
        let nodes' : Nat → Node := fun k => if k = (lo + hi) / 2 then updated else nodes k
        by_cases him : i = (lo + hi) / 2
        · rw [if_pos him, if_pos him]
          have hout := shiftLoop_outside nodes' slot delta lo ((lo + hi) / 2) i (by omega)
          rw [hout]
          simp only [nodes', updated, him, if_true, eagerShiftAt]
          rw [if_neg hmlt, if_neg hmeq]
          congr 1 <;> omega
        · rw [if_neg him, if_neg him]
          by_cases hilt : i < (lo + hi) / 2
          · rw [if_pos hilt, if_pos hilt]
            have hstep := ih lo ((lo + hi) / 2) (by omega) nodes' hs1 (by omega)
              acc i hi1 hilt
            have hcongr_orig :
                realAtIn nodes' lo ((lo + hi) / 2) acc i =
                realAtIn nodes lo ((lo + hi) / 2) acc i := by
              dsimp only [realAtIn]
              have h1 := expandOff_congr nodes' nodes lo ((lo + hi) / 2) acc i
                fun k _ hk2 => by simp [nodes', show k ≠ (lo + hi) / 2 by omega]
              have h2 : nodes' i = nodes i := by simp [nodes', him]
              rw [h1, h2]
            rw [hcongr_orig] at hstep
            exact hstep
          · rw [if_neg hilt, if_neg hilt]
            have hmid_out :
                (shiftLoop nodes' slot delta lo ((lo + hi) / 2)).1 ((lo + hi) / 2) = updated := by
              rw [shiftLoop_outside nodes' slot delta _ _ _ (by omega)]
              simp [nodes']
            have hi_out :
                (shiftLoop nodes' slot delta lo ((lo + hi) / 2)).1 i = nodes i := by
              rw [shiftLoop_outside nodes' slot delta _ _ _ (by omega)]
              simp [nodes', him]
            have hcongr :
                expandOff (shiftLoop nodes' slot delta lo ((lo + hi) / 2)).1
                  ((lo + hi) / 2 + 1) hi (acc + updated.shift) i =
                expandOff nodes ((lo + hi) / 2 + 1) hi
                  (acc + (nodes ((lo + hi) / 2)).shift + delta) i := by
              have ha : acc + updated.shift =
                  acc + (nodes ((lo + hi) / 2)).shift + delta := by
                dsimp [updated]; omega
              rw [ha]
              exact expandOff_congr _ _ _ _ _ i fun k hk1 _ => by
                rw [shiftLoop_outside nodes' slot delta _ _ k (by omega)]
                simp [nodes', show k ≠ (lo + hi) / 2 by omega]
            rw [hmid_out, hi_out, hcongr, expandOff_add_acc]
            have hgt : ¬ (i < slot) ∧ ¬ (i = slot) := by omega
            simp only [eagerShiftAt, if_neg hgt.1, if_neg hgt.2]
            congr 1 <;> omega

-- Core theorem: deferred shift followed by expansion equals eager shift.
theorem shift_expand_commute (nodes : Nat → Node) (n slot : Nat) (delta : Int)
    (hslot : slot < n) :
    ∀ i, i < n →
      realAt (editShift nodes n slot delta) n i =
        eagerShift (realAt nodes n) slot delta i := by
  intro i hi
  exact shiftLoop_expand_commute nodes slot delta 0 n (Nat.zero_le _) hslot 0 i
    (Nat.zero_le _) hi

/-! ### Arbitrary finite sequences of deferred shifts -/

def applyShifts (nodes : Nat → Node) (n : Nat) : List (Nat × Int) → Nat → Node
  | [] => nodes
  | (slot, delta) :: ops => applyShifts (editShift nodes n slot delta) n ops

def applyEagerShifts (ivs : Nat → Interval) : List (Nat × Int) → Nat → Interval
  | [] => ivs
  | (slot, delta) :: ops => applyEagerShifts (eagerShift ivs slot delta) ops

theorem shifts_expand_commute (nodes : Nat → Node) (n : Nat)
    (ops : List (Nat × Int)) (hvalid : ∀ op ∈ ops, op.1 < n) :
    ∀ i, i < n →
      realAt (applyShifts nodes n ops) n i =
        applyEagerShifts (realAt nodes n) ops i := by
  induction ops generalizing nodes with
  | nil =>
    intro i _
    rfl
  | cons op ops ih =>
    obtain ⟨slot, delta⟩ := op
    have hslot : slot < n := hvalid (slot, delta) (List.mem_cons_self ..)
    have htail : ∀ p ∈ ops, p.1 < n := fun p hp =>
      hvalid p (List.mem_cons_of_mem _ hp)
    intro i hi
    simp only [applyShifts, applyEagerShifts]
    rw [ih (editShift nodes n slot delta) htail i hi]
    have heq : ∀ (f g : Nat → Interval), f i = g i →
        applyEagerShifts f ops i = applyEagerShifts g ops i := by
      clear ih htail hvalid hslot
      induction ops with
      | nil => intro f g hfg; exact hfg
      | cons q qs ihq =>
        intro f g hfg
        simp only [applyEagerShifts]
        exact ihq (eagerShift f q.1 q.2) (eagerShift g q.1 q.2)
          (by simp [eagerShift, hfg])
    exact heq _ _ (shift_expand_commute nodes n slot delta hslot i hi)

theorem shift_cancel (nodes : Nat → Node) (n slot : Nat) (delta : Int)
    (hslot : slot < n) :
    ∀ i, i < n →
      realAt (editShift (editShift nodes n slot delta) n slot (-delta)) n i =
        realAt nodes n i := by
  intro i hi
  rw [shift_expand_commute _ n slot (-delta) hslot i hi]
  rw [eagerShift, shift_expand_commute nodes n slot delta hslot i hi]
  dsimp only [eagerShift, eagerShiftAt]
  cases h : realAt nodes n i with
  | mk b e =>
    by_cases h1 : i < slot
    · simp [h1]
    · by_cases h2 : i = slot
      · simp only [if_neg h1, if_pos h2]; congr 1 <;> omega
      · simp only [if_neg h1, if_neg h2]; congr 1 <;> omega

theorem shift_commute (nodes : Nat → Node) (n s1 s2 : Nat) (d1 d2 : Int)
    (h1 : s1 < n) (h2 : s2 < n) :
    ∀ i, i < n →
      realAt (editShift (editShift nodes n s1 d1) n s2 d2) n i =
        realAt (editShift (editShift nodes n s2 d2) n s1 d1) n i := by
  intro i hi
  rw [shift_expand_commute _ n s2 d2 h2 i hi,
      shift_expand_commute _ n s1 d1 h1 i hi]
  dsimp only [eagerShift]
  rw [shift_expand_commute nodes n s1 d1 h1 i hi,
      shift_expand_commute nodes n s2 d2 h2 i hi]
  dsimp only [eagerShift, eagerShiftAt]
  cases realAt nodes n i with
  | mk b e =>
    by_cases a1 : i < s1
    · simp only [if_pos a1]
    · simp only [if_neg a1]
      by_cases a2 : i = s1
      · simp only [if_pos a2]
        by_cases b1 : i < s2
        · simp only [if_pos b1]
        · simp only [if_neg b1]
          by_cases b2 : i = s2
          · simp only [if_pos b2]; congr 1 <;> omega
          · simp only [if_neg b2]; congr 1 <;> omega
      · simp only [if_neg a2]
        by_cases b1 : i < s2
        · simp only [if_pos b1]
        · simp only [if_neg b1]
          by_cases b2 : i = s2
          · simp only [if_pos b2]; congr 1 <;> omega
          · simp only [if_neg b2]; congr 1 <;> omega

/-! ### Logarithmic step bound for deferred shift -/

theorem shiftLoop_steps_le (nodes : Nat → Node) (slot : Nat) (delta : Int)
    (lo hi k : Nat) (hbound : hi - lo < 2 ^ k) :
    (shiftLoop nodes slot delta lo hi).2 ≤ k := by
  induction lo, hi using intervalInduction generalizing nodes k with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [shiftLoop, dif_pos hlt]
      cases k with
      | zero => simp at hbound; omega
      | succ k' =>
        have hpow : 2 ^ (k' + 1) = 2 ^ k' + 2 ^ k' := by
          rw [Nat.pow_succ]; omega
        by_cases hmlt : (lo + hi) / 2 < slot
        · rw [if_pos hmlt]
          have hle := ih ((lo + hi) / 2 + 1) hi (by omega) nodes k' (by omega)
          dsimp only; omega
        · rw [if_neg hmlt]
          by_cases hmeq : (lo + hi) / 2 = slot
          · rw [if_pos hmeq, if_pos hmeq]; dsimp only; omega
          · rw [if_neg hmeq, if_neg hmeq]
            have hle := ih lo ((lo + hi) / 2) (by omega)
              (fun j => if j = (lo + hi) / 2 then
                { beg := (nodes ((lo + hi) / 2)).beg + delta,
                  stop := (nodes ((lo + hi) / 2)).stop + delta,
                  shift := (nodes ((lo + hi) / 2)).shift + delta }
                else nodes j)
              k' (by omega)
            dsimp only; omega
    · rw [shiftLoop, dif_neg hlt]; exact Nat.zero_le _

private theorem lt_two_pow_log2_succ (n : Nat) : n < 2 ^ (Nat.log2 n + 1) := by
  induction n using Nat.strongRecOn with
  | ind n ih =>
    by_cases h2 : n < 2
    · have : 1 ≤ 2 ^ Nat.log2 n := Nat.one_le_pow _ _ (by omega)
      have hge : 2 ≤ 2 ^ (Nat.log2 n + 1) := by
        rw [Nat.pow_succ]
        omega
      omega
    · rw [Nat.log2, if_pos (by omega)]
      have hsub := ih (n / 2) (by omega)
      have hpow : 2 ^ (Nat.log2 (n / 2) + 1 + 1) = 2 ^ (Nat.log2 (n / 2) + 1) * 2 := by
        rw [Nat.pow_succ]
      rw [hpow]
      omega

theorem editShift_steps_log (nodes : Nat → Node) (n slot : Nat) (delta : Int) :
    editShiftSteps nodes n slot delta ≤ Nat.log2 n + 1 :=
  shiftLoop_steps_le nodes slot delta 0 n (Nat.log2 n + 1)
    (by simpa using lt_two_pow_log2_succ n)

/-! ### Validity preservation and binary search equivalence -/

def OrderedEnds (ivs : Nat → Interval) (n : Nat) : Prop :=
  ∀ i j, i ≤ j → j < n → (ivs i).stop ≤ (ivs j).stop

def ValidIntervals (ivs : Nat → Interval) (n : Nat) : Prop :=
  (∀ i, i < n → (ivs i).beg ≤ (ivs i).stop) ∧
  (∀ i, i + 1 < n → (ivs i).stop ≤ (ivs (i + 1)).beg)

theorem valid_ordered_ends {ivs : Nat → Interval} {n : Nat}
    (hv : ValidIntervals ivs n) : OrderedEnds ivs n := by
  intro i j hij hj
  induction j with
  | zero =>
    have : i = 0 := by omega
    subst this
    exact Int.le_refl _
  | succ j' ih =>
    by_cases heq : i = j' + 1
    · subst heq; exact Int.le_refl _
    · have h1 : (ivs i).stop ≤ (ivs j').stop := ih (by omega) (by omega)
      have h2 : (ivs j').stop ≤ (ivs (j' + 1)).beg := hv.2 j' hj
      have h3 : (ivs (j' + 1)).beg ≤ (ivs (j' + 1)).stop := hv.1 (j' + 1) hj
      omega

theorem eagerShift_preserves_valid {ivs : Nat → Interval} {n slot : Nat}
    {delta : Int} (hv : ValidIntervals ivs n)
    (hlegal : (ivs slot).beg ≤ (ivs slot).stop + delta) :
    ValidIntervals (eagerShift ivs slot delta) n := by
  constructor
  · intro i hi
    dsimp only [eagerShift, eagerShiftAt]
    have hwi := hv.1 i hi
    by_cases h1 : i < slot
    · rw [if_pos h1]; exact hwi
    · rw [if_neg h1]
      by_cases h2 : i = slot
      · rw [if_pos h2]; subst h2; exact hlegal
      · rw [if_neg h2]; dsimp only; omega
  · intro i hi
    dsimp only [eagerShift, eagerShiftAt]
    have hsep := hv.2 i hi
    by_cases h1 : i < slot
    · rw [if_pos h1]
      by_cases h2 : i + 1 < slot
      · rw [if_pos h2]; exact hsep
      · rw [if_neg h2]
        have heq : i + 1 = slot := by omega
        rw [if_pos heq]; exact hsep
    · rw [if_neg h1]
      have h2 : ¬ (i + 1 < slot) ∧ ¬ (i + 1 = slot) := by omega
      rw [if_neg h2.1, if_neg h2.2]
      by_cases heq : i = slot
      · rw [if_pos heq]; dsimp only; omega
      · rw [if_neg heq]; dsimp only; omega

-- A local adjustment adds a signed delta to just one stored end.
-- The caller computes separate deltas for the range and the block.
def trimEnd (nodes : Nat → Node) (slot : Nat) (delta : Int) : Nat → Node :=
  fun i => if i = slot then { nodes i with stop := (nodes i).stop + delta } else nodes i

def eagerTrimEnd (ivs : Nat → Interval) (slot : Nat) (delta : Int) : Nat → Interval :=
  fun i => if i = slot then { ivs i with stop := (ivs i).stop + delta } else ivs i

theorem trimEnd_preserves_offsets (nodes : Nat → Node) (n slot : Nat) (delta : Int)
    (i : Nat) :
    expandOff (trimEnd nodes slot delta) 0 n 0 i = expandOff nodes 0 n 0 i := by
  apply expandOff_shift_only
  intro k _ _
  unfold trimEnd
  split <;> rfl

theorem trimEnd_spec (nodes : Nat → Node) (n slot : Nat) (delta : Int) (i : Nat) :
    realAt (trimEnd nodes slot delta) n i = eagerTrimEnd (realAt nodes n) slot delta i := by
  by_cases h : i = slot <;>
    simp [realAt, eagerTrimEnd, trimEnd_preserves_offsets, trimEnd, h, Int.add_assoc]

-- Unlike editShift, this operation leaves the next interval in place.
theorem trimEnd_preserves_valid {ivs : Nat → Interval} {n slot : Nat} {delta : Int}
    (hv : ValidIntervals ivs n) (hbeg : (ivs slot).beg ≤ (ivs slot).stop + delta)
    (hnext : slot + 1 < n → (ivs slot).stop + delta ≤ (ivs (slot + 1)).beg) :
    ValidIntervals (eagerTrimEnd ivs slot delta) n := by
  constructor
  · intro i hi
    by_cases h : i = slot
    · simpa [eagerTrimEnd, h] using hbeg
    · simpa [eagerTrimEnd, h] using hv.1 i hi
  · intro i hi
    have beg : (eagerTrimEnd ivs slot delta (i + 1)).beg = (ivs (i + 1)).beg := by
      unfold eagerTrimEnd
      split <;> rfl
    rw [beg]
    by_cases h : i = slot
    · subst i
      simpa [eagerTrimEnd] using hnext hi
    · simpa [eagerTrimEnd, h] using hv.2 i hi

-- Independent linear specification for by-position lookup.
def linearLocateAux (ivs : Nat → Interval) (key : Int) (i n : Nat) : Option Nat :=
  if _ : i < n then
    if key ≤ (ivs i).stop then some i
    else linearLocateAux ivs key (i + 1) n
  else none
termination_by n - i

def linearLocate (ivs : Nat → Interval) (n : Nat) (key : Int) : Option Nat :=
  linearLocateAux ivs key 0 n

theorem linearLocateAux_spec (ivs : Nat → Interval) (key : Int) (i n : Nat) :
    (∀ r, linearLocateAux ivs key i n = some r →
      i ≤ r ∧ r < n ∧ key ≤ (ivs r).stop ∧
      ∀ k, i ≤ k → k < r → (ivs k).stop < key) ∧
    (linearLocateAux ivs key i n = none →
      ∀ k, i ≤ k → k < n → (ivs k).stop < key) := by
  suffices ∀ rem i, n - i = rem →
      (∀ r, linearLocateAux ivs key i n = some r →
        i ≤ r ∧ r < n ∧ key ≤ (ivs r).stop ∧
        ∀ k, i ≤ k → k < r → (ivs k).stop < key) ∧
      (linearLocateAux ivs key i n = none →
        ∀ k, i ≤ k → k < n → (ivs k).stop < key) from
    this (n - i) i rfl
  intro rem
  induction rem with
  | zero =>
    intro i hrem
    have hge : ¬ (i < n) := by omega
    rw [linearLocateAux, dif_neg hge]
    exact ⟨fun _ h => Option.noConfusion h, fun _ k _ hk2 => by omega⟩
  | succ rem' ih =>
    intro i hrem
    have hlt : i < n := by omega
    rw [linearLocateAux, dif_pos hlt]
    by_cases hle : key ≤ (ivs i).stop
    · rw [if_pos hle]
      refine ⟨fun r hr => ?_, fun h => Option.noConfusion h⟩
      injection hr with hr
      subst hr
      exact ⟨Nat.le_refl _, hlt, hle, fun k hk1 hk2 => by omega⟩
    · rw [if_neg hle]
      have hnext := ih (i + 1) (by omega)
      constructor
      · intro r hr
        obtain ⟨h1, h2, h3, h4⟩ := hnext.1 r hr
        refine ⟨by omega, h2, h3, fun k hk1 hk2 => ?_⟩
        by_cases heq : k = i
        · subst heq; omega
        · exact h4 k (by omega) hk2
      · intro hnone k hk1 hk2
        by_cases heq : k = i
        · subst heq; omega
        · exact hnext.2 hnone k (by omega) hk2

-- Literal model of djot--edit-locate.
def locateLoop (nodes : Nat → Node) (key : Int) (bySlot : Bool)
    (lo hi : Nat) (shift : Int) (selected : Option Int) : Option (Nat × Int) :=
  if _ : lo < hi then
    let mid := (lo + hi) / 2
    let entry := nodes mid
    let pivot : Int := if bySlot then (mid : Int) else shift + entry.stop
    if key ≤ pivot then
      locateLoop nodes key bySlot lo mid shift (some shift)
    else
      locateLoop nodes key bySlot (mid + 1) hi (shift + entry.shift) selected
  else
    selected.map fun s => (lo, s)
termination_by hi - lo

def editLocate (nodes : Nat → Node) (n : Nat) (key : Int)
    (bySlot : Bool := false) : Option (Nat × Int) :=
  locateLoop nodes key bySlot 0 n 0 none

def editContaining (nodes : Nat → Node) (n : Nat) (beg stop : Int) : Option Nat :=
  match editLocate nodes n beg false with
  | none => none
  | some (slot, off) =>
    if off + (nodes slot).beg ≤ beg ∧ stop ≤ off + (nodes slot).stop then
      some slot
    else none

private def pivotOf (nodes : Nat → Node) (n : Nat) (bySlot : Bool) (j : Nat) : Int :=
  if bySlot then (j : Int) else (realAt nodes n j).stop

private theorem expandOff_split (nodes : Nat → Node) (lo hi : Nat) (acc : Int)
    (hlt : lo < hi) :
    let mid := (lo + hi) / 2
    expandOff nodes lo hi acc mid = acc ∧
    (∀ j, lo ≤ j → j < mid →
      expandOff nodes lo hi acc j = expandOff nodes lo mid acc j) ∧
    (∀ j, mid + 1 ≤ j → j < hi →
      expandOff nodes lo hi acc j =
        expandOff nodes (mid + 1) hi (acc + (nodes mid).shift) j) := by
  refine ⟨?_, ?_, ?_⟩
  · rw [expandOff, dif_pos hlt, if_pos rfl]
  · intro j _ hj2
    rw [expandOff, dif_pos hlt, if_neg (by omega), if_pos hj2]
  · intro j hj1 _
    rw [expandOff, dif_pos hlt, if_neg (by omega), if_neg (by omega)]

theorem locateLoop_spec (nodes : Nat → Node) (n : Nat) (key : Int) (bySlot : Bool)
    (hmono : ∀ i j, i ≤ j → j < n → pivotOf nodes n bySlot i ≤ pivotOf nodes n bySlot j)
    (lo hi : Nat) (shift : Int) (selected : Option Int)
    (hhi : hi ≤ n)
    (hshift : ∀ j, lo ≤ j → j < hi →
      expandOff nodes 0 n 0 j = expandOff nodes lo hi shift j)
    (hleft : ∀ j, j < lo → pivotOf nodes n bySlot j < key)
    (hsel : match selected with
      | none => hi = n
      | some s => hi < n ∧ s = expandOff nodes 0 n 0 hi ∧
                  key ≤ pivotOf nodes n bySlot hi) :
    match locateLoop nodes key bySlot lo hi shift selected with
    | none => ∀ j, j < n → pivotOf nodes n bySlot j < key
    | some (slot, off) =>
        slot < n ∧ off = expandOff nodes 0 n 0 slot ∧
        key ≤ pivotOf nodes n bySlot slot ∧
        ∀ j, j < slot → pivotOf nodes n bySlot j < key := by
  induction lo, hi using intervalInduction generalizing shift selected with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [locateLoop, dif_pos hlt]
      let mid := (lo + hi) / 2
      have hsp := expandOff_split nodes lo hi shift hlt
      have hmid_off : expandOff nodes 0 n 0 mid = shift := by
        rw [hshift mid (by omega) (by omega)]
        exact hsp.1
      have hpiv : (if bySlot then (mid : Int) else shift + (nodes mid).stop) =
          pivotOf nodes n bySlot mid := by
        cases bySlot <;> simp [pivotOf, realAt, hmid_off]
      by_cases hle : key ≤ (if bySlot then (mid : Int) else shift + (nodes mid).stop)
      · rw [if_pos hle]
        rw [hpiv] at hle
        exact ih lo mid (by omega) shift (some shift) (by omega)
          (fun j hj1 hj2 => by rw [hshift j hj1 (by omega)]; exact hsp.2.1 j hj1 hj2)
          hleft
          ⟨by omega, hmid_off.symm, hle⟩
      · rw [if_neg hle]
        rw [hpiv] at hle
        have hleft' : ∀ j, j < mid + 1 → pivotOf nodes n bySlot j < key := by
          intro j hj
          have hle_m := hmono j mid (by omega) (by omega)
          omega
        exact ih (mid + 1) hi (by omega) (shift + (nodes mid).shift) selected hhi
          (fun j hj1 hj2 => by rw [hshift j (by omega) hj2]; exact hsp.2.2 j hj1 hj2)
          hleft'
          hsel
    · rw [locateLoop, dif_neg hlt]
      cases selected with
      | none =>
        dsimp only [Option.map]
        intro j hj
        exact hleft j (by omega)
      | some s =>
        dsimp only [Option.map]
        obtain ⟨hhi_lt, hs_eq, hkey⟩ := hsel
        have hlo_eq : lo = hi := by
          by_cases hgt : hi < lo
          · have := hleft hi hgt; omega
          · omega
        subst hlo_eq
        exact ⟨hhi_lt, hs_eq, hkey, hleft⟩

-- By-slot locate recovers the exact slot and expandOff for every 0 ≤ slot < n.
theorem locateBySlot_spec (nodes : Nat → Node) (n slot : Nat) :
    editLocate nodes n (slot : Int) true =
      if slot < n then some (slot, expandOff nodes 0 n 0 slot) else none := by
  have hmono : ∀ i j, i ≤ j → j < n →
      pivotOf nodes n true i ≤ pivotOf nodes n true j := by
    intro i j hij _; simp [pivotOf]; omega
  have h := locateLoop_spec nodes n (slot : Int) true hmono 0 n 0 none
    (Nat.le_refl _) (fun _ _ _ => rfl) (fun _ hj => by omega) rfl
  dsimp only [editLocate]
  cases hres : locateLoop nodes (slot : Int) true 0 n 0 none with
  | none =>
    rw [hres] at h
    by_cases hlt : slot < n
    · have := h slot hlt
      simp [pivotOf] at this
    · rw [if_neg hlt]
  | some p =>
    obtain ⟨r, off⟩ := p
    rw [hres] at h
    obtain ⟨hr, hoff, hle, hlt⟩ := h
    simp only [pivotOf, ite_true] at hle hlt
    have hreq : r = slot := by
      by_cases hgt : slot < r
      · have := hlt slot hgt; omega
      · omega
    subst hreq
    rw [if_pos hr, hoff]

-- A negative key is outside the slot API. It would select the leftmost slot.
theorem locateBySlot_neg_witness (nodes : Nat → Node) :
    editLocate nodes 4 (-1) true = some (0, 0) := by
  simp [editLocate, locateLoop]

-- By-position locate matches the independent linear scan whenever ends are ordered.
theorem locateByPos_spec (nodes : Nat → Node) (n : Nat) (key : Int)
    (hord : OrderedEnds (realAt nodes n) n) :
    editLocate nodes n key false =
      (linearLocate (realAt nodes n) n key).map fun s =>
        (s, expandOff nodes 0 n 0 s) := by
  have hmono : ∀ i j, i ≤ j → j < n →
      pivotOf nodes n false i ≤ pivotOf nodes n false j := by
    intro i j hij hj; simp only [pivotOf, Bool.false_eq_true, ite_false]
    exact hord i j hij hj
  have h := locateLoop_spec nodes n key false hmono 0 n 0 none
    (Nat.le_refl _) (fun _ _ _ => rfl) (fun _ hj => by omega) rfl
  have hlin := linearLocateAux_spec (realAt nodes n) key 0 n
  dsimp only [editLocate, linearLocate]
  cases hres : locateLoop nodes key false 0 n 0 none with
  | none =>
    rw [hres] at h
    cases hl : linearLocateAux (realAt nodes n) key 0 n with
    | none => rfl
    | some r =>
      obtain ⟨_, hrn, hle, _⟩ := hlin.1 r hl
      have := h r hrn
      simp only [pivotOf, Bool.false_eq_true, ite_false] at this
      omega
  | some p =>
    obtain ⟨s, off⟩ := p
    rw [hres] at h
    obtain ⟨hsn, hoff, hle, hlt⟩ := h
    simp only [pivotOf, Bool.false_eq_true, ite_false] at hle hlt
    cases hl : linearLocateAux (realAt nodes n) key 0 n with
    | none =>
      have := hlin.2 hl s (Nat.zero_le _) hsn
      omega
    | some r =>
      obtain ⟨_, hrn, hrle, hrlt⟩ := hlin.1 r hl
      have hseq : s = r := by
        by_cases hsr : s < r
        · have := hrlt s (Nat.zero_le _) hsr; omega
        · by_cases hrs : r < s
          · have := hlt r hrs; omega
          · omega
      subst hseq
      simp [hoff]

-- Exact characterization of djot--edit-containing, including adjacent edges.
theorem containing_spec (nodes : Nat → Node) (n : Nat) (beg stop : Int)
    (hord : OrderedEnds (realAt nodes n) n) :
    editContaining nodes n beg stop =
      match linearLocate (realAt nodes n) n beg with
      | none => none
      | some s =>
        if (realAt nodes n s).beg ≤ beg ∧ stop ≤ (realAt nodes n s).stop then
          some s
        else none := by
  dsimp only [editContaining]
  rw [locateByPos_spec nodes n beg hord]
  cases linearLocate (realAt nodes n) n beg with
  | none => rfl
  | some s => simp [realAt]

-- On strictly separated intervals, editContaining finds the unique enclosing slot.
theorem containing_unique_separated (nodes : Nat → Node) (n : Nat)
    (beg stop : Int) (hle : beg ≤ stop)
    (hsep : ∀ i, i + 1 < n → (realAt nodes n i).stop < (realAt nodes n (i + 1)).beg)
    (hw : ∀ i, i < n → (realAt nodes n i).beg ≤ (realAt nodes n i).stop)
    (s : Nat) (hsn : s < n)
    (hbe : (realAt nodes n s).beg ≤ beg) (hes : stop ≤ (realAt nodes n s).stop) :
    editContaining nodes n beg stop = some s := by
  have hv : ValidIntervals (realAt nodes n) n :=
    ⟨hw, fun i hi => Int.le_of_lt (hsep i hi)⟩
  have hord := valid_ordered_ends hv
  rw [containing_spec nodes n beg stop hord]
  have hlin := linearLocateAux_spec (realAt nodes n) beg 0 n
  cases hl : linearLocate (realAt nodes n) n beg with
  | none =>
    have := hlin.2 hl s (Nat.zero_le _) hsn
    have := hw s hsn
    omega
  | some r =>
    obtain ⟨_, hrn, hrle, hrlt⟩ := hlin.1 r hl
    have hreq : r = s := by
      by_cases hrs : r < s
      · have h1 : (realAt nodes n r).stop ≤ (realAt nodes n (s - 1)).stop :=
          hord r (s - 1) (by omega) (by omega)
        have h2 : (realAt nodes n (s - 1)).stop < (realAt nodes n s).beg := by
          have := hsep (s - 1) (by omega)
          rwa [show s - 1 + 1 = s by omega] at this
        omega
      · by_cases hsr : s < r
        · have := hrlt s (Nat.zero_le _) hsr
          have := hw s hsn
          omega
        · omega
    subst hreq
    simp [hbe, hes]

/-! ### Same-count replacement: djot--edit-localize + djot--edit-overwrite -/

-- Shifting at `last` never changes the cumulative shift of any slot <= last.
theorem shift_preserves_prefix_offsets (nodes : Nat → Node) (n last : Nat)
    (delta : Int) (s : Nat) (hs : s ≤ last) :
    expandOff (editShift nodes n last delta) 0 n 0 s =
      expandOff nodes 0 n 0 s := by
  suffices ∀ nodes lo hi acc,
      expandOff (shiftLoop nodes last delta lo hi).1 lo hi acc s =
        expandOff nodes lo hi acc s from this nodes 0 n 0
  intro nodes lo hi acc
  induction lo, hi using intervalInduction generalizing nodes acc with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [shiftLoop, dif_pos hlt]
      by_cases hmlt : (lo + hi) / 2 < last
      · rw [if_pos hmlt, expandOff, expandOff, dif_pos hlt, dif_pos hlt]
        by_cases hsm : s = (lo + hi) / 2
        · rw [if_pos hsm, if_pos hsm]
        · rw [if_neg hsm, if_neg hsm]
          by_cases hslt : s < (lo + hi) / 2
          · rw [if_pos hslt, if_pos hslt]
            exact expandOff_congr _ _ lo ((lo + hi) / 2) acc s fun k _ hk2 =>
              shiftLoop_outside nodes last delta _ _ k (by omega)
          · rw [if_neg hslt, if_neg hslt]
            have hmo := shiftLoop_outside nodes last delta ((lo + hi) / 2 + 1) hi
              ((lo + hi) / 2) (by omega)
            rw [hmo]
            exact ih ((lo + hi) / 2 + 1) hi (by omega) nodes
              (acc + (nodes ((lo + hi) / 2)).shift)
      · rw [if_neg hmlt]
        by_cases hmeq : (lo + hi) / 2 = last
        · rw [if_pos hmeq, if_pos hmeq, expandOff, expandOff, dif_pos hlt, dif_pos hlt]
          by_cases hsm : s = (lo + hi) / 2
          · rw [if_pos hsm, if_pos hsm]
          · rw [if_neg hsm, if_neg hsm]
            have hslt : s < (lo + hi) / 2 := by omega
            rw [if_pos hslt, if_pos hslt]
            exact expandOff_congr _ _ lo ((lo + hi) / 2) acc s fun k _ hk2 => by
              simp [show k ≠ (lo + hi) / 2 by omega]
        · rw [if_neg hmeq, if_neg hmeq, expandOff, expandOff, dif_pos hlt, dif_pos hlt]
          have hsm : s ≠ (lo + hi) / 2 := by omega
          have hslt : s < (lo + hi) / 2 := by omega
          rw [if_neg hsm, if_neg hsm, if_pos hslt, if_pos hslt]
          rw [ih lo ((lo + hi) / 2) (by omega) _ acc]
          exact expandOff_congr _ _ lo ((lo + hi) / 2) acc s fun k _ hk2 => by
            simp [show k ≠ (lo + hi) / 2 by omega]
    · rw [shiftLoop, dif_neg hlt]

-- Model of the coordinates left by djot--edit-localize followed by
-- djot--edit-overwrite. Paths and sharing are outside the model.
def editLocalizeOverwrite (nodes : Nat → Node) (n slot count : Nat)
    (entries : Nat → Interval) (delta : Int) : Nat → Node :=
  let shifted :=
    if delta = 0 then nodes else editShift nodes n (slot + count - 1) delta
  fun i =>
    if slot ≤ i ∧ i < slot + count then
      -- Localize uses the pre-shift slot offset (as in djot--edit-prepare-prose),
      -- while overwrite keeps the post-shift pivot shift field.
      let preOff := expandOff nodes 0 n 0 i
      let entry := entries (i - slot)
      { beg := entry.beg - preOff,
        stop := entry.stop - preOff,
        shift := (shifted i).shift }
    else
      shifted i

def eagerOverwrite (ivs : Nat → Interval) (slot count : Nat)
    (entries : Nat → Interval) (delta : Int) : Nat → Interval :=
  fun i =>
    if i < slot then ivs i
    else if i < slot + count then entries (i - slot)
    else { beg := (ivs i).beg + delta, stop := (ivs i).stop + delta }

theorem localize_overwrite_spec (nodes : Nat → Node) (n slot count : Nat)
    (entries : Nat → Interval) (delta : Int)
    (hc : 0 < count) (hbound : slot + count ≤ n) :
    ∀ i, i < n →
      realAt (editLocalizeOverwrite nodes n slot count entries delta) n i =
        eagerOverwrite (realAt nodes n) slot count entries delta i := by
  intro i hi
  let shifted :=
    if delta = 0 then nodes else editShift nodes n (slot + count - 1) delta
  have hshift_eq : ∀ k, (editLocalizeOverwrite nodes n slot count entries delta k).shift =
      (shifted k).shift := by
    intro k
    dsimp only [editLocalizeOverwrite, shifted]
    split <;> rfl
  have hoff : expandOff (editLocalizeOverwrite nodes n slot count entries delta) 0 n 0 i =
      expandOff shifted 0 n 0 i :=
    expandOff_shift_only _ _ 0 n 0 i fun k _ _ => hshift_eq k
  dsimp only [realAt, eagerOverwrite]
  rw [hoff]
  by_cases hlt : i < slot
  · rw [if_pos hlt]
    have hnotin : ¬ (slot ≤ i ∧ i < slot + count) := by omega
    dsimp only [editLocalizeOverwrite]
    rw [if_neg hnotin]
    change realAt shifted n i = realAt nodes n i
    dsimp only [shifted]
    split
    · rfl
    · rw [shift_expand_commute nodes n (slot + count - 1) delta (by omega) i hi]
      simp [eagerShift, eagerShiftAt, show i < slot + count - 1 by omega]
  · rw [if_neg hlt]
    by_cases hin : i < slot + count
    · rw [if_pos hin]
      have hcond : slot ≤ i ∧ i < slot + count := ⟨by omega, hin⟩
      dsimp only [editLocalizeOverwrite]
      rw [if_pos hcond]
      have hpre : expandOff shifted 0 n 0 i = expandOff nodes 0 n 0 i := by
        dsimp only [shifted]
        split
        · rfl
        · exact shift_preserves_prefix_offsets nodes n (slot + count - 1) delta i
            (by omega)
      rw [hpre]
      cases entries (i - slot)
      simp only [Interval.mk.injEq]
      omega
    · rw [if_neg hin]
      have hnotin : ¬ (slot ≤ i ∧ i < slot + count) := by omega
      dsimp only [editLocalizeOverwrite]
      rw [if_neg hnotin]
      change realAt shifted n i =
        { beg := (realAt nodes n i).beg + delta,
          stop := (realAt nodes n i).stop + delta }
      dsimp only [shifted]
      split
      · rename_i hz
        subst hz
        cases realAt nodes n i
        simp only [Interval.mk.injEq]; omega
      · rw [shift_expand_commute nodes n (slot + count - 1) delta (by omega) i hi]
        have hgt : ¬ (i < slot + count - 1) ∧ ¬ (i = slot + count - 1) := by omega
        simp [eagerShift, eagerShiftAt, if_neg hgt.1, if_neg hgt.2]

/-! ### Length-changing splice: djot--edit-resize -/

-- Model of the coordinates left by djot--edit-resize. Its loop inserts at
-- i = slot, so slot < n. Expand all pending offsets, splice newCount fresh
-- absolute entries at slot, and shift the suffix by delta. The code stores
-- each new entry unchanged. Setting shift := 0 here therefore assumes that
-- callers pass entries with shift 0, as every constructor call does.
-- Paths, chunk-delta and object sharing are outside the model.
def editResize (nodes : Nat → Node) (n slot count newCount : Nat)
    (entries : Nat → Interval) (delta : Int) : Nat → Node :=
  let offs := expandOffsets nodes 0 n 0 (fun _ => 0)
  fun j =>
    if j < slot then
      let old := nodes j
      let off := offs j
      { beg := off + old.beg, stop := off + old.stop, shift := 0 }
    else if j < slot + newCount then
      let e := entries (j - slot)
      { beg := e.beg, stop := e.stop, shift := 0 }
    else
      let oldIdx := j - newCount + count
      let old := nodes oldIdx
      let off := offs oldIdx + delta
      { beg := off + old.beg, stop := off + old.stop, shift := 0 }

def eagerResize (ivs : Nat → Interval) (slot count newCount : Nat)
    (entries : Nat → Interval) (delta : Int) : Nat → Interval :=
  fun j =>
    if j < slot then ivs j
    else if j < slot + newCount then entries (j - slot)
    else
      let old := ivs (j - newCount + count)
      { beg := old.beg + delta, stop := old.stop + delta }

theorem resize_spec (nodes : Nat → Node) (n slot count newCount : Nat)
    (entries : Nat → Interval) (delta : Int)
    (_hslot : slot < n) (hbound : slot + count ≤ n) :
    let n' := n - count + newCount
    let res := editResize nodes n slot count newCount entries delta
    (∀ j, (res j).shift = 0) ∧
    (∀ j, j < n' →
      realAt res n' j =
        eagerResize (realAt nodes n) slot count newCount entries delta j) := by
  intro n' res
  have hzero : ∀ j, (res j).shift = 0 := by
    intro j
    dsimp only [res, editResize]
    by_cases h1 : j < slot
    · rw [if_pos h1]
    · rw [if_neg h1]
      by_cases h2 : j < slot + newCount
      · rw [if_pos h2]
      · rw [if_neg h2]
  refine ⟨hzero, ?_⟩
  intro j hj
  dsimp only [realAt]
  rw [expandOff_zero_shifts res 0 n' 0 j (fun k _ _ => hzero k)]
  dsimp only [res, editResize, eagerResize]
  by_cases h1 : j < slot
  · rw [if_pos h1, if_pos h1]
    have hoff := expandOffsets_eq_expandOff nodes 0 n 0 (fun _ => 0) j
      (Nat.zero_le _) (by omega)
    rw [hoff]
    simp only [Int.zero_add, realAt]
  · rw [if_neg h1, if_neg h1]
    by_cases h2 : j < slot + newCount
    · rw [if_pos h2, if_pos h2]
      simp only [Int.zero_add]
    · rw [if_neg h2, if_neg h2]
      have hoff := expandOffsets_eq_expandOff nodes 0 n 0 (fun _ => 0)
        (j - newCount + count) (Nat.zero_le _) (by omega)
      rw [hoff]
      simp only [Int.zero_add, realAt, Interval.mk.injEq]
      omega

/-! ### Multi-step histories of shift, trim, overwrite and resize -/

inductive IndexReachable : (n : Nat) → (Nat → Node) → (Nat → Interval) → Prop where
  | init (n : Nat) (ivs : Nat → Interval) (hv : ValidIntervals ivs n) :
      IndexReachable n
        (fun i => { beg := (ivs i).beg, stop := (ivs i).stop, shift := 0 }) ivs
  | shift {n nodes ivs} (r : IndexReachable n nodes ivs)
      (slot : Nat) (delta : Int) (hslot : slot < n)
      (hlegal : (ivs slot).beg ≤ (ivs slot).stop + delta) :
      IndexReachable n (editShift nodes n slot delta) (eagerShift ivs slot delta)
  | trim {n nodes ivs} (r : IndexReachable n nodes ivs)
      (slot : Nat) (delta : Int) (hslot : slot < n)
      (hbeg : (ivs slot).beg ≤ (ivs slot).stop + delta)
      (hnext : slot + 1 < n → (ivs slot).stop + delta ≤ (ivs (slot + 1)).beg) :
      IndexReachable n (trimEnd nodes slot delta) (eagerTrimEnd ivs slot delta)
  | overwrite {n nodes ivs} (r : IndexReachable n nodes ivs)
      (slot count : Nat) (entries : Nat → Interval) (delta : Int)
      (hc : 0 < count) (hbound : slot + count ≤ n)
      (hv' : ValidIntervals (eagerOverwrite ivs slot count entries delta) n) :
      IndexReachable n
        (editLocalizeOverwrite nodes n slot count entries delta)
        (eagerOverwrite ivs slot count entries delta)
  | resize {n nodes ivs} (r : IndexReachable n nodes ivs)
      (slot count newCount : Nat) (entries : Nat → Interval) (delta : Int)
      (hslot : slot < n) (hbound : slot + count ≤ n)
      (hv' : ValidIntervals (eagerResize ivs slot count newCount entries delta)
                            (n - count + newCount)) :
      IndexReachable (n - count + newCount)
        (editResize nodes n slot count newCount entries delta)
        (eagerResize ivs slot count newCount entries delta)

theorem multi_step_index_spec {n nodes ivs} (r : IndexReachable n nodes ivs) :
    ValidIntervals ivs n ∧
    (∀ i, i < n → realAt nodes n i = ivs i) ∧
    (∀ (slot : Nat), editLocate nodes n (slot : Int) true =
      if slot < n then some (slot, expandOff nodes 0 n 0 slot) else none) ∧
    (∀ key, editLocate nodes n key false =
      (linearLocate ivs n key).map fun s => (s, expandOff nodes 0 n 0 s)) := by
  have core : ValidIntervals ivs n ∧ ∀ i, i < n → realAt nodes n i = ivs i := by
    induction r with
    | init n ivs hv =>
      refine ⟨hv, fun i _ => ?_⟩
      dsimp only [realAt]
      rw [expandOff_zero_shifts _ 0 n 0 i (fun _ _ _ => rfl)]
      simp only [Int.zero_add]
    | shift _ slot delta hslot hlegal ih =>
      obtain ⟨hv, hreal⟩ := ih
      refine ⟨eagerShift_preserves_valid hv hlegal, fun i hi => ?_⟩
      rw [shift_expand_commute _ _ slot delta hslot i hi]
      simp only [eagerShift, hreal i hi]
    | trim _ slot delta _ hbeg hnext ih =>
      obtain ⟨hv, hreal⟩ := ih
      refine ⟨trimEnd_preserves_valid hv hbeg hnext, fun i hi => ?_⟩
      rw [trimEnd_spec]
      simp only [eagerTrimEnd, hreal i hi]
    | overwrite _ slot count entries delta hc hbound hv' ih =>
      obtain ⟨_, hreal⟩ := ih
      refine ⟨hv', fun i hi => ?_⟩
      rw [localize_overwrite_spec _ _ slot count entries delta hc hbound i hi]
      dsimp only [eagerOverwrite]
      split
      · exact hreal i hi
      · split
        · rfl
        · rw [hreal i hi]
    | resize _ slot count newCount entries delta hslot hbound hv' ih =>
      obtain ⟨_, hreal⟩ := ih
      refine ⟨hv', fun j hj => ?_⟩
      rw [(resize_spec _ _ slot count newCount entries delta hslot hbound).2 j hj]
      dsimp only [eagerResize]
      split
      · exact hreal j (by omega)
      · split
        · rfl
        · rw [hreal (j - newCount + count) (by omega)]
  obtain ⟨hv, hreal⟩ := core
  refine ⟨hv, hreal, fun slot => locateBySlot_spec nodes n slot, fun key => ?_⟩
  have hord : OrderedEnds (realAt nodes n) n := by
    intro i j hij hj
    rw [hreal i (by omega), hreal j hj]
    exact valid_ordered_ends hv i j hij hj
  rw [locateByPos_spec nodes n key hord]
  have hlin_eq : linearLocate (realAt nodes n) n key = linearLocate ivs n key := by
    suffices ∀ rem k, n - k = rem →
        linearLocateAux (realAt nodes n) key k n = linearLocateAux ivs key k n from
      this n 0 (by omega)
    intro rem
    induction rem with
    | zero =>
      intro k hrem
      have hge : ¬ (k < n) := by omega
      unfold linearLocateAux
      rw [dif_neg hge, dif_neg hge]
    | succ rem' ih =>
      intro k hrem
      have hlt : k < n := by omega
      unfold linearLocateAux
      rw [dif_pos hlt, dif_pos hlt, hreal k hlt]
      by_cases hle : key ≤ (ivs k).stop
      · rw [if_pos hle, if_pos hle]
      · rw [if_neg hle, if_neg hle]
        exact ih (k + 1) (by omega)
  rw [hlin_eq]

/-! ### Unified result-and-step models for locate and expand (FV7.6) -/

-- Single recursion returning both the lookup result and the exact iteration
-- count of djot--edit-locate, mirroring shiftLoop above.
def locateLoopTraced (nodes : Nat → Node) (key : Int) (bySlot : Bool)
    (lo hi : Nat) (shift : Int) (selected : Option Int) :
    Option (Nat × Int) × Nat :=
  if _ : lo < hi then
    let mid := (lo + hi) / 2
    let entry := nodes mid
    let pivot : Int := if bySlot then (mid : Int) else shift + entry.stop
    if key ≤ pivot then
      let r := locateLoopTraced nodes key bySlot lo mid shift (some shift)
      (r.1, r.2 + 1)
    else
      let r := locateLoopTraced nodes key bySlot (mid + 1) hi
        (shift + entry.shift) selected
      (r.1, r.2 + 1)
  else
    match selected with
    | some s => (some (lo, s), 0)
    | none => (none, 0)
termination_by hi - lo

def editLocateTraced (nodes : Nat → Node) (n : Nat) (key : Int)
    (bySlot : Bool := false) : Option (Nat × Int) × Nat :=
  locateLoopTraced nodes key bySlot 0 n 0 none

def editLocateSteps (nodes : Nat → Node) (n : Nat) (key : Int)
    (bySlot : Bool := false) : Nat :=
  (editLocateTraced nodes n key bySlot).2

theorem locateLoopTraced_fst (nodes : Nat → Node) (key : Int) (bySlot : Bool)
    (lo hi : Nat) (shift : Int) (selected : Option Int) :
    (locateLoopTraced nodes key bySlot lo hi shift selected).1 =
      locateLoop nodes key bySlot lo hi shift selected := by
  induction lo, hi using intervalInduction generalizing shift selected with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [locateLoopTraced.eq_def, locateLoop.eq_def, dif_pos hlt, dif_pos hlt]
      dsimp only
      by_cases hle : key ≤ (if bySlot then (((lo + hi) / 2 : Nat) : Int)
          else shift + (nodes ((lo + hi) / 2)).stop)
      · rw [if_pos hle, if_pos hle]
        exact ih lo ((lo + hi) / 2) (by omega) shift (some shift)
      · rw [if_neg hle, if_neg hle]
        exact ih ((lo + hi) / 2 + 1) hi (by omega)
          (shift + (nodes ((lo + hi) / 2)).shift) selected
    · rw [locateLoopTraced.eq_def, locateLoop.eq_def, dif_neg hlt, dif_neg hlt]
      cases selected <;> rfl

theorem editLocateTraced_fst (nodes : Nat → Node) (n : Nat) (key : Int)
    (bySlot : Bool := false) :
    (editLocateTraced nodes n key bySlot).1 = editLocate nodes n key bySlot :=
  locateLoopTraced_fst nodes key bySlot 0 n 0 none

theorem locateLoopTraced_snd_le (nodes : Nat → Node) (key : Int) (bySlot : Bool)
    (lo hi k : Nat) (shift : Int) (selected : Option Int)
    (hbound : hi - lo < 2 ^ k) :
    (locateLoopTraced nodes key bySlot lo hi shift selected).2 ≤ k := by
  induction lo, hi using intervalInduction generalizing shift selected k with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [locateLoopTraced.eq_def, dif_pos hlt]
      dsimp only
      cases k with
      | zero => simp at hbound; omega
      | succ k' =>
        have hpow : 2 ^ (k' + 1) = 2 ^ k' + 2 ^ k' := by
          rw [Nat.pow_succ]; omega
        by_cases hle : key ≤ (if bySlot then (((lo + hi) / 2 : Nat) : Int)
            else shift + (nodes ((lo + hi) / 2)).stop)
        · rw [if_pos hle]
          have hsub := ih lo ((lo + hi) / 2) (by omega) k' shift (some shift) (by omega)
          omega
        · rw [if_neg hle]
          have hsub := ih ((lo + hi) / 2 + 1) hi (by omega) k'
            (shift + (nodes ((lo + hi) / 2)).shift) selected (by omega)
          omega
    · rw [locateLoopTraced.eq_def, dif_neg hlt]
      cases selected <;> exact Nat.zero_le _

theorem editLocateSteps_log (nodes : Nat → Node) (n : Nat) (key : Int)
    (bySlot : Bool := false) :
    editLocateSteps nodes n key bySlot ≤ Nat.log2 n + 1 :=
  locateLoopTraced_snd_le nodes key bySlot 0 n (Nat.log2 n + 1) 0 none
    (by simpa using lt_two_pow_log2_succ n)

theorem editLocateSteps_pos (nodes : Nat → Node) (n : Nat) (key : Int)
    (bySlot : Bool := false) (hn : 0 < n) :
    1 ≤ editLocateSteps nodes n key bySlot := by
  unfold editLocateSteps editLocateTraced
  rw [locateLoopTraced.eq_def, dif_pos hn]
  dsimp only
  by_cases hle : key ≤ (if bySlot then (((0 + n) / 2 : Nat) : Int)
      else 0 + (nodes ((0 + n) / 2)).stop)
  · rw [if_pos hle]; exact Nat.le_add_left 1 _
  · rw [if_neg hle]; exact Nat.le_add_left 1 _

-- Depth of the external leaf for insertion slot s. This recurrence uses
-- only interval geometry, independent of keys, node values or branch costs.
def slotDepth (lo hi s : Nat) : Nat :=
  if _ : lo < hi then
    let m := (lo + hi) / 2
    if s ≤ m then slotDepth lo m s + 1 else slotDepth (m + 1) hi s + 1
  else 0
termination_by hi - lo

-- A missing candidate represents the one-past-end insertion slot n.
private theorem locateLoop_depth (nodes : Nat → Node) (n : Nat) (key : Int)
    (bySlot : Bool) (lo hi : Nat) (shift : Int) (selected : Option Int)
    (hle : lo ≤ hi) (hsel : selected = none → hi = n) :
    let r := locateLoopTraced nodes key bySlot lo hi shift selected
    let s := (r.1.map Prod.fst).getD n
    lo ≤ s ∧ s ≤ hi ∧ r.2 = slotDepth lo hi s := by
  induction lo, hi using intervalInduction generalizing shift selected with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [locateLoopTraced.eq_def, dif_pos hlt]
      let m := (lo + hi) / 2
      by_cases h : key ≤ (if bySlot then (m : Int) else shift + (nodes m).stop)
      · rw [if_pos h]
        dsimp only
        obtain ⟨ha, hb, hc⟩ := ih lo m (by omega) shift (some shift)
          (by omega) (by simp)
        exact ⟨ha, Nat.le_trans hb (by omega), by
          rw [slotDepth, dif_pos hlt, if_pos hb, hc]⟩
      · rw [if_neg h]
        dsimp only
        obtain ⟨ha, hb, hc⟩ := ih (m + 1) hi (by omega)
          (shift + (nodes m).shift) selected (by omega) hsel
        exact ⟨Nat.le_trans (by omega) ha, hb, by
          rw [slotDepth, dif_pos hlt, if_neg (Nat.not_le_of_lt ha), hc]⟩
    · rw [locateLoopTraced.eq_def, dif_neg hlt]
      dsimp only
      rw [slotDepth.eq_def, dif_neg hlt]
      cases selected <;> simp at * <;> omega

-- Any lookup pays exactly the depth of its returned slot (n on a miss).
-- This also covers by-position lookup without assuming sorted ends.
theorem editLocateSteps_eq_depth (nodes : Nat → Node) (n : Nat) (key : Int)
    (bySlot : Bool) :
    editLocateSteps nodes n key bySlot =
      slotDepth 0 n (((editLocate nodes n key bySlot).map Prod.fst).getD n) := by
  rw [← editLocateTraced_fst nodes n key bySlot]
  exact (locateLoop_depth nodes n key bySlot 0 n 0 none (Nat.zero_le _) (by simp)).2.2

-- The path to slot 0 is all left. Slot 15 visits 8, 12, 14, 15 (R,R,R,L).
theorem editLocateSteps_16_0 (nodes : Nat → Node) :
    editLocateSteps nodes 16 0 true = 5 := by
  simp [editLocateSteps, editLocateTraced, locateLoopTraced]

theorem editLocateSteps_16_15 (nodes : Nat → Node) :
    editLocateSteps nodes 16 15 true = 4 := by
  simp [editLocateSteps, editLocateTraced, locateLoopTraced]

-- Increasing endpoints 9, 19, ..., 159. Position 1 takes the leftmost
-- path, and position 160 and slot 16 take the all-right path.
theorem editLocateSteps_16_positions :
    let nodes : Nat → Node := fun i => ⟨10 * (i : Int) + 1, 10 * i + 9, 0⟩
    editLocateSteps nodes 16 1 false = 5 ∧
    editLocateSteps nodes 16 160 false = 4 ∧
    editLocateSteps nodes 16 16 true = 4 := by
  simp [editLocateSteps, editLocateTraced, locateLoopTraced]

-- Single recursion returning both expanded offsets and exact visited-node count
-- matching djot--edit-expand-offsets.
def expandOffsetsTraced (nodes : Nat → Node) (lo hi : Nat) (acc : Int)
    (out : Nat → Int) : (Nat → Int) × Nat :=
  if _ : lo < hi then
    let mid := (lo + hi) / 2
    let shift := (nodes mid).shift
    let out1 := fun k => if k = mid then acc else out k
    let r1 := expandOffsetsTraced nodes lo mid acc out1
    let r2 := expandOffsetsTraced nodes (mid + 1) hi (acc + shift) r1.1
    (r2.1, 1 + r1.2 + r2.2)
  else (out, 0)
termination_by hi - lo

theorem expandOffsetsTraced_fst (nodes : Nat → Node) (lo hi : Nat) (acc : Int)
    (out : Nat → Int) :
    (expandOffsetsTraced nodes lo hi acc out).1 =
      expandOffsets nodes lo hi acc out := by
  induction lo, hi using intervalInduction generalizing acc out with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [expandOffsetsTraced, expandOffsets, dif_pos hlt, dif_pos hlt]
      dsimp only
      have h1 := ih lo ((lo + hi) / 2) (by omega) acc
        (fun k => if k = (lo + hi) / 2 then acc else out k)
      rw [h1]
      exact ih ((lo + hi) / 2 + 1) hi (by omega)
        (acc + (nodes ((lo + hi) / 2)).shift) _
    · rw [expandOffsetsTraced, expandOffsets, dif_neg hlt, dif_neg hlt]

theorem expandOffsetsTraced_snd (nodes : Nat → Node) (lo hi : Nat) (acc : Int)
    (out : Nat → Int) :
    (expandOffsetsTraced nodes lo hi acc out).2 = hi - lo := by
  induction lo, hi using intervalInduction generalizing acc out with
  | step lo hi ih =>
    by_cases hlt : lo < hi
    · rw [expandOffsetsTraced, dif_pos hlt]
      dsimp only
      rw [ih lo ((lo + hi) / 2) (by omega) acc _,
          ih ((lo + hi) / 2 + 1) hi (by omega) _ _]
      omega
    · rw [expandOffsetsTraced, dif_neg hlt]; omega

-- Concrete witness: starting expandOffsets on a subrange [2, 4) with zero
-- ancestor offset loses the shift deferred at pivot 2 (from fv-candidates.md).
example :
    let init : Nat → Node := fun i =>
      { beg := 1 + 10 * (i : Int), stop := 9 + 10 * (i : Int), shift := 0 }
    let after := editShift init 4 0 10
    expandOffsets after 0 4 0 (fun _ => 0) 3 = 10 ∧
    expandOffsets after 2 4 0 (fun _ => 0) 3 = 0 := by
  simp [editShift, shiftLoop, expandOffsets]

-- A reachable history: IndexReachable's side conditions can hold together.
example : ∃ nodes ivs, IndexReachable 4 nodes ivs := by
  let three : Nat → Interval := fun i => ⟨10 * i, 10 * i + 8⟩
  have a := IndexReachable.init 3 three (by
    constructor <;> intro i _ <;> simp [three] <;> omega)
  have b := (a.shift 0 3 (by omega) (by simp [three])).trim 1 1 (by omega)
    (by simp [eagerShift, eagerShiftAt, three])
    (by intro _; simp [eagerShift, eagerShiftAt, three])
  exact ⟨_, _, b.resize 0 1 2 (fun k => ⟨3 * k, 3 * k + 2⟩) 0 (by omega)
    (by omega) (by
      constructor <;> intro i hi <;>
        obtain rfl | rfl | rfl | rfl : i = 0 ∨ i = 1 ∨ i = 2 ∨ i = 3 := by
          omega
      all_goals simp [eagerResize, eagerTrimEnd, eagerShift, eagerShiftAt,
        three] at *)⟩

#print axioms expandOffsets_eq_expandOff
#print axioms shift_expand_commute
#print axioms shifts_expand_commute
#print axioms shift_cancel
#print axioms shift_commute
#print axioms editShift_steps_log
#print axioms trimEnd_preserves_offsets
#print axioms trimEnd_spec
#print axioms trimEnd_preserves_valid
#print axioms locateBySlot_neg_witness
#print axioms locateBySlot_spec
#print axioms locateByPos_spec
#print axioms editLocateTraced_fst
#print axioms editLocateSteps_log
#print axioms editLocateSteps_pos
#print axioms editLocateSteps_eq_depth
#print axioms editLocateSteps_16_positions
#print axioms editLocateSteps_16_0
#print axioms editLocateSteps_16_15
#print axioms expandOffsetsTraced_fst
#print axioms expandOffsetsTraced_snd
#print axioms containing_spec
#print axioms containing_unique_separated
#print axioms localize_overwrite_spec
#print axioms resize_spec
#print axioms multi_step_index_spec

end Djot.IntervalIndex
