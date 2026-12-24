-- SPDX-License-Identifier: MIT
import AttrCache
import IntervalIndex

/-!
Print the test vectors that test/djot-fv-model.el replays without Lean.
Run through test/test_fv_vectors.py --write. Every expected value comes
from the definitions that the theorems are about, not from a copy.
-/

open Djot

namespace Stacks
open Attr

def kinds : List (String × Frame) :=
  [("d3", .div 3 (by omega)), ("d5", .div 5 (by omega)), ("l", .list),
   ("i1", .listItem 1), ("i2", .listItem 2), ("q", .blockquote),
   ("f1", .footnoteDef 1)]

-- Innermost frame first, as in the model.
def all : Nat → List (List (String × Frame))
  | 0 => [[]]
  | n + 1 => (all n).flatMap fun s => kinds.map (· :: s)

-- [frames, [min-div or 0, prefix with 0 for a quote], index per width 3-6]
def row (s : List (String × Frame)) : String :=
  let fs := s.map Prod.snd
  let c := attrContext fs
  let steps := c.physical.map fun | .quote => 0 | .indent n => n
  let found := [3, 4, 5, 6].map fun w =>
    (matchingDiv w fs 0 none).elim (-1) Int.ofNat
  s!"[\"{" ".intercalate (s.map Prod.fst)}\", {c.limit.getD 0 :: steps}, {found}]"

end Stacks

namespace Index
open IntervalIndex

def random (seed bound : Nat) : Nat := seed / 65536 % bound
def advance (seed : Nat) : Nat := (seed * 1103515245 + 12345) % 2147483648

-- [key, slot and shift by position, the same by slot, containing slot]
def query (nodes : Nat → Node) (n : Nat) (key : Int) : List Int :=
  let hit (bySlot : Bool) : List Int :=
    match editLocate nodes n key bySlot with
    | none => [-1, 0]
    | some (i, shift) => [i, shift]
  key :: hit false ++ hit true ++
    [(editContaining nodes n key (key + 2)).elim (-1) Int.ofNat]

-- One history per size. A row holds the update and the whole new state.
def history (size steps : Nat) : List String := Id.run do
  let mut seed := size
  let mut n := size
  let mut state := (List.range n).map fun i : Nat =>
    (⟨10 * i + 1, 10 * i + 7, 0⟩ : Node)
  let mut rows := [s!"[\"start\", {n}]"]
  for step in List.range steps do
    let saved := state.toArray
    let nodes := fun i => saved.getD i ⟨0, 0, 0⟩
    seed := advance seed
    let slot := random seed n
    seed := advance seed
    let count := 1 + random seed (min 3 (n - slot))
    seed := advance seed
    let new := random seed 4
    seed := advance seed
    let old := realAt nodes n slot
    let last := realAt nodes n (slot + count - 1)
    -- Keep the intervals ordered. Fresh entries start where SLOT did.
    let gap := random seed 6
    let entries := fun k : Nat =>
      (⟨old.beg + 3 * k, old.beg + 3 * k + 2⟩ : Interval)
    let grow (k : Nat) : Int := old.beg + 3 * k + gap - last.stop
    let (op, delta, m, next) :=
      if step % 4 = 3 ∧ n - count + new > 0 then
        ("resize", grow new, n - count + new,
          editResize nodes n slot count new entries (grow new))
      else if step % 4 = 1 then
        ("overwrite", grow count, n,
          editLocalizeOverwrite nodes n slot count entries (grow count))
      else
        let delta := old.beg + 2 * gap - old.stop
        ("shift", delta, n, editShift nodes n slot delta)
    state := (List.range m).map next
    n := m
    let after := state.toArray
    let nodes := fun i => after.getD i ⟨0, 0, 0⟩
    let flat := state.flatMap fun x => [x.beg, x.stop, x.shift]
    let offsets := (List.range n).map (expandOffsets nodes 0 n 0 fun _ => 0)
    let first := realAt nodes n 0
    let mid := realAt nodes n (n / 2)
    let final := realAt nodes n (n - 1)
    let keys : List Int := [0, (n / 2 : Nat), n, first.stop, mid.beg,
      mid.stop + 1, final.stop, final.stop + 1]
    let args : List Int := [slot, count, new, old.beg, delta]
    rows := s!"[\"{op}\", {args}, {flat}, {offsets}, {keys.map (query nodes n)}]"
      :: rows
  return rows.reverse

end Index

def main : IO Unit := do
  let stacks := (List.range 4).flatMap fun n => (Stacks.all n).map Stacks.row
  let index := (List.range 12).flatMap fun n => Index.history (n + 1) 8
  let list (rows : List String) := ", ".intercalate rows
  IO.println s!"\{\"stacks\": [{list stacks}], \"index\": [{list index}]}"
