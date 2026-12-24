-- SPDX-License-Identifier: MIT
import Std

/-!
FV2. Trigger search in djot--push-inlines and opener slot updates.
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

-- Parent links are list tails. The separate parenthesis slot is excluded.
-- IDs model object identity, independent of the mutable run position.
-- Only the specification sees live, a ghost flag cleared by a bare ].
structure Frame where
  key : Nat
  id : Nat
  prev : Option Nat
  live : Bool

abbrev Heads := Nat → Option Nat

def put (heads : Heads) (key : Nat) (v : Option Nat) : Heads :=
  fun k => if k = key then v else heads k

def nearest : List Frame → Heads
  | [] => fun _ => none
  | f :: fs => fun k => if k = f.key ∧ f.live then some f.id else nearest fs k

-- An ineligible frame can have a stale predecessor even while on the stack.
def Linked : List Frame → Prop
  | [] => True
  | f :: fs => f.id ∉ fs.map Frame.id ∧
      (f.live → f.prev = nearest fs f.key) ∧ Linked fs

theorem push_spec {fs : List Frame} (ok : Linked fs) (key id : Nat)
    (newId : id ∉ fs.map Frame.id) :
    let f : Frame := ⟨key, id, nearest fs key, true⟩
    Linked (f :: fs) ∧ nearest (f :: fs) = put (nearest fs) key (some id) := by
  exact ⟨⟨newId, fun _ => rfl, ok⟩, by funext k; simp [nearest, put]⟩

private theorem fresh_ne {fs : List Frame} {id : Nat} (k : Nat)
    (h : id ∉ fs.map Frame.id) : nearest fs k ≠ some id := by
  induction fs with
  | nil => simp [nearest]
  | cons f fs ih =>
    simp only [List.map, List.mem_cons, not_or] at h
    simp only [nearest]
    split
    · exact fun e => h.1 (Option.some.inj e).symm
    · exact ih h.2

-- A bare ] changes only the bracket head, leaving even stale links intact.
-- Any other keys and already demoted frames may intervene above f.
theorem demote_spec (above below : List Frame) (f : Frame)
    (ok : Linked (above ++ f :: below))
    (head : nearest (above ++ f :: below) f.key = some f.id) :
    let changed := above ++ {f with live := false} :: below
    f.live ∧ Linked changed ∧
    nearest changed = put (nearest (above ++ f :: below)) f.key f.prev := by
  induction above with
  | nil =>
    obtain ⟨newId, prev, tail⟩ := ok
    have live : f.live := by
      simpa [nearest, fresh_ne f.key newId] using head
    exact ⟨live, ⟨newId, by simp, tail⟩, by
      funext k; by_cases e : k = f.key <;> simp [nearest, put, e, prev live]⟩
  | cons g gs ih =>
    rw [List.cons_append, Linked] at ok
    obtain ⟨newId, prev, tail⟩ := ok
    have diff : g.id ≠ f.id := fun e => newId (by simp [e])
    have skip : ¬ (f.key = g.key ∧ g.live) := by
      intro h; simp [nearest, h.1, h.2, diff] at head
    obtain ⟨hf, valid, effect⟩ := ih tail (by simpa [nearest, skip] using head)
    simp only [List.cons_append, Linked]
    refine ⟨hf, ⟨by simpa using newId, ?_, valid⟩, ?_⟩
    · intro live
      have ne : g.key ≠ f.key := fun e => skip ⟨e.symm, live⟩
      rw [effect, put, if_neg ne, prev live]
    · funext k
      by_cases e : k = f.key <;> simp [nearest, effect, put, e, skip]

def guardedRestore (heads : Heads) (f : Frame) : Heads :=
  if heads f.key = some f.id then put heads f.key f.prev else heads

-- The removed prefix includes the match, as in djot--pop-through.
theorem pop_spec (removed kept : List Frame) (ok : Linked (removed ++ kept)) :
    removed.foldl guardedRestore (nearest (removed ++ kept)) = nearest kept ∧
    Linked kept := by
  induction removed with
  | nil => exact ⟨rfl, ok⟩
  | cons f fs ih =>
    rw [List.cons_append, Linked] at ok
    obtain ⟨newId, prev, tail⟩ := ok
    have one : guardedRestore (nearest (f :: (fs ++ kept))) f =
        nearest (fs ++ kept) := by
      funext k
      by_cases live : f.live
      · by_cases e : k = f.key <;>
          simp [guardedRestore, nearest, live, put, e, prev live]
      · simp [guardedRestore, nearest, live, fresh_ne f.key newId]
    rw [List.cons_append, List.foldl_cons, one]
    exact ih tail

-- Reinsert the same live frame after a partial run or provisional target.
theorem reattach_spec (above kept : List Frame) (f : Frame)
    (ok : Linked (above ++ f :: kept))
    (head : nearest (above ++ f :: kept) f.key = some f.id) :
    let heads := above.foldl guardedRestore (nearest (above ++ f :: kept))
    put (guardedRestore heads f) f.key (some f.id) = nearest (f :: kept) ∧
    Linked (f :: kept) := by
  have live := (demote_spec above kept f ok head).1
  obtain ⟨effect, valid⟩ := pop_spec above (f :: kept) ok
  refine ⟨?_, valid⟩
  have one : guardedRestore (nearest (f :: kept)) f = nearest kept :=
    (pop_spec [f] kept valid).1
  rw [effect, one]
  funext k
  simp [put, nearest, live]

-- Compose the four stack operations from the empty state. Each step
-- reads actual head slots. Only the conclusion compares them to nearest.
inductive Reachable : List Frame → Heads → Prop where
  | empty : Reachable [] (fun _ => none)
  | push {fs h} (key id : Nat) (r : Reachable fs h) (fresh : id ∉ fs.map Frame.id) :
      Reachable (⟨key, id, h key, true⟩ :: fs) (put h key (some id))
  | demote {h} (above below : List Frame) (f : Frame)
      (r : Reachable (above ++ f :: below) h) (head : h f.key = some f.id) :
      Reachable (above ++ {f with live := false} :: below) (put h f.key f.prev)
  | pop {h} (removed kept : List Frame) (r : Reachable (removed ++ kept) h) :
      Reachable kept (removed.foldl guardedRestore h)
  | reattach {h} (above kept : List Frame) (f : Frame)
      (r : Reachable (above ++ f :: kept) h) (head : h f.key = some f.id) :
      Reachable (f :: kept)
        (put (guardedRestore (above.foldl guardedRestore h) f) f.key (some f.id))

theorem multi_step_spec {fs h} (r : Reachable fs h) :
    Linked fs ∧ h = nearest fs := by
  induction r with
  | empty => exact ⟨trivial, rfl⟩
  | push key id _ fresh ih =>
    obtain ⟨ok, rfl⟩ := ih
    obtain ⟨valid, effect⟩ := push_spec ok key id fresh
    exact ⟨valid, effect.symm⟩
  | demote above below f _ head ih =>
    obtain ⟨ok, rfl⟩ := ih
    obtain ⟨_, valid, effect⟩ := demote_spec above below f ok head
    exact ⟨valid, effect.symm⟩
  | pop removed kept _ ih =>
    obtain ⟨ok, rfl⟩ := ih
    exact (pop_spec removed kept ok).symm
  | reattach above kept f _ head ih =>
    obtain ⟨ok, rfl⟩ := ih
    exact (reattach_spec above kept f ok head).symm

-- At the closing star in [[*x[]]*](u), the bracket at 4 still points to 1.
-- Both are ineligible. Writing back every prev would expose 1 instead of 0.
example :
    let removed : List Frame := [⟨1, 4, some 1, false⟩, ⟨8, 2, none, true⟩]
    let kept : List Frame := [⟨1, 1, some 0, false⟩, ⟨1, 0, none, true⟩]
    let h := nearest (removed ++ kept)
    Linked (removed ++ kept) ∧ h 1 = some 0 ∧
    removed.foldl guardedRestore h 1 = some 0 ∧
    removed.foldl (fun a f => put a f.key f.prev) h 1 = some 1 := by
  simp [Linked, nearest, guardedRestore, put]

-- Witness Legal and a history that demotes twice before a pop.
example : Legal 12 0 [(2, 5), (7, 12)] ∧
    run (fun i => i == 9) 12 2 5 [(7, 12)] = ([5, 9], 8) := by
  simp [Legal, run, replay, search, scan]

example : ∃ fs h, Reachable fs h ∧ fs.length = 1 ∧ h 1 = some 0 := by
  have a := Reachable.push 1 0 .empty (by simp)
  have b := Reachable.push 1 1 a (by simp)
  have c := Reachable.push 8 2 b (by simp)
  have d := Reachable.push 1 4 c (by simp)
  have e := Reachable.demote [] _ _ d (by simp [put])
  have f := Reachable.demote [_, _] [_] _ e (by simp [put])
  exact ⟨_, _, .pop [_, _, _] [_] f, by simp, by simp [guardedRestore, put]⟩

#print axioms run_spec
#print axioms push_spec
#print axioms demote_spec
#print axioms pop_spec
#print axioms reattach_spec
#print axioms multi_step_spec

end Djot.Inline
