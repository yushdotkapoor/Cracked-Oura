"""
The own scores (current SCORE_VERSION): pure functions on plain-dict nights. This module is the interface the agreement
script loads (devtools/score_agreement.py, class Scores): version, features, score and candidate.
"""

from datetime import date

from . import readiness, sleep
from .constants import SCORE_VERSION
from .night import features
from .sleepwake import candidate

__all__ = ["version", "features", "score", "candidate"]


def version() -> str:
    return SCORE_VERSION


def score(kind: str, day: date, nights: dict) -> tuple:
    """(score or None, {contributor: value}) of kind "sleep" or "readiness" for `day`; nights is {day: features}."""
    return {"sleep": sleep.score, "readiness": readiness.score}[kind](day, nights)
