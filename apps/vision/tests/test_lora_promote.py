"""The ship-marker promotion is the gate's only teeth at serving, so it is
guarded here rather than only run on Modal."""

from pathlib import Path

import pytest

from app.lora.promote import (
    SCOPES,
    SHIPPED_MARKER,
    apply_ship_marker,
    restore_previous,
    scoped_shared_dir,
    snapshot_previous,
)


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


# ── Env-isolation: prod can never resolve or read a preview-built adapter ──────


def test_prod_and_preview_resolve_to_disjoint_subtrees() -> None:
    prod = scoped_shared_dir("/adapters", "prod", "shared")
    preview = scoped_shared_dir("/adapters", "preview", "shared")

    assert prod == "/adapters/prod/shared"
    assert preview == "/adapters/preview/shared"
    # The whole point: the two paths share no prefix below /adapters, so a prod
    # server cannot FORM the preview path, let alone read its marker.
    assert prod != preview
    assert not prod.startswith(preview)
    assert not preview.startswith(prod)


def test_an_unknown_scope_raises_rather_than_falling_back_to_prod() -> None:
    # A typo'd scope must not silently resolve to prod — that would reopen the
    # preview↔prod bleed the split exists to close.
    with pytest.raises(ValueError):
        scoped_shared_dir("/adapters", "staging", "shared")


def test_the_server_resolver_agrees_with_the_promote_resolver() -> None:
    # The reader (dialogue serve) and the writer (promote) must agree on the
    # scoped path for BOTH scopes, or a promoted adapter would never be found.
    from app.dialogue import serve

    for scope in SCOPES:
        assert serve._scoped_shared_dir(scope) == scoped_shared_dir(
            serve.ADAPTER_ROOT, scope, serve.SHARED_ADAPTER_ID
        )


def test_a_preview_marker_is_invisible_to_a_prod_read(tmp_path: Path) -> None:
    # The concrete isolation claim, exercised on a real filesystem: a preview
    # promote writes its SHIPPED marker; a prod read of its OWN scope sees nothing.
    root = tmp_path / "adapters"
    preview_dir = scoped_shared_dir(root, "preview", "shared")
    prod_dir = scoped_shared_dir(root, "prod", "shared")

    assert apply_ship_marker(preview_dir, True) is True
    assert (Path(preview_dir) / SHIPPED_MARKER).exists()
    # Prod's blessed-marker path is a different subtree and does not exist.
    assert not (Path(prod_dir) / SHIPPED_MARKER).exists()


# ── Keep the previous version for an instant, exact rollback ───────────────────


def test_snapshot_keeps_the_previous_adapter_and_restore_rolls_back(tmp_path: Path) -> None:
    adapter = tmp_path / "prod" / "shared"
    adapter.mkdir(parents=True)
    (adapter / "adapter_model.bin").write_text("v1", encoding="utf-8")

    assert snapshot_previous(adapter) == f"{adapter}.previous"

    # A new version overwrites the blessed adapter in place.
    (adapter / "adapter_model.bin").write_text("v2", encoding="utf-8")
    assert (adapter / "adapter_model.bin").read_text(encoding="utf-8") == "v2"

    # Rollback restores the EXACT previous weights, not merely RAG-only.
    assert restore_previous(adapter) is True
    assert (adapter / "adapter_model.bin").read_text(encoding="utf-8") == "v1"


def test_snapshot_is_a_noop_on_the_cold_start_first_train(tmp_path: Path) -> None:
    # Nothing to keep before the first-ever adapter exists.
    adapter = tmp_path / "prod" / "shared"
    assert snapshot_previous(adapter) is None
    assert restore_previous(adapter) is False
