-- SPDX-License-Identifier: MIT
import Std

/-!
FV2. Trigger search in djot--push-inlines and ordinary opener slots.
A fixed predicate describes all trigger starts in the entire input.
Queries arrive in nondecreasing order, even on return to a parent.
We count searched character positions including hits, not regexp costs.
-/

namespace Djot.Inline

variable (trigger : Nat → Bool) (n : Nat)

def scan (i : Nat) : Nat :=
  if i < n then
    if trigger i then i else scan (i + 1)
  else n
termination_by n - i

theorem scan_bounds {i : Nat} (h : i ≤ n) :
    i ≤ scan trigger n i ∧ scan trigger n i ≤ n := by
  induction i using scan.induct trigger n with
  | case1 i lt hit => rw [scan, if_pos lt, if_pos hit]; omega
  | case3 i ge => rw [scan, if_neg ge]; omega
  | case2 i hlt miss ih =>
    rw [scan, if_pos hlt, if_neg miss]
    specialize ih hlt
    omega

theorem reuse {i j : Nat} (lo : i ≤ j) (hi : j ≤ scan trigger n i) :
    scan trigger n i = scan trigger n j := by
  induction i using scan.induct trigger n with
  | case1 i lt hit =>
    rw [scan, if_pos lt, if_pos hit] at hi
    rw [Nat.le_antisymm lo hi]
  | case3 i ge =>
    rw [scan, if_neg ge] at hi
    rw [show i = j by omega]
  | case2 i hlt miss ih =>
    by_cases e : i = j
    · rw [e]
    rw [scan, if_pos hlt, if_neg miss] at hi ⊢
    exact ih (by omega) hi

abbrev Queries := List (Nat × Nat)

def Legal (lo : Nat) : Queries → Prop
  | [] => True
  | (i, stop) :: qs => lo ≤ i ∧ i < stop ∧ stop ≤ n ∧ Legal i qs

def fresh (qs : Queries) : List Nat :=
  qs.map fun (i, stop) => min (scan trigger n i) stop

def search (i : Nat) : Nat × Nat :=
  let hit := scan trigger n i
  (hit, min n (hit + 1) - i)

-- Keep the full hit in the cache. Only the answer is clipped to the slice.
def replay (hit : Nat) : Queries → List Nat × Nat
  | [] => ([], 0)
  | (i, stop) :: qs =>
    let p := if hit < i then search trigger n i else (hit, 0)
    let rest := replay p.1 qs
    ((if i < p.1 then min p.1 stop else i) :: rest.1, p.2 + rest.2)

theorem replay_spec {lo : Nat} {qs : Queries} (h : Legal n lo qs) :
    let r := replay trigger n (scan trigger n lo) qs
    r.1 = fresh trigger n qs ∧ min n (scan trigger n lo + 1) + r.2 ≤ n := by
  induction qs generalizing lo with
  | nil => simp [replay, fresh, Nat.min_le_left]
  | cons q qs ih =>
    obtain ⟨i, stop⟩ := q
    obtain ⟨mono, lt, le, tail⟩ := h
    obtain ⟨eq, bound⟩ := ih tail
    have lower := (scan_bounds trigger n (i := i) (by omega)).1
    have clip : (if i < scan trigger n i then min (scan trigger n i) stop
                 else i) = min (scan trigger n i) stop := by split <;> omega
    simp only [fresh] at eq
    simp only [replay, fresh, List.map_cons]
    split
    · simp only [search, clip, eq, true_and]
      omega
    · rw [reuse trigger n mono (by omega)]
      simp only [clip, eq, true_and, Nat.zero_add]
      exact bound

-- Include the initial, unconditional search from beg for a nonempty slice.
def run (beg stop : Nat) (qs : Queries) : List Nat × Nat :=
  let first := search trigger n beg
  let rest := replay trigger n first.1 qs
  (min first.1 stop :: rest.1, first.2 + rest.2)

theorem run_spec {beg stop : Nat} {qs : Queries}
    (h : Legal n 0 ((beg, stop) :: qs)) :
    let r := run trigger n beg stop qs
    r.1 = fresh trigger n ((beg, stop) :: qs) ∧ r.2 ≤ n - beg := by
  obtain ⟨_, lt, le, tail⟩ := h
  obtain ⟨eq, bound⟩ := replay_spec trigger n tail
  have lower := (scan_bounds trigger n (i := beg) (by omega)).1
  simp only [run, search, eq, fresh, List.map_cons, true_and]
  omega

-- Ordinary quote and delimiter slots only. Project out parentheses
-- and brackets, whose eligibility rules differ. IDs denote frame identity.
structure Frame where
  key : Nat
  id : Nat
  prev : Option Nat

abbrev Heads := Nat → Option Nat

def nearest : List Frame → Heads
  | [] => fun _ => none
  | f :: fs => fun k => if k = f.key then some f.id else nearest fs k

def Linked : List Frame → Prop
  | [] => True
  | f :: fs => f.prev = nearest fs f.key ∧ Linked fs

theorem push_spec {fs : List Frame} (ok : Linked fs) (key id : Nat) :
    let f : Frame := ⟨key, id, nearest fs key⟩
    Linked (f :: fs) ∧
    nearest (f :: fs) = fun k => if k = key then some id else nearest fs k :=
  ⟨⟨rfl, ok⟩, rfl⟩

def restore (heads : Heads) (f : Frame) : Heads :=
  fun k => if k = f.key then f.prev else heads k

-- The removed prefix includes the match, as in djot--pop-through.
theorem pop_spec (removed kept : List Frame) (ok : Linked (removed ++ kept)) :
    removed.foldl restore (nearest (removed ++ kept)) = nearest kept ∧
    Linked kept := by
  induction removed with
  | nil => exact ⟨rfl, ok⟩
  | cons f fs ih =>
    obtain ⟨prev, tail⟩ := ok
    have one : restore (nearest (f :: (fs ++ kept))) f =
        nearest (fs ++ kept) := by
      funext k
      simp only [restore, nearest, prev]
      split <;> simp_all
    rw [List.cons_append, List.foldl_cons, one]
    exact ih tail

#print axioms run_spec
#print axioms push_spec
#print axioms pop_spec

end Djot.Inline
