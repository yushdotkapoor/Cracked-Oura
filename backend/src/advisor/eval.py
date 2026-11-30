"""
Scores the installed Ollama models as the advisor, on synthetic data only.

    S=<scratch dir>
    python -m backend.src.devtools.synthetic_export --days 240 --seed-data-dir $S/devdata   # once
    python -m backend.src.advisor.eval --data-dir $S/devdata --out $S/eval.json
    python -m backend.src.advisor.eval --data-dir $S/devdata --models gemma4:12b --out $S/eval.json

Eight realistic questions per model, one model at a time (keep_alive 1m, unloaded afterwards,
never two loaded together). For each answer it records:
- tool use: valid calls / all calls, and whether a fitting tool was used for the question;
- grounding: the share of numbers in the answer that trace back to the tool results (or the
  digest), allowing rounding, unit conversions (h <-> min, fraction <-> %) and differences of two
  numbers. An answer is "grounded" when >= 80% of its numbers match and it has at least one;
- correctness: whether the answer contains a key fact computed straight from the data (e.g. the
  HRV means with/without alcohol, last night's sleep score, the illness dates);
- latency: seconds to the first token and to the end.
Results are merged into --out (JSON; models already there are skipped unless --rerun), and a
Markdown table is printed. Refuses to run against the real data directory.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import re
import statistics
import sys
import time
from datetime import date, timedelta
from pathlib import Path
from typing import Any, Dict, List, Optional

DEFAULT_MODELS = ["gemma4:12b", "gemma4:26b", "qwen3.8:27b-16k", "qwen3.8:27b", "dolphin-llama3:8b"]
GROUNDED_SHARE = 0.8

MONTHS = r"(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)[a-z]*\.?"
_NOT_DATA = [
    re.compile(r"\b\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}(?::\d{2})?)?\b"),
    re.compile(rf"\b{MONTHS}\s+\d{{1,2}}(?:st|nd|rd|th)?(?:\s*[–-]\s*\d{{1,2}})?(?:,?\s+\d{{4}})?", re.I),
    re.compile(rf"\b\d{{1,2}}(?:st|nd|rd|th)?\s+(?:of\s+)?{MONTHS}(?:,?\s+\d{{4}})?", re.I),
    re.compile(r"\b\d{1,2}/\d{1,2}(?:/\d{2,4})?\b"),
    re.compile(r"\b\d{1,2}:\d{2}\b"),
    re.compile(r"\b(?:19|20)\d{2}\b"),
]
_HOURS_MIN = re.compile(r"(\d+)\s*h(?:ours?|rs?)?\.?\s*(?:and\s*)?(\d+)\s*m(?:in(?:utes?)?)?\b", re.I)
_NUMBER = re.compile(r"[-+−]?\d{1,3}(?:,\d{3})+(?:\.\d+)?|[-+−]?\d+(?:\.\d+)?")


def _to_float(token: str) -> float:
    return float(token.replace(",", "").replace("−", "-"))


def answer_numbers(text: str) -> List[tuple]:
    """(value, tolerance) for each data number in an answer; dates, times, years and n <= 10 skipped."""
    found = []
    for match in _HOURS_MIN.finditer(text):
        found.append((int(match.group(1)) + int(match.group(2)) / 60, 1 / 60 + 1e-9))
    text = _HOURS_MIN.sub(" ", text)
    for pattern in _NOT_DATA:
        text = pattern.sub(" ", text)
    for token in _NUMBER.findall(text):
        value = abs(_to_float(token))
        decimals = len(token.split(".")[1]) if "." in token else 0
        if decimals == 0 and value <= 10:
            continue
        tolerance = 0.5 * 10 ** (-decimals) + 1e-9
        if value >= 100:
            tolerance = max(tolerance, value * 0.01)
        found.append((value, tolerance))
    return found


def source_values(texts: List[str]) -> List[float]:
    """Numbers in the sources, their unit conversions and differences of nearby numbers
    (e.g. with/without means of one tag effect)."""
    values = set()
    for text in texts:
        nums = [abs(_to_float(t)) for t in _NUMBER.findall(text)]
        for i, x in enumerate(nums):
            values.update({x, x * 60, x / 60, x * 100, x / 100})
            for y in nums[i + 1:i + 4]:
                values.add(abs(x - y))
    return sorted(values)


def grounding(answer: str, sources: List[str]) -> Dict[str, Any]:
    import bisect

    numbers = answer_numbers(answer)
    candidates = source_values(sources)
    matched, unmatched = 0, []
    for value, tol in numbers:
        i = bisect.bisect_left(candidates, value - tol)
        if i < len(candidates) and candidates[i] <= value + tol:
            matched += 1
        else:
            unmatched.append(round(value, 3))
    total = len(numbers)
    share = matched / total if total else 0.0
    return {"numbers": total, "matched": matched, "share": round(share, 2), "unmatched": unmatched[:10],
            "grounded": total > 0 and share >= GROUNDED_SHARE}


def _day_patterns(days) -> List[str]:
    out = []
    for d in days:
        month = d.strftime("%b")
        out += [d.isoformat(), rf"{month}[a-z]*\.?\s+{d.day}\b", rf"\b{d.day}(?:st|nd|rd|th)?\s+{month}"]
    return out


def build_questions(today: date) -> List[Dict[str, Any]]:
    """The questions plus ground truth computed straight from the data ("facts": any of these
    numbers or patterns in the answer makes it correct)."""
    import pandas as pd

    from backend.src.metric_catalog import data_range, load_daily, load_tag_events

    first, last = data_range()
    ids = ["sleep.score", "readiness.score", "activity.score", "night.average_hrv", "night.lowest_heart_rate",
           "night.total_sleep", "night.deep_sleep", "activity.steps", "readiness.temperature_deviation"]
    df = load_daily(ids, first, last)

    def mean(col, start, end):
        return float(df.loc[start:end, col].mean())

    def num(value, tol):
        return (abs(value), tol)

    # Alcohol: the nights after alcohol vs all other nights.
    tags = load_tag_events(first, last)
    alcohol_nights = set(tags[tags["code"] == "tag_generic_alcohol"]["night_day"])
    is_alcohol = pd.Series([d in alcohol_nights for d in df.index], index=df.index)
    alcohol_facts = []
    for col, tol in (("night.average_hrv", 0.6), ("night.deep_sleep", 0.03), ("sleep.score", 0.6),
                     ("night.lowest_heart_rate", 0.6), ("readiness.score", 0.6)):
        with_, without = df.loc[is_alcohol, col].mean(), df.loc[~is_alcohol, col].mean()
        alcohol_facts += [num(with_, tol), num(without, tol), num(with_ - without, tol),
                          num((with_ - without) / without * 100, 1.5)]

    # Last month = the previous calendar month; also accept the last 30 days.
    month_end = today.replace(day=1) - timedelta(days=1)
    month_start = month_end.replace(day=1)
    hrv_month = df.loc[month_start:month_end, "night.average_hrv"].dropna()
    half = len(hrv_month) // 2
    hrv_facts = [num(hrv_month.mean(), 0.6), num(hrv_month.iloc[:half].mean(), 0.6),
                 num(hrv_month.iloc[half:].mean(), 0.6), num(hrv_month.min(), 0.5), num(hrv_month.max(), 0.5),
                 num(mean("night.average_hrv", last - timedelta(days=29), last), 0.6)]

    this_week = (last - timedelta(days=6), last)
    prev_week = (last - timedelta(days=13), last - timedelta(days=7))
    week_facts = []
    for col, tol in (("sleep.score", 0.6), ("readiness.score", 0.6), ("night.average_hrv", 0.6),
                     ("night.total_sleep", 0.06), ("activity.score", 0.6), ("night.lowest_heart_rate", 0.6),
                     ("night.deep_sleep", 0.03), ("activity.steps", 60)):
        a, b = mean(col, *this_week), mean(col, *prev_week)
        week_facts += [num(a, tol), num(b, tol), num(a - b, tol), num((a - b) / b * 100, 0.15)]

    recent = df.loc[max(first, last - timedelta(days=59)):last]
    low_day = recent["readiness.score"].idxmin()
    low_facts = [num(df.at[low_day, c], t) for c, t in (
        ("readiness.score", 0.5), ("night.average_hrv", 0.5), ("night.lowest_heart_rate", 0.5),
        ("readiness.temperature_deviation", 0.06))]

    night_facts = [num(df.at[last, c], t) for c, t in (
        ("sleep.score", 0.5), ("night.total_sleep", 0.05), ("night.average_hrv", 0.5), ("night.deep_sleep", 0.05))]

    pair = df[["activity.steps", "activity.score"]].dropna()
    rho = float(pair["activity.steps"].rank().corr(pair["activity.score"].rank()))

    sick_days = [d for d, v in recent["readiness.temperature_deviation"].items() if v >= 0.5]

    rhr = df.loc[last - timedelta(days=89):last, "night.lowest_heart_rate"].dropna()
    rhr_facts = [num(rhr.mean(), 0.6), num(rhr.min(), 0.5)]

    return [
        {"id": "alcohol", "q": "How did alcohol affect my sleep?",
         "tools": {"tag_impact", "run_sql", "get_metric_series"}, "facts": alcohol_facts, "patterns": []},
        {"id": "hrv_trend", "q": "What was my HRV trend last month?",
         "tools": {"get_metric_series", "run_sql", "get_baselines"}, "facts": hrv_facts, "patterns": []},
        {"id": "compare_weeks", "q": "Compare this week with last week.",
         "tools": {"compare_periods", "get_metric_series", "weekly_summary", "run_sql"},
         "facts": week_facts, "patterns": []},
        {"id": "low_readiness", "q": f"Why was my readiness low on {low_day.strftime('%B')} {low_day.day}?",
         "tools": {"get_day", "get_baselines", "get_night", "find_anomalies", "run_sql"},
         "facts": low_facts, "patterns": []},
        {"id": "last_night", "q": "How did I sleep last night?",
         "tools": {"get_day", "get_night", "get_baselines", "run_sql"}, "facts": night_facts, "patterns": []},
        {"id": "steps_activity", "q": "Is my step count related to my activity score?",
         "tools": {"find_correlations", "get_metric_series", "run_sql"},
         "facts": [num(rho, 0.06)], "patterns": [r"\bstrong(ly)?\b.{0,40}\b(positive|correlat|link|relat)"]},
        {"id": "illness", "q": "Were there any signs that I was getting sick in the last two months?",
         "tools": {"find_anomalies", "get_metric_series", "get_baselines", "run_sql"},
         "facts": [], "patterns": _day_patterns(sick_days)},
        {"id": "rhr_90d", "q": "What's my average resting heart rate over the last 90 days, and which night "
                               "was the lowest?",
         "tools": {"get_metric_series", "run_sql"}, "facts": rhr_facts, "patterns": []},
    ]


def correct(answer: str, question: Dict[str, Any]) -> bool:
    if not answer:
        return False
    if any(re.search(p, answer, re.I | re.S) for p in question.get("patterns", [])):
        return True
    numbers = answer_numbers(answer)
    # Also count small numbers here (e.g. rho 0.78 or a 0.9 °C deviation).
    numbers += [(abs(_to_float(t)), 0.5 * 10 ** -len(t.split(".")[1]) + 1e-9)
                for t in re.findall(r"[-+−]?\d+\.\d+", answer)]
    return any(abs(value - fact) <= max(tol, ftol) for value, tol in numbers
               for fact, ftol in question.get("facts", []))


async def ask(client, model: str, question: Dict[str, Any], keep_alive: str, think: Optional[bool]) -> Dict[str, Any]:
    from backend.src.advisor.engine import chat_events

    trace: list = []
    started = time.monotonic()
    first_token = None
    events: List[tuple] = []
    async for kind, data in chat_events([{"role": "user", "content": question["q"]}], model=model,
                                        client=client, keep_alive=keep_alive, think=think, trace=trace):
        if kind == "token" and first_token is None:
            first_token = time.monotonic() - started
        events.append((kind, data))
    elapsed = time.monotonic() - started
    final = events[-1][1] if events and events[-1][0] == "done" else None
    error = events[-1][1].get("message") if events and events[-1][0] == "error" else None
    return {
        "id": question["id"], "question": question["q"], "seconds": round(elapsed, 1),
        "first_token_s": round(first_token, 1) if first_token is not None else None,
        "answer": final["message"] if final else None, "mode": final.get("mode") if final else None,
        "error": error,
        "calls": [{"name": r.name, "arguments": r.arguments, "ok": r.ok, "invalid": r.invalid,
                   "summary": r.summary} for r in trace],
        "tool_texts": [r.model_text for r in trace if r.ok],
    }


def score(result: Dict[str, Any], question: Dict[str, Any], digest: str) -> Dict[str, Any]:
    calls = result["calls"]
    sources = list(result["tool_texts"]) + ([digest] if result.get("mode") == "digest" else [])
    sources.append(question["q"])  # numbers the user gave ("last 90 days") are not invented
    g = grounding(result["answer"] or "", sources) if result["answer"] else {
        "numbers": 0, "matched": 0, "share": 0.0, "unmatched": [], "grounded": False}
    return {
        "calls": len(calls),
        "valid_calls": sum(1 for c in calls if not c["invalid"]),
        "ok_calls": sum(1 for c in calls if c["ok"]),
        "fitting_tool": any(c["name"] in question["tools"] and c["ok"] for c in calls),
        "correct": correct(result["answer"] or "", question),
        **g,
    }


def summarize(model: str, results: List[Dict[str, Any]]) -> Dict[str, Any]:
    calls = sum(r["score"]["calls"] for r in results)
    ok = sum(r["score"]["ok_calls"] for r in results)
    times = [r["seconds"] for r in results]
    digest = all(r.get("mode") == "digest" for r in results if r.get("answer"))
    return {
        "model": model,
        "mode": "digest" if digest else "tools",
        "questions": len(results),
        "answered": sum(1 for r in results if r["answer"]),
        "tool_calls": calls,
        "tool_ok": ok,
        "fitting_tool": sum(1 for r in results if r["score"]["fitting_tool"]),
        "grounded": sum(1 for r in results if r["score"]["grounded"]),
        "correct": sum(1 for r in results if r["score"]["correct"]),
        "median_s": round(statistics.median(times), 1) if times else None,
        "median_first_token_s": round(statistics.median(
            [r["first_token_s"] for r in results if r["first_token_s"] is not None] or [0]), 1),
        "errors": [r["error"] for r in results if r["error"]],
    }


def table(summaries: List[Dict[str, Any]]) -> str:
    lines = ["| Model | Mode | Tool success (ok/calls) | Fitting tool | Grounded answers | Correct | "
             "Median latency | Median first token |", "|---|---|---|---|---|---|---|---|"]
    for s in summaries:
        tool = "n/a (digest)" if s["mode"] == "digest" else f"{s['tool_ok']}/{s['tool_calls']}"
        fitting = "n/a" if s["mode"] == "digest" else f"{s['fitting_tool']}/{s['questions']}"
        lines.append(f"| {s['model']} | {s['mode']} | {tool} | {fitting} | {s['grounded']}/{s['questions']} | "
                     f"{s.get('correct', '?')}/{s['questions']} | {s['median_s']} s | {s['median_first_token_s']} s |")
    return "\n".join(lines)


async def run_model(client, model: str, questions, keep_alive: str, think, digest: str, log) -> Dict[str, Any]:
    from backend.src.advisor.ollama import OllamaError

    for running in await client.running():  # never two models at once
        log(f"unloading {running.get('name')} first")
        await client.unload(running.get("name"))
    results = []
    try:
        for question in questions:
            result = await ask(client, model, question, keep_alive, think)
            result["score"] = score(result, question, digest)
            s = result["score"]
            log(f"{model} | {question['id']}: {result['seconds']} s, calls "
                f"{[c['name'] + ('' if c['ok'] else '!') for c in result['calls']]}, numbers {s['matched']}/"
                f"{s['numbers']}, correct {s['correct']}{' ERROR ' + result['error'] if result['error'] else ''}")
            results.append(result)
    finally:
        try:
            await client.unload(model)
        except OllamaError:
            pass
    return {"summary": summarize(model, results), "results": results}


def _refuse_real_data_dir(data_dir: Path) -> None:
    real = (Path.home() / ".local" / "share" / "CrackedOura").resolve()
    if data_dir.resolve() == real or real in data_dir.resolve().parents:
        sys.exit("Refusing to run the eval against the real data directory. Use a synthetic one.")
    if not (data_dir / "oura_database.db").is_file():
        sys.exit(f"{data_dir} has no oura_database.db. Create one with "
                 "`python -m backend.src.devtools.synthetic_export --seed-data-dir <dir>`.")


def main(argv: Optional[List[str]] = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--data-dir", required=True, help="synthetic data dir (never the real one)")
    parser.add_argument("--models", default=",".join(DEFAULT_MODELS))
    parser.add_argument("--host", default="http://127.0.0.1:11434")
    parser.add_argument("--out", required=True, help="results JSON (merged across runs)")
    parser.add_argument("--keep-alive", default="1m")
    parser.add_argument("--think", action="store_true", help="let thinking models think (slower)")
    parser.add_argument("--questions", type=int, default=8, help="use only the first N questions")
    parser.add_argument("--max-seconds", type=float, default=300.0, help="per answer")
    parser.add_argument("--rerun", action="store_true", help="re-run models already in --out")
    parser.add_argument("--rescore", action="store_true", help="only re-score the answers saved in --out")
    args = parser.parse_args(argv)

    data_dir = Path(args.data_dir).expanduser()
    _refuse_real_data_dir(data_dir)
    os.environ["CRACKED_OURA_DATA_DIR"] = str(data_dir)  # before anything imports backend.src.database

    from backend.src.advisor import engine
    from backend.src.advisor.digest import build_digest
    from backend.src.advisor.ollama import OllamaClient

    engine.ANSWER_TIMEOUT_S = args.max_seconds
    out_path = Path(args.out)
    saved = json.loads(out_path.read_text()) if out_path.exists() else {"runs": {}}
    questions = build_questions(date.today())[: args.questions]
    digest = build_digest()
    client = OllamaClient(args.host)
    log_lines: List[str] = []

    def log(line: str) -> None:
        stamp = time.strftime("%H:%M:%S")
        print(f"[{stamp}] {line}", flush=True)
        log_lines.append(line)

    if args.rescore:
        by_id = {q["id"]: q for q in build_questions(date.today())}
        for key, run in saved["runs"].items():
            for result in run["results"]:
                result["score"] = score(result, by_id[result["id"]], run.get("digest", digest))
            run["summary"] = {**summarize(key, run["results"]), "model": key}
        out_path.write_text(json.dumps(saved, indent=1, default=str))
        print(table([r["summary"] for r in saved["runs"].values()]))
        return

    async def go():
        installed = {m.get("name") for m in await client.list_models()}
        for model in [m.strip() for m in args.models.split(",") if m.strip()]:
            key = model + (" (think)" if args.think else "")
            if model not in installed:
                log(f"skip {model}: not installed")
                continue
            if key in saved["runs"] and not args.rerun:
                log(f"skip {key}: already in {out_path}")
                continue
            log(f"--- {key}")
            run = await run_model(client, model, questions, args.keep_alive, args.think or None, digest, log)
            run["summary"]["model"] = key
            if run["summary"]["mode"] == "digest":
                run["digest"] = digest  # what the model saw, for --rescore
            saved["runs"][key] = run
            out_path.write_text(json.dumps(saved, indent=1, default=str))
            log(f"{key}: {run['summary']}")

    asyncio.run(go())
    print()
    print(table([r["summary"] for r in saved["runs"].values()]))


if __name__ == "__main__":
    main()
