"""
Realistic synthetic Oura export for development and tests. No real data.

    python -m backend.src.devtools.synthetic_export --days 240 --out /path/export.zip
    python -m backend.src.devtools.synthetic_export --days 240 --seed-data-dir /path/devdata

The second form also ingests the export into a fresh database in that data dir, so a dev
server started with CRACKED_OURA_DATA_DIR=/path/devdata has a populated dashboard.

The data has planted, known effects so the insights engine has something real to find:
- alcohol tag (evening)    -> that night: HRV -18%, lowest/avg HR +5, deep sleep -20%,
                              sleep score ~-7, next-day readiness ~-9
- late_meal tag            -> latency +12 min, lowest HR +3, sleep score ~-4
- hard workout             -> that night deep sleep +8%, next-day readiness ~-3
- two illness episodes     -> 4 days of temperature deviation +0.6..1.0 C, RHR +7, HRV -25%
- weekends                 -> bedtime ~50 min later, fewer steps on Sundays
- slow trend               -> HRV improves ~8 ms over the whole period
- steps <-> activity score, total sleep <-> sleep score (strong positive)
The 30-s movement classes and the per-minute MET come from a second random stream (default_rng([seed, 1])), so
every other column is byte-identical to the export before they were added.
Use KNOWN_EFFECTS to assert against in tests.
"""
from __future__ import annotations

import argparse
import io
import json
import math
import os
import zipfile
from dataclasses import dataclass, field
from datetime import date, datetime, time, timedelta, timezone
from typing import Dict, List, Optional

import numpy as np

TZ = timezone(timedelta(hours=-5))

KNOWN_EFFECTS = {
    "alcohol": {"tag_type_code": "tag_generic_alcohol", "hrv_pct": -0.18, "hr_bpm": 5, "deep_pct": -0.20},
    "late_meal": {"tag_type_code": "tag_generic_late_meal", "latency_min": 12, "hr_bpm": 3},
    "hard_workout": {"deep_pct": 0.08},
    "illness": {"temp_dev": (0.6, 1.0), "rhr_bpm": 7, "hrv_pct": -0.25, "days": 4},
    "weekend_bedtime_min": 50,
    "hrv_trend_ms": 8,
}

TAG_CODES = {
    "alcohol": "tag_generic_alcohol",
    "late_meal": "tag_generic_late_meal",
    "caffeine": "tag_generic_caffeine",
    "sauna": "tag_generic_sauna",
}


def _clip(x: float, lo: float = 0, hi: float = 100) -> float:
    return float(max(lo, min(hi, x)))


def _iso(dt: datetime) -> str:
    return dt.isoformat(timespec="seconds")


def _iso_utc(dt: datetime) -> str:
    """Like real exports, the high-frequency files carry UTC timestamps (sleep sessions are local)."""
    return dt.astimezone(timezone.utc).isoformat(timespec="seconds")


def _json_cell(value) -> str:
    """JSON in a ';' CSV cell, quoted the way Oura's export does (inner quotes doubled)."""
    text = json.dumps(value, separators=(", ", ": "))
    return '"' + text.replace('"', '""') + '"'


def _csv(header: List[str], rows: List[List]) -> str:
    def cell(v):
        if v is None:
            return ""
        if isinstance(v, bool):
            return "true" if v else "false"
        if isinstance(v, float):
            return f"{v:.4g}" if abs(v) < 1e5 else f"{v:.0f}"
        return str(v)

    lines = [";".join(header)]
    lines += [";".join(cell(v) for v in row) for row in rows]
    return "\n".join(lines) + "\n"


@dataclass
class Night:
    day: date  # the day you wake up (Oura's convention)
    bedtime_start: datetime
    bedtime_end: datetime
    phases: str  # 5-min hypnogram: 1 deep, 2 light, 3 REM, 4 awake
    hr: List[Optional[float]]
    hrv: List[Optional[float]]
    latency_s: int
    lowest_hr: int
    avg_hr: float
    avg_hrv: float
    deep_s: int
    rem_s: int
    light_s: int
    awake_s: int
    total_s: int
    efficiency: int
    restless: int
    avg_breath: float


@dataclass
class DayState:
    day: date
    tags: List[str] = field(default_factory=list)  # tags logged the evening before this night
    workout: Optional[str] = None  # intensity of a workout on this day
    ill: bool = False


def _hypnogram(rng: np.random.Generator, n_slots: int, latency_slots: int, deep_factor: float) -> str:
    """~90-minute cycles: deep early in the night, REM later, short awakenings."""
    out = ["4"] * latency_slots
    i = latency_slots
    cycle = 0
    while i < n_slots:
        cycle_len = int(rng.integers(16, 21))  # 80-105 minutes
        frac = i / max(n_slots, 1)
        deep_len = max(0, int(round((6 - 4.5 * frac) * deep_factor + rng.normal(0, 1))))
        rem_len = max(1, int(round(2 + 5 * frac + rng.normal(0, 1))))
        light_len = max(2, cycle_len - deep_len - rem_len)
        seq = ["2"] * (light_len // 2) + ["1"] * deep_len + ["2"] * (light_len - light_len // 2) + ["3"] * rem_len
        if rng.random() < 0.35 + 0.2 * frac:
            seq.append("4")
        out.extend(seq)
        i = len(out)
        cycle += 1
    out = out[:n_slots]
    out[-1] = "4"
    return "".join(out)


# Per 5-min hypnogram character: the chance a 30-s slot moves, and the moving classes' weights (2, 3, 4).
_MOVE_CHANCE = {"1": 0.03, "2": 0.10, "3": 0.12, "4": 0.60}
_MOVE_CLASSES = (["2", "3", "4"], [0.6, 0.3, 0.1])


def _movement(rng: np.random.Generator, phases: str) -> str:
    """movement_30_sec: 10 classes per hypnogram character, '1' still, '2'-'4' moving."""
    out = []
    for phase in phases:
        moving = rng.random(10) < _MOVE_CHANCE[phase]
        classes = rng.choice(_MOVE_CLASSES[0], size=10, p=_MOVE_CLASSES[1])
        out.extend(c if m else "1" for m, c in zip(moving, classes))
    return "".join(out)


def _met(rng: np.random.Generator, workout: Optional[str]) -> List[float]:
    """1440 per-minute MET values from local midnight: rest at night, light by day, the workout at 17:30."""
    items = []
    for minute in range(1440):
        hour = minute / 60
        if hour < 7 or hour >= 23:
            met = 0.9 + 0.1 * rng.random()
        elif workout and 17.5 <= hour < 18.5:
            met = {"easy": 4.0, "moderate": 6.0, "hard": 8.5}[workout] + rng.normal(0, 0.5)
        else:
            met = 1.2 + rng.gamma(1.5, 0.4)
        items.append(round(float(met), 1))
    return items


def _night(rng: np.random.Generator, st: DayState, idx: int, n_days: int) -> Night:
    wake_day = st.day
    weekend_night = (wake_day - timedelta(days=1)).weekday() in (4, 5)  # Fri/Sat nights
    bed_min = 23 * 60 + rng.normal(0, 20) + (KNOWN_EFFECTS["weekend_bedtime_min"] if weekend_night else 0)
    if "alcohol" in st.tags:
        bed_min += 25
    bedtime_start = datetime.combine(wake_day - timedelta(days=1), time(0, 0), TZ) + timedelta(minutes=bed_min)
    in_bed_min = rng.normal(470, 35) - (20 if "alcohol" in st.tags else 0)
    in_bed_slots = int(_clip(in_bed_min, 330, 590) // 5)
    bedtime_end = bedtime_start + timedelta(minutes=in_bed_slots * 5)

    latency_min = max(2.0, rng.normal(12, 5) + (KNOWN_EFFECTS["late_meal"]["latency_min"] if "late_meal" in st.tags else 0)
                      + (6 if "caffeine" in st.tags else 0))
    latency_slots = int(round(latency_min / 5))

    deep_factor = 1.0
    if "alcohol" in st.tags:
        deep_factor *= 1 + KNOWN_EFFECTS["alcohol"]["deep_pct"]
    if st.workout == "hard":
        deep_factor *= 1 + KNOWN_EFFECTS["hard_workout"]["deep_pct"]
    if st.ill:
        deep_factor *= 0.9
    phases = _hypnogram(rng, in_bed_slots, latency_slots, deep_factor)

    trend = KNOWN_EFFECTS["hrv_trend_ms"] * idx / max(n_days - 1, 1)
    base_hrv = 48 + trend + rng.normal(0, 4)
    base_low_hr = 49 + rng.normal(0, 1.5)
    if "alcohol" in st.tags:
        base_hrv *= 1 + KNOWN_EFFECTS["alcohol"]["hrv_pct"]
        base_low_hr += KNOWN_EFFECTS["alcohol"]["hr_bpm"]
    if "late_meal" in st.tags:
        base_low_hr += KNOWN_EFFECTS["late_meal"]["hr_bpm"]
    if st.ill:
        base_hrv *= 1 + KNOWN_EFFECTS["illness"]["hrv_pct"]
        base_low_hr += KNOWN_EFFECTS["illness"]["rhr_bpm"]

    hr, hrv = [], []
    for s in range(in_bed_slots):
        x = s / max(in_bed_slots - 1, 1)
        dip = math.sin(math.pi * min(1.0, x * 1.4)) if x < 0.72 else 0.85 - (x - 0.72)
        phase = phases[s]
        h = base_low_hr + 12 * (1 - dip) + (6 if phase == "4" else 2 if phase == "3" else 0) + rng.normal(0, 1)
        v = base_hrv * (0.75 + 0.45 * dip) + (-8 if phase == "4" else 4 if phase == "1" else 0) + rng.normal(0, 3)
        drop = rng.random() < 0.03 or phase == "4" and rng.random() < 0.5
        hr.append(None if drop else round(h, 1))
        hrv.append(None if drop else round(max(8.0, v), 1))

    counts = {c: phases.count(c) for c in "1234"}
    deep_s, light_s, rem_s, awake_s = (counts["1"] * 300, counts["2"] * 300, counts["3"] * 300, counts["4"] * 300)
    total_s = deep_s + light_s + rem_s
    valid_hr = [x for x in hr if x is not None]
    valid_hrv = [x for x in hrv if x is not None]
    return Night(
        day=wake_day,
        bedtime_start=bedtime_start,
        bedtime_end=bedtime_end,
        phases=phases,
        hr=hr,
        hrv=hrv,
        latency_s=int(latency_slots * 300),
        lowest_hr=int(round(min(valid_hr))) if valid_hr else int(base_low_hr),
        avg_hr=round(float(np.mean(valid_hr)), 2) if valid_hr else base_low_hr + 6,
        avg_hrv=round(float(np.mean(valid_hrv)), 1) if valid_hrv else base_hrv,
        deep_s=deep_s,
        rem_s=rem_s,
        light_s=light_s,
        awake_s=awake_s,
        total_s=total_s,
        efficiency=int(round(100 * total_s / max(in_bed_slots * 300, 1))),
        restless=int(rng.integers(80, 260)),
        avg_breath=round(float(rng.normal(14.2, 0.4) + (0.6 if st.ill else 0)), 3),
    )


def generate(days: int = 240, end: Optional[date] = None, seed: int = 7) -> Dict[str, str]:
    """Returns {filename: csv_text} for a synthetic export covering `days` days ending at `end`."""
    rng = np.random.default_rng(seed)
    rng_added = np.random.default_rng([seed, 1])  # movement_30_sec and met only; leaves rng's draws unchanged
    end = end or date.today()
    start = end - timedelta(days=days - 1)
    all_days = [start + timedelta(days=i) for i in range(days)]

    # Illness episodes at ~35% and ~75% of the period
    ill_days = set()
    for frac in (0.35, 0.75):
        first = int(days * frac)
        ill_days.update(all_days[first:first + KNOWN_EFFECTS["illness"]["days"]])

    states: List[DayState] = []
    for d in all_days:
        st = DayState(day=d, ill=d in ill_days)
        evening = d - timedelta(days=1)  # tags are logged the evening before the night that ends on d
        weekend_evening = evening.weekday() in (4, 5)
        if rng.random() < (0.55 if weekend_evening else 0.08) and not st.ill:
            st.tags.append("alcohol")
        if rng.random() < 0.15:
            st.tags.append("late_meal")
        if rng.random() < 0.10:
            st.tags.append("caffeine")
        if evening.weekday() == 6 and rng.random() < 0.4:
            st.tags.append("sauna")
        if not st.ill and rng.random() < (0.3 if d.weekday() in (5, 6) else 0.5):
            st.workout = rng.choice(["easy", "moderate", "hard"], p=[0.35, 0.4, 0.25])
        states.append(st)

    nights = [_night(rng, st, i, days) for i, st in enumerate(states)]

    files: Dict[str, List] = {}

    # --- sleep ---
    sleepmodel, dailysleep, sleeptime, spo2 = [], [], [], []
    readiness_rows, stress_rows, resilience_rows, cva_rows = [], [], [], []
    activity_rows, workout_rows, session_rows, tag_rows = [], [], [], []
    prev_activity_score = 75.0
    for i, (st, n) in enumerate(zip(states, nights)):
        total_h = n.total_s / 3600
        c_total = _clip(55 + (total_h - 6) * 22)
        c_deep = _clip(40 + n.deep_s / 60 * 0.7)
        c_rem = _clip(45 + n.rem_s / 60 * 0.45)
        c_eff = _clip((n.efficiency - 70) * 3.3)
        c_lat = _clip(100 - max(0, n.latency_s / 60 - 10) * 3)
        c_rest = _clip(100 - (n.restless - 80) * 0.25)
        bed_hour = n.bedtime_start.hour + n.bedtime_start.minute / 60
        c_timing = _clip(100 - abs((bed_hour if bed_hour > 12 else bed_hour + 24) - 23.0) * 25)
        sleep_score = int(round(_clip(
            0.35 * c_total + 0.1 * c_deep + 0.1 * c_rem + 0.1 * c_eff + 0.1 * c_lat + 0.15 * c_rest + 0.1 * c_timing
            + rng.normal(0, 2) - (4 if "alcohol" in st.tags else 0))))
        sid = f"syn-sleep-{n.day.isoformat()}"
        readiness_json = None

        # readiness for the day you wake up
        temp_dev = round(float(rng.normal(0, 0.15) + (rng.uniform(*KNOWN_EFFECTS["illness"]["temp_dev"]) if st.ill else 0)), 2)
        rc = {
            "activity_balance": int(_clip(70 + rng.normal(0, 8))),
            "body_temperature": int(_clip(100 - abs(temp_dev) * 60)),
            "hrv_balance": int(_clip(50 + (n.avg_hrv - 45) * 1.5)),
            "previous_day_activity": int(_clip(prev_activity_score + rng.normal(0, 5))),
            "previous_night": int(_clip(sleep_score + rng.normal(0, 3))),
            "recovery_index": int(_clip(85 - (n.lowest_hr - 48) * 4)),
            "resting_heart_rate": int(_clip(100 - (n.lowest_hr - 47) * 6)),
            "sleep_balance": int(_clip(60 + (total_h - 6.5) * 15)),
        }
        readiness_score = int(round(_clip(
            np.mean(list(rc.values())) + rng.normal(0, 2)
            - (5 if "alcohol" in st.tags else 0)
            - (3 if i > 0 and states[i - 1].workout == "hard" else 0)
            - (8 if st.ill else 0))))
        readiness_json = {"contributors": rc, "score": readiness_score, "temperature_deviation": temp_dev,
                          "temperature_trend_deviation": round(temp_dev * 0.6, 2)}

        sleepmodel.append([
            sid, n.day.isoformat(), _iso(n.bedtime_start), _iso(n.bedtime_end), "long_sleep",
            n.efficiency, n.latency_s, n.total_s, n.deep_s, n.rem_s, n.light_s, n.awake_s,
            int((n.bedtime_end - n.bedtime_start).total_seconds()), n.avg_hr, n.avg_hrv, n.lowest_hr,
            n.avg_breath, n.restless, 0, "v2", False, n.phases,
            _json_cell({"interval": 300.0, "items": n.hr, "timestamp": _iso(n.bedtime_start)}),
            _json_cell({"interval": 300.0, "items": n.hrv, "timestamp": _iso(n.bedtime_start)}),
            _json_cell(readiness_json), int(rng.integers(-3, 4)), round(float(rng.normal(0, 1.5)), 1),
            _movement(rng_added, n.phases),
        ])
        dailysleep.append([f"syn-ds-{n.day}", n.day.isoformat(), sleep_score, f"{n.day}T00:00:00.000-05:00",
                           _json_cell({"deep_sleep": int(c_deep), "efficiency": int(c_eff), "latency": int(c_lat),
                                       "rem_sleep": int(c_rem), "restfulness": int(c_rest), "timing": int(c_timing),
                                       "total_sleep": int(c_total)})])
        sleeptime.append([f"syn-st-{n.day}", n.day.isoformat(),
                          _json_cell({"day_tz": -18000, "end_offset": 3600, "start_offset": -1800}),
                          "follow_optimal_bedtime", "optimal_found"])
        spo2.append([f"syn-spo2-{n.day}", n.day.isoformat(),
                     _json_cell({"average": round(float(rng.normal(96.6, 0.7) - (1.0 if st.ill else 0)), 3)}),
                     int(max(0, rng.normal(3, 2)))])
        readiness_rows.append([f"syn-rd-{n.day}", n.day.isoformat(), readiness_score, temp_dev,
                               round(temp_dev * 0.6, 2), f"{n.day}T00:00:00.000-05:00", _json_cell(rc)])

        # --- activity for this calendar day ---
        d = st.day
        steps = rng.normal(8500, 2200)
        if d.weekday() == 6:
            steps *= 0.7
        if st.workout:
            steps += {"easy": 2500, "moderate": 4500, "hard": 6500}[st.workout]
        if st.ill:
            steps *= 0.45
        steps = int(max(800, steps))
        high_t = int((st.workout == "hard") * rng.integers(1500, 3600))
        med_t = int(max(0, rng.normal(3600, 1500) + (2400 if st.workout in ("moderate", "hard") else 0)))
        low_t = int(max(0, rng.normal(14000, 3000)))
        sed_t = int(max(0, 57600 - high_t - med_t - low_t + rng.normal(0, 2000)))
        active_cal = int(steps * 0.045 + high_t / 60 * 8 + med_t / 60 * 4)
        ac = {
            "meet_daily_targets": int(_clip(40 + active_cal / 10)),
            "move_every_hour": int(_clip(100 - sed_t / 1500)),
            "recovery_time": int(_clip(70 + rng.normal(0, 10))),
            "stay_active": int(_clip(30 + steps / 200)),
            "training_frequency": int(_clip(60 + (20 if st.workout else 0) + rng.normal(0, 5))),
            "training_volume": int(_clip(55 + high_t / 120 + rng.normal(0, 5))),
        }
        activity_score = int(round(_clip(0.25 * ac["meet_daily_targets"] + 0.15 * ac["move_every_hour"]
                                         + 0.3 * ac["stay_active"] + 0.1 * ac["recovery_time"]
                                         + 0.1 * ac["training_frequency"] + 0.1 * ac["training_volume"]
                                         + rng.normal(0, 2))))
        prev_activity_score = activity_score
        classes = []
        for slot in range(288):
            hour = slot / 12
            if hour < 7 or hour >= 23:
                classes.append("1")  # non-wear/rest at night
            elif st.workout and 17.5 <= hour < 18.5:
                classes.append("4" if st.workout == "hard" else "3")
            else:
                classes.append(rng.choice(["2", "2", "2", "3", "0"]))
        activity_rows.append([
            f"syn-act-{d}", d.isoformat(), activity_score, steps, active_cal, active_cal + 1900,
            round(float(1.5 + active_cal / 800), 3), int(steps * 0.75),
            high_t, int(high_t / 60 * 9), med_t, int(med_t / 60 * 4.5), low_t, int(low_t / 60 * 2.2),
            sed_t, int(rng.integers(20000, 30000)), int(rng.integers(0, 3600)), int(rng.integers(0, 3)),
            550, 10000, int(max(0, 10000 - steps * 0.75)), _json_cell(ac), "".join(classes),
            f"{d}T04:00:00.000-05:00",
            _json_cell({"interval": 60.0, "items": _met(rng_added, st.workout),
                        "timestamp": f"{d}T00:00:00.000-05:00"}),
        ])

        stress_high = int(max(0, rng.normal(5400, 2400) + (3600 if st.ill else 0) + (1800 if "alcohol" in st.tags else 0)))
        recovery_high = int(max(0, rng.normal(4200, 1800) - (1800 if st.ill else 0)))
        summary = "stressful" if stress_high > 8000 else "restored" if recovery_high > 5000 else "normal"
        stress_rows.append([f"syn-str-{d}", d.isoformat(), stress_high, recovery_high, summary])
        level = ["limited", "adequate", "solid", "strong", "exceptional"][int(_clip(readiness_score / 20, 0, 4))]
        resilience_rows.append([f"syn-res-{d}", d.isoformat(), level,
                                _json_cell({"sleep_recovery": round(float(_clip(sleep_score + rng.normal(0, 5))), 1),
                                            "daytime_recovery": round(float(_clip(recovery_high / 90)), 1),
                                            "stress": round(float(_clip(stress_high / 120)), 1)})])
        if d.day in (1, 15):
            cva_rows.append([f"syn-cva-{d}", d.isoformat(), int(round(31 - 2 * i / days + rng.normal(0, 0.5)))])

        if st.workout:
            ws = datetime.combine(d, time(17, 30), TZ)
            dur = {"easy": 35, "moderate": 50, "hard": 65}[st.workout]
            kind = rng.choice(["running", "cycling", "walking", "strength_training"])
            workout_rows.append([f"syn-wo-{d}", kind, round(dur * {"easy": 6, "moderate": 9, "hard": 12}[st.workout], 1),
                                 d.isoformat(), round(dur * 140.0, 1) if kind != "strength_training" else None,
                                 _iso(ws + timedelta(minutes=dur)), st.workout, None, "autodetected", _iso(ws)])
        if rng.random() < 0.12:
            ms = datetime.combine(d, time(21, 15), TZ)
            session_rows.append([f"syn-ses-{d}", d.isoformat(), _iso(ms), _iso(ms + timedelta(minutes=10)),
                                 rng.choice(["breathing", "meditation", "rest"]), None])
        evening = datetime.combine(d - timedelta(days=1), time(19, 30), TZ)
        for k, tag in enumerate(st.tags):
            t0 = evening + timedelta(minutes=40 * k)
            tag_rows.append([f"syn-tag-{d}-{tag}", _iso(t0), _iso(t0 + timedelta(hours=2)), TAG_CODES[tag], None,
                             (d - timedelta(days=1)).isoformat(), d.isoformat(), None])

    files["sleepmodel.csv"] = _csv(
        ["id", "day", "bedtime_start", "bedtime_end", "type", "efficiency", "latency", "total_sleep_duration",
         "deep_sleep_duration", "rem_sleep_duration", "light_sleep_duration", "awake_time", "time_in_bed",
         "average_heart_rate", "average_hrv", "lowest_heart_rate", "average_breath", "restless_periods", "period",
         "sleep_algorithm_version", "low_battery_alert", "sleep_phase_5_min", "heart_rate", "hrv", "readiness",
         "sleep_score_delta", "readiness_score_delta", "movement_30_sec"], sleepmodel)
    files["dailysleep.csv"] = _csv(["id", "day", "score", "timestamp", "contributors"], dailysleep)
    files["sleeptime.csv"] = _csv(["id", "day", "optimal_bedtime", "recommendation", "status"], sleeptime)
    files["dailyspo2.csv"] = _csv(["id", "day", "spo2_percentage", "breathing_disturbance_index"], spo2)
    files["dailyreadiness.csv"] = _csv(["id", "day", "score", "temperature_deviation", "temperature_trend_deviation",
                                        "timestamp", "contributors"], readiness_rows)
    files["dailystress.csv"] = _csv(["id", "day", "stress_high", "recovery_high", "day_summary"], stress_rows)
    files["dailyresilience.csv"] = _csv(["id", "day", "level", "contributors"], resilience_rows)
    files["dailycardiovascularage.csv"] = _csv(["id", "day", "vascular_age"], cva_rows)
    files["dailyactivity.csv"] = _csv(
        ["id", "day", "score", "steps", "active_calories", "total_calories", "average_met_minutes",
         "equivalent_walking_distance", "high_activity_time", "high_activity_met_minutes", "medium_activity_time",
         "medium_activity_met_minutes", "low_activity_time", "low_activity_met_minutes", "sedentary_time",
         "resting_time", "non_wear_time", "inactivity_alerts", "target_calories", "target_meters", "meters_to_target",
         "contributors", "class_5_min", "timestamp", "met"], activity_rows)
    files["workout.csv"] = _csv(["id", "activity", "calories", "day", "distance", "end_datetime", "intensity", "label",
                                 "source", "start_datetime"], workout_rows)
    files["session.csv"] = _csv(["id", "day", "start_datetime", "end_datetime", "type", "mood"], session_rows)
    files["enhancedtag.csv"] = _csv(["id", "start_time", "end_time", "tag_type_code", "comment", "start_day", "end_day",
                                     "custom_name"], tag_rows)
    files["ringconfiguration.csv"] = _csv(["id", "color", "design", "firmware_version", "hardware_type", "set_up_at",
                                           "size"], [["syn-ring", "stealth_black", "heritage", "2.9.21", "gen3",
                                                      f"{start}T09:00:00+00:00", 10]])

    # High-frequency data only from two weeks before the second illness on (keeps ingestion fast,
    # and lets the raw-reading metrics build a baseline and see that illness).
    hf_days = all_days[max(0, min(int(days * 0.75) - 14, days - 30)):]
    hr_rows, temp_rows, batt_rows, dstress_rows = [], [], [], []
    temp_dev_by_day = {row[1]: row[3] for row in readiness_rows}
    for d in hf_days:
        night = nights[all_days.index(d)]
        for slot in range(7 * 12, 23 * 12):  # daytime, every 5 min
            ts = datetime.combine(d, time(0, 0), TZ) + timedelta(minutes=5 * slot)
            in_workout = states[all_days.index(d)].workout and 17.5 <= slot / 12 < 18.5
            bpm = int(rng.normal(128, 12)) if in_workout else int(rng.normal(72, 7))
            hr_rows.append([_iso_utc(ts), bpm, "workout" if in_workout else "awake"])
        for k, v in enumerate(night.hr):
            if v is not None:
                hr_rows.append([_iso_utc(night.bedtime_start + timedelta(minutes=5 * k)), int(v), "sleep"])
        for k in range(0, len(night.phases), 2):
            # The night's planted temperature deviation shows up in the raw skin temperature too.
            temp_rows.append([_iso_utc(night.bedtime_start + timedelta(minutes=5 * k)),
                              round(float(34.6 + temp_dev_by_day.get(d.isoformat(), 0) + rng.normal(0, 0.1)), 2)])
        for h in range(0, 24, 2):
            ts = datetime.combine(d, time(h, 0), TZ)
            charging = h == 8
            batt_rows.append([_iso_utc(ts), int(max(5, 100 - (h * 3 + rng.integers(0, 5)) % 95)), charging, charging])
        for q in range(9 * 4, 21 * 4):
            ts = datetime.combine(d, time(0, 0), TZ) + timedelta(minutes=15 * q)
            dstress_rows.append([_iso_utc(ts), int(max(0, rng.normal(30, 20))), int(max(0, rng.normal(25, 15)))])
    # Like real exports, the large heart-rate file comes in numbered parts.
    half = len(hr_rows) // 2
    files["heartrate_0.csv"] = _csv(["timestamp", "bpm", "source"], hr_rows[:half])
    files["heartrate_1.csv"] = _csv(["timestamp", "bpm", "source"], hr_rows[half:])
    files["temperature.csv"] = _csv(["timestamp", "skin_temp"], temp_rows)
    files["ringbatterylevel.csv"] = _csv(["timestamp", "level", "charging", "in_charger"], batt_rows)
    files["daytimestress.csv"] = _csv(["timestamp", "stress_value", "recovery_value"], dstress_rows)
    # One time zone for the whole period (Etc/GMT+5 is UTC-5, the zone of every local timestamp here).
    files["timezone.csv"] = _csv(["timestamp", "identifier", "offset"],
                                 [[_iso(datetime.combine(all_days[0], time(0, 0), TZ)), "Etc/GMT+5", -18000]])
    return files


def write_zip(path: str, days: int = 240, end: Optional[date] = None, seed: int = 7) -> str:
    files = generate(days=days, end=end, seed=seed)
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name, text in files.items():
            z.writestr(f"oura_export/{name}", text)
    with open(path, "wb") as f:
        f.write(buf.getvalue())
    return path


def seed_data_dir(data_dir: str, days: int = 240, end: Optional[date] = None, seed: int = 7) -> str:
    """Creates <data_dir>/oura_database.db from a synthetic export (run in a fresh process)."""
    os.environ["CRACKED_OURA_DATA_DIR"] = os.path.abspath(data_dir)
    os.makedirs(data_dir, exist_ok=True)
    from backend.src.database import init_db  # imported late: the data dir is read at import time
    from backend.src.sync import ingest_export

    init_db()
    zip_path = os.path.join(data_dir, "synthetic_export.zip")
    write_zip(zip_path, days=days, end=end, seed=seed)
    ingest_export(zip_path, keep_on_failure=False)  # a synthetic export is never kept for a retry
    return zip_path


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--days", type=int, default=240)
    parser.add_argument("--end", type=date.fromisoformat, default=None, help="last day (default: today)")
    parser.add_argument("--seed", type=int, default=7)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--out", help="write the export zip here")
    group.add_argument("--seed-data-dir", help="create a populated data dir here")
    args = parser.parse_args()
    if args.out:
        print(write_zip(args.out, args.days, args.end, args.seed))
    else:
        print(seed_data_dir(args.seed_data_dir, args.days, args.end, args.seed))


if __name__ == "__main__":
    main()
