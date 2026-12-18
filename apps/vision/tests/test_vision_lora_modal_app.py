"""Unit tests for the vision LoRA training harness (pure helpers; no GPU, no Modal calls)."""

import json
from typing import Any

from app.vision_lora.modal_app import _model_class_name, build_messages, target_json


def test_model_class_name_selects_qwen3_for_qwen3_vl() -> None:
    assert _model_class_name("Qwen/Qwen3-VL-4B-Instruct") == "Qwen3VLForConditionalGeneration"
    assert _model_class_name("Qwen/Qwen2.5-VL-7B") == "Qwen2_5_VLForConditionalGeneration"


def test_target_json_is_serving_schema_with_truth() -> None:
    books: list[dict[str, Any]] = [{"title": "The Idiot", "author": "Elif Batuman"}]
    out = json.loads(target_json(books))
    assert out["books"][0]["title"] == "The Idiot"
    assert out["books"][0]["author"] == "Elif Batuman"
    for k in ("confidence", "raw_text", "corrected_text", "identification_signals"):
        assert k in out["books"][0]


def test_build_messages_prompt_only_omits_assistant() -> None:
    assert len(build_messages("P", object(), None)) == 1
    full = build_messages("P", object(), "answer")
    assert len(full) == 2
    assert full[1]["role"] == "assistant"
    assert full[0]["content"][1]["text"] == "P"
