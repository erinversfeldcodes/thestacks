"""Ship promotion: giving the privacy gate teeth at serving time.

`privacy_eval.ship_decision` is the authority on whether a trained adapter MAY
ship, but a verdict changes nothing until it reaches the dialogue server. The
server (`app/dialogue/serve.py`) loads the shared platform adapter ONLY when a
`SHIPPED` marker sits beside it; its absence keeps RAG-only in place. This module
is the single writer of that marker — the link that was missing between the gate
and serving.

It is a plain filesystem operation with no Modal dependency so the write/remove
logic is unit-testable without a GPU or a volume: the marker IS the gate's
enforcement, so it must be guarded by a test, not just run on Modal.
"""

from __future__ import annotations

import shutil
from pathlib import Path

# The read side (app/dialogue/serve.py) must agree on this name; a mismatch would
# silently keep a cleared adapter from ever serving. `test_lora_promote.py` pins
# the two together.
SHIPPED_MARKER = "SHIPPED"

# The two artifact scopes. PREVIEW is where a candidate is built and tested; PROD
# is the ONE blessed version prod serves. They are kept in SEPARATE subtrees of
# the shared volume so a preview train/promote can never write the adapter prod
# reads — the boundary that did not exist when prod and preview both wrote
# `/adapters/shared`. The read side (serve.py) resolves the SAME subtree for its
# own scope, so prod resolves ONLY the prod subtree and can never form, let alone
# load, the preview one. `test_lora_promote.py` pins the two resolvers together.
SCOPES = ("prod", "preview")

# Kept beside a blessed adapter when a NEW one is promoted over it, so a bad
# promote rolls back to the exact previous weights rather than only to RAG-only.
PREVIOUS_SUFFIX = ".previous"


def scoped_shared_dir(adapter_root: str | Path, scope: str, adapter_id: str) -> str:
    """Resolve the shared adapter directory for one env scope.

    `scope` MUST be one of `SCOPES`; an unrecognised scope raises rather than
    silently falling back to prod, because a typo that resolved to prod is
    exactly the preview↔prod bleed this boundary exists to stop. Returns
    `<adapter_root>/<scope>/<adapter_id>` — disjoint per scope by construction.
    """
    if scope not in SCOPES:
        raise ValueError(f"unknown artifact scope {scope!r}; expected one of {SCOPES}")
    return f"{Path(adapter_root)}/{scope}/{adapter_id}"


def snapshot_previous(adapter_dir: str | Path) -> str | None:
    """Keep the CURRENT blessed adapter as the rollback target before a new one
    overwrites it. Copies `<adapter_dir>` to `<adapter_dir>.previous` (replacing
    any older snapshot). Returns the snapshot path, or None when there is nothing
    yet to keep (the cold-start first promote). Pure filesystem — unit-testable
    without a GPU or a volume."""
    src = Path(adapter_dir)
    if not src.is_dir():
        return None
    dst = Path(f"{src}{PREVIOUS_SUFFIX}")
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(src, dst)
    return str(dst)


def restore_previous(adapter_dir: str | Path) -> bool:
    """Roll back to the kept previous adapter: replace `<adapter_dir>` with the
    contents of `<adapter_dir>.previous`. Returns whether a rollback happened
    (False when no snapshot exists — the caller then falls back to RAG-only by
    clearing the SHIPPED marker). Pure filesystem — unit-testable."""
    dst = Path(adapter_dir)
    prev = Path(f"{dst}{PREVIOUS_SUFFIX}")
    if not prev.is_dir():
        return False
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(prev, dst)
    return True


def apply_ship_marker(adapter_dir: str | Path, ship: bool) -> bool:
    """Reflect the ship verdict onto the adapter directory.

    `ship=True` writes the `SHIPPED` marker beside the adapter (the server will
    now load it). `ship=False` removes any marker that is there — so a re-eval
    that now fails DEMOTES a previously shipped adapter back to RAG-only, never
    the other way around. Returns whether the marker exists afterwards, i.e.
    whether the adapter will be served. Idempotent.
    """
    marker = Path(adapter_dir) / SHIPPED_MARKER
    if ship:
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text("shipped: cleared the privacy ship-gate\n", encoding="utf-8")
    else:
        marker.unlink(missing_ok=True)
    return marker.exists()
