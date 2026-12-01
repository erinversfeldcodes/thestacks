"""The ship-marker promotion is the gate's only teeth at serving, so it is
guarded here rather than only run on Modal."""

from pathlib import Path

from app.lora.promote import SHIPPED_MARKER, apply_ship_marker


def test_writes_the_marker_on_ship(tmp_path: Path) -> None:
    adapter = tmp_path / "me"
    assert apply_ship_marker(adapter, True) is True
    assert (adapter / SHIPPED_MARKER).exists()


def test_removes_a_stale_marker_on_no_ship(tmp_path: Path) -> None:
    adapter = tmp_path / "me"
    adapter.mkdir()
    (adapter / SHIPPED_MARKER).write_text("stale", encoding="utf-8")
    assert apply_ship_marker(adapter, False) is False
    assert not (adapter / SHIPPED_MARKER).exists()


def test_is_idempotent(tmp_path: Path) -> None:
    adapter = tmp_path / "me"
    apply_ship_marker(adapter, True)
    assert apply_ship_marker(adapter, True) is True
    apply_ship_marker(adapter, False)
    assert apply_ship_marker(adapter, False) is False


def test_marker_name_matches_the_dialogue_server() -> None:
    # Writer (here) and reader (the dialogue server) must agree on the name, or a
    # cleared adapter silently never serves.
    from app.dialogue import serve

    assert serve.SHIPPED_MARKER == SHIPPED_MARKER
