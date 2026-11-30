"""The model eval's scoring helpers (no models are run here)."""
from pathlib import Path

import pytest

from backend.src.advisor import eval as advisor_eval


def test_answer_numbers_skip_dates_times_and_small_counts():
    text = ("On Nov 3, 2026 (2026-11-03) at 23:15 your HRV was 44.8 ms vs 53.7 ms. "
            "1. Slept 7 h 12 min. 2. Steps 9,025. Over 7 days.")
    values = [round(v, 3) for v, _ in advisor_eval.answer_numbers(text)]
    assert sorted(values) == sorted([7.2, 44.8, 53.7, 9025.0])


def test_grounding_matches_rounding_conversions_and_differences():
    sources = ['{"with":44.8,"without":53.7,"diff":-8.9,"pct":-16.6,"deep_h":0.46,"steps":9025}']
    good = "HRV fell from 53.7 to 44.8 ms (about 17% lower, roughly 9 ms), deep sleep 28 min shorter; 9,000 steps."
    result = advisor_eval.grounding(good, sources)
    assert result["grounded"] and result["share"] == 1.0
    bad = advisor_eval.grounding("Your HRV averaged 99 ms and your resting heart rate 31 bpm.", sources)
    assert not bad["grounded"] and bad["unmatched"] == [99.0, 31.0]
    assert not advisor_eval.grounding("You slept well.", sources)["grounded"]  # nothing to verify


def test_correctness_uses_facts_and_patterns():
    question = {"facts": [(91.0, 0.5), (8.17, 0.05)], "patterns": [r"Oct[a-z]*\.?\s+2\b"]}
    assert advisor_eval.correct("Your sleep score was 91.", question)
    assert advisor_eval.correct("You slept 8 h 10 min.", question)
    assert advisor_eval.correct("Possibly ill around Oct 2.", question)
    assert not advisor_eval.correct("Your sleep score was 85.", question)
    assert not advisor_eval.correct("", question)


def test_questions_have_ground_truth(seeded_db):
    questions = advisor_eval.build_questions(seeded_db["end"])
    assert len(questions) == 8
    for q in questions:
        assert q["q"] and q["tools"] and (q["facts"] or q["patterns"]), q["id"]


def test_refuses_the_real_data_dir(tmp_path):
    real = Path.home() / ".local" / "share" / "CrackedOura"
    with pytest.raises(SystemExit, match="real data"):
        advisor_eval._refuse_real_data_dir(real)
    with pytest.raises(SystemExit, match="no oura_database.db"):
        advisor_eval._refuse_real_data_dir(tmp_path)
    (tmp_path / "oura_database.db").touch()
    advisor_eval._refuse_real_data_dir(tmp_path)  # fine


def test_summary_table():
    results = [{"seconds": 10.0, "first_token_s": 4.0, "answer": "x", "mode": "tools", "error": None,
                "score": {"calls": 2, "ok_calls": 2, "fitting_tool": True, "grounded": True, "correct": True}},
               {"seconds": 30.0, "first_token_s": 6.0, "answer": "y", "mode": "tools", "error": None,
                "score": {"calls": 1, "ok_calls": 0, "fitting_tool": False, "grounded": False, "correct": False}}]
    summary = advisor_eval.summarize("m:1b", results)
    assert summary["tool_ok"] == 2 and summary["tool_calls"] == 3 and summary["median_s"] == 20.0
    table = advisor_eval.table([summary])
    assert "| m:1b | tools | 2/3 | 1/2 | 1/2 | 1/2 | 20.0 s | 5.0 s |" in table
