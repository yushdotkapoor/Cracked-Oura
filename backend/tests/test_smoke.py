def test_data_dir_override_is_used(data_dir):
    from backend.src.database import DB_PATH

    assert DB_PATH.startswith(data_dir)


def test_server_runs_without_auto_reload_unless_asked(monkeypatch):
    """A self-hosted service must not run uvicorn's development file watcher."""
    from backend.src.api import main

    monkeypatch.delenv("CRACKED_OURA_RELOAD", raising=False)
    assert main._wants_reload([]) is False
    assert main._wants_reload(["--reload"]) is True
    monkeypatch.setenv("CRACKED_OURA_RELOAD", "1")
    assert main._wants_reload([]) is True


def test_existing_data_dir_is_made_private(tmp_path, monkeypatch):
    """Data folders created by older versions were 0775; they hold health data and the Oura session."""
    import stat as stat_mod

    from backend.src import paths

    old = tmp_path / "old-install"
    old.mkdir(mode=0o775)
    old.chmod(0o775)
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(old))
    assert paths.get_user_data_dir() == old
    assert stat_mod.S_IMODE(old.stat().st_mode) == 0o700
