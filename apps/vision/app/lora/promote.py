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

from pathlib import Path

# The read side (app/dialogue/serve.py) must agree on this name; a mismatch would
# silently keep a cleared adapter from ever serving. `test_lora_promote.py` pins
# the two together.
SHIPPED_MARKER = "SHIPPED"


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
