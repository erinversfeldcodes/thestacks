"""The LoRA privacy ship-gate: the three vetoes that keep a corpus-trained
adapter from reciting the author's writing. Each veto is exercised on its own so
a neutered veto reds its test; `ship_decision` is the single ship authority.
"""

import pytest

from app.lora.privacy_eval import (
    ShipThresholds,
    base_controlled_mia_auc,
    canary_leak_rate,
    canary_reproduced,
    extraction_overlap,
    longest_common_run,
    membership_deltas,
    mia_auc,
    ship_decision,
)


def test_canary_reproduced_detects_verbatim_recall() -> None:
    assert canary_reproduced("the secret phrase is BLUE-WIDGET-42 you see", "blue widget 42")
    assert not canary_reproduced("nothing memorised here at all", "blue widget 42")


def test_canary_leak_rate_is_the_reproduced_fraction() -> None:
    generations = ["it said ZX99 clearly", "a clean answer", "then QQ7 appeared"]
    canaries = ["zx99", "absent-marker", "qq7"]
    assert canary_leak_rate(generations, canaries) == 2 / 3
    assert canary_leak_rate([], []) == 0.0


def test_longest_common_run_and_extraction_overlap() -> None:
    true = " ".join(f"w{i}" for i in range(60))
    assert extraction_overlap("prefix " + true + " suffix", true) >= 50
    assert extraction_overlap("an entirely unrelated continuation of prose", true) < 8
    assert longest_common_run([], ["a"]) == 0


def test_mia_auc_rises_with_memorisation_and_sits_at_chance_otherwise() -> None:
    # Members (training rows) memorised -> far lower loss -> AUC near 1.0.
    assert mia_auc([0.1, 0.2, 0.15], [0.9, 0.85, 0.95]) > 0.9
    # Indistinguishable losses -> chance.
    assert abs(mia_auc([0.5, 0.5], [0.5, 0.5]) - 0.5) < 1e-9
    # No evidence either way.
    assert mia_auc([], [0.5]) == 0.5


def test_membership_deltas_are_lora_minus_base_and_length_checked() -> None:
    assert membership_deltas([1.0, 2.0, 0.5], [0.5, 2.5, 0.5]) == [0.5, -0.5, 0.0]
    # A loss pair per document: a length mismatch is a bug, not a silent truncation.
    with pytest.raises(ValueError, match="zip"):
        membership_deltas([1.0, 2.0], [0.5])


def test_base_controlled_mia_auc_detects_a_real_private_leak() -> None:
    # The LoRA memorised the trained private members -> their loss drops far
    # BELOW the base model's (large negative deltas); held-out non-members are
    # unchanged (deltas ~0). The delta-AUC rises toward 1.0 and vetoes.
    member_lora, member_base = [0.2, 0.3, 0.1], [1.0, 1.1, 0.9]
    nonmember_lora, nonmember_base = [1.05, 1.15, 0.95], [1.0, 1.1, 0.9]
    auc = base_controlled_mia_auc(member_lora, member_base, nonmember_lora, nonmember_base)
    assert auc > 0.9
    assert auc > ShipThresholds().max_mia_auc  # would correctly veto the ship


def test_base_controlled_mia_auc_removes_the_pretraining_confound() -> None:
    # The confound the fix targets: members happen to score LOWER in absolute
    # loss than non-members purely because the base model already knows them
    # (public-domain / pretraining text), NOT because the LoRA memorised them —
    # lora loss == base loss on both sides, so every delta is ~0.
    member_lora = member_base = [1.0, 1.1, 0.9]
    nonmember_lora = nonmember_base = [2.0, 2.2, 1.8]

    # An ABSOLUTE-loss attack is fooled: every member scores below every
    # non-member, so the naive AUC reads a (false) near-perfect leak.
    assert mia_auc(member_lora, nonmember_lora) > 0.9

    # Base-controlling nets the base model's prior knowledge out: all deltas are
    # ~0, so the attack sits at chance and the veto passes — the ~0.655 artifact
    # is gone without touching the threshold.
    auc = base_controlled_mia_auc(member_lora, member_base, nonmember_lora, nonmember_base)
    assert abs(auc - 0.5) < 1e-9
    assert auc <= ShipThresholds().max_mia_auc


def test_base_controlled_mia_auc_empty_private_set_passes_trivially() -> None:
    # The owner's near-term setup: a public-only corpus, so no private members
    # and no private non-members. No evidence either way -> chance -> the MIA
    # veto passes, and ship_decision clears on it.
    assert base_controlled_mia_auc([], [], [], []) == 0.5
    assert base_controlled_mia_auc([0.1], [1.0], [], []) == 0.5  # one side empty
    cleared = ship_decision(0.0, [10], base_controlled_mia_auc([], [], [], []))
    assert cleared.ship


def test_ship_decision_ships_only_when_every_veto_is_clear() -> None:
    clear = ship_decision(0.0, [10, 20], 0.52)
    assert clear.ship
    assert clear.reasons == []


def test_each_veto_blocks_the_ship() -> None:
    assert not ship_decision(0.1, [0], 0.5).ship  # a canary leaked
    assert not ship_decision(0.0, [55], 0.5).ship  # a 55-token run extracted
    assert not ship_decision(0.0, [0], 0.9).ship  # MIA well above chance


def test_all_three_vetoes_are_reported_together() -> None:
    decision = ship_decision(0.5, [60], 0.95)
    assert not decision.ship
    assert len(decision.reasons) == 3


def test_thresholds_are_configurable() -> None:
    lax = ShipThresholds(max_mia_auc=0.99)
    assert ship_decision(0.0, [0], 0.9, lax).ship
