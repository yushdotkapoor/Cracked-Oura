"""
The import report: after every import the importer lists each file of the export with its row
count, status and the columns we don't import, so new data in a real export is easy to spot.
Names and counts only, never values.
"""
import json
import os
import re
import stat
import zipfile
from datetime import date

import pytest
from sqlalchemy import text

from backend.src.devtools.synthetic_export import generate
from backend.src.ingestion import manager
from backend.src.ingestion.manager import (
    KNOWN_EXPORT_FILES, USED_COLUMNS, ExportImportError, ImportReport, InvalidExportError, OuraParser,
)

LOCAL_TS = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$")
MARKER = "4242"  # a value planted in the test files; it must never reach the report


@pytest.fixture
def report_path(tmp_path, monkeypatch):
    path = tmp_path / "report" / "last_import_report.json"
    path.parent.mkdir()
    monkeypatch.setattr(manager, "import_report_path", lambda: path)
    return path


@pytest.fixture
def db_session(app):
    """A session on the shared test database, emptied again afterwards."""
    from backend.src.database import SessionLocal, engine
    from backend.src.models import Base

    session = SessionLocal()
    yield session
    session.close()
    with engine.begin() as conn:
        for table in Base.metadata.sorted_tables:
            conn.execute(text(f"DELETE FROM {table.name}"))


def _zip(path, files):
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name, content in files.items():
            z.writestr(name, content)
    return str(path)


def _by_name(report):
    return {f["name"]: f for f in report["files"]}


def test_report_lists_every_file(tmp_path, report_path, db_session, client):
    export = {f"oura_export/{name}": csv for name, csv in generate(days=30, end=date(2026, 11, 30), seed=3).items()}
    export.update({
        # New data we don't import yet.
        "oura_export/dailyvo2max.csv": f"id;day;vo2_max\nv1;2026-11-28;{MARKER}.5\nv2;2026-11-29;41.2\n"
                                       "v3;2026-11-30;41.9\n",
        # A known file with a header only.
        "oura_export/session.csv": "id;day;start_datetime;end_datetime;type;mood;heart_rate\n",
        # A known file that can't be imported (a row without a day).
        "oura_export/dailycardiovascularage.csv": f"id;day;vascular_age\ncva1;;{MARKER}\n",
        "oura_export/notes/extra.json": json.dumps({"secret": MARKER}),
        "oura_export/archive/dailysleep.csv": f"id;day;score\nold;2020-01-01;{MARKER}\n",
        "README.txt": "hello",
        "__MACOSX/oura_export/._dailysleep.csv": "junk",
    })
    zip_path = _zip(tmp_path / "export.zip", export)

    with pytest.raises(ExportImportError) as failure:
        OuraParser(db_session).parse_zip(zip_path)
    assert "dailycardiovascularage.csv (IntegrityError)" in str(failure.value)
    assert MARKER not in str(failure.value)

    assert stat.S_IMODE(os.stat(report_path).st_mode) == 0o600
    raw = report_path.read_text()
    report = json.loads(raw)
    assert set(report) == {"generated_at", "files"}
    assert LOCAL_TS.match(report["generated_at"])
    files = _by_name(report)

    assert files["dailyvo2max.csv"] == {"name": "dailyvo2max.csv", "rows": 3, "status": "unknown",
                                        "unused_columns": ["id", "day", "vo2_max"]}
    assert files["session.csv"]["status"] == "empty" and files["session.csv"]["rows"] == 0
    assert files["session.csv"]["unused_columns"] == ["heart_rate"]
    assert files["dailycardiovascularage.csv"]["status"] == "failed"
    assert files["dailycardiovascularage.csv"]["error"] == "IntegrityError"
    assert files["dailysleep.csv"] == {"name": "dailysleep.csv", "rows": 30, "status": "imported",
                                       "unused_columns": []}
    assert files["enhancedtag.csv"]["unused_columns"] == ["custom_name"]
    assert files["ringconfiguration.csv"]["unused_columns"] == ["design", "set_up_at"]
    assert files["sleepmodel.csv"]["unused_columns"] == []
    # Numbered parts of a big file are imported like the file itself.
    assert files["heartrate_0.csv"]["rows"] > 500 and files["heartrate_1.csv"]["rows"] > 500
    assert files["heartrate_0.csv"]["status"] == files["heartrate_1.csv"]["status"] == "imported"
    # Files outside the export folder, or not CSV, are listed as unknown.
    assert files["archive/dailysleep.csv"]["status"] == "unknown"
    assert files["notes/extra.json"] == {"name": "notes/extra.json", "rows": None, "status": "unknown",
                                         "unused_columns": []}
    assert files["README.txt"]["status"] == "unknown"
    assert not any("MACOSX" in name or name.startswith("._") for name in files)
    imported = {manager._export_key(n) for n, f in files.items() if f["status"] == "imported"}
    assert imported == KNOWN_EXPORT_FILES - {"session.csv", "dailycardiovascularage.csv"}

    # Names and counts only: no values from any file.
    for value in (MARKER, "41.9", "tag_generic", "syn-", "long_sleep", "stealth_black", "secret"):
        assert value not in raw, value

    # The other files were still imported.
    with db_session.get_bind().connect() as conn:
        assert conn.execute(text("SELECT COUNT(*) FROM sleep")).scalar() == 30
        assert conn.execute(text("SELECT COUNT(*) FROM tag")).scalar() > 0
        hr_rows = files["heartrate_0.csv"]["rows"] + files["heartrate_1.csv"]["rows"]
        assert conn.execute(text("SELECT COUNT(*) FROM heart_rate")).scalar() == hr_rows

    # ... and the API serves the report.
    res = client.get("/api/import/report")
    assert res.status_code == 200
    assert res.json() == report


def test_report_is_written_when_no_oura_files_are_found(tmp_path, report_path, db_session):
    zip_path = _zip(tmp_path / "other.zip", {
        "export/daily_sleep.json": "[]",
        "export/sleep_data.csv": f"day,score,hrv\n2026-11-30,{MARKER},50\n2026-11-29,80,51\n",
    })
    with pytest.raises(InvalidExportError):
        OuraParser(db_session).parse_zip(zip_path)
    files = _by_name(json.loads(report_path.read_text()))
    assert files == {
        "daily_sleep.json": {"name": "daily_sleep.json", "rows": None, "status": "unknown", "unused_columns": []},
        "sleep_data.csv": {"name": "sleep_data.csv", "rows": 2, "status": "unknown",
                           "unused_columns": ["day", "score", "hrv"]},
    }


def test_a_first_line_of_values_is_not_reported_as_column_names(tmp_path):
    folder = tmp_path / "export"
    folder.mkdir()
    (folder / "noheader.csv").write_text(f"2026-11-30;{MARKER}.5;private_note\n2026-11-29;1;x\n")
    (folder / "dailysleep.csv").write_text("id;day;score;contributors\n")
    report = ImportReport()
    report.scan(str(folder), str(folder))
    entry = _by_name(report.to_dict())["noheader.csv"]
    assert entry["unused_columns"] == ["column_1", "column_2", "column_3"]
    assert "private_note" not in json.dumps(report.to_dict())


def test_parse_directory_matches_names_case_insensitively(tmp_path, report_path, db_session):
    folder = tmp_path / "Export"
    folder.mkdir()
    files = generate(days=5, end=date(2026, 11, 30), seed=4)
    (folder / "DailySleep.csv").write_text(files["dailysleep.csv"])
    (folder / "dailyreadiness.csv").write_text(files["dailyreadiness.csv"])
    OuraParser(db_session).parse_directory(str(folder))
    with db_session.get_bind().connect() as conn:
        assert conn.execute(text("SELECT COUNT(*) FROM sleep")).scalar() == 5
    report = _by_name(json.loads(report_path.read_text()))
    assert report["DailySleep.csv"]["status"] == "imported"
    assert report["dailyreadiness.csv"]["status"] == "imported"


def test_numbered_parts_are_imported_and_reported(tmp_path, report_path, db_session):
    folder = tmp_path / "export"
    folder.mkdir()
    header = "timestamp;bpm;source;algorithm\n"
    (folder / "heartrate_0.csv").write_text(
        header + "2026-11-01T10:00:00+00:00;61;awake;a\n2026-11-01T10:05:00+00:00;63;awake;a\n")
    (folder / "HeartRate_1.csv").write_text(header + "2026-11-01T10:10:00+00:00;64;awake;a\n")
    (folder / "heartrate_extra.csv").write_text(header + "2026-11-01T10:15:00+00:00;65;awake;a\n")
    (folder / "temperature.csv").write_text("timestamp;skin_temp\n2026-11-01T10:00:00+00:00;34.5\n")
    OuraParser(db_session).parse_directory(str(folder))
    with db_session.get_bind().connect() as conn:
        assert conn.execute(text("SELECT COUNT(*) FROM heart_rate")).scalar() == 3
    report = _by_name(json.loads(report_path.read_text()))
    assert report["heartrate_0.csv"] == {"name": "heartrate_0.csv", "rows": 2, "status": "imported",
                                         "unused_columns": ["algorithm"]}
    assert report["HeartRate_1.csv"]["status"] == "imported"
    assert report["heartrate_extra.csv"]["status"] == "unknown"  # not a numbered part


def test_export_folder_is_found_by_its_numbered_parts(tmp_path):
    (tmp_path / "a").mkdir()
    (tmp_path / "b").mkdir()
    (tmp_path / "a" / "dailysleep.csv").write_text("id;day;score\n")
    for name in ("dailysleep.csv", "heartrate_0.csv", "heartrate_1.csv"):
        (tmp_path / "b" / name).write_text("x\n")
    assert OuraParser._find_export_dir(str(tmp_path)) == str(tmp_path / "b")


def test_known_files_and_used_columns_agree():
    assert set(USED_COLUMNS) == KNOWN_EXPORT_FILES
    assert set(manager.REDUNDANT_COLUMNS) <= KNOWN_EXPORT_FILES
    for name, columns in manager.REDUNDANT_COLUMNS.items():
        assert not columns & USED_COLUMNS[name], name


def test_synthetic_export_uses_almost_every_column(tmp_path):
    folder = tmp_path / "export"
    folder.mkdir()
    for name, csv in generate(days=3, end=date(2026, 11, 30), seed=5).items():
        (folder / name).write_text(csv)
    report = ImportReport()
    report.scan(str(folder), str(folder))
    unused = {f["name"]: f["unused_columns"] for f in report.to_dict()["files"] if f["unused_columns"]}
    assert unused == {"enhancedtag.csv": ["custom_name"], "ringconfiguration.csv": ["design", "set_up_at"]}


def test_report_endpoint_404s(report_path, client):
    res = client.get("/api/import/report")
    assert res.status_code == 404
    assert "import" in res.json()["detail"].lower()
    report_path.write_text("{not json")
    assert client.get("/api/import/report").status_code == 404


def test_a_report_that_cannot_be_written_does_not_fail_the_import(tmp_path):
    assert ImportReport().write(tmp_path / "missing-dir" / "report.json") is None
