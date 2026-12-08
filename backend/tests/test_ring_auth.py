"""The advisor's SQL cannot read the seven raw ring tables (design D1, I1 WP2a)."""
import pytest


# --- the advisor cannot read the ring tables --------------------------------------------------------

def _ring_tables():
    from conftest import RING_TABLES

    return RING_TABLES


def test_the_advisor_list_is_the_seven_ring_tables():
    from backend.src.advisor import sql as advisor_sql

    assert advisor_sql.RING_RAW_TABLES == frozenset(_ring_tables())
    assert len(advisor_sql.RING_RAW_TABLES) == 7
    assert not advisor_sql.RING_RAW_TABLES & set(advisor_sql.HINT_TABLES)


@pytest.mark.parametrize("table", _ring_tables())
@pytest.mark.parametrize("template", [
    "SELECT * FROM {t}",
    "SELECT count(*) FROM {t}",
    "SELECT COUNT(1) FROM {T}",
    "SELECT 1 FROM main.{t} LIMIT 1",
    "SELECT rowid FROM {t}",
    "SELECT EXISTS (SELECT 1 FROM {t})",
    "SELECT (SELECT count(*) FROM {t}) AS n",
    "WITH x AS (SELECT * FROM {t}) SELECT count(*) FROM x",
    "SELECT * FROM heart_rate WHERE 0 < (SELECT count(*) FROM \"{T}\")",
    "SELECT max(rowid) FROM {t}",
])
def test_the_advisor_cannot_select_from_a_ring_table(ring_env, table, template):
    from backend.src.advisor.sql import SqlError, run_select

    with pytest.raises(SqlError):
        run_select(template.format(t=table, T=table.upper()))


def test_the_advisor_cannot_count_rows_through_dbstat(ring_env):
    from backend.src.advisor.sql import SqlError, run_select

    with pytest.raises(SqlError):
        run_select("SELECT name, sum(ncell) FROM dbstat WHERE name = 'ring_record' GROUP BY name")


def test_the_advisor_still_reads_the_decoded_tables(ring_env):
    from backend.src.advisor.sql import run_select

    for table in ("heart_rate", "temperature", "ring_battery", "sleep_session", "sleep"):
        assert run_select(f"SELECT count(*) FROM {table}")["row_count"] == 1
    names = run_select("SELECT name FROM sqlite_master WHERE type = 'table'")["rows"]
    assert ["ring_record"] in names  # the schema stays visible; only the rows are hidden
