-- SPDX-License-Identifier: MIT
import Std

/-!
FV1. A finite trace describes one candidate with the physical prefix
already fixed. Follow potential lines without applying fence cutoffs,
retaining even widths hidden under the current limit. Each node
requests a line inside an unfinished group.
The width guard and failure table can cut a trace short, never turn an
unfinished group into a success. No visited key is added on success.

This models control at continuation boundaries, not the Djot lexer.
Aligned is the bridge obligation for the lexer. It identifies failure
only. Successful payloads can depend on all previously parsed text.
-/

namespace Djot.Attr

inductive Mode where
  | between | comment | quoted
  deriving DecidableEq

structure Key where
  col : Nat
  mode : Mode
  deriving DecidableEq

inductive Step where
  | quote
  | indent (count : Nat)
  deriving DecidableEq

-- Read one group of horizontal whitespace units. A tab, like a space,
-- costs one unit. Treat the quote reader as an arbitrary fixed function.
variable {β : Type}

def eat (blank : β → Bool) : Nat → List β → Option (List β)
  | 0, xs => some xs
  | _ + 1, [] => none
  | n + 1, x :: xs => if blank x then eat blank n xs else none

theorem eat_add (blank : β → Bool) (a b : Nat) (xs : List β) :
    eat blank (a + b) xs = (eat blank a xs).bind (eat blank b) := by
  induction a generalizing xs with
  | zero => simp [eat]
  | succ a ih =>
    rw [Nat.succ_add]
    cases xs with
    | nil => rfl
    | cons x xs => cases h : blank x <;> simp [eat, h, ih]

def consume (blank : β → Bool) (quote : List β → Option (List β)) :
    List Step → List β → Option (List β)
  | [], xs => some xs
  | .quote :: tail, xs => (quote xs).bind (consume blank quote tail)
  | .indent n :: tail, xs => (eat blank n xs).bind (consume blank quote tail)

def compact : List Step → List Step
  | [] => []
  | .quote :: tail => .quote :: compact tail
  | .indent n :: tail =>
    match compact tail with
    | .indent m :: rest => .indent (n + m) :: rest
    | other => .indent n :: other

theorem compact_spec (blank : β → Bool) (quote : List β → Option (List β))
    (steps : List Step) :
    consume blank quote (compact steps) = consume blank quote steps := by
  induction steps with
  | nil => rfl
  | cons step tail ih =>
    funext xs
    cases step with
    | quote => simp [compact, consume, ih]
    | indent n =>
      rw [consume, ← ih, compact]
      cases compact tail with
      | nil => rfl
      | cons hd rest =>
        cases hd with
        | quote => rfl
        | indent m =>
          rw [consume, eat_add]
          cases eat blank n xs <;> simp [consume]

-- none denotes no visible div (infinite threshold), or no closing fence.
abbrev Width := Option Nat

structure Context where
  physical : List Step
  limit : Width

def blocks : Width → Width → Bool
  | some m, some w => decide (m ≤ w)
  | _, _ => false

def tighter : Width → Width → Bool
  | _, none => true
  | some m, some old => decide (m ≤ old)
  | none, some _ => false

def minimum : List Nat → Width
  | [] => none
  | w :: ws => some (min w ((minimum ws).getD w))

-- Widths are collected up to the first quote or footnote barrier.
theorem minimum_spec (ws : List Nat) (w : Nat) :
    blocks (minimum ws) (some w) = true ↔ ∃ d ∈ ws, d ≤ w := by
  induction ws with
  | nil => simp [minimum, blocks]
  | cons a xs ih =>
    rw [show (∃ d ∈ a :: xs, d ≤ w) ↔ a ≤ w ∨ ∃ d ∈ xs, d ≤ w by simp]
    rw [← ih]
    cases h : minimum xs <;> simp [minimum, h, blocks] <;> omega

theorem blocks_mono {m old : Width} (h : tighter m old = true)
    (w : Width) (b : blocks old w = true) : blocks m w = true := by
  cases m <;> cases old <;> cases w <;> simp_all [blocks, tighter] <;> omega

inductive Trace (α : Type) where
  | fail
  | done (payload : α)
  | line (key : Key) (width : Width) (rest : Trace α)

variable {α : Type}

def plain (m : Width) : Trace α → Option α
  | .fail => none
  | .done a => some a
  | .line _ w t => if blocks m w then none else plain m t

theorem failure_mono {m old : Width} (h : tighter m old = true)
    (t : Trace α) (fail : plain old t = none) : plain m t = none := by
  induction t with
  | fail => rfl
  | done => contradiction
  | line k w t ih =>
    simp only [plain] at fail ⊢
    split at fail
    · exact if_pos (blocks_mono h w ‹blocks old w = true›)
    · split
      · rfl
      · exact ih fail

-- A looser limit really can turn the same blocked trace into success.
example (k : Key) :
    let t := Trace.line k (some 3) (.done 1)
    plain (some 3) t = none ∧ plain (some 4) t = some 1 := by
  exact ⟨rfl, rfl⟩

abbrev Table := Key → Option Context
abbrev Failure := List Step → Key → Width → Prop

-- F describes failure after admitting this line. A key must always
-- describe the same residual decision in this document and prefix.
def Aligned (F : Failure) (p : List Step) : Trace α → Prop
  | .fail | .done _ => True
  | .line k _ t => (∀ m, plain m t = none ↔ F p k m) ∧ Aligned F p t

def Valid (F : Failure) (tab : Table) : Prop :=
  ∀ k c, tab k = some c → F c.physical k c.limit

def hit (tab : Table) (c : Context) (k : Key) : Bool :=
  match tab k with
  | none => false
  | some old => decide (c.physical = old.physical) && tighter c.limit old.limit

-- Keep even the prefix of a path ending at an earlier cached failure.
def walk (tab : Table) (c : Context) : Trace α → Option α × List Key
  | .fail => (none, [])
  | .done a => (some a, [])
  | .line k w t =>
    if blocks c.limit w || hit tab c k then (none, [])
    else
      let r := walk tab c t
      (r.1, k :: r.2)

variable {F : Failure} {tab : Table} {c : Context}

theorem hit_sound (valid : Valid F tab) (k : Key) (t : Trace α)
    (atKey : ∀ m, plain m t = none ↔ F c.physical k m)
    (found : hit tab c k = true) : plain c.limit t = none := by
  unfold hit at found
  cases h : tab k with
  | none => simp [h] at found
  | some old =>
    simp [h] at found
    apply failure_mono found.2
    apply (atKey old.limit).mpr
    rw [found.1]
    exact valid k old h

theorem walk_spec (valid : Valid F tab) (t : Trace α)
    (aligned : Aligned F c.physical t) :
    (walk tab c t).1 = plain c.limit t ∧
    ((walk tab c t).1 = none →
      ∀ k ∈ (walk tab c t).2, F c.physical k c.limit) := by
  induction t with
  | fail | done => simp [walk, plain]
  | line k w t ih =>
    obtain ⟨atKey, rest⟩ := aligned
    obtain ⟨eq, path⟩ := ih rest
    by_cases b : blocks c.limit w = true
    · simp [walk, plain, b]
    by_cases f : hit tab c k = true
    · simp [walk, plain, b, f, hit_sound valid k t atKey f]
    simp only [walk, Bool.or_eq_true, b, f, or_self, plain]
    refine ⟨eq, ?_⟩
    intro failed key mem
    rcases List.mem_cons.mp mem with rfl | tail
    · exact (atKey _).mp (eq.symm.trans failed)
    · exact path failed key tail

def attempt (tab : Table) (c : Context) (t : Trace α) : Option α × Table :=
  let r := walk tab c t
  (r.1, match r.1 with
    | some _ => tab
    | none => fun k => if k ∈ r.2 then some c else tab k)

theorem empty_valid (F : Failure) : Valid F (fun _ => none) := by
  intro k c h
  contradiction

-- Applies to every attempt, including overwrites and changes of prefix.
theorem attempt_spec (valid : Valid F tab) (t : Trace α)
    (aligned : Aligned F c.physical t) :
    (attempt tab c t).1 = plain c.limit t ∧ Valid F (attempt tab c t).2 := by
  obtain ⟨eq, path⟩ := walk_spec valid t aligned
  refine ⟨eq, ?_⟩
  simp only [attempt]
  cases h : (walk tab c t).1 with
  | some a => exact valid
  | none =>
    intro k old written
    by_cases mem : k ∈ (walk tab c t).2
    · simp [mem] at written
      subst old
      exact path h k mem
    · exact valid k old (by simpa [mem] using written)

-- The trace extraction assumption must hold for a single document F
-- throughout the sequence. The first uncached failure leaves an empty
-- table in Elisp. Starting here with the next candidate covers that case.
abbrev Query (α : Type) := Context × Trace α

def replay (tab : Table) : List (Query α) → List (Option α)
  | [] => []
  | (ctx, t) :: rest =>
    let r := attempt tab ctx t
    r.1 :: replay r.2 rest

theorem replay_spec (qs : List (Query α)) (valid : Valid F tab)
    (aligned : ∀ q ∈ qs, Aligned F q.1.physical q.2) :
    replay tab qs = qs.map (fun q => plain q.1.limit q.2) := by
  induction qs generalizing tab with
  | nil => rfl
  | cons q qs ih =>
    obtain ⟨ctx, t⟩ := q
    have h := attempt_spec (c := ctx) valid t (aligned (ctx, t) (by simp))
    rw [replay, List.map_cons, h.1, ih h.2 (fun q hq => aligned q (by simp [hq]))]

-- Inject the distinct keys into slots 0 through 3*n - 1.
def slot (k : Key) : Nat :=
  3 * k.col + match k.mode with
  | .between => 0
  | .comment => 1
  | .quoted => 2

theorem slot_unique (a b : Key) (h : slot a = slot b) : a = b := by
  obtain ⟨x, i⟩ := a
  obtain ⟨y, j⟩ := b
  cases i <;> cases j <;> simp [slot] at h ⊢ <;> omega

theorem table_bound (keys : List Key) (distinct : keys.Nodup)
    (n : Nat) (inside : ∀ k ∈ keys, k.col < n) : keys.length ≤ 3 * n := by
  have bound (xs : List Key) (nd : xs.Nodup) (slots : List Nat)
      (fits : ∀ k ∈ xs, slot k ∈ slots) : xs.length ≤ slots.length := by
    induction xs generalizing slots with
    | nil => simp
    | cons k ks ih =>
      obtain ⟨fresh, tail⟩ := List.nodup_cons.mp nd
      have mem := fits k (by simp)
      have less := ih tail (slots.erase (slot k)) (by
        intro j hj
        have ne : slot j ≠ slot k := fun e => fresh (slot_unique j k e ▸ hj)
        exact (List.mem_erase_of_ne ne).mpr (fits j (by simp [hj])))
      rw [List.length_erase_of_mem mem] at less
      have := List.length_pos_of_mem mem
      simp only [List.length_cons]
      omega
  have fits : ∀ k ∈ keys, slot k ∈ List.range (3 * n) := by
    intro k mem
    have h := inside k mem
    rw [List.mem_range]
    unfold slot
    cases k.mode <;> simp only <;> omega
  simpa using bound keys distinct _ fits

-- Only keys from the source may enter the table. Connect the slot
-- bound to the path produced by walk, rather than assuming that every
-- new table is in range.
def InDoc (n : Nat) : Trace α → Prop
  | .line k _ t => k.col < n ∧ InDoc n t
  | _ => True

def InRange (n : Nat) (a : Table) : Prop :=
  ∀ k, a k ≠ none → k.col < n

theorem attempt_range (n : Nat) (old : InRange n tab)
    (t : Trace α) (inside : InDoc n t) :
    InRange n (attempt tab c t).2 := by
  have path : ∀ k ∈ (walk tab c t).2, k.col < n := by
    induction t with
    | fail | done => simp [walk]
    | line k w t ih =>
      obtain ⟨head, rest⟩ := inside
      simp only [walk]
      split
      · simp
      · intro j h
        rcases List.mem_cons.mp h with rfl | mem
        · exact head
        · exact ih rest j mem
  intro k used
  by_cases mem : k ∈ (walk tab c t).2
  · exact path k mem
  · have unchanged : (attempt tab c t).2 k = tab k := by
      simp only [attempt]
      cases (walk tab c t).1 <;> simp [mem]
    rw [unchanged] at used
    exact old k used

theorem table_size (n : Nat) (old : InRange n tab) (t : Trace α)
    (inside : InDoc n t) (keys : List Key) (distinct : keys.Nodup)
    (present : ∀ k ∈ keys, (attempt tab c t).2 k ≠ none) :
    keys.length ≤ 3 * n :=
  table_bound keys distinct n (fun k hk =>
    attempt_range n old t inside k (present k hk))

-- A concrete aligned pair hits b at a tighter limit. Only a is new.
example (a b d : Key) (ab : a ≠ b) (ad : a ≠ d) (bd : b ≠ d) :
    let A : Context := ⟨[], some 4⟩
    let B : Context := ⟨[], some 3⟩
    let t : Trace Nat := .line b none (.line d (some 4) (.done 9))
    let cache := (attempt (fun _ => none) A t).2
    let u := Trace.line a none t
    let F : Failure := fun _ k m => k ≠ d ∧ blocks m (some 4) = true
    Aligned F [] u ∧ Aligned F [] t ∧
    (walk cache B u).2 = [a] ∧ (attempt cache B u).2 a = some B ∧
      (attempt cache B u).2 b = some A := by
  simp [Aligned, plain, attempt, walk, blocks, hit, tighter, ab, Ne.symm ab, ad, bd]

#print axioms compact_spec
#print axioms minimum_spec
#print axioms failure_mono
#print axioms attempt_spec
#print axioms replay_spec
#print axioms table_size

end Djot.Attr
