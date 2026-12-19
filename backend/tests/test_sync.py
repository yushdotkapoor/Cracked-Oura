"""Sync service tests: OTP pause/resume, scheduler rules, outcomes and state migration (fake automator)."""
import asyncio
import json
import os
import time
from datetime import datetime, timedelta

import pytest

from backend.src.config import ConfigLockTimeout, ConfigManager, config_manager
from backend.src.ingestion.manager import InvalidExportError
from backend.src.sync import DOWNLOADS_SUBDIR, SyncConflictError, SyncService, sync_service

EMAIL = "jane.doe@example.com"
OTP_REQUIRED = {"status": "otp_required", "message": "OTP required"}


class FakeAutomator:
    """Implements the automator contract without a browser or network."""

    def __init__(self, login_results=None, otp_result=None, export_result="zip"):
        self.progress_callback = None
        self._is_initialized = False
        self.email = None
        self.login_results = list(login_results or [])
        self.otp_result = otp_result or {"status": "success", "message": "Login successful!"}
        self.export_result = export_result
        self.calls = []
        self.states_seen_during_export = []

    async def initialize(self, headless=None):
        self.calls.append("initialize")
        self._is_initialized = True

    async def login(self):
        self.calls.append("login")
        if self.progress_callback:
            self.progress_callback("logging_in", "Signing in to Oura...")
        return self.login_results.pop(0) if self.login_results else {"status": "success", "message": "ok"}

    async def submit_otp(self, otp):
        self.calls.append(("submit_otp", otp))
        return self.otp_result

    async def _export(self, save_dir):
        if self.progress_callback:
            self.progress_callback("waiting_for_export", "Waiting for Oura...")
        self.states_seen_during_export.append(config_manager.get_config()["state"])
        if self.export_result != "zip":
            return self.export_result
        path = os.path.join(save_dir, "oura-export.zip")
        with open(path, "wb") as f:
            f.write(b"PK fake export")
        return path

    async def request_new_export_and_download(self, save_dir):
        self.calls.append("request_new_export_and_download")
        return await self._export(save_dir)

    async def download_existing_export(self, save_dir):
        self.calls.append("download_existing_export")
        return await self._export(save_dir)

    async def clear_session(self):
        self.calls.append("clear_session")
        return True

    async def cleanup(self):
        self.calls.append("cleanup")
        self._is_initialized = False


class FakeIngest:
    def __init__(self, error=None):
        self.error = error
        self.paths = []

    def __call__(self, zip_path, work_dir=None):
        assert os.path.exists(zip_path)
        self.paths.append(zip_path)
        if self.error:
            raise self.error


@pytest.fixture(autouse=True)
def reset_state():
    config_manager.set_state(
        "idle", "", pending_action=None, last_error=None, last_run=None, last_scheduled_date=None,
        otp_requested_at=None, otp_unanswered=0, login_retry_after=None, login_retry_action=None,
        export_pending_since=None, export_last_check=None,
    )
    config_manager.update_config(email=EMAIL, schedule_time="11:00", is_active=True, headless=True)
    yield
    config_manager.update_config(email="")


def make_service(automator=None, ingest=None):
    return SyncService(automator or FakeAutomator(), config=config_manager, ingest=ingest or FakeIngest())


def run(coro):
    return asyncio.run(coro)


async def _start_and_wait(service, action="sync"):
    payload = await (service.start_sync() if action == "sync" else service.start_download())
    await service.wait()
    return payload


# --- OTP pause / resume ---


def test_login_needing_otp_pauses_in_otp_required_with_pending_action():
    automator = FakeAutomator(login_results=[OTP_REQUIRED])
    service = make_service(automator)

    started = run(_start_and_wait(service))
    assert started["busy"] is True and started["state"] == "preparing"

    status = service.status()
    assert status["state"] == "otp_required"
    assert status["pending_action"] == "sync"
    assert status["busy"] is False
    assert "j***@example.com" in status["message"]
    assert EMAIL not in status["message"]
    # The browser stays open so the code can be entered into the same login.
    assert "cleanup" not in automator.calls
    assert "request_new_export_and_download" not in automator.calls


def test_login_endpoint_flow_sets_pending_login():
    service = make_service(FakeAutomator(login_results=[OTP_REQUIRED]))
    status = run(service.login(email="other@example.com"))
    assert status["state"] == "otp_required"
    assert status["pending_action"] == "login"
    assert status["email"] == "other@example.com"


def test_submit_otp_resumes_the_pending_sync():
    automator = FakeAutomator(login_results=[OTP_REQUIRED])
    ingest = FakeIngest()
    service = make_service(automator, ingest)

    async def scenario():
        await _start_and_wait(service)
        assert service.status()["state"] == "otp_required"
        payload = await service.submit_otp("123456")
        assert payload["busy"] is True and payload["pending_action"] is None
        await service.wait()

    run(scenario())
    status = service.status()
    assert status["state"] == "completed"
    assert status["pending_action"] is None
    assert status["busy"] is False
    assert ("submit_otp", "123456") in automator.calls
    assert automator.calls.index(("submit_otp", "123456")) < automator.calls.index("request_new_export_and_download")
    assert len(ingest.paths) == 1


def test_submit_otp_with_resume_none_only_logs_in():
    automator = FakeAutomator(login_results=[OTP_REQUIRED])
    service = make_service(automator)

    async def scenario():
        await _start_and_wait(service)
        return await service.submit_otp("123456", resume="none")

    status = run(scenario())
    assert status["state"] == "completed"
    assert status["busy"] is False
    assert "request_new_export_and_download" not in automator.calls
    assert automator.calls[-1] == "cleanup"


def test_rejected_code_keeps_waiting_for_a_new_one():
    automator = FakeAutomator(
        login_results=[OTP_REQUIRED], otp_result={"status": "error", "message": "Invalid OTP code."}
    )
    service = make_service(automator)

    async def scenario():
        await _start_and_wait(service)
        return await service.submit_otp("000000")

    status = run(scenario())
    assert status["state"] == "otp_required"
    assert status["pending_action"] == "sync"
    assert status["busy"] is False
    assert "Invalid OTP code" in status["message"]


def test_submit_otp_without_a_pending_login_is_a_conflict():
    service = make_service()
    with pytest.raises(SyncConflictError):
        run(service.submit_otp("123456"))
    assert not service.busy


# --- Outcomes ---


def test_successful_ingestion_sets_completed_and_last_run(data_dir):
    config_manager.set_state("error", "old failure", last_error="old failure")
    automator = FakeAutomator()
    ingest = FakeIngest()
    service = make_service(automator, ingest)

    run(_start_and_wait(service, action="download"))

    status = service.status()
    assert status["state"] == "completed"
    assert status["last_error"] is None
    assert datetime.fromisoformat(status["last_run"]).tzinfo is not None
    assert "download_existing_export" in automator.calls
    assert automator.calls[-1] == "cleanup"
    # Downloads land in the data dir's downloads folder and are deleted after ingestion.
    assert os.path.dirname(ingest.paths[0]) == os.path.join(data_dir, DOWNLOADS_SUBDIR)
    assert os.listdir(os.path.join(data_dir, DOWNLOADS_SUBDIR)) == []


def test_progress_callback_updates_the_state():
    automator = FakeAutomator()
    service = make_service(automator)
    run(_start_and_wait(service))
    assert automator.states_seen_during_export == ["waiting_for_export"]

    # Outside a flow, stray progress updates are ignored.
    automator.progress_callback("downloading", "late update")
    assert service.status()["state"] == "completed"


@pytest.mark.parametrize(
    "automator, ingest, reason",
    [
        (FakeAutomator(), FakeIngest(error=InvalidExportError("not an Oura export")), "not an Oura export"),
        (FakeAutomator(export_result=None), FakeIngest(), "Oura did not provide an export"),
        (FakeAutomator(export_result={"status": "error", "message": "boom"}), FakeIngest(), "boom"),
    ],
)
def test_failure_sets_error_and_last_error(automator, ingest, reason):
    service = make_service(automator, ingest)
    run(_start_and_wait(service))

    status = service.status()
    assert status["state"] == "error"
    assert reason in status["last_error"]
    assert reason in status["message"]
    assert status["last_run"] is None
    assert status["busy"] is False
    assert automator.calls[-1] == "cleanup"


@pytest.mark.parametrize("flow", ["sync", "login", "background_login"])
def test_config_lock_timeout_still_closes_the_browser(monkeypatch, flow):
    automator = FakeAutomator()
    service = make_service(automator)

    async def fail_login(action):
        def locked(*args, **kwargs):
            raise ConfigLockTimeout("locked")
        monkeypatch.setattr(service, "_set_state", locked)  # every later state write times out
        raise ConfigLockTimeout("locked")

    monkeypatch.setattr(service, "_ensure_logged_in", fail_login)
    call = {"sync": lambda: service._run_flow("sync"), "login": service.login,
            "background_login": service._run_login}[flow]
    with pytest.raises(ConfigLockTimeout):
        run(call())
    assert automator.calls == ["cleanup"]


@pytest.mark.parametrize("kind", ["otp_success", "followup", "cancel"])
def test_config_lock_timeout_on_later_paths_still_closes_the_browser(monkeypatch, kind):
    automator = FakeAutomator()
    automator._is_initialized = True
    service = make_service(automator)

    def locked(*args, **kwargs):
        raise ConfigLockTimeout("locked")

    async def fail_login(action):
        monkeypatch.setattr(service, "_set_state", locked)
        raise asyncio.CancelledError() if kind == "cancel" else ConfigLockTimeout("locked")

    if kind == "otp_success":
        # the "Checking the login code..." write succeeds; the "completed" one after the login times out
        monkeypatch.setattr(service, "_login_succeeded", lambda: monkeypatch.setattr(service, "_set_state", locked))
        call = service._submit_otp_locked("123456", None)
    else:
        monkeypatch.setattr(service, "_ensure_logged_in", fail_login)
        call = service._run_flow("download", followup=kind == "followup")
    with pytest.raises(ConfigLockTimeout):
        run(call)
    assert automator.calls[-1:] == ["cleanup"]


def test_missing_email_is_an_error_without_starting_the_browser():
    config_manager.update_config(email="")
    automator = FakeAutomator()
    service = make_service(automator)
    run(_start_and_wait(service))
    assert service.status()["state"] == "error"
    assert "initialize" not in automator.calls


def test_errors_mask_email_addresses():
    automator = FakeAutomator(export_result={"status": "error", "message": f"Could not log in {EMAIL}"})
    service = make_service(automator)
    run(_start_and_wait(service))
    status = service.status()
    assert EMAIL not in status["message"] and EMAIL not in status["last_error"]
    assert "j***@example.com" in status["last_error"]


def test_restart_recovery_resets_interrupted_and_pending_states():
    service = make_service()
    config_manager.set_state("downloading", "Downloading...")
    service.recover_after_restart()
    assert service.status()["state"] == "idle"

    config_manager.set_state("otp_required", "Enter the code", pending_action="sync")
    service.recover_after_restart()
    status = service.status()
    assert status["state"] == "idle" and status["pending_action"] is None


# --- Scheduler ---


def _today_at(hour, minute=0, days=0):
    base = datetime.now().replace(hour=hour, minute=minute, second=0, microsecond=0)
    return base + timedelta(days=days)


def test_scheduler_does_not_run_while_otp_required():
    automator = FakeAutomator()
    service = make_service(automator)
    asked = _today_at(12)
    config_manager.set_state(
        "otp_required", "Enter the code", pending_action="sync", otp_requested_at=asked.isoformat()
    )

    assert run(service.scheduler_tick(now=asked + timedelta(minutes=5))) is False
    assert run(service.scheduler_tick(now=asked + timedelta(minutes=29))) is False
    assert automator.calls == []
    assert service.status()["state"] == "otp_required"
    assert service.status()["otp_requested_at"].startswith(asked.strftime("%Y-%m-%dT%H:%M"))


# --- Unanswered login codes ---


async def _tick_and_wait(service, now):
    started = await service.scheduler_tick(now=now)
    await service.wait()
    return started


def test_an_unanswered_code_expires_and_the_sync_is_retried_after_a_backoff():
    automator = FakeAutomator(login_results=[OTP_REQUIRED])
    service = make_service(automator)
    t0 = _today_at(11, 1)
    assert run(_tick_and_wait(service, t0)) is True  # the daily sync needs a code
    assert service.status()["state"] == "otp_required"
    config_manager.update_config(otp_requested_at=t0.isoformat())

    # Nobody enters it: after 30 minutes the waiting login is closed (no new code yet).
    assert run(_tick_and_wait(service, t0 + timedelta(minutes=31))) is False
    status = service.status()
    assert status["state"] == "idle" and status["login_retry_action"] == "sync"
    assert "wasn't entered in time" in status["message"] and "14:3" in status["message"]
    assert automator.calls[-1] == "cleanup"
    cfg = config_manager.get_config()
    assert cfg["otp_unanswered"] == 1 and cfg["last_scheduled_date"] is None

    # Nothing is retried before the backoff (3 hours) ends...
    calls = len(automator.calls)
    assert run(_tick_and_wait(service, t0 + timedelta(hours=2))) is False
    assert len(automator.calls) == calls
    # ... then the sync is retried, which asks for a new code (here: the saved login works).
    assert run(_tick_and_wait(service, t0 + timedelta(hours=3, minutes=35))) is True
    status = service.status()
    assert status["state"] == "completed" and status["login_retry_action"] is None
    assert status["login_retry_at"] is None
    assert config_manager.get_config()["otp_unanswered"] == 0
    assert automator.calls.count("request_new_export_and_download") == 1


def test_the_backoff_grows_with_each_unanswered_code():
    service = make_service(FakeAutomator())
    now = _today_at(12)
    hours = []
    for count in range(4):
        config_manager.set_state(
            "otp_required", "", pending_action="sync",
            otp_requested_at=(now - timedelta(hours=1)).isoformat(), otp_unanswered=count,
        )
        run(service.scheduler_tick(now=now))
        retry = datetime.fromisoformat(config_manager.get_config()["login_retry_after"])
        hours.append((retry - now).total_seconds() / 3600)
    assert hours == [3, 6, 12, 12]


def test_an_unanswered_code_for_a_manual_download_is_not_retried_automatically():
    service = make_service(FakeAutomator())
    now = _today_at(12)
    config_manager.set_state(
        "otp_required", "", pending_action="download", otp_requested_at=(now - timedelta(hours=1)).isoformat()
    )
    run(service.scheduler_tick(now=now))
    status = service.status()
    assert status["state"] == "idle" and status["login_retry_action"] == "download"
    assert status["login_retry_at"] is None
    assert "Send a new code" in status["message"]


def test_an_unanswered_code_for_a_pending_export_check_is_retried(clear_pending):
    automator = SlowExportAutomator()
    service = make_service(automator)
    now = _today_at(12)
    config_manager.set_state(
        "otp_required", "", pending_action="download", otp_requested_at=(now - timedelta(hours=1)).isoformat(),
        export_pending_since=(now - timedelta(days=1)).isoformat(timespec="seconds"),
        export_last_check=(now - timedelta(hours=1)).isoformat(timespec="seconds"),
    )
    run(service.scheduler_tick(now=now))
    assert service.status()["login_retry_at"] is not None
    assert run(_tick_and_wait(service, now + timedelta(hours=1))) is False  # backing off
    assert run(_tick_and_wait(service, now + timedelta(hours=3, minutes=1))) is True  # checks again
    assert "download_existing_export" in automator.calls


def test_send_new_code_restarts_the_waiting_flow_with_a_fresh_login():
    automator = FakeAutomator(login_results=[OTP_REQUIRED, OTP_REQUIRED])
    service = make_service(automator)
    run(_start_and_wait(service))
    assert service.status()["state"] == "otp_required"

    async def resend():
        payload = await service.send_new_code()
        await service.wait()
        return payload

    run(resend())
    # The old browser was closed (so Oura emails a new code) and the sync asked again.
    assert automator.calls.count("cleanup") >= 1
    assert automator.calls.count("login") == 2
    status = service.status()
    assert status["state"] == "otp_required" and status["pending_action"] == "sync"


def test_send_new_code_after_an_expired_code_resumes_that_flow():
    automator = FakeAutomator()
    service = make_service(automator)
    config_manager.set_state("idle", "", login_retry_action="download", otp_unanswered=2,
                             login_retry_after=_today_at(23).isoformat())

    async def resend():
        await service.send_new_code()
        await service.wait()

    run(resend())
    status = service.status()
    assert status["state"] == "completed"
    assert "download_existing_export" in automator.calls
    cfg = config_manager.get_config()
    assert cfg["otp_unanswered"] == 0 and cfg["login_retry_after"] is None


def test_send_new_code_without_a_waiting_login_is_a_conflict():
    service = make_service(FakeAutomator())
    with pytest.raises(SyncConflictError):
        run(service.send_new_code())
    assert not service.busy


def test_send_new_code_endpoint(client):
    res = client.post("/api/automation/send-new-code")
    assert res.status_code == 409


def test_scheduler_runs_once_per_day_after_the_scheduled_time():
    automator = FakeAutomator()
    service = make_service(automator)

    async def tick(now):
        started = await service.scheduler_tick(now=now)
        await service.wait()
        return started

    assert run(tick(_today_at(10, 59))) is False  # before the scheduled time
    assert run(tick(_today_at(11, 7))) is True  # first check after 11:00 (the exact minute was missed)
    assert service.status()["state"] == "completed"
    assert run(tick(_today_at(11, 8))) is False  # already ran today
    assert run(tick(_today_at(23, 59))) is False
    assert run(tick(_today_at(10, 0, days=1))) is False
    assert run(tick(_today_at(11, 0, days=1))) is True  # next day
    assert automator.calls.count("request_new_export_and_download") == 2


def test_scheduler_skips_when_inactive_busy_or_without_email():
    automator = FakeAutomator()
    service = make_service(automator)

    config_manager.update_config(is_active=False)
    assert run(service.scheduler_tick(now=_today_at(12))) is False
    config_manager.update_config(is_active=True, email="")
    assert run(service.scheduler_tick(now=_today_at(12))) is False
    config_manager.update_config(email=EMAIL)
    with service.exclusive():
        assert run(service.scheduler_tick(now=_today_at(12))) is False
    assert automator.calls == []


def test_next_run_is_computed_from_the_schedule():
    cfg = {"is_active": True, "email": EMAIL, "schedule_time": "11:00", "last_scheduled_date": None}
    morning = _today_at(9)
    assert datetime.fromisoformat(SyncService.next_run(cfg, now=morning)).hour == 11
    cfg["last_scheduled_date"] = morning.date().isoformat()
    next_run = datetime.fromisoformat(SyncService.next_run(cfg, now=_today_at(12)))
    assert next_run.date() == (morning + timedelta(days=1)).date()
    assert SyncService.next_run({**cfg, "is_active": False}, now=morning) is None


# --- HTTP wiring ---


def _wait_for_state(client, states, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        status = client.get("/api/automation/status").json()
        if status["state"] in states and not status["busy"]:
            return status
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {states}; last status: {status}")


def test_http_sync_pauses_for_otp_and_resumes_after_submit(app, monkeypatch):
    from fastapi.testclient import TestClient

    automator = FakeAutomator(login_results=[OTP_REQUIRED])
    ingest = FakeIngest()
    monkeypatch.setattr(sync_service, "automator", automator)
    monkeypatch.setattr(sync_service, "ingest", ingest)
    config_manager.update_config(is_active=False)  # keep the scheduler out of this test

    with TestClient(app, headers={"Authorization": "Bearer test-token"}) as client:
        res = client.post("/api/automation/sync")
        assert res.status_code == 202
        assert res.json()["busy"] is True

        status = _wait_for_state(client, {"otp_required", "error", "completed"})
        assert status["state"] == "otp_required" and status["pending_action"] == "sync"

        res = client.post("/api/automation/submit-otp", json={"otp": "123 456"})
        assert res.status_code == 200

        status = _wait_for_state(client, {"completed", "error"})
        assert status["state"] == "completed"
        assert status["last_run"] is not None

    assert ("submit_otp", "123456") in automator.calls
    assert len(ingest.paths) == 1


# --- Legacy config migration ---


def test_legacy_free_text_status_is_migrated(tmp_path, monkeypatch):
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(tmp_path))
    legacy = {
        "email": EMAIL,
        "schedule_time": "11:00",
        "status": "Ingestion Failed: bad file",
        "next_run": "2026-01-03 11:00:00",
        "last_run": "2026-01-02 03:04:05",
        "llm_host": "http://example:11434",
    }
    (tmp_path / "oura_config.json").write_text(json.dumps(legacy), encoding="utf-8")

    manager = ConfigManager()
    raw = json.loads((tmp_path / "oura_config.json").read_text(encoding="utf-8"))
    assert "status" not in raw and "next_run" not in raw
    cfg = manager.get_config()
    assert cfg["state"] == "error"
    assert cfg["last_error"] == "Ingestion Failed: bad file"
    assert cfg["last_run"].startswith("2026-01-02T03:04:05")
    assert cfg["llm_host"] == "http://example:11434"
    assert (tmp_path / "oura_config.json").stat().st_mode & 0o777 == 0o600


@pytest.mark.parametrize(
    "legacy_status, state",
    [("Idle", "idle"), ("Waiting for OTP...", "otp_required"), ("Error: x", "error"), ("Downloading...", "preparing")],
)
def test_legacy_status_mapping(tmp_path, monkeypatch, legacy_status, state):
    monkeypatch.setenv("CRACKED_OURA_DATA_DIR", str(tmp_path))
    (tmp_path / "oura_config.json").write_text(json.dumps({"status": legacy_status}), encoding="utf-8")
    assert ConfigManager().get_config()["state"] == state


# --- Export still being prepared after the in-browser wait ---


class SlowExportAutomator(FakeAutomator):
    """Oura hasn't finished the export: the request flow times out, downloads find nothing until `ready`."""

    def __init__(self):
        super().__init__()
        self.ready = False
        self.export_wait_timed_out = False

    async def request_new_export_and_download(self, save_dir):
        self.calls.append("request_new_export_and_download")
        self.export_wait_timed_out = True
        return None

    async def download_existing_export(self, save_dir):
        self.calls.append("download_existing_export")
        if not self.ready:
            return None
        return await self._export(save_dir)


def _pending_fields():
    cfg = config_manager.get_config()
    return cfg.get("export_pending_since"), cfg.get("export_last_check")


@pytest.fixture
def clear_pending():
    config_manager.set_state("idle", "", export_pending_since=None, export_last_check=None)
    yield
    config_manager.set_state("idle", "", export_pending_since=None, export_last_check=None)


def test_export_timeout_is_pending_not_an_error(clear_pending):
    automator = SlowExportAutomator()
    service = make_service(automator)
    run(_start_and_wait(service))
    status = service.status()
    assert status["state"] == "idle"
    assert status["last_error"] is None
    assert "still preparing" in status["message"]
    since, last = _pending_fields()
    assert since and last


def test_scheduler_follows_up_every_20_minutes_until_the_export_is_ready(clear_pending):
    automator = SlowExportAutomator()
    ingest = FakeIngest()
    service = make_service(automator, ingest)
    run(_start_and_wait(service))
    since, _ = _pending_fields()
    t0 = datetime.fromisoformat(since)

    async def tick(now):
        started = await service.scheduler_tick(now=now)
        await service.wait()
        return started

    # Too soon after the last check: nothing happens; no new export is requested.
    assert run(tick(t0 + timedelta(minutes=10))) is False
    # 20 minutes later: download-only check, still not ready -> stays pending, not an error.
    assert run(tick(t0 + timedelta(minutes=21))) is True
    assert service.status()["state"] == "idle" and service.status()["last_error"] is None
    assert _pending_fields()[0] == since
    # Next check finds the export and imports it; pending is cleared and today counts as synced.
    automator.ready = True
    assert run(tick(t0 + timedelta(minutes=42))) is True
    assert service.status()["state"] == "completed"
    assert _pending_fields() == (None, None)
    assert len(ingest.paths) == 1
    assert automator.calls.count("request_new_export_and_download") == 1
    assert config_manager.get_config()["last_scheduled_date"] == datetime.now().date().isoformat()


def test_daily_sync_does_not_request_a_new_export_while_one_is_pending(clear_pending):
    automator = SlowExportAutomator()
    service = make_service(automator)
    stamp = _today_at(12).isoformat(timespec="seconds")
    config_manager.set_state("idle", "", export_pending_since=stamp, export_last_check=stamp)
    assert run(service.scheduler_tick(now=_today_at(12, 5))) is False  # past 11:00, but pending
    assert "request_new_export_and_download" not in automator.calls


def test_pending_export_is_still_checked_every_20_minutes_after_days(clear_pending):
    automator = SlowExportAutomator()
    service = make_service(automator)
    since = _today_at(9)
    last = since + timedelta(days=3)
    config_manager.set_state(
        "idle",
        "",
        export_pending_since=since.isoformat(timespec="seconds"),
        export_last_check=last.isoformat(timespec="seconds"),
    )

    async def tick(now):
        started = await service.scheduler_tick(now=now)
        await service.wait()
        return started

    # Oura can take days: a 3-day-old export is still waited for, at the same pace (a slower
    # pace let Oura's login lapse and email a new code).
    assert run(tick(last + timedelta(minutes=15))) is False
    assert service.status()["last_error"] is None
    assert run(tick(last + timedelta(minutes=21))) is True
    assert service.status()["state"] == "idle" and service.status()["last_error"] is None
    assert _pending_fields()[0] == since.isoformat(timespec="seconds")
    assert "request_new_export_and_download" not in automator.calls


def test_pending_export_expires_after_11_days(clear_pending):
    automator = SlowExportAutomator()
    service = make_service(automator)
    stamp = _today_at(9).isoformat(timespec="seconds")
    config_manager.set_state("idle", "", export_pending_since=stamp, export_last_check=stamp)
    assert run(service.scheduler_tick(now=_today_at(9, 1, days=11))) is False
    status = service.status()
    assert status["state"] == "error" and "11 days" in status["last_error"]
    assert _pending_fields() == (None, None)
    assert automator.calls == []


def test_a_manual_sync_replaces_the_pending_export(clear_pending):
    automator = FakeAutomator()
    service = make_service(automator)
    stamp = _today_at(9).isoformat(timespec="seconds")
    config_manager.set_state("idle", "", export_pending_since=stamp, export_last_check=stamp)
    run(_start_and_wait(service))
    assert service.status()["state"] == "completed"
    assert _pending_fields() == (None, None)


def test_a_manual_sync_counts_as_todays_scheduled_sync():
    automator = FakeAutomator()
    service = make_service(automator)
    run(_start_and_wait(service))  # manual "Sync now" in the afternoon
    assert config_manager.get_config()["last_scheduled_date"] == datetime.now().date().isoformat()
    # The scheduler must not start a second sync (and a second export request / code email) today.
    assert run(service.scheduler_tick(now=_today_at(23, 0))) is False
    assert automator.calls.count("request_new_export_and_download") == 1
