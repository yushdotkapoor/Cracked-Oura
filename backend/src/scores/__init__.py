"""
The own scores (design own-1): pure functions on plain-dict nights. This module is the interface the agreement
script loads (devtools/score_agreement.py, class Scores): version, features, score, candidate and activity_days.
"""

from datetime import date

from . import activity, readiness, sleep
from .constants import SCORE_VERSION
from .night import features
from .sleepwake import candidate

__all__ = ["version", "features", "score", "candidate", "activity_days"]


def version() -> str:
    return SCORE_VERSION


def score(kind: str, day: date, nights: dict) -> tuple:
    """(score or None, {contributor: value}) of kind "sleep" or "readiness" for `day`, nights {day: features};
    or kind "activity", nights {day: activity measures} (activity_days)."""
    return {"sleep": sleep.score, "readiness": readiness.score, "activity": activity.score}[kind](day, nights)


activity_days = activity.days
