"""
WP4, the read side: ring heart-rate rows exactly on a day's bounds, and a next day offered by both the day
tables and the ring's heart rate (mutants of data_api's _RING_HR_ON, _RING_HR_BEFORE, _RING_HR_AFTER and of
_neighbours survived test_ring_readside.py).

A day is [00:00, next 00:00) in stored local time: a ring row at midnight belongs to the day that starts
there, not to the one that ends there. On empty data tables with one registered ring.
"""
from datetime import date, datetime

import pytest

import test_ring_readside as readside
from backend.src import data_api
from conftest import _empty_data_tables

CUTOVER = datetime(2026, 12, 1, 9, 0)


@pytest.fixture
def ring_id(ring_env):
    """Empty data tables, one ring registered at CUTOVER (so the heart-rate lookups run); its id."""
    _empty_data_tables()
    yield readside.add_ring("AAA1", CUTOVER)
    _empty_data_tables()


def heart_rate_at(ring_id, *stamps: datetime) -> None:
    from backend.src.ring.db import sql_datetime

    for stamp in stamps:
        readside._ring_exec("INSERT INTO heart_rate (timestamp, bpm, source, ring_id) VALUES (?,?,?,?)",
                            (sql_datetime(stamp), 58, "ring", ring_id))


def has_day(day: date) -> bool:
    from backend.src.database import engine

    with engine.connect() as conn:
        return data_api._has_day(conn, day, data_api.DAY_TABLES)


def neighbours(day: date) -> tuple:
    from backend.src.database import engine

    with engine.connect() as conn:
        return data_api._neighbours(conn, day, data_api.DAY_TABLES)


def test_a_ring_row_at_midnight_makes_the_day_it_starts_not_the_day_it_ends(ring_id, client):
    heart_rate_at(ring_id, datetime(2026, 12, 4, 0, 0))
    assert has_day(date(2026, 12, 4))
    assert not has_day(date(2026, 12, 3))
    assert client.get("/api/day/2026-12-03").status_code == 404
    assert client.get("/api/day/2026-12-04").status_code == 200
    assert client.get("/api/day/latest").json()["day"] == "2026-12-04"


def test_the_previous_day_leaves_out_a_ring_row_at_the_days_own_midnight(ring_id, client):
    heart_rate_at(ring_id, datetime(2026, 12, 2, 10, 0), datetime(2026, 12, 4, 0, 0))
    assert neighbours(date(2026, 12, 4)) == ("2026-12-02", None)
    assert client.get("/api/day/2026-12-04").json()["prev_day"] == "2026-12-02"


def test_the_next_day_takes_a_ring_row_at_the_next_midnight(ring_id, client):
    heart_rate_at(ring_id, datetime(2026, 12, 3, 12, 0), datetime(2026, 12, 4, 0, 0), datetime(2026, 12, 6, 12, 0))
    assert neighbours(date(2026, 12, 3)) == (None, "2026-12-04")
    assert client.get("/api/day/2026-12-03").json()["next_day"] == "2026-12-04"
    assert neighbours(date(2026, 12, 4)) == ("2026-12-03", "2026-12-06")


@pytest.mark.parametrize("session_day, ring_day", [(date(2026, 12, 7), date(2026, 12, 5)),
                                                   (date(2026, 12, 5), date(2026, 12, 7))])
def test_the_next_day_is_the_earlier_of_the_two_candidates(ring_id, client, session_day, ring_day):
    """One next day from a day table (a sleep session), one from the ring's heart rate: the nearer one wins."""
    heart_rate_at(ring_id, datetime(2026, 12, 3, 12, 0), datetime(ring_day.year, ring_day.month, ring_day.day, 12))
    readside.add_session("ring-AAA1-1", session_day, "long_sleep", 7, 6)
    assert neighbours(date(2026, 12, 3)) == (None, "2026-12-05")
    assert client.get("/api/day/2026-12-03").json()["next_day"] == "2026-12-05"


@pytest.mark.parametrize("session_day, ring_day", [(date(2026, 12, 2), date(2026, 12, 1)),
                                                   (date(2026, 12, 1), date(2026, 12, 2))])
def test_the_previous_day_is_the_later_of_the_two_candidates(ring_id, client, session_day, ring_day):
    heart_rate_at(ring_id, datetime(2026, 12, 3, 12, 0), datetime(ring_day.year, ring_day.month, ring_day.day, 12))
    readside.add_session("ring-AAA1-1", session_day, "long_sleep", 7, 6)
    assert neighbours(date(2026, 12, 3)) == ("2026-12-02", None)
    assert client.get("/api/day/2026-12-03").json()["prev_day"] == "2026-12-02"
