"""
Tests for the Oura browser automation that need no browser and no network.
Playwright pages are replaced with small fakes where page interaction matters.
"""

import asyncio
import json
import os
import stat
import time
from pathlib import Path

import pytest

from backend.src import automation
from backend.src.automation import (
    OuraAutomator,
    get_session_path,
    mask_email,
    migrate_legacy_session,
    pick_verification_option,
)

OTP_URL = "https://membership.ouraring.com/authn/otp"
BASE_URL = "https://membership.ouraring.com"


# --- Verification method picker ---


@pytest.mark.parametrize(
    "labels, expected",
    [
        # The upstream regression: passkey listed first, both name='selectedId'.
        (["Use passkey", "Email me a code"], 1),
        (["Email me a code", "Use passkey"], 0),
        (["Käytä pääsyavainta", "Lähetä koodi sähköpostiin"], 1),
        (["패스키 사용", "이메일로 코드 받기"], 1),
        (["パスキーを使用", "メールでコードを受け取る"], 1),
        # Language-independent: attribute values / masked address in the label.
        (["Использовать ключ webauthn", "Получить по почте email"], 1),
        (["Use passkey", "j***@example.com"], 1),
        # Single option (the old flow) and unknown labels fall back to the last.
        (["Send code"], 0),
        (["Lähetä"], 0),
        (["Option A", "Option B"], 1),
        (["", None], 1),
    ],
)
def test_pick_verification_option_prefers_email_code(labels, expected):
    assert pick_verification_option(labels) == expected


@pytest.mark.parametrize("labels", [[], ["Use passkey"], ["Passkey", "Pass key"]])
def test_pick_verification_option_never_picks_a_passkey(labels):
    assert pick_verification_option(labels) is None


# --- Email masking ---


@pytest.mark.parametrize(
    "email, masked",
    [
        ("jane.doe@example.com", "j***@example.com"),
        ("  j@example.com ", "j***@example.com"),
        ("not-an-address", "***"),
        ("", "<no email>"),
        (None, "<no email>"),
    ],
)
def test_mask_email(email, masked):
    assert mask_email(email) == masked


# --- Session storage ---


def _mode(path):
    return stat.S_IMODE(os.stat(path).st_mode)


@pytest.mark.parametrize("layout", ["as run", "cwd a prefix of the data dir"])
def test_session_path_is_in_user_data_dir(data_dir, tmp_path, monkeypatch, layout):
    if layout != "as run":
        # /x/oura-integ-data is not inside /x/oura-integ, though one path starts with the other.
        data_dir = str(tmp_path / "oura-integ-data")
        monkeypatch.setenv("CRACKED_OURA_DATA_DIR", data_dir)
        (tmp_path / "oura-integ").mkdir()
        monkeypatch.chdir(tmp_path / "oura-integ")
    path = get_session_path()
    assert os.path.dirname(path) == data_dir
    assert os.path.basename(path) == "oura_session.json"
    assert OuraAutomator().storage_state_path == path
    assert not Path(path).is_relative_to(os.getcwd())


def test_legacy_session_is_migrated_once(tmp_path):
    legacy = tmp_path / "cwd" / "oura_session.json"
    legacy.parent.mkdir()
    legacy.write_text('{"cookies": []}')
    os.chmod(legacy, 0o644)
    target = tmp_path / "data" / "oura_session.json"
    target.parent.mkdir()

    assert migrate_legacy_session(str(target), str(legacy)) is True
    assert not legacy.exists()
    assert target.read_text() == '{"cookies": []}'
    if os.name == "posix":
        assert _mode(target) == 0o600

    # An existing session is never overwritten by a stale legacy file.
    legacy.write_text('{"cookies": ["old"]}')
    assert migrate_legacy_session(str(target), str(legacy)) is False
    assert target.read_text() == '{"cookies": []}'


def test_automator_migrates_from_old_working_directory(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    (tmp_path / "oura_session.json").write_text("{}")
    bot = OuraAutomator()
    bot.storage_state_path = str(tmp_path / "data_session.json")

    assert bot._migrate_legacy_session() is True
    assert os.path.exists(bot.storage_state_path)
    assert not (tmp_path / "oura_session.json").exists()


class _FakeContext:
    def __init__(self, state):
        self._state = state

    async def storage_state(self, path=None):
        assert path is None, "state must be written by the automator, not Playwright"
        return self._state


def test_save_context_writes_owner_only_file(tmp_path):
    bot = OuraAutomator()
    bot.storage_state_path = str(tmp_path / "oura_session.json")
    state = {"cookies": [{"name": "session", "value": "secret"}], "origins": []}
    bot.context = _FakeContext(state)

    asyncio.run(bot.save_context())
    assert json.loads(open(bot.storage_state_path).read()) == state
    if os.name == "posix":
        assert _mode(bot.storage_state_path) == 0o600

    # Saving again keeps the permissions tight even if they were loosened.
    if os.name == "posix":
        os.chmod(bot.storage_state_path, 0o644)
    asyncio.run(bot.save_context())
    if os.name == "posix":
        assert _mode(bot.storage_state_path) == 0o600
    assert not os.path.exists(bot.storage_state_path + ".tmp")


def test_clear_session_removes_new_and_legacy_files(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    bot = OuraAutomator()
    bot.storage_state_path = str(tmp_path / "data_session.json")
    open(bot.storage_state_path, "w").close()
    open(tmp_path / "oura_session.json", "w").close()

    assert asyncio.run(bot.clear_session()) is True
    assert not os.path.exists(bot.storage_state_path)
    assert not (tmp_path / "oura_session.json").exists()
    assert asyncio.run(bot.clear_session()) is False


# --- Progress hook ---


def test_progress_callback_defaults_to_noop():
    bot = OuraAutomator()
    assert bot.progress_callback is None
    bot._report_progress("preparing", "nothing listens")  # must not raise


def test_progress_callback_receives_state_and_message():
    events = []
    bot = OuraAutomator()
    bot.progress_callback = lambda state, message: events.append((state, message))
    bot._report_progress("logging_in", "Signing in")
    assert events == [("logging_in", "Signing in")]


def test_failing_progress_callback_does_not_break_automation():
    def boom(state, message):
        raise RuntimeError("listener bug")

    bot = OuraAutomator()
    bot.progress_callback = boom
    bot._report_progress("downloading", "x")  # swallowed and logged


class _FakeLocator:
    def __init__(self, visible):
        self._visible = visible
        self.filled = None

    @property
    def first(self):
        return self

    async def is_visible(self):
        return self._visible

    async def fill(self, value):
        self.filled = value

    async def click(self, **kwargs):
        pass

    async def dispatch_event(self, *args):
        pass

    async def all(self):
        return [self] if self._visible else []


class _FakeKeyboard:
    def __init__(self, page):
        self.page = page

    async def press(self, key):
        # Submitting the OTP form succeeds and lands on the dashboard.
        self.page.url = BASE_URL


class _FakePage:
    """Just enough of a Playwright Page; selectors in `visible` are shown."""

    def __init__(self, url, visible=()):
        self.url = url
        self.visible = set(visible)
        self.gotos = []
        self.locators = {}
        self.keyboard = _FakeKeyboard(self)

    def locator(self, selector):
        loc = _FakeLocator(selector in self.visible)
        self.locators.setdefault(selector, []).append(loc)
        return loc

    def get_by_text(self, *args, **kwargs):
        return _FakeLocator(False)

    async def goto(self, url, **kwargs):
        self.gotos.append(url)
        self.url = BASE_URL  # pretend the saved session is still valid
        self.visible.clear()

    async def wait_for_timeout(self, ms):
        pass

    async def wait_for_load_state(self, *args, **kwargs):
        pass

    async def reload(self, *args, **kwargs):
        pass


def test_wait_for_export_reports_each_attempt():
    events = []
    bot = OuraAutomator()
    bot.page = _FakePage(f"{BASE_URL}/data-export")
    bot.progress_callback = lambda state, message: events.append((state, message))
    bot.EXPORT_POLL_ATTEMPTS = 3
    bot.EXPORT_POLL_INTERVAL = 0

    assert asyncio.run(bot._wait_for_processing()) is False
    assert [state for state, _ in events] == ["waiting_for_export"] * 3
    assert "1/3" in events[0][1] and "3/3" in events[2][1]


# --- Login: never burn a pending code ---


def _bot_on_otp_screen(events):
    bot = OuraAutomator()
    bot.email = "jane@example.com"
    bot.page = _FakePage(OTP_URL, visible={"input[name='otp']"})
    bot.progress_callback = lambda state, message: events.append((state, message))
    return bot


def test_login_while_code_pending_does_not_resubmit_email():
    events = []
    bot = _bot_on_otp_screen(events)
    bot._otp_requested_at = time.monotonic()
    bot._otp_email = "jane@example.com"

    result = asyncio.run(bot.login())

    assert result["status"] == "otp_required"
    assert "j***@example.com" in result["message"]
    assert "jane@" not in result["message"]
    assert bot.page.gotos == []
    assert "input[name='username']" not in bot.page.locators
    assert events[-1][0] == "otp_required"


def test_login_with_expired_code_starts_over():
    events = []
    bot = _bot_on_otp_screen(events)
    bot._otp_requested_at = time.monotonic() - bot.OTP_REUSE_SECONDS - 1

    result = asyncio.run(bot.login())

    assert bot.page.gotos == [BASE_URL]
    assert result["status"] == "success"
    assert ("logging_in", "Signing in to Oura...") in events


def test_login_after_a_rejected_code_requests_a_new_one():
    bot = _bot_on_otp_screen([])
    bot._otp_requested_at = time.monotonic()
    bot._otp_rejected = True

    asyncio.run(bot.login())
    assert bot.page.gotos == [BASE_URL]


def test_login_for_a_different_email_starts_over():
    bot = _bot_on_otp_screen([])
    bot._otp_requested_at = time.monotonic()
    bot._otp_email = "typo@example.com"

    asyncio.run(bot.login())
    assert bot.page.gotos == [BASE_URL]


def test_submit_otp_never_logs_the_code(caplog, tmp_path):
    events = []
    bot = _bot_on_otp_screen(events)
    bot.storage_state_path = str(tmp_path / "oura_session.json")
    with caplog.at_level("DEBUG", logger=automation.logger.name):
        result = asyncio.run(bot.submit_otp(" 482913 "))

    assert result["status"] == "success"
    filled = [loc.filled for loc in bot.page.locators["input[name='otp']"]]
    assert "482913" in filled
    assert "482913" not in caplog.text
    assert "jane@example.com" not in caplog.text
    assert events[0][0] == "logging_in"


def test_rejected_code_is_reported_and_not_reused(monkeypatch):
    bot = _bot_on_otp_screen([])
    bot.page.visible.add("button[type='submit']")  # submitting does not redirect

    async def no_redirect(self, timeout_s=10):
        return False

    monkeypatch.setattr(OuraAutomator, "_wait_for_login", no_redirect)

    result = asyncio.run(bot.submit_otp("000000"))

    assert result["status"] == "error"
    assert "Invalid or expired" in result["message"]
    assert bot._pending_otp_reusable() is False


@pytest.mark.parametrize(
    "platform, env, expected",
    [
        ("linux", {}, False),
        ("linux", {"DISPLAY": ":0"}, True),
        ("linux", {"WAYLAND_DISPLAY": "wayland-0"}, True),
        ("darwin", {}, True),
        ("win32", {}, True),
    ],
)
def test_has_display(monkeypatch, platform, env, expected):
    """A visible browser is impossible on a headless Linux server, so sync must fall back to headless."""
    monkeypatch.setattr(automation.sys, "platform", platform)
    monkeypatch.delenv("DISPLAY", raising=False)
    monkeypatch.delenv("WAYLAND_DISPLAY", raising=False)
    for key, value in env.items():
        monkeypatch.setenv(key, value)
    assert automation.has_display() is expected


class _UrlOnlyPage:
    def __init__(self, url):
        self.url = url


class _ClosableContext(_FakeContext):
    async def close(self):
        pass


@pytest.mark.parametrize(
    "url, saved",
    [
        ("https://membership.ouraring.com/data-export", True),  # signed in: keep refreshed cookies
        ("https://membership.ouraring.com/login?next=x", False),
        ("https://cloud.ouraring.com/authn/verify", False),
        ("about:blank", False),
    ],
)
def test_cleanup_saves_the_refreshed_session_only_when_signed_in(tmp_path, url, saved):
    bot = OuraAutomator()
    bot.storage_state_path = str(tmp_path / "oura_session.json")
    bot.context = _ClosableContext({"cookies": [{"name": "rotated", "value": "new"}], "origins": []})
    bot.page = _UrlOnlyPage(url)
    asyncio.run(bot.cleanup())
    assert os.path.exists(bot.storage_state_path) is saved
    assert bot.context is None and bot.page is None


def test_clear_session_does_not_save_before_removing(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    bot = OuraAutomator()
    bot.storage_state_path = str(tmp_path / "oura_session.json")
    bot.context = _ClosableContext({"cookies": [], "origins": []})
    bot.page = _UrlOnlyPage("https://membership.ouraring.com/data-export")
    asyncio.run(bot.clear_session())
    assert not os.path.exists(bot.storage_state_path)
