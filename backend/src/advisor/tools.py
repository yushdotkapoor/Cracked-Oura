"""
The advisor's tools: small, typed, read-only lookups the model can call.

Each tool has a JSON schema (sent to Ollama), lenient argument coercion (models send "1" for 1,
a comma-separated string for a list, "hrv" for "night.average_hrv", ...) and strict validation:
anything that can't be coerced raises ToolArgError with a message written for the model.

Data comes from the shared metric catalogue (series, metric list), the data API
(`backend.src.data_api`: day and night details) and the insights engine (`backend.src.insights`).
Those two are imported lazily inside the tools, so the advisor still works (with fewer tools)
when one of them is missing or broken.

Every result is compact JSON, at most MODEL_LIMIT_BYTES for the model; `data` (for the UI's
mini chart/table) is at most UI_LIMIT_BYTES.
"""
from __future__ import annotations

import copy
import difflib
import json
import logging
import math
import re
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta
from typing import Any, Callable, Dict, List, Optional, Tuple

logger = logging.getLogger("Advisor.tools")

MODEL_LIMIT_BYTES = 4000
UI_LIMIT_BYTES = 4096
MAX_SERIES_IDS = 6
MAX_RANGE_DAYS = 3700
MAX_LIST_ROWS = 15  # rows of tables (correlations, anomalies, ...) shown to the model

CATEGORIES = ("sleep", "readiness", "activity", "night", "body", "stress")


class ToolArgError(ValueError):
    """The model called a tool with arguments we can't use. The message is shown to the model."""


class ToolFailure(RuntimeError):
    """The tool ran but has no answer (no data, feature unavailable). Shown to the model."""


@dataclass
class Param:
    name: str
    kind: str  # string | integer | date | day | metric | metrics | enum | sql
    description: str
    required: bool = False
    enum: Tuple[Any, ...] = ()
    aliases: Tuple[str, ...] = ()


@dataclass
class ToolOutput:
    payload: Any  # JSON-able, fed to the model
    summary: str  # one line for the UI
    data: Optional[Dict[str, Any]] = None  # small structure for a mini chart/table


@dataclass
class Tool:
    name: str
    description: str
    params: List[Param]
    run: Callable[..., ToolOutput]

    def schema(self) -> Dict[str, Any]:
        props = {p.name: _param_schema(p) for p in self.params}
        return {
            "type": "function",
            "function": {
                "name": self.name,
                "description": self.description,
                "parameters": {
                    "type": "object",
                    "properties": props,
                    "required": [p.name for p in self.params if p.required],
                },
            },
        }


@dataclass
class ToolResult:
    id: str
    name: str
    arguments: Dict[str, Any]
    ok: bool
    summary: str
    model_text: str
    data: Optional[Dict[str, Any]] = None
    invalid: bool = False  # bad tool name or arguments (the model's mistake)
    truncated: bool = False
    extra: Dict[str, Any] = field(default_factory=dict)


# --- JSON helpers --------------------------------------------------------------------------

def dumps(obj: Any) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"), default=_json_default)


def _json_default(value: Any) -> Any:
    if isinstance(value, (date, datetime)):
        return value.isoformat()
    if hasattr(value, "item"):  # numpy scalars
        return value.item()
    return str(value)


def _size(obj: Any) -> int:
    return len(dumps(obj).encode("utf-8"))


def _lists(node: Any, out: List[list]) -> None:
    if isinstance(node, list):
        if len(node) > 1:
            out.append(node)
        for item in node:
            _lists(item, out)
    elif isinstance(node, dict):
        for value in node.values():
            _lists(value, out)


def _shrink_lists(obj: Any, limit: int) -> Tuple[Any, bool]:
    """Halves the biggest list until the JSON fits (or nothing is left to cut)."""
    if _size(obj) <= limit:
        return obj, False
    obj = copy.deepcopy(obj)
    if isinstance(obj, dict):
        obj["truncated"] = "Output shortened to fit; ask for a narrower range or fewer metrics for more."
    for _ in range(80):
        if _size(obj) <= limit:
            break
        lists: List[list] = []
        _lists(obj, lists)
        if not lists:
            break
        # The longest list first (rows, points, effects), not the outer list of groups.
        longest = max(lists, key=lambda lst: (len(lst), _size(lst)))
        del longest[max(1, len(longest) // 2):]
    return obj, True


def fit_json(obj: Any, limit: int = MODEL_LIMIT_BYTES) -> Tuple[str, bool]:
    """Compact JSON of at most `limit` bytes; lists are shortened first, then the text is cut."""
    obj, truncated = _shrink_lists(obj, limit)
    text = dumps(obj)
    raw = text.encode("utf-8")
    if len(raw) <= limit:
        return text, truncated
    return raw[: limit - 20].decode("utf-8", "ignore") + " …[truncated]", True


def fit_data(data: Optional[Dict[str, Any]], limit: int = UI_LIMIT_BYTES) -> Optional[Dict[str, Any]]:
    """UI data shortened to fit `limit` bytes, or None when it can't be."""
    if not data:
        return None
    data, _ = _shrink_lists(data, limit)
    return data if _size(data) <= limit else None


def _clean(node: Any, decimals: int = 2) -> Any:
    """Drops None values and rounds floats, recursively."""
    if isinstance(node, dict):
        return {k: _clean(v, decimals) for k, v in node.items() if v is not None}
    if isinstance(node, list):
        return [_clean(v, decimals) for v in node]
    if isinstance(node, float):
        if math.isnan(node) or math.isinf(node):
            return None
        return round(node, decimals)
    if hasattr(node, "item") and not isinstance(node, (str, bytes)):
        return _clean(node.item(), decimals)
    if isinstance(node, (date, datetime)):
        return node.isoformat()
    return node


# --- Argument coercion ---------------------------------------------------------------------

METRIC_ALIASES = {
    "hrv": "night.average_hrv",
    "average_hrv": "night.average_hrv",
    "heart_rate_variability": "night.average_hrv",
    "rhr": "night.lowest_heart_rate",
    "resting_hr": "night.lowest_heart_rate",
    "resting_heart_rate": "night.lowest_heart_rate",
    "lowest_heart_rate": "night.lowest_heart_rate",
    "lowest_hr": "night.lowest_heart_rate",
    "heart_rate": "night.average_heart_rate",
    "average_heart_rate": "night.average_heart_rate",
    "sleep": "sleep.score",
    "sleep_score": "sleep.score",
    "readiness": "readiness.score",
    "readiness_score": "readiness.score",
    "activity": "activity.score",
    "activity_score": "activity.score",
    "steps": "activity.steps",
    "step_count": "activity.steps",
    "total_sleep": "night.total_sleep",
    "total_sleep_duration": "night.total_sleep",
    "sleep_duration": "night.total_sleep",
    "sleep_time": "night.total_sleep",
    "deep": "night.deep_sleep",
    "deep_sleep": "night.deep_sleep",
    "deep_sleep_duration": "night.deep_sleep",
    "rem": "night.rem_sleep",
    "rem_sleep": "night.rem_sleep",
    "rem_sleep_duration": "night.rem_sleep",
    "light_sleep": "night.light_sleep",
    "efficiency": "night.efficiency",
    "sleep_efficiency": "night.efficiency",
    "latency": "night.latency",
    "sleep_latency": "night.latency",
    "temperature": "readiness.temperature_deviation",
    "temp": "readiness.temperature_deviation",
    "temperature_deviation": "readiness.temperature_deviation",
    "body_temperature": "readiness.temperature_deviation",
    "respiratory_rate": "night.average_breath",
    "breathing_rate": "night.average_breath",
    "average_breath": "night.average_breath",
    "bedtime": "night.bedtime",
    "wake_time": "night.wake_time",
    "calories": "activity.active_calories",
    "active_calories": "activity.active_calories",
    "spo2": "sleep.average_spo2",
    "stress": "stress.stress_high",
    "resilience": "stress.resilience_level",
    "awake_time": "night.awake_time",
    "time_in_bed": "night.time_in_bed",
}


def _catalog():
    from backend.src import metric_catalog

    return metric_catalog


def resolve_metric(value: Any) -> str:
    catalog = _catalog().SHARED
    if not isinstance(value, str) or not value.strip():
        raise ToolArgError("Metric ids are strings like 'night.average_hrv'.")
    raw = value.strip()
    if raw in catalog:
        return raw
    key = re.sub(r"[\s\-]+", "_", raw.lower())
    # The own scores are not metric ids. Caught by prefix before the aliases, which would map
    # "own.sleep_score" or "own_scores.sleep" to Oura's score; no alias or category starts with "own".
    if key.split(".")[0].startswith("own"):
        raise ToolArgError("Own scores are not metric ids; get_day returns them under own_scores.")
    if key in catalog:
        return key
    if key in METRIC_ALIASES:
        return METRIC_ALIASES[key]
    tail = key.split(".")[-1]
    if tail in METRIC_ALIASES:
        return METRIC_ALIASES[tail]
    close = difflib.get_close_matches(key, list(catalog), n=3, cutoff=0.6)
    hint = f" Did you mean: {', '.join(close)}?" if close else ""
    raise ToolArgError(f"Unknown metric '{raw}'.{hint} Call list_metrics to see valid ids.")


def last_data_day() -> Optional[date]:
    rng = _catalog().data_range()
    return rng[1] if rng else None


_DATE_RE = re.compile(r"^(\d{4})[-/](\d{1,2})[-/](\d{1,2})")


def parse_date(value: Any, name: str, allow_latest: bool = False) -> date:
    if isinstance(value, datetime):
        return value.date()
    if isinstance(value, date):
        return value
    if not isinstance(value, str):
        raise ToolArgError(f"'{name}' must be a date string like 2026-11-30.")
    text = value.strip().lower()
    today = date.today()
    if text == "today":
        return today
    if text == "yesterday":
        return today - timedelta(days=1)
    if text in ("latest", "last", "last night", "most recent", "recent"):
        if not allow_latest:
            raise ToolArgError(f"'{name}' must be a date like 2026-11-30.")
        return last_data_day() or today
    match = _DATE_RE.match(text)
    if match:
        try:
            return date(int(match.group(1)), int(match.group(2)), int(match.group(3)))
        except ValueError:
            pass
    hint = " or 'latest'" if allow_latest else ""
    raise ToolArgError(f"'{name}' must be a date like 2026-11-30{hint}, got {value!r}.")


def _as_list(value: Any) -> List[Any]:
    if isinstance(value, list):
        return value
    if isinstance(value, tuple):
        return list(value)
    if isinstance(value, str):
        text = value.strip()
        if text.startswith("["):
            try:
                parsed = json.loads(text)
                if isinstance(parsed, list):
                    return parsed
            except ValueError:
                pass
        return [part for part in re.split(r"[,\s]+", text) if part]
    return [value]


def _coerce(param: Param, value: Any) -> Any:
    kind = param.kind
    if kind in ("string", "sql"):
        if isinstance(value, (dict, list)):
            raise ToolArgError(f"'{param.name}' must be a string.")
        return str(value).strip()
    if kind == "integer":
        if isinstance(value, bool):
            value = int(value)
        try:
            number = float(value)
        except (TypeError, ValueError):
            raise ToolArgError(f"'{param.name}' must be a whole number.") from None
        if not number.is_integer():
            raise ToolArgError(f"'{param.name}' must be a whole number.")
        number = int(number)
        if param.enum and number not in param.enum:
            raise ToolArgError(f"'{param.name}' must be one of {list(param.enum)}.")
        return number
    if kind == "enum":
        text = str(value).strip().lower()
        text = {"daily": "day", "weekly": "week", "monthly": "month", "days": "day",
                "weeks": "week", "months": "month"}.get(text, text)
        if text not in param.enum:
            raise ToolArgError(f"'{param.name}' must be one of {list(param.enum)}, got {value!r}.")
        return text
    if kind == "date":
        return parse_date(value, param.name)
    if kind == "day":
        return parse_date(value, param.name, allow_latest=True)
    if kind == "metric":
        if isinstance(value, list) and len(value) == 1:
            value = value[0]
        return resolve_metric(value)
    if kind == "metrics":
        ids = list(dict.fromkeys(resolve_metric(v) for v in _as_list(value)))
        if not ids:
            raise ToolArgError(f"'{param.name}' needs at least one metric id.")
        if len(ids) > MAX_SERIES_IDS:
            raise ToolArgError(f"'{param.name}' takes at most {MAX_SERIES_IDS} metrics per call.")
        return ids
    raise ToolArgError(f"Unsupported parameter type for '{param.name}'.")


def validate(tool: Tool, raw: Any) -> Dict[str, Any]:
    """Coerced keyword arguments for `tool.run`, or ToolArgError."""
    if raw is None or raw == "":
        raw = {}
    if isinstance(raw, str):
        try:
            raw = json.loads(raw)
        except ValueError:
            raise ToolArgError("Arguments must be a JSON object.") from None
    if not isinstance(raw, dict):
        raise ToolArgError("Arguments must be a JSON object.")
    args: Dict[str, Any] = {}
    for param in tool.params:
        value = None
        for key in (param.name, *param.aliases):
            if raw.get(key) not in (None, "", []):
                value = raw[key]
                break
        if value is None:
            if param.required:
                raise ToolArgError(f"Missing required argument '{param.name}'.")
            continue
        args[param.name] = _coerce(param, value)
    return args


def _param_schema(param: Param) -> Dict[str, Any]:
    if param.kind == "integer":
        schema: Dict[str, Any] = {"type": "integer"}
    elif param.kind == "metrics":
        schema = {"type": "array", "items": {"type": "string"}}
    else:
        schema = {"type": "string"}
    if param.enum:
        schema["enum"] = list(param.enum)
    schema["description"] = param.description
    return schema


def describe_args(tool: Tool) -> str:
    parts = []
    for p in tool.params:
        kind = {"date": "YYYY-MM-DD", "day": "YYYY-MM-DD or 'latest'", "metrics": "list of metric ids",
                "metric": "metric id", "sql": "SELECT statement"}.get(p.kind, p.kind)
        if p.enum:
            kind = " | ".join(str(e) for e in p.enum)
        parts.append(f"{p.name}{'' if p.required else '?'}: {kind}")
    return f"{tool.name}({', '.join(parts)})"


# --- Shared helpers ------------------------------------------------------------------------

def _data_range() -> Tuple[date, date]:
    rng = _catalog().data_range()
    if rng is None:
        raise ToolFailure("No health data has been imported yet.")
    return rng


def _window(start: Optional[date], end: Optional[date], default_days: int) -> Tuple[date, date]:
    first, last = _data_range()
    if end is None:
        end = last if start is None else min(last, start + timedelta(days=default_days - 1))
    if start is None:
        start = end - timedelta(days=default_days - 1)
        if start < first <= end:
            start = first  # don't report a window wider than the data
    if start > end:
        raise ToolArgError("'start' must be on or before 'end'.")
    if (end - start).days + 1 > MAX_RANGE_DAYS:
        raise ToolArgError(f"The date range is too long (max {MAX_RANGE_DAYS} days).")
    return start, end


def _module(name: str):
    try:
        if name == "data_api":
            from backend.src import data_api as module
        else:
            from backend.src import insights as module
    except ImportError as e:
        raise ToolFailure("This lookup isn't available in this version of the app.") from e
    return module


def _call(module_name: str, fn_name: str, *args, **kwargs) -> Any:
    fn = getattr(_module(module_name), fn_name, None)
    if not callable(fn):
        raise ToolFailure("This lookup isn't available in this version of the app.")
    try:
        return fn(*args, **kwargs)
    except (ToolArgError, ToolFailure):
        raise
    except Exception as e:
        status = getattr(e, "status_code", None)
        detail = str(getattr(e, "detail", "") or e)[:300]
        if status == 404 or isinstance(e, LookupError):
            raise ToolFailure(detail or "No data found for that request.") from e
        if status == 400 or isinstance(e, ValueError):
            raise ToolArgError(detail or "Invalid arguments.") from e
        raise


def _round(value: Any, decimals: int) -> Any:
    if value is None:
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return value
    if math.isnan(number) or math.isinf(number):
        return None
    return int(round(number)) if decimals <= 0 else round(number, decimals)


def _clock(metric, hours: Optional[float]) -> Optional[str]:
    """Time-of-day metrics (hours after 18:00 or midnight) as HH:MM."""
    if hours is None or (isinstance(hours, float) and math.isnan(hours)):
        return None
    origin = 18 if metric.id == "night.bedtime" else 0
    minutes = int(round((origin + hours) * 60)) % (24 * 60)
    return f"{minutes // 60:02d}:{minutes % 60:02d}"


def _fmt(metric, value: Any, extra_decimals: int = 0) -> Any:
    if metric.kind == "time_of_day":
        return _clock(metric, value)
    return _round(value, metric.decimals + extra_decimals)


def _metric_meta(metric_id: str) -> Dict[str, Any]:
    m = _catalog().CATALOG[metric_id]
    meta = {"label": m.label}
    if m.unit:
        meta["unit"] = m.unit
    if m.kind == "time_of_day":
        meta["unit"] = "clock time"
    return meta


# --- Tools -------------------------------------------------------------------------------

def t_list_metrics(category: Optional[str] = None) -> ToolOutput:
    mc = _catalog()
    rng = mc.data_range()
    groups: Dict[str, List[str]] = {}
    for m in mc.SHARED.values():
        if category and m.category != category:
            continue
        unit = "clock time" if m.kind == "time_of_day" else m.unit
        groups.setdefault(m.category, []).append(f"{m.id}: {m.label}" + (f" [{unit}]" if unit else ""))
    payload = {
        "data_range": {"first": rng[0].isoformat(), "last": rng[1].isoformat()} if rng else None,
        "metrics": groups,
    }
    count = sum(len(v) for v in groups.values())
    return ToolOutput(payload, f"{count} metrics" + (f" in {category}" if category else ""))


def _period_start(day: date, agg: str) -> date:
    if agg == "week":
        return day - timedelta(days=day.weekday())
    if agg == "month":
        return day.replace(day=1)
    return day


def _stats(metric, series) -> Dict[str, Any]:
    values = series.dropna()
    if values.empty:
        return {"n": 0}
    stats: Dict[str, Any] = {
        "n": int(values.size),
        "mean": _fmt(metric, float(values.mean()), 1),
        "median": _fmt(metric, float(values.median()), 1),
        "min": {"t": values.idxmin().isoformat(), "v": _fmt(metric, float(values.min()))},
        "max": {"t": values.idxmax().isoformat(), "v": _fmt(metric, float(values.max()))},
        "first": {"t": values.index[0].isoformat(), "v": _fmt(metric, float(values.iloc[0]))},
        "last": {"t": values.index[-1].isoformat(), "v": _fmt(metric, float(values.iloc[-1]))},
    }
    if values.size >= 6:
        half = values.size // 2
        stats["first_half_mean"] = _fmt(metric, float(values.iloc[:half].mean()), 1)
        stats["second_half_mean"] = _fmt(metric, float(values.iloc[half:].mean()), 1)
        x = [d.toordinal() for d in values.index]
        mean_x = sum(x) / len(x)
        mean_y = float(values.mean())
        sxx = sum((xi - mean_x) ** 2 for xi in x)
        if sxx > 0:
            slope = sum((xi - mean_x) * (yi - mean_y) for xi, yi in zip(x, values.tolist())) / sxx
            if metric.kind == "time_of_day":
                stats["trend_min_per_week"] = _round(slope * 7 * 60, 1)
            else:
                stats["trend_per_week"] = _round(slope * 7, metric.decimals + 2)
    return stats


def t_get_metric_series(metric_ids: List[str], start: Optional[date] = None, end: Optional[date] = None,
                        agg: str = "day") -> ToolOutput:
    mc = _catalog()
    start, end = _window(start, end, 30)
    df = mc.load_daily(metric_ids, start, end)

    def build(level: str, with_values: bool) -> Dict[str, Any]:
        metrics: Dict[str, Any] = {}
        for mid in metric_ids:
            m = mc.CATALOG[mid]
            col = df[mid]
            block = {**_metric_meta(mid), **_stats(m, col)}
            if with_values:
                if level == "day":
                    points = col.dropna()
                else:  # a partial first period is labelled with the range's first day
                    points = col.groupby([max(start, _period_start(d, level)) for d in col.index]).mean().dropna()
                block["values"] = {d.isoformat(): _fmt(m, float(v)) for d, v in points.items()}
            metrics[mid] = block
        out: Dict[str, Any] = {"start": start.isoformat(), "end": end.isoformat(), "agg": level,
                               "metrics": metrics}
        if level != agg:
            out["note"] = (f"Too many points for daily values; showing {level}ly means "
                           "(keyed by the first day of each period). Ask for a shorter range for daily values.")
        if not with_values:
            out["note"] = "Too many points to list values; statistics only. Ask for a shorter range."
        return out

    # Daily values if they fit, else coarser means, else statistics only.
    levels = ["day", "week", "month"]
    attempts = [(level, True) for level in levels[levels.index(agg):]] + [(agg, False)]
    for level, with_values in attempts:
        payload = build(level, with_values)
        if _size(payload) <= MODEL_LIMIT_BYTES:
            break

    present = {mid: int(df[mid].notna().sum()) for mid in metric_ids}
    if not any(present.values()):
        payload["note"] = "No data for these metrics in this range."
    labels = ", ".join(mc.CATALOG[mid].label for mid in metric_ids)
    summary = f"{labels}: {start.isoformat()} to {end.isoformat()} ({max(present.values())} days with data)"
    ui_series = []
    for mid in metric_ids:
        m = mc.CATALOG[mid]
        col = df[mid]
        if agg != "day":
            col = col.groupby([max(start, _period_start(d, agg)) for d in col.index]).mean()
        ui_series.append({"id": mid, "label": m.label, "unit": m.unit,
                          "points": [{"t": d.isoformat(), "v": _round(v, m.decimals)}
                                     for d, v in col.items()]})
    data = _fit_series_ui({"kind": "series", "agg": agg, "series": ui_series})
    return ToolOutput(payload, summary, data)


def _fit_series_ui(data: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    """Downsamples the points (every k-th) until the series fit the UI limit."""
    step = 1
    original = [s["points"] for s in data["series"]]
    while _size(data) > UI_LIMIT_BYTES and step < 400:
        step *= 2
        for s, pts in zip(data["series"], original):
            s["points"] = pts[::step]
        data["step"] = step
    return data if _size(data) <= UI_LIMIT_BYTES else None


_SECONDS_TO = {
    "total_sleep_s": ("total_sleep_h", 3600, 2),
    "deep_s": ("deep_h", 3600, 2),
    "rem_s": ("rem_h", 3600, 2),
    "light_s": ("light_h", 3600, 2),
    "awake_s": ("awake_min", 60, 0),
    "time_in_bed_s": ("time_in_bed_h", 3600, 2),
    "latency_s": ("latency_min", 60, 0),
}


def _human_durations(block: Optional[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    if not isinstance(block, dict):
        return block
    out = {}
    for key, value in block.items():
        if key in _SECONDS_TO and isinstance(value, (int, float)):
            new_key, divisor, decimals = _SECONDS_TO[key]
            out[new_key] = _round(value / divisor, decimals)
        else:
            out[key] = value
    return out


def _hhmm(stamp: Any) -> Any:
    if isinstance(stamp, str) and len(stamp) >= 16 and stamp[10] == "T":
        return stamp[11:16]
    return stamp


def _label_key(metric) -> str:
    unit = "clock time" if metric.kind == "time_of_day" else metric.unit
    return f"{metric.label} [{unit}]" if unit else metric.label


def _contributors(block: Any) -> Any:
    if isinstance(block, list):
        return {c.get("key") or c.get("label"): c.get("value") for c in block if isinstance(c, dict)}
    return block


OWN_SCORES_NOTE = "computed by this app from ring data; not Oura's score and not on Oura's scale"


def _own_scores(block: Any) -> Optional[Dict[str, Any]]:
    """get_day's own_scores for the model, with its note; None when no component is shown."""
    if not isinstance(block, dict):
        return None
    own = {kind: {**{k: v for k, v in entry.items() if k not in ("id", "contributors")},
                  # A weight-0 contributor's label ends "(not counted)" (own_scores.component); keep that mark.
                  "contributors": {c.get("key") + (" (not counted)" if str(c.get("label")).endswith(" (not counted)")
                                                   else ""): c.get("score")
                                   for c in entry.get("contributors") or [] if isinstance(c, dict)}}
           for kind, entry in block.items() if kind != "version" and isinstance(entry, dict)}
    return {"note": OWN_SCORES_NOTE, **own} if own else None


def t_get_day(day: date) -> ToolOutput:
    result = _call("data_api", "get_day", day.isoformat())
    if not isinstance(result, dict):
        raise ToolFailure("No data for that day.")
    scores = {}
    for name, block in (result.get("scores") or {}).items():
        if isinstance(block, dict):
            scores[name] = {**block, "contributors": _contributors(block.get("contributors"))}
    metrics = {}
    for mid, value in (result.get("metrics") or {}).items():  # get_day's metrics hold shared ids only
        m = _catalog().CATALOG.get(mid)
        # Scores and their contributors are already under "scores".
        if value is None or (m is not None and (m.json_key or m.id.endswith(".score"))):
            continue
        # Keyed by label and unit: models read "Resting heart rate (lowest) [bpm]" more reliably
        # than an id like night.lowest_heart_rate.
        metrics[_label_key(m) if m else mid] = _fmt(m, value) if m else value
    night = _human_durations(result.get("night"))
    if isinstance(night, dict):
        night = {k: (_hhmm(v) if k.startswith("bedtime") else v) for k, v in night.items() if k != "session_id"}

    def tags(items):
        return [{"label": t.get("label") or t.get("code"), "start_time": t.get("start_time")}
                for t in items or [] if isinstance(t, dict)]

    payload = _clean({
        "day": result.get("day"),
        "prev_day": result.get("prev_day"),
        "next_day": result.get("next_day"),
        "scores": scores,
        "own_scores": _own_scores(result.get("own_scores")),
        "metrics": metrics,
        "night": night,
        "tags_logged_this_day": tags(result.get("tags")),
        "tags_affecting_last_night": tags(result.get("night_tags")),
        "workouts": [{k: w.get(k) for k in ("activity", "intensity", "start_time", "end_time", "calories")}
                     for w in result.get("workouts") or [] if isinstance(w, dict)],
        "resilience": result.get("resilience"),
    })
    score_text = ", ".join(f"{k} {v.get('score')}" for k, v in scores.items()
                           if isinstance(v, dict) and v.get("score") is not None)
    own = payload.get("own_scores") or {}
    own_text = ", ".join(f"own {k} {v['score']}" for k, v in own.items() if isinstance(v, dict) and "score" in v)
    summary = f"{payload.get('day', day.isoformat())}: " + (", ".join(t for t in (score_text, own_text) if t)
                                                            or "no scores")
    data = {"kind": "day", "day": payload.get("day"),
            "scores": {k: v.get("score") for k, v in scores.items() if isinstance(v, dict)}}
    if own:
        data["own_scores"] = {k: v.get("score") for k, v in own.items() if isinstance(v, dict)}
    return ToolOutput(payload, summary, data)


def _segments(hypnogram: List[Dict[str, Any]]) -> List[list]:
    segments: List[list] = []
    times: List[Optional[datetime]] = []
    for point in hypnogram or []:
        if not isinstance(point, dict):
            continue
        stage, stamp = point.get("stage"), point.get("t")
        try:
            moment = datetime.fromisoformat(str(stamp)[:19])
        except ValueError:
            continue
        if segments and segments[-1][1] == stage:
            continue
        segments.append([moment.strftime("%H:%M"), stage])
        times.append(moment)
    if hypnogram:
        try:
            end = datetime.fromisoformat(str(hypnogram[-1].get("t"))[:19]) + timedelta(minutes=5)
        except (ValueError, AttributeError):
            end = None
    else:
        end = None
    for i, seg in enumerate(segments):
        nxt = times[i + 1] if i + 1 < len(times) else end
        if nxt is not None:
            seg.append(int((nxt - times[i]).total_seconds() // 60))
    return segments


def _hourly(points: List[Dict[str, Any]]) -> Dict[str, Any]:
    buckets: Dict[str, List[float]] = {}
    for point in points or []:
        if not isinstance(point, dict) or point.get("v") is None:
            continue
        stamp = str(point.get("t"))
        if len(stamp) < 13:
            continue
        buckets.setdefault(stamp[11:13] + ":00", []).append(float(point["v"]))
    return {hour: _round(sum(v) / len(v), 0) for hour, v in buckets.items()}


def t_get_night(day: date) -> ToolOutput:
    result = _call("data_api", "get_night", day.isoformat())
    sessions = result.get("sessions") if isinstance(result, dict) else None
    if not sessions:
        raise ToolFailure("No sleep recorded for that night.")
    out_sessions = []
    main_segments: List[list] = []
    for s in sessions:
        if not isinstance(s, dict):
            continue
        block = {
            "type": s.get("type"),
            "is_main": s.get("is_main"),
            "bedtime_start": s.get("bedtime_start"),
            "bedtime_end": s.get("bedtime_end"),
            "summary": _human_durations(s.get("summary")),
        }
        if s.get("is_main") or len(sessions) == 1:
            segs = _segments(s.get("hypnogram") or [])
            main_segments = segs
            block["stages"] = segs
            block["stages_format"] = "[start HH:MM, stage, minutes]"
            block["heart_rate_hourly_bpm"] = _hourly(s.get("heart_rate") or [])
            block["hrv_hourly_ms"] = _hourly(s.get("hrv") or [])
        out_sessions.append(block)
    payload = _clean({"day": result.get("day"), "prev_day": result.get("prev_day"),
                      "next_day": result.get("next_day"), "sessions": out_sessions})
    main = next((s for s in out_sessions if s.get("is_main")), out_sessions[0] if out_sessions else {})
    total = (main.get("summary") or {}).get("total_sleep_h")
    summary = f"Night of {result.get('day', day.isoformat())}: {len(out_sessions)} session(s)"
    if total is not None:
        summary += f", {total} h asleep"
    data = {"kind": "night", "day": result.get("day"), "stages": main_segments}
    return ToolOutput(payload, summary, data)


def _table(rows: List[Dict[str, Any]], columns: List[str], title: str) -> Dict[str, Any]:
    return {"kind": "table", "title": title, "columns": columns,
            "rows": [[r.get(c) for c in columns] for r in rows]}


BASELINE_FIELDS = ("id", "label", "unit", "value", "baseline", "low", "high", "z", "status", "good")


def t_get_baselines(day: date, metric_ids: Optional[List[str]] = None) -> ToolOutput:
    result = _call("insights", "baselines", day, ids=metric_ids or None)
    rows = [r for r in (result or {}).get("metrics", []) if isinstance(r, dict)]
    payload = _clean({"day": result.get("day"), "window_days": result.get("window_days"),
                      "how": "baseline = median of the previous 28 days; low/high = typical range "
                             "(25th-75th percentile); z = robust z-score",
                      "metrics": [{k: r.get(k) for k in BASELINE_FIELDS} for r in rows]})
    unusual = [r.get("label") for r in rows if r.get("status") in ("above", "below")]
    summary = f"Baselines for {result.get('day', day.isoformat())}: " + (
        f"unusual: {', '.join(map(str, unusual))}" if unusual else "all within the usual range")
    data = _table(_clean(rows), ["label", "value", "baseline", "low", "high", "status"], "Baselines")
    return ToolOutput(payload, summary, data)


def t_find_correlations(target: str, lag: int = 0) -> ToolOutput:
    first, last = _data_range()
    start = max(first, last - timedelta(days=364))
    result = _call("insights", "correlations", target, start, last, lag=lag)
    rows = [r for r in (result or {}).get("results", []) if isinstance(r, dict)]
    shown = rows[:MAX_LIST_ROWS]
    payload = _clean({
        "target": result.get("target", target), "lag": result.get("lag", lag),
        "window": {"start": start.isoformat(), "end": last.isoformat()},
        "n_days": result.get("n_days"),
        "how": "Spearman rho with 95% CI; derived = part of the same score (not an independent finding)",
        "results": [{k: r.get(k) for k in ("id", "label", "rho", "n", "ci_low", "ci_high", "p", "strength",
                                           "derived")} for r in shown],
        "more_results": max(0, len(rows) - len(shown)) or None,
    })
    label = _catalog().CATALOG.get(target)
    top = next((r for r in rows if not r.get("derived")), None)
    summary = f"Correlations with {label.label if label else target}"
    if top:
        summary += f": strongest {top.get('label')} (rho {_round(top.get('rho'), 2)})"
    data = _table(_clean(shown), ["label", "rho", "n", "strength", "derived"], "Correlations")
    return ToolOutput(payload, summary, data)


def t_tag_impact(start: Optional[date] = None, end: Optional[date] = None) -> ToolOutput:
    start, end = _window(start, end, 365)
    result = _call("insights", "tag_impact", start, end)
    tags = [t for t in (result or {}).get("tags", []) if isinstance(t, dict)]
    out_tags = []
    rows = []
    for tag in tags[:8]:
        effects = [e for e in tag.get("effects", []) if isinstance(e, dict)][:4]
        out_tags.append({"label": tag.get("label"), "count": tag.get("count"),
                         "effects": [{"metric": e.get("label"), "id": e.get("id"), "unit": e.get("unit") or None,
                                      "with": e.get("with_mean"), "without": e.get("without_mean"),
                                      "diff": e.get("diff"), "pct": e.get("pct"),
                                      "ci": [e.get("ci_low"), e.get("ci_high")],
                                      "n_with": e.get("n_with"), "confidence": e.get("confidence"),
                                      "good": e.get("good")} for e in effects]})
        for e in effects[:3]:
            rows.append({"tag": tag.get("label"), "metric": e.get("label"), "diff": e.get("diff"),
                         "pct": e.get("pct"), "confidence": e.get("confidence")})
    payload = _clean({"window": {"start": start.isoformat(), "end": end.isoformat()},
                      "how": "with = mean on days affected by the tag, without = mean on other days; "
                             "diff = with - without; pct = % change; ci = 95% CI of diff; effects sorted "
                             "by effect size (strongest first)",
                      "tags": out_tags})
    summary = f"Tag impact for {len(tags)} tag(s)" if tags else "No tag was logged often enough (3+ times)"
    data = _table(_clean(rows), ["tag", "metric", "diff", "pct", "confidence"], "Tag impact")
    return ToolOutput(payload, summary, data)


def t_compare_periods(a_start: date, a_end: date, b_start: date, b_end: date,
                      metric_ids: Optional[List[str]] = None) -> ToolOutput:
    for s, e, name in ((a_start, a_end, "a"), (b_start, b_end, "b")):
        if s > e:
            raise ToolArgError(f"'{name}_start' must be on or before '{name}_end'.")
    result = _call("insights", "compare", a_start, a_end, b_start, b_end, ids=metric_ids or None)
    rows = [r for r in (result or {}).get("metrics", []) if isinstance(r, dict)]
    payload = _clean({
        "a": result.get("a"), "b": result.get("b"),
        "how": "diff = A mean - B mean; pct = % change of A relative to B; effect_size = Hedges' g",
        "metrics": [{k: r.get(k) for k in ("id", "label", "unit", "a_mean", "b_mean", "diff", "pct",
                                           "effect_size", "good", "a_n", "b_n")} for r in rows],
    })
    summary = f"Compared {a_start}..{a_end} with {b_start}..{b_end} ({len(rows)} metrics)"
    data = _table(_clean(rows), ["label", "a_mean", "b_mean", "diff", "pct"], "Comparison")
    return ToolOutput(payload, summary, data)


def t_find_anomalies(start: Optional[date] = None, end: Optional[date] = None) -> ToolOutput:
    start, end = _window(start, end, 60)
    result = _call("insights", "anomalies", start, end)
    anomalies = [a for a in (result or {}).get("anomalies", []) if isinstance(a, dict)]
    events = [e for e in (result or {}).get("events", []) if isinstance(e, dict)]
    anomalies.sort(key=lambda a: abs(a.get("z") or 0), reverse=True)
    payload = _clean({
        "window": {"start": start.isoformat(), "end": end.isoformat()},
        "events": events,
        "anomalies": anomalies[:MAX_LIST_ROWS],
        "more_anomalies": max(0, len(anomalies) - MAX_LIST_ROWS) or None,
    })
    summary = f"{len(events)} pattern(s), {len(anomalies)} unusual value(s) from {start} to {end}"
    data = _table(_clean(anomalies[:MAX_LIST_ROWS]), ["day", "label", "value", "baseline", "z"], "Anomalies")
    return ToolOutput(payload, summary, data)


def t_weekly_summary(week_end: Optional[date] = None) -> ToolOutput:
    result = _call("insights", "weekly_summary", week_end)
    if not isinstance(result, dict):
        raise ToolFailure("No weekly summary is available.")
    # The highlights repeat the sentences; leave them to the UI.
    payload = _clean({k: v for k, v in result.items() if k != "highlights"})
    summary = str(result.get("headline") or f"Week {result.get('week_start')} to {result.get('week_end')}")
    data = {"kind": "summary", "headline": result.get("headline"),
            "sentences": result.get("sentences") or []}
    return ToolOutput(payload, summary[:200], data)


def t_run_sql(query: str) -> ToolOutput:
    from .sql import SqlError, run_select

    try:
        result = run_select(query)
    except SqlError as e:
        hint = getattr(e, "hint", None)
        message = str(e) + (f" Schema hint: {dumps(hint)}" if hint else "")
        raise ToolArgError(message) from None
    summary = f"{result['row_count']} row(s)" + (" (capped at 200)" if result["truncated"] else "")
    data = {"kind": "table", "title": "Query result", "columns": result["columns"], "rows": result["rows"]}
    return ToolOutput(result, summary, data)


_DAY_NOTE = "Sleep, readiness and night metrics belong to the morning the user woke up."

RUN_SQL_DESCRIPTION = (
    "Escape hatch: run ONE read-only SQLite SELECT over the raw tables when no other tool fits "
    "(max 200 rows). Tables (one row per day, day = 'YYYY-MM-DD' text): "
    "sleep(day, score, contributors JSON, average_spo2, breathing_disturbance_index); "
    "readiness(day, score, temperature_deviation, contributors JSON, stress_high, recovery_high); "
    "activity(day, score, steps, active_calories, total_calories, high_activity_time, "
    "medium_activity_time, low_activity_time, sedentary_time); "
    "sleep_session(day, type ['long_sleep' = main night], start_time, end_time, total_sleep_duration, "
    "deep_sleep_duration, rem_sleep_duration, light_sleep_duration, awake_time, latency, efficiency, "
    "average_hrv, average_heart_rate, lowest_heart_rate, average_breath, restless_periods, time_in_bed); "
    "tag(start_time, end_time, tag_type_code e.g. 'tag_generic_alcohol', comment); "
    "workout(day, activity, intensity, start_time, end_time, calories, distance); "
    "resilience(day, level, sleep_recovery, daytime_recovery). "
    "All durations here are in SECONDS (divide by 3600 for hours)."
)

_TOOLS: List[Tool] = [
    Tool("list_metrics",
         "List the metric ids you can pass to the other tools (with labels and units) and the date "
         "range covered by the data.",
         [Param("category", "enum", "Only this category.", enum=CATEGORIES)],
         t_list_metrics),
    Tool("get_metric_series",
         "Values of up to 6 metrics between two dates (daily, or weekly/monthly means) plus stats: "
         "mean, median, min/max with dates, first-half vs second-half mean and the trend per week. "
         "Use it for trends, averages and 'when was X highest'. Defaults: the last 30 days, agg=day.",
         [Param("metric_ids", "metrics", "Metric ids, e.g. ['night.average_hrv', 'sleep.score'].",
                required=True, aliases=("metric_id", "metrics", "ids", "metric")),
          Param("start", "date", "First day, YYYY-MM-DD.", aliases=("start_date", "from")),
          Param("end", "date", "Last day, YYYY-MM-DD (inclusive).", aliases=("end_date", "to")),
          Param("agg", "enum", "day, week or month (means).", enum=("day", "week", "month"),
                aliases=("aggregation", "granularity"))],
         t_get_metric_series),
    Tool("get_day",
         "Everything for one day: sleep, readiness and activity scores with their contributors, key "
         "metrics, the main night's summary, tags and workouts. " + _DAY_NOTE,
         [Param("day", "day", "YYYY-MM-DD, or 'latest' for the most recent day with data.", required=True,
                aliases=("date",))],
         t_get_day),
    Tool("get_night",
         "One night in detail: sleep stages over time, hourly heart rate and HRV, and the night's "
         "summary. day = the date the user woke up.",
         [Param("day", "day", "YYYY-MM-DD (wake-up date), or 'latest'.", required=True, aliases=("date",))],
         t_get_night),
    Tool("get_baselines",
         "Compare one day with the user's personal baseline (median of the previous 28 days, typical "
         "range, robust z-score, status above/below/normal). Use it for 'was X unusual on D?' and "
         "'why was my readiness low on D?'.",
         [Param("day", "day", "YYYY-MM-DD, or 'latest'.", required=True, aliases=("date",)),
          Param("metric_ids", "metrics", "Optional metric ids (default: the key metrics).",
                aliases=("metric_id", "metrics", "ids"))],
         t_get_baselines),
    Tool("find_correlations",
         "Which metrics move together with a target metric over the last year (Spearman rho, 95% CI, "
         "n). lag=1 pairs each metric on day d with the target on day d+1 ('does X today predict the "
         "target tomorrow?').",
         [Param("target", "metric", "Target metric id, e.g. 'sleep.score'.", required=True,
                aliases=("metric", "metric_id", "target_metric")),
          Param("lag", "integer", "0 = same day (default), 1 = next day.", enum=(0, 1))],
         t_find_correlations),
    Tool("tag_impact",
         "How each logged tag (alcohol, late meal, caffeine, sauna, ...) changes sleep, readiness and "
         "other metrics: mean with vs without the tag, difference, % change, 95% CI and confidence. "
         "Default window: the last 365 days.",
         [Param("start", "date", "First day, YYYY-MM-DD.", aliases=("start_date",)),
          Param("end", "date", "Last day, YYYY-MM-DD.", aliases=("end_date",))],
         t_tag_impact),
    Tool("compare_periods",
         "Compare two date ranges, e.g. this week (A) vs last week (B): mean of each metric in A and B, "
         "difference, % change and effect size.",
         [Param("a_start", "date", "First day of period A.", required=True),
          Param("a_end", "date", "Last day of period A.", required=True),
          Param("b_start", "date", "First day of period B.", required=True),
          Param("b_end", "date", "Last day of period B.", required=True),
          Param("metric_ids", "metrics", "Optional metric ids (default: the key metrics).",
                aliases=("metric_id", "metrics", "ids"))],
         t_compare_periods),
    Tool("find_anomalies",
         "Unusual days (values far from the personal baseline) and multi-day patterns such as possible "
         "illness (raised temperature with low HRV or high resting heart rate) and poor or great "
         "recovery. Default: the last 60 days.",
         [Param("start", "date", "First day, YYYY-MM-DD.", aliases=("start_date",)),
          Param("end", "date", "Last day, YYYY-MM-DD.", aliases=("end_date",))],
         t_find_anomalies),
    Tool("weekly_summary",
         "A ready-made summary of one week (the 7 days ending week_end; default the latest week): "
         "headline, plain-English sentences, highlights and averages vs the previous week and baseline.",
         [Param("week_end", "date", "Last day of the week, YYYY-MM-DD.", aliases=("end", "date"))],
         t_weekly_summary),
    Tool("run_sql", RUN_SQL_DESCRIPTION,
         [Param("query", "sql", "A single SELECT statement.", required=True, aliases=("sql",))],
         t_run_sql),
]

TOOLS: Dict[str, Tool] = {t.name: t for t in _TOOLS}


def tool_specs() -> List[Dict[str, Any]]:
    return [t.schema() for t in _TOOLS]


def _jsonable_args(args: Dict[str, Any]) -> Dict[str, Any]:
    return json.loads(dumps(args))


def _error(call_id: str, name: str, arguments: Any, message: str, invalid: bool) -> ToolResult:
    args = arguments if isinstance(arguments, dict) else {"raw": str(arguments)[:500]}
    return ToolResult(id=call_id, name=name, arguments=args, ok=False, summary=message[:300],
                      model_text=fit_json({"error": message})[0], invalid=invalid)


def execute(name: str, raw_args: Any, call_id: str = "call_0") -> ToolResult:
    """Validates and runs one tool call. Never raises."""
    tool = TOOLS.get(name)
    if tool is None:
        return _error(call_id, name, raw_args,
                      f"Unknown tool '{name}'. Available tools: {', '.join(TOOLS)}.", invalid=True)
    try:
        args = validate(tool, raw_args)
    except ToolArgError as e:
        return _error(call_id, name, raw_args, f"{e} Expected: {describe_args(tool)}", invalid=True)
    shown_args = _jsonable_args(args)
    try:
        out = tool.run(**args)
    except ToolArgError as e:
        return _error(call_id, name, shown_args, f"{e} Expected: {describe_args(tool)}", invalid=True)
    except ToolFailure as e:
        return _error(call_id, name, shown_args, str(e), invalid=False)
    except Exception as e:  # a bug or a broken data module: tell the model, keep the details private
        logger.warning("Advisor tool %s failed: %s", name, type(e).__name__)
        return _error(call_id, name, shown_args,
                      f"The {name} lookup failed ({type(e).__name__}). Try another tool.", invalid=False)
    text, truncated = fit_json(out.payload)
    return ToolResult(id=call_id, name=name, arguments=shown_args, ok=True, summary=out.summary[:300],
                      model_text=text, data=fit_data(out.data), truncated=truncated)
