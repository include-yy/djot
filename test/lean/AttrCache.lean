-- SPDX-License-Identifier: MIT
import Std

/-!
FV1. Frame projection, per-line transitions, and failure caching.
runDynamic_equiv compares a cold-starting driver with a driver using
matchingDiv and no cache. Both consume the same deterministic Scanner.
The caller may choose the next candidate from the preceding answer.

The scanner interface separates control from history-dependent payloads.
derived_aligned discharges Aligned for this interface. Relating the
actual Elisp character reader and physical offsets to Scanner remains
an external obligation tested by the FV1 Elisp checks.
-/

namespace Djot.Attr

/-! ## Physical prefixes and visible divs -/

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

-- Only the matching stack segment is represented, innermost frame first.
-- The document root is implicit. Its first child has stack index 1.
inductive Frame where
  | div (width : Nat) (valid : 3 ≤ width)
  | list
  | listItem (need : Nat)
  | blockquote
  | footnoteDef (need : Nat)

-- Independent projections. All physical frames contribute to the prefix,
-- but a quote or a footnote hides enclosing divs from the current line.
def physicalSteps : List Frame → List Step → List Step
  | [], p => p
  | .blockquote :: fs, p => physicalSteps fs (.quote :: p)
  | .listItem n :: fs, p | .footnoteDef n :: fs, p =>
    physicalSteps fs (.indent n :: p)
  | _ :: fs, p => physicalSteps fs p

def visibleWidths : List Frame → List Nat
  | [] | .blockquote :: _ | .footnoteDef _ :: _ => []
  | .div d _ :: fs => d :: visibleWidths fs
  | _ :: fs => visibleWidths fs

def pushIndent (n : Nat) : List Step → List Step
  | .indent m :: rest => .indent (n + m) :: rest
  | p => .indent n :: p

-- djot--attr-context scans outwards once and builds the physical
-- steps in source order. The barrier affects only the minimum width.
def attrAux : List Frame → Bool → Width → List Step → Context
  | [], _, m, p => ⟨p, m⟩
  | .div d _ :: fs, b, m, p =>
    attrAux fs b (if b then m else some (min d (m.getD d))) p
  | .list :: fs, b, m, p => attrAux fs b m p
  | .blockquote :: fs, _, m, p => attrAux fs true m (.quote :: p)
  | .listItem n :: fs, b, m, p => attrAux fs b m (pushIndent n p)
  | .footnoteDef n :: fs, _, m, p => attrAux fs true m (pushIndent n p)

def attrContext (fs : List Frame) : Context := attrAux fs false none []

theorem attrAux_prefix (fs : List Frame) (b : Bool) (m : Width)
    (p : List Step) :
    (attrAux fs b m (compact p)).physical = compact (physicalSteps fs p) := by
  have push (n : Nat) (xs : List Step) :
      pushIndent n (compact xs) = compact (.indent n :: xs) := by
    simp only [compact]
    cases compact xs with
    | nil => rfl
    | cons s _ => cases s <;> rfl
  induction fs generalizing b m p with
  | nil => rfl
  | cons f fs ih =>
    cases f with
    | blockquote => exact ih true m (.quote :: p)
    | _ => simp only [attrAux, physicalSteps, push] <;> apply ih

-- Once the prefix is consumed, the caller still checks for a leading
-- space and nonblank text. Exhausting the line never admits a new row.
theorem attrContext_prefix_equiv (fs : List Frame)
    (blank : β → Bool) (quote : List β → Option (List β)) :
    consume blank quote (attrContext fs).physical =
      consume blank quote (physicalSteps fs []) := by
  unfold attrContext
  rw [show [] = compact [] from rfl, attrAux_prefix, compact_spec]
  rfl

theorem attrAux_blocks (fs : List Frame) (b : Bool) (m : Width)
    (p : List Step) (w : Nat) :
    blocks (attrAux fs b m p).limit (some w) = true ↔
      blocks m (some w) = true ∨
      (b = false ∧ ∃ d ∈ visibleWidths fs, d ≤ w) := by
  induction fs generalizing b m p with
  | nil => simp [attrAux, visibleWidths]
  | cons f fs ih =>
    cases f with
    | div d hd =>
      cases b <;> simp [attrAux, ih, visibleWidths]
      cases m <;> simp [blocks]
      rw [← or_assoc (b := d ≤ w)]
      exact or_congr (by omega) Iff.rfl
    | _ => simp [attrAux, ih, visibleWidths]

theorem attrContext_limit (fs : List Frame) :
    (attrContext fs).limit = minimum (visibleWidths fs) := by
  have ext (x y : Width)
      (e : ∀ w, blocks x (some w) = true ↔ blocks y (some w) = true) :
      x = y := by
    have a := e (x.getD 0)
    have b := e (y.getD 0)
    cases x <;> cases y <;> simp [blocks] at a b ⊢ <;> omega
  apply ext
  intro w
  rw [attrContext, attrAux_blocks, minimum_spec]
  simp [blocks]

-- djot--cstack-matching-div upgrades to a wider qualifying frame.
-- An exact match wins immediately, even with more divs outside.
def matchingDiv (w : Nat) : List Frame → Nat → Option Nat → Option Nat
  | .div d _ :: fs, best, found =>
    if d ≤ w ∧ best < d then
      if d = w then some (fs.length + 1)
      else matchingDiv w fs d (some (fs.length + 1))
    else if d = w then found else matchingDiv w fs best found
  | .list :: fs, best, found | .listItem _ :: fs, best, found =>
    matchingDiv w fs best found
  | _, _, found => found

theorem matchingDiv_spec (fs : List Frame) (w best : Nat)
    (found : Option Nat) (inv : found.isSome = true ↔ 0 < best) :
    (matchingDiv w fs best found).isSome = true ↔
      found.isSome = true ∨ ∃ d ∈ visibleWidths fs, d ≤ w := by
  induction fs generalizing best found with
  | nil => simp [matchingDiv, visibleWidths]
  | cons f fs ih =>
    cases f with
    | div d hd =>
      simp only [matchingDiv, visibleWidths]
      split
      · next h =>
        split
        · simp [h.1]
        · rw [ih _ _ (by simp; omega)]
          simp [h.1]
      · next h =>
        split
        · have pos := inv.mpr (by omega)
          simp [pos]
        · rw [ih _ _ inv]
          simp [inv]
          by_cases pos : 0 < best
          · simp [pos]
          · have big : ¬d ≤ w := by omega
            simp [big]
    | list | listItem => exact ih _ _ inv
    | _ => simp [matchingDiv, visibleWidths]

-- The reader needs existence only. This does not specify which index
-- the main parser should close if several fences qualify.
theorem cstack_div_equiv (fs : List Frame) (w : Nat) :
    (matchingDiv w fs 0 none).isSome =
      blocks (attrContext fs).limit (some w) := by
  apply Bool.eq_iff_iff.mpr
  rw [matchingDiv_spec _ _ _ _ (by simp), attrContext_limit, minimum_spec]
  simp

/-! ## An attempt with tracking enabled -/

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

-- Reuse is exact: every fence that could stop the old reader must
-- also stop the new reader. This tests hit even if it is never taken.
theorem hit_iff (tab : Table) (c : Context) (k : Key) :
    hit tab c k = true ↔ ∃ old, tab k = some old ∧
      c.physical = old.physical ∧
      ∀ w, blocks old.limit w = true → blocks c.limit w = true := by
  cases h : tab k with
  | none => simp [hit, h]
  | some old =>
    simp only [hit, h, Bool.and_eq_true, decide_eq_true_eq,
      Option.some.injEq, exists_eq_left']
    refine and_congr_right fun _ => ⟨fun t w => blocks_mono t w, ?_⟩
    intro covers
    cases hOld : old.limit with
    | none => simp [tighter]
    | some w =>
      have b := covers (some w) (by simp [hOld, blocks])
      cases hNew : c.limit <;> simp_all [blocks, tighter]

-- Characterize the final value at *every* key, including off-path keys.
theorem attempt_effect (tab : Table) (c : Context) (t : Trace α) (k : Key) :
    (attempt tab c t).2 k =
      if (walk tab c t).1.isNone ∧ k ∈ (walk tab c t).2 then some c
      else tab k := by
  simp only [attempt]
  cases (walk tab c t).1 <;> simp

theorem attempt_hit_preserves (t : Trace α) (k : Key)
    (found : hit tab c k = true) : (attempt tab c t).2 k = tab k := by
  have skipped : k ∉ (walk tab c t).2 := by
    induction t with
    | fail | done => simp [walk]
    | line j w r ih =>
      simp only [walk]
      split
      · simp
      · intro mem
        rcases List.mem_cons.mp mem with rfl | tail
        · simp [found] at *
        · exact ih tail
  simp [attempt_effect, skipped]

-- Once tracking is enabled, a failed attempt through an admitted
-- first line always supplies a reusable entry for a retry.
theorem attempt_remembers (tab : Table) (c : Context) (k : Key)
    (w : Width) (tail : Trace α) (openLine : blocks c.limit w = false)
    (failed : (attempt tab c (.line k w tail)).1 = none) :
    hit (attempt tab c (.line k w tail)).2 c k = true := by
  by_cases found : hit tab c k = true
  · unfold hit at *
    rw [attempt_hit_preserves _ _ found]
    exact found
  · change (walk tab c (.line k w tail)).1 = none at failed
    have visited : k ∈ (walk tab c (.line k w tail)).2 := by
      simp [walk, openLine, found]
    simp [hit, attempt_effect, visited, failed, show tighter c.limit c.limit
      = true by cases c.limit <;> simp [tighter]]

/-! ## Static schedules and key bounds -/

-- A fixed schedule is useful for rechecking arbitrary traces. Keep the
-- final cache so the bound can be applied at every finite prefix.
abbrev Query (α : Type) := Context × Trace α

def replayState (tab : Table) : List (Query α) → List (Option α) × Table
  | [] => ([], tab)
  | (ctx, t) :: rest =>
    let r := attempt tab ctx t
    let restRun := replayState r.2 rest
    (r.1 :: restRun.1, restRun.2)

theorem replay_spec (qs : List (Query α)) (valid : Valid F tab)
    (aligned : ∀ q ∈ qs, Aligned F q.1.physical q.2) :
    (replayState tab qs).1 = qs.map (fun q => plain q.1.limit q.2) ∧
    Valid F (replayState tab qs).2 := by
  induction qs generalizing tab with
  | nil => exact ⟨rfl, valid⟩
  | cons q qs ih =>
    obtain ⟨ctx, t⟩ := q
    have h := attempt_spec (c := ctx) valid t (aligned (ctx, t) (by simp))
    have r := ih h.2 (fun q hq => aligned q (by simp [hq]))
    simp only [replayState, List.map_cons, h.1, r.1, true_and]
    exact r.2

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

/-! ## Lazy activation and bounds across attempts -/

-- An empty active table and a disabled table are distinct states.
abbrev Cache := Option Table

def materialize (cache : Cache) : Table :=
  cache.getD (fun _ => none)

def crossed (m : Width) : Trace α → Bool
  | .line _ w _ => !blocks m w
  | _ => false

-- This relates activation to an actual admission, independently of
-- how the lazy driver represents the flag.
theorem crossed_spec (m : Width) (t : Trace α) :
    crossed m t = true ↔
      ∃ k w rest, t = .line k w rest ∧ blocks m w = false := by
  cases t <;> simp [crossed, and_assoc]

def attemptLazy (cache : Cache) (ctx : Context) (t : Trace α) :
    Option α × Cache :=
  match cache with
  | none =>
    let out := plain ctx.limit t
    (out, if out.isNone && crossed ctx.limit t then
            some (fun _ => none) else none)
  | some active =>
    let r := attempt active ctx t
    (r.1, some r.2)

-- In the cold state, a failed attempt activates tracking exactly when
-- at least one continuation was admitted. It publishes no old path.
theorem first_failure (ctx : Context) (t : Trace α) :
    ((attemptLazy none ctx t).2.isSome = true ↔
      plain ctx.limit t = none ∧
      ∃ k w rest, t = .line k w rest ∧ blocks ctx.limit w = false) ∧
    materialize (attemptLazy none ctx t).2 = (fun _ => none) := by
  rw [← crossed_spec]
  cases h : plain ctx.limit t <;> cases e : crossed ctx.limit t <;>
    simp [attemptLazy, materialize, h, e]

-- Once enabled, every request must carry forward exactly the table
-- produced by attempt, even though discarding writes would be sound.
theorem tracking_step (tab : Table) (ctx : Context) (t : Trace α) :
    (attemptLazy (some tab) ctx t).2 = some (attempt tab ctx t).2 := rfl

def Safe (F : Failure) (n : Nat) (cache : Cache) : Prop :=
  Valid F (materialize cache) ∧ InRange n (materialize cache)

theorem cold_safe (F : Failure) (n : Nat) : Safe F n none :=
  ⟨empty_valid F, fun _ h => False.elim (h rfl)⟩

theorem attemptLazy_spec {n : Nat} {cache : Cache}
    (safe : Safe F n cache) (t : Trace α)
    (aligned : Aligned F c.physical t) (inside : InDoc n t) :
    (attemptLazy cache c t).1 = plain c.limit t ∧
    Safe F n (attemptLazy cache c t).2 := by
  cases cache with
  | none =>
    refine ⟨rfl, ?_⟩
    unfold Safe
    rw [(first_failure c t).2]
    exact cold_safe F n
  | some active =>
    have h := attempt_spec (tab := active) safe.1 t aligned
    exact ⟨h.1, h.2, attempt_range (c := c) n safe.2 t inside⟩

theorem replay_range (n : Nat) (qs : List (Query α))
    (old : InRange n tab) (inside : ∀ q ∈ qs, InDoc n q.2) :
    InRange n (replayState tab qs).2 := by
  induction qs generalizing tab with
  | nil => exact old
  | cons q qs ih =>
    obtain ⟨ctx, t⟩ := q
    exact ih (attempt_range (c := ctx) n old t (inside (ctx,t) (by simp)))
      (fun x hx => inside x (by simp [hx]))

theorem replay_table_size (n : Nat) (qs : List (Query α))
    (inside : ∀ q ∈ qs, InDoc n q.2)
    (keys : List Key) (distinct : keys.Nodup)
    (present : ∀ k ∈ keys, (replayState (fun _ => none) qs).2 k ≠ none) :
    keys.length ≤ 3 * n := by
  have init : InRange n (fun _ => none) := fun _ h => False.elim (h rfl)
  exact table_bound keys distinct n fun k hk =>
    replay_range n qs init inside k (present k hk)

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
  simp [Aligned, plain, attempt, walk, blocks, hit, tighter, ab,
    Ne.symm ab, ad, bd]

/-! ## Deriving aligned traces from a deterministic scanner -/

-- A fixed document supplies two deterministic operations. After a line
-- is admitted, its characters determine the next decision from the key.
-- In particular, a failed later group has no fallback to an earlier one.
inductive LineStep where
  | fail
  | done (endPos : Nat)
  | needNext (nextPos : Nat) (mode : Mode)

structure Scanner where
  size : Nat
  scan : Key → LineStep
  nextPhys : List Step → Nat → Option (Nat × Width)

-- Record a potential line even if its width will block the attempt.
-- Only the payload builder can depend on the candidate's earlier groups.
def traceWithPayload (d : Scanner) (p : List Step) (payload : Nat → α)
    (pos : Nat) (step : LineStep) : Trace α :=
  match step with
  | .fail => .fail
  | .done e => .done (payload e)
  | .needNext next mode =>
    match d.nextPhys p next with
    | none => .fail
    | some (col, w) =>
      if pos < next ∧ next ≤ col ∧ col < d.size then
        let k : Key := ⟨col, mode⟩
        .line k w (traceWithPayload d p payload col (d.scan k))
      else .fail
termination_by d.size - pos
decreasing_by omega

-- Discard the candidate's payload and run from the admitted key.
def Scanner.failure (d : Scanner) : Failure :=
  fun p k m =>
    plain m (traceWithPayload d p (fun _ => ()) k.col (d.scan k)) = none

theorem failure_independent (d : Scanner) (p : List Step)
    (payload : Nat → α) (pos : Nat) (step : LineStep) (m : Width) :
    plain m (traceWithPayload d p payload pos step) = none ↔
      plain m (traceWithPayload d p (fun _ => ()) pos step) = none := by
  rw [traceWithPayload.eq_def, traceWithPayload.eq_def]
  cases step with
  | fail | done => simp [plain]
  | needNext next mode =>
    cases h : d.nextPhys p next with
    | none => simp [h, plain]
    | some a =>
      obtain ⟨col, w⟩ := a
      by_cases ok : pos < next ∧ next ≤ col ∧ col < d.size
      · have ih := failure_independent d p payload col (d.scan ⟨col, mode⟩) m
        simp [h, ok, plain, ih]
      · simp [h, ok, plain]
termination_by d.size - pos
decreasing_by omega

theorem derived_aligned (d : Scanner) (p : List Step) (payload : Nat → α)
    (pos : Nat) (step : LineStep) :
    Aligned d.failure p (traceWithPayload d p payload pos step) ∧
    InDoc d.size (traceWithPayload d p payload pos step) := by
  rw [traceWithPayload.eq_def]
  cases step with
  | fail | done => simp [Aligned, InDoc]
  | needNext next mode =>
    cases h : d.nextPhys p next with
    | none => simp [h, Aligned, InDoc]
    | some a =>
      obtain ⟨col, w⟩ := a
      by_cases ok : pos < next ∧ next ≤ col ∧ col < d.size
      · have ih := derived_aligned d p payload col (d.scan ⟨col, mode⟩)
        simp only [h, if_pos ok, Aligned, InDoc]
        exact ⟨⟨failure_independent d p payload col (d.scan ⟨col, mode⟩),
          ih.1⟩, ok.2.2, ih.2⟩
      · simp [h, ok, Aligned, InDoc]
termination_by d.size - pos
decreasing_by omega

-- Two terminal suffixes suffice to witness distinct decisions: " }"
-- and " x%}". Only a comment can swallow the bare x. Neither suffix
-- closes a quoted value. This is a finite fixture, not a general lexer.
private def ending (hasX : Bool) : Scanner where
  size := if hasX then 5 else 3
  nextPhys _ n := if n = 1 then some (1, none) else none
  scan k :=
    match k.mode with
    | .between => if hasX then .fail else .done 3
    | .comment => .done (if hasX then 5 else 3)
    | .quoted => .fail

theorem mode_separation (a b : Mode)
    (same : ∀ x, (ending x).failure [] ⟨1, a⟩ none ↔
                  (ending x).failure [] ⟨1, b⟩ none) : a = b := by
  have short := same false
  have long := same true
  cases a <;> cases b <;>
    simp [Scanner.failure, ending, traceWithPayload, plain] at short long ⊢

/-! ## Lockstep execution under a dynamic caller -/

-- A caller chooses the matched frames and first decision from its
-- current state. Carry endPos in the result even if the caller's payload
-- omits it. The cache is private: neither choose nor advance can read it.
structure Candidate (α : Type) where
  frames : List Frame
  start : Nat
  first : LineStep
  payload : Nat → α

def Candidate.trace (q : Candidate α) (d : Scanner) : Trace (Nat × α) :=
  traceWithPayload d (attrContext q.frames).physical
    (fun e => (e, q.payload e)) q.start q.first

-- The uncached driver checks the original stack at each fence. Obtain
-- a canonical argument for nextPhys from the independent projection.
def plainFrames (fs : List Frame) : Trace α → Option α
  | .done a => some a
  | .fail => none
  | .line _ none t => plainFrames fs t
  | .line _ (some w) t =>
    if (matchingDiv w fs 0 none).isSome then none else plainFrames fs t

theorem plainFrames_spec (fs : List Frame) (t : Trace α) :
    plainFrames fs t = plain (attrContext fs).limit t := by
  induction t with
  | fail | done => rfl
  | line _ w _ ih =>
    cases w with
    | none => simpa [plainFrames, plain, blocks] using ih
    | some w => simp [plainFrames, plain, cstack_div_equiv, ih]

def Candidate.reference (q : Candidate α) (d : Scanner) : Option (Nat × α) :=
  plainFrames q.frames
    (traceWithPayload d (compact (physicalSteps q.frames []))
      (fun e => (e, q.payload e)) q.start q.first)

theorem Candidate.reference_spec (q : Candidate α) (d : Scanner) :
    q.reference d = plain (attrContext q.frames).limit (q.trace d) := by
  have p : (attrContext q.frames).physical =
      compact (physicalSteps q.frames []) :=
    attrAux_prefix q.frames false none []
  rw [Candidate.reference, plainFrames_spec, Candidate.trace, p]

abbrev Answer (α : Type) := Option (Nat × α)

structure Driver (σ α : Type) where
  choose : σ → Option (Candidate α)
  advance : σ → Answer α → σ

variable {σ : Type}

-- Fuel bounds the number of requests, not the depth of a candidate.
-- For every finite prefix compare the answers and the final caller state.
def runPlain (d : Scanner) (driver : Driver σ α) :
    Nat → σ → List (Answer α) × σ
  | 0, s => ([], s)
  | fuel + 1, s =>
    match driver.choose s with
    | none => ([], s)
    | some q =>
      let a := q.reference d
      let r := runPlain d driver fuel (driver.advance s a)
      (a :: r.1, r.2)

def runDynamic (d : Scanner) (driver : Driver σ α) :
    Nat → σ → Cache → (List (Answer α) × σ) × Cache
  | 0, s, cache => (([], s), cache)
  | fuel + 1, s, cache =>
    match driver.choose s with
    | none => (([], s), cache)
    | some q =>
      let a := attemptLazy cache (attrContext q.frames) (q.trace d)
      let r := runDynamic d driver fuel (driver.advance s a.1) a.2
      ((a.1 :: r.1.1, r.1.2), r.2)

theorem runDynamic_spec (d : Scanner) (driver : Driver σ α)
    (fuel : Nat) (s : σ) {cache : Cache}
    (safe : Safe d.failure d.size cache) :
    (runDynamic d driver fuel s cache).1 = runPlain d driver fuel s ∧
    Safe d.failure d.size (runDynamic d driver fuel s cache).2 := by
  induction fuel generalizing s cache with
  | zero => exact ⟨rfl, safe⟩
  | succ fuel ih =>
    cases h : driver.choose s with
    | none => simpa [runDynamic, runPlain, h] using safe
    | some q =>
      let ctx := attrContext q.frames
      have a := derived_aligned d ctx.physical (fun e => (e, q.payload e))
        q.start q.first
      have step := attemptLazy_spec (c := ctx) safe (q.trace d) a.1 a.2
      have r := ih (driver.advance s (plain ctx.limit (q.trace d))) step.2
      dsimp only [ctx] at step r
      simp only [runDynamic, runPlain, h, Candidate.reference_spec,
        step.1, r.1, true_and]
      exact r.2

theorem runDynamic_equiv (d : Scanner) (driver : Driver σ α)
    (fuel : Nat) (s : σ) :
    (runDynamic d driver fuel s none).1 = runPlain d driver fuel s :=
  (runDynamic_spec d driver fuel s (cold_safe _ _)).1

theorem runDynamic_size (d : Scanner) (driver : Driver σ α)
    (fuel : Nat) (s : σ) (keys : List Key) (distinct : keys.Nodup)
    (present : ∀ k ∈ keys,
      materialize (runDynamic d driver fuel s none).2 k ≠ none) :
    keys.length ≤ 3 * d.size :=
  table_bound keys distinct d.size fun k hk =>
    (runDynamic_spec d driver fuel s (cold_safe _ _)).2.2 k (present k hk)

#print axioms attrContext_prefix_equiv
#print axioms attrContext_limit
#print axioms cstack_div_equiv
#print axioms failure_mono
#print axioms attempt_spec
#print axioms hit_iff
#print axioms attempt_effect
#print axioms attempt_hit_preserves
#print axioms attempt_remembers
#print axioms replay_spec
#print axioms replay_table_size
#print axioms first_failure
#print axioms tracking_step
#print axioms attemptLazy_spec
#print axioms derived_aligned
#print axioms mode_separation
#print axioms runDynamic_equiv
#print axioms runDynamic_size

end Djot.Attr
