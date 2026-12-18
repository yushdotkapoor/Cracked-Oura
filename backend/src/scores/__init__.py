"""
The own scores (design own-1): pure functions on plain-dict nights. This module is the interface the agreement
script loads (devtools/score_agreement.py, class Scores): version, features, score and candidate.
"""

from .constants import SCORE_VERSION
from .night import features
from .sleepwake import candidate

__all__ = ["version", "features", "candidate"]


def version() -> str:
    return SCORE_VERSION
