import SwiftReceiveLength

set_option autoImplicit false
set_option warningAsError true

namespace M4

/-- The arithmetic rule in `M4Read.Matches`, using Swift's actual low-word width. -/
def LengthRule (length : ReceiveLength) (total : Nat) : Prop :=
  match length with
  | .exact size => total = size.toNat
  | .lowWord size => total % (2 ^ 32) = size.toNat
  | .unknown => True

theorem matches_iff_rule (length : ReceiveLength) (count : BitVec 64) :
    swiftMatches length count = true ↔ LengthRule length count.toNat := by
  cases length with
  | exact size => rw [swiftMatches, LengthRule, beq_iff_eq, BitVec.toNat_eq]
  | lowWord size => rw [swiftMatches, LengthRule, beq_iff_eq, BitVec.toNat_eq, BitVec.toNat_setWidth]
  | unknown => exact ⟨fun _ => trivial, fun _ => rfl⟩

theorem exact_determines_total (size first second : BitVec 64)
    (firstAccepted : swiftMatches (.exact size) first = true)
    (secondAccepted : swiftMatches (.exact size) second = true) : first = second := by
  have firstTotal := (matches_iff_rule (.exact size) first).mp firstAccepted
  have secondTotal := (matches_iff_rule (.exact size) second).mp secondAccepted
  exact BitVec.eq_of_toNat_eq (firstTotal.trans secondTotal.symm)

theorem low_word_does_not_determine_total :
    ∃ first second : BitVec 64,
      first.toNat = 1 ∧ second.toNat = 4294967297 ∧ first ≠ second ∧
      swiftMatches (.lowWord 1) first = true ∧ swiftMatches (.lowWord 1) second = true ∧
      swiftMatches (.exact first) second = false := by
  refine ⟨1, 4294967297, ?_⟩
  decide

#print axioms matches_iff_rule
#print axioms exact_determines_total
#print axioms low_word_does_not_determine_total

end M4
