"""
Every tunable number of the insights engine, in one place.

Change a threshold here and the API, the advisor and the weekly summary all follow.
"""
from __future__ import annotations

# --- Metrics -------------------------------------------------------------------------------------

# The default set for baselines, anomalies, tag impact, compare and the weekly summary.
KEY_METRICS = (
    "sleep.score",
    "readiness.score",
    "activity.score",
    "night.average_hrv",
    "night.lowest_heart_rate",
    "night.total_sleep",
    "night.deep_sleep",
    "night.rem_sleep",
    "night.efficiency",
    "night.latency",
    "readiness.temperature_deviation",
    "night.average_breath",
    "activity.steps",
)

# Percent changes make no sense for these (values cross zero or are clock times).
NO_PERCENT_METRICS = frozenset({
    "readiness.temperature_deviation", "body.skin_temp_deviation", "night.bedtime", "night.wake_time",
})

# Metrics whose method changes when the source changes between Oura's export and the ring's own records
# (in either direction). Their "usual" uses only days of the evaluated day's era (see Snapshot.era), so
# it is unknown until BASELINE_MIN_VALUES nights of the new source exist. night.average_hrv is not here.
METHOD_CHANGE_METRICS = frozenset({
    "body.skin_temp_deviation",
    "body.skin_temp",
    "night.lowest_hr_raw",
    "night.lowest_heart_rate",
    "night.total_sleep",
    "night.efficiency",
    "night.latency",
    "night.awake_time",
    "night.time_in_bed",
    "own.sleep_score",  # the own scores exist in the ring era only; their usual is never Oura-era
    "own.readiness_score",
    "own.activity_score",
})

# --- Date windows --------------------------------------------------------------------------------

DEFAULT_WINDOW_DAYS = 90  # correlations, tag impact, baseline series: the 90 days ending on the last data day
ANOMALY_WINDOW_DAYS = 60  # anomalies: the 60 days ending on the last data day
COMPARE_DEFAULT_DAYS = 7  # compare: this week vs the week before
MAX_RANGE_DAYS = 3700  # longest window accepted (about 10 years)

# --- Personal baselines --------------------------------------------------------------------------

BASELINE_WINDOW_DAYS = 28  # the baseline of day D is the 28 days before D (D itself excluded)
BASELINE_MIN_VALUES = 7  # fewer values in the window -> status "unknown"
MAD_TO_SD = 1.4826  # robust z = (value - median) / (1.4826 * MAD)
IQR_TO_SD = 1.349  # fallback when the MAD is 0: IQR / 1.349
STATUS_Z = 1.5  # |z| >= 1.5 -> "above" / "below"
# Smallest robust scale (in display units) per metric. Whole-number metrics such as efficiency
# or resting HR often have a MAD of 0.5-1 unit, which would make a 2-unit wobble look like a
# 3-sigma event; the floor is roughly the smallest change worth mentioning divided by 2.5.
# Set to {} to use the bare MAD -> IQR -> SD chain.
MIN_SCALE = {
    "sleep.score": 2.0,
    "readiness.score": 2.0,
    "activity.score": 2.0,
    "own.sleep_score": 5.0,  # often 100-100: one part slightly off is not "well below"
    "own.readiness_score": 2.0,
    "own.activity_score": 2.0,
    "night.average_hrv": 2.0,  # ms
    "night.lowest_heart_rate": 1.0,  # bpm
    "night.average_heart_rate": 1.0,  # bpm
    "night.total_sleep": 10 / 60,  # h
    "night.deep_sleep": 5 / 60,  # h
    "night.rem_sleep": 5 / 60,  # h
    "night.light_sleep": 10 / 60,  # h
    "night.efficiency": 1.5,  # %
    "night.latency": 3.0,  # min
    "readiness.temperature_deviation": 0.15,  # °C
    # Computed from raw readings (raw_metrics.py): the fallbacks when Oura's numbers are missing.
    "body.skin_temp_deviation": 0.15,  # °C
    "body.skin_temp": 0.15,  # °C
    "night.lowest_hr_raw": 1.0,  # bpm
    "night.average_breath": 0.3,  # breaths/min
    "activity.steps": 500.0,
}

# --- Anomalies and multi-day events --------------------------------------------------------------

ANOMALY_Z = 2.5
ILLNESS_TEMP_C = 0.4  # temperature deviation (°C) at or above this ...
ILLNESS_HRV_Z = -1.5  # ... and HRV z at or below this ...
ILLNESS_RHR_Z = 1.5  # ... or lowest heart rate z at or above this ...
ILLNESS_MIN_DAYS = 2  # ... on at least this many consecutive days
POOR_RECOVERY_Z = -2.0  # readiness z at or below this ...
POOR_RECOVERY_MIN_DAYS = 2  # ... on consecutive days (days already in an illness event don't count)
GREAT_RECOVERY_READINESS_Z = 2.0  # readiness z at or above this and ...
GREAT_RECOVERY_HRV_Z = 1.5  # ... HRV z at or above this
GREAT_RECOVERY_MIN_DAYS = 1  # a single great day is worth showing
EVENT_CONTEXT_Z = 1.0  # other key metrics this far off (mean z over the event) are named in the summary
EVENT_LOOKAROUND_DAYS = 14  # events are detected on a slightly wider window so edges aren't cut off

# --- Correlations --------------------------------------------------------------------------------

CORR_MIN_PAIRS = 20  # fewer paired days -> not reported
BIN_MIN_PAIRS = 10  # fewer -> no quintile bins in the single-pair view
CI_Z = 1.959964  # 95% two-sided
# Fieller, Hartley & Pearson (1957): for Spearman's rho, Var(atanh(rho)) ~ 1.06 / (n - 3).
SPEARMAN_SE_FACTOR = 1.06
STRENGTH_LEVELS = ((0.5, "strong"), (0.3, "moderate"), (0.1, "weak"))  # |rho| >= threshold; below: "none"
FDR_Q = 0.05  # Benjamini-Hochberg false discovery rate for the "significant" flag

# Score families: a score and its own contributors move together by construction.
SCORE_FAMILIES = ("sleep", "readiness", "activity")
RESILIENCE_FAMILY = frozenset({"stress.resilience_level", "stress.sleep_recovery", "stress.daytime_recovery"})
# Other pairs where one metric is computed from the other, or is a part of it.
DERIVED_PAIRS = frozenset(frozenset(p) for p in (
    # raw measurement <-> the score contributor Oura computes from it
    ("night.total_sleep", "sleep.total_sleep"),
    ("night.deep_sleep", "sleep.deep_sleep"),
    ("night.rem_sleep", "sleep.rem_sleep"),
    ("night.efficiency", "sleep.efficiency"),
    ("night.latency", "sleep.latency"),
    ("night.restless_periods", "sleep.restfulness"),
    ("night.bedtime", "sleep.timing"),
    ("night.average_hrv", "readiness.hrv_balance"),
    ("night.lowest_heart_rate", "readiness.resting_heart_rate"),
    ("night.lowest_heart_rate", "readiness.recovery_index"),
    ("readiness.temperature_deviation", "readiness.body_temperature"),
    ("night.total_sleep", "readiness.sleep_balance"),
    ("sleep.score", "readiness.previous_night"),
    ("activity.score", "readiness.previous_day_activity"),
    ("activity.steps", "activity.stay_active"),
    ("activity.active_calories", "activity.meet_daily_targets"),
    ("activity.sedentary_time", "activity.move_every_hour"),
    ("activity.high_activity_time", "activity.training_volume"),
    # parts of a whole
    ("night.deep_sleep", "night.total_sleep"),
    ("night.rem_sleep", "night.total_sleep"),
    ("night.light_sleep", "night.total_sleep"),
    ("night.total_sleep", "night.time_in_bed"),
    ("night.awake_time", "night.time_in_bed"),
    ("night.awake_time", "night.efficiency"),
    ("night.total_sleep", "night.efficiency"),
    ("activity.active_calories", "activity.total_calories"),
    # two summaries of the same night's heart rate
    ("night.average_heart_rate", "night.lowest_heart_rate"),
))

# --- Tag impact ----------------------------------------------------------------------------------

TAG_MIN_OCCURRENCES = 3  # a tag needs this many logged days in the window
TAG_MIN_VALUES = 3  # each side of a comparison needs this many days with a value
BOOTSTRAP_RESAMPLES = 1000
BOOTSTRAP_SEED = 20240917  # fixed: the same data always gives the same intervals
BOOTSTRAP_EXPANDED = True  # small-sample "expanded percentile" levels instead of plain 2.5/97.5
TAG_STRATIFY_BY_WEEKDAY = True  # compare tag days with other days of the same weekday
TAG_STRATUM_MIN_WITHOUT = 2  # a weekday needs this many tag-free days to match tag days against
TAG_EXCLUDE_ILLNESS = True  # leave days inside possible_illness events out of tag comparisons ...
# ... except for tags that are about being ill (matched on the code and label, case-insensitive)
SICK_TAG_PATTERN = r"\b(sick\w*|ill|illness|fever\w*|flu|influenza|covid\w*|infection\w*|symptoms?)\b"
HIGH_CONFIDENCE_MIN_N = 10
HIGH_CONFIDENCE_MIN_G = 0.5
# Which day a tag affects, per metric category: activity -> the day it was logged,
# everything else (sleep, readiness, night, body, stress) -> the night that follows.
TAG_DAY_FIELD = {"activity": "day"}
TAG_DEFAULT_DAY_FIELD = "night_day"

# Anomalies explained by tags: a tag on that day/night explains an anomaly when, over this much
# history, the tag has a medium/high-confidence effect on that metric in the same direction.
ANOMALY_TAG_LOOKBACK_DAYS = 365
ANOMALY_DEFAULT_LIMIT = 50
ANOMALY_MAX_LIMIT = 1000
ANOMALY_MIN_Z_RANGE = (1.0, 10.0)

# --- Weekly summary ------------------------------------------------------------------------------

SUMMARY_TAG_LOOKBACK_DAYS = 180  # tag effects quoted in the summary come from this much history
SUMMARY_NOTABLE_Z = 1.0  # week mean vs baseline, in standard errors, before we call it "above/below usual"
SUMMARY_MAX_ANOMALIES = 3
SUMMARY_MAX_TAG_EFFECTS = 2
# (metric, how to express the difference): "pct" = percent, "points" = score points, "delta" = units
SUMMARY_METRICS = (
    ("night.total_sleep", "delta"),
    ("sleep.score", "points"),
    ("readiness.score", "points"),
    ("night.average_hrv", "pct"),
    ("night.lowest_heart_rate", "delta"),
    ("activity.steps", "pct"),
)
