import asyncio
import json
import logging
import os
import re
import shutil
import sys
import time
from typing import Any, Callable, Dict, List, Optional, Sequence

from playwright.async_api import (
    Browser,
    BrowserContext,
    Locator,
    Page,
    async_playwright,
)

from .config import config_manager
from .paths import get_user_data_dir

# Configure logging
logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("OuraAutomator")

SESSION_FILENAME = "oura_session.json"

# Called as callback(state, message); states come from the sync state vocabulary.
ProgressCallback = Callable[[str, str], None]

# Oura's "choose a verification method" screen renders one button per method and
# they all share name='selectedId'. Passkeys need a platform authenticator and
# can never work in an automated browser, so they are excluded first.
_PASSKEY_RE = re.compile(
    r"pass\s?key|webauthn|fido|security key|pääsyavain|패스키|パスキー", re.I
)
# '@' matches a label showing the destination address, whatever the language.
_EMAIL_CODE_RE = re.compile(
    r"@|mail|posti|courriel|correo|code|codic|c[oó]digo|kod|koodi"
    r"|이메일|코드|メール|コード",
    re.I,
)
_INVALID_CODE_TEXT_RE = re.compile(
    r"(invalid|incorrect|wrong|expired) (verification )?code|virheellinen koodi",
    re.I,
)

_OTP_INPUT_SELECTORS = (
    "input[name='otp']",
    "#otp-code",
    "input[name='verification_code']",
    "input[autocomplete='one-time-code']",
)
_EMAIL_INPUT_SELECTORS = ("input[name='username']", "input[type='email']")
_SUBMIT_SELECTORS = ("button[type='submit']", "#submit-button")
_DOWNLOAD_SELECTORS = (
    "button[aria-label='Download data']",
    "a[aria-label='Download data']",
    "button[aria-label*='ownload']",
    "a[aria-label*='ownload']",
    "a[download]",
)


def pick_verification_option(labels: Sequence[Optional[str]]) -> Optional[int]:
    """
    Chooses which "verification method" button to click.

    `labels` has one descriptor per visible option (its text plus identifying
    attributes such as `value`). Passkey options are dropped; among the rest an
    e-mail/code option wins, otherwise the last one (where Oura lists the
    fallback method). Returns None if no usable option is left.
    """
    usable = [
        i for i, label in enumerate(labels) if not _PASSKEY_RE.search(label or "")
    ]
    for i in usable:
        if _EMAIL_CODE_RE.search(labels[i] or ""):
            return i
    return usable[-1] if usable else None


def has_display() -> bool:
    """False on a Linux server with no X11/Wayland session, where a visible browser can't open."""
    if not sys.platform.startswith("linux"):
        return True
    return bool(os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))


def mask_email(email: Optional[str]) -> str:
    """Masks an address for logs: 'jane@example.com' -> 'j***@example.com'."""
    if not email:
        return "<no email>"
    local, sep, domain = email.strip().partition("@")
    if not sep:
        return "***"
    return f"{local[:1]}***@{domain}"


def get_session_path() -> str:
    """Where the Playwright storage state (Oura auth cookies) is kept."""
    return os.path.join(get_user_data_dir(), SESSION_FILENAME)


def _restrict_permissions(path: str) -> None:
    """Makes a credentials file readable by the current user only (POSIX)."""
    if os.name == "posix":
        os.chmod(path, 0o600)


def _write_private_json(path: str, data: Any) -> None:
    """Atomically writes JSON to a file that only the current user can read."""
    tmp_path = f"{path}.tmp"
    if os.path.exists(tmp_path):
        os.remove(tmp_path)
    fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f)
        os.replace(tmp_path, path)
    except BaseException:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)
        raise
    _restrict_permissions(path)


def migrate_legacy_session(session_path: str, legacy_path: str) -> bool:
    """
    Moves a session file from its old location (the process working directory)
    to `session_path`, once. Returns True if a file was migrated.
    """
    if os.path.exists(session_path) or not os.path.isfile(legacy_path):
        return False
    try:
        shutil.move(legacy_path, session_path)
    except OSError as e:
        # A cross-device move may have copied the file but failed to remove the
        # original (e.g. read-only directory); the copy is still usable.
        logger.warning(f"Could not fully migrate legacy session file: {e}")
    if not os.path.exists(session_path):
        return False
    _restrict_permissions(session_path)
    logger.info("Moved legacy session file into the user data directory.")
    return True


class OuraAutomator:
    """
    Automates Oura Web Dashboard interactions using Playwright.
    Handles Login, OTP verification, Data Export request, and File Download.
    """

    # A code we already asked for is treated as pending for this long; after
    # that, login() requests a fresh one instead of waiting on the old screen.
    OTP_REUSE_SECONDS = 10 * 60
    EXPORT_POLL_ATTEMPTS = 30  # ~2.5 hours total
    EXPORT_POLL_INTERVAL = 300  # seconds between checks

    def __init__(self):
        self.browser: Optional[Browser] = None
        self.context: Optional[BrowserContext] = None
        self.page: Optional[Page] = None
        self.playwright = None
        self._is_initialized = False
        self.storage_state_path = get_session_path()
        self.export_wait_timed_out = False
        # Sessions used to be written to the working directory (read-only in an
        # AppImage, and the repo root in dev); they are migrated on first use.
        self._legacy_storage_state_path = os.path.join(os.getcwd(), SESSION_FILENAME)
        self.email: Optional[str] = None
        self.password: Optional[str] = None
        self.base_url = "https://membership.ouraring.com"
        self.export_url = f"{self.base_url}/data-export"
        self.progress_callback: Optional[ProgressCallback] = None
        self._otp_requested_at: Optional[float] = None
        self._otp_email: Optional[str] = None
        self._otp_rejected = False

        # Use a writable directory for browsers
        self.browser_dir = os.path.join(get_user_data_dir(), "browsers")
        os.environ["PLAYWRIGHT_BROWSERS_PATH"] = self.browser_dir

    def _report_progress(self, state: str, message: str) -> None:
        """Forwards a progress update to `progress_callback`, if one is set."""
        if self.progress_callback is None:
            return
        try:
            self.progress_callback(state, message)
        except Exception as e:
            logger.warning(f"Progress callback failed: {e}")

    async def initialize(self, headless: Optional[bool] = None):
        """Initializes the Playwright browser session."""
        if self._is_initialized:
            return

        self._report_progress("preparing", "Starting the browser...")

        # Ensure browser is installed
        await self._ensure_browser_installed()

        config = config_manager.get_config()
        # If headless not provided, read from config
        if headless is None:
            headless = config.get("headless", True)
        if not headless and not has_display():
            logger.warning(
                "No display available (headless server); running the browser hidden."
            )
            headless = True

        # Load credentials from config if not already set
        if not self.email:
            self.email = config.get("email")
            self.password = config.get("password")

        logger.info(f"Initializing Playwright (Headless: {headless})")
        self.playwright = await async_playwright().start()

        launch_args = ["--start-maximized"]
        try:
            self.browser = await self.playwright.chromium.launch(
                headless=headless, args=launch_args
            )
        except Exception as e:
            logger.error(f"Failed to launch browser: {e}")
            logger.info("Retrying installation...")
            await self._ensure_browser_installed(force=True)
            self.browser = await self.playwright.chromium.launch(
                headless=headless, args=launch_args
            )

        # Load session if exists
        self._migrate_legacy_session()
        state = (
            self.storage_state_path if os.path.exists(self.storage_state_path) else None
        )
        if state:
            logger.info("Loading saved Oura session.")

        self.context = await self.browser.new_context(
            viewport={"width": 1920, "height": 1080}, storage_state=state
        )

        self.page = await self.context.new_page()
        self._is_initialized = True

    async def _ensure_browser_installed(self, force=False):
        """Checks if Chromium is installed and installs it if missing."""
        # Check if we suspect it's missing (simple check: is the dir empty?)
        if (
            not force
            and os.path.exists(self.browser_dir)
            and os.listdir(self.browser_dir)
        ):
            return

        logger.info("Installing Playwright Chromium browser...")
        self._report_progress(
            "preparing", "Installing the browser (Chromium). This only happens once."
        )

        try:
            # Import internal driver helpers to find the bundled Node.js
            from playwright._impl._driver import (
                compute_driver_executable,
                get_driver_env,
            )

            driver_executable, driver_cli = compute_driver_executable()
            env = get_driver_env()

            # Use the bundled Node.js to run the install command directly
            # This avoids recursive app launching

            logger.info(f"Using driver: {driver_executable} {driver_cli}")

            process = await asyncio.create_subprocess_exec(
                driver_executable,
                driver_cli,
                "install",
                "chromium",
                env=env,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            stdout, stderr = await process.communicate()

            if process.returncode != 0:
                logger.error(f"Browser install failed: {stderr.decode()}")
                raise Exception(f"Failed to install browser: {stderr.decode()}")

            logger.info("Browser installed successfully.")

        except Exception as e:
            logger.error(f"Browser installation error: {e}")
            raise

    async def start_login(self, email: str):
        """Initiates the login process with the provided email."""
        if not self._is_initialized:
            await self.initialize()
        self.email = email
        return await self.login()

    async def cleanup(self, save_session: bool = True):
        """
        Closes browser resources and stops Playwright. Safe to call twice.
        Saves the session first while on an authenticated Oura page: Oura refreshes its cookies
        during long waits, and a stale copy would force a new emailed code on the next sync.
        """
        if save_session and self._on_authenticated_page():
            try:
                await self.save_context()
            except Exception as e:
                logger.warning(f"Could not save the session before closing: {e}")
        for name, resource in (
            ("context", self.context),
            ("browser", self.browser),
        ):
            if resource:
                try:
                    await resource.close()
                except Exception as e:
                    logger.warning(f"Error closing {name}: {e}")
        if self.playwright:
            try:
                await self.playwright.stop()
            except Exception as e:
                logger.warning(f"Error stopping Playwright: {e}")
        self.context = None
        self.browser = None
        self.page = None
        self.playwright = None
        self._otp_requested_at = None
        self._otp_email = None
        self._otp_rejected = False
        self._is_initialized = False
        logger.info("OuraAutomator cleaned up.")

    async def clear_session(self) -> bool:
        """Clears stored session file and closes browser resources."""
        await self.cleanup(save_session=False)
        removed = False
        for path in {self.storage_state_path, self._legacy_storage_state_path}:
            if os.path.isfile(path):
                try:
                    os.remove(path)
                    removed = True
                except OSError as e:
                    logger.warning(f"Could not remove session file: {e}")
        if removed:
            logger.info("Session file removed.")
        return removed

    async def save_context(self):
        """Saves current browser context (cookies/local storage) to disk."""
        if not self.context:
            return
        state = await self.context.storage_state()
        try:
            _write_private_json(self.storage_state_path, state)
        except OSError as e:
            logger.warning(f"Could not save session: {e}")
            return
        logger.info(f"Session saved to {self.storage_state_path}")

    def _migrate_legacy_session(self) -> bool:
        return migrate_legacy_session(
            self.storage_state_path, self._legacy_storage_state_path
        )

    # --- Page helpers ---

    async def _first_visible(self, selectors: Sequence[str]) -> Optional[Locator]:
        """Returns the first visible match among `selectors` (strict-mode safe)."""
        for selector in selectors:
            locator = self.page.locator(selector).first
            try:
                if await locator.is_visible():
                    return locator
            except Exception:
                continue
        return None

    async def _find_otp_input(self) -> Optional[Locator]:
        return await self._first_visible(_OTP_INPUT_SELECTORS)

    # --- Login Logic ---

    async def login(self) -> Optional[Dict[str, str]]:
        """
        Executes the login flow.
        Returns a status dictionary ("success" or "otp_required"); raises on failure.
        """
        if not self.page:
            raise Exception("Page not initialized")

        # If a code was just emailed and the page is waiting for it, keep waiting:
        # submitting the email again would send a new code and invalidate the
        # one the user is about to type.
        on_otp_screen = await self._find_otp_input() is not None
        if on_otp_screen and self._pending_otp_reusable():
            logger.info("Verification code already requested; waiting for it.")
            return self._otp_required()

        self._report_progress("logging_in", "Signing in to Oura...")
        logger.info("Checking login status...")
        try:
            # Check if already on the correct domain or redirect to it
            if on_otp_screen or self.base_url not in self.page.url:
                await self.page.goto(self.base_url, timeout=60000)

            await self.page.wait_for_load_state("networkidle", timeout=10000)

            if self._is_logged_in():
                logger.info("Already logged in.")
                await self.save_context()
                return {"status": "success", "message": "Already logged in."}

            logger.info("Not logged in. Attempting login...")
            if not self.email:
                raise Exception("Login required but no email configured.")

            return await self._perform_login_actions()

        except Exception as e:
            logger.error(f"Login error: {e}")
            raise

    def _pending_otp_reusable(self) -> bool:
        """Whether the code on screen was requested recently, for this email."""
        if self._otp_rejected:
            # After a rejected code, asking to log in again means "send a new one".
            return False
        if self._otp_email and self.email:
            if self._otp_email.strip().lower() != self.email.strip().lower():
                return False
        if self._otp_requested_at is None:
            return True
        return time.monotonic() - self._otp_requested_at <= self.OTP_REUSE_SECONDS

    def _otp_required(self) -> Dict[str, str]:
        if self._otp_requested_at is None:
            self._otp_requested_at = time.monotonic()
        message = (
            f"Enter the verification code Oura emailed to {mask_email(self.email)}."
        )
        self._report_progress("otp_required", message)
        return {"status": "otp_required", "message": message}

    def _on_authenticated_page(self) -> bool:
        """True on any membership page we only see when signed in (not login/verification)."""
        if not self.context or not self.page:
            return False
        try:
            url = self.page.url
        except Exception:
            return False
        return url.startswith(self.base_url) and "login" not in url and "authn" not in url

    def _is_logged_in(self) -> bool:
        """Determines if user is logged in based on current URL."""
        if not self.page:
            return False
        url = self.page.url.rstrip("/")
        return (url == self.base_url) and ("login" not in url) and ("authn" not in url)

    async def _perform_login_actions(self) -> Dict[str, str]:
        """
        Interacts with the login form, handling email submission and checking
        for OTP requirements.
        """
        if "login" not in self.page.url and "authn" not in self.page.url:
            await self.page.goto(f"{self.base_url}/login", timeout=30000)

        # Fill Email (this requests a new code, so any pending one is void)
        self._otp_requested_at = None
        self._otp_email = self.email
        self._otp_rejected = False
        logger.info(f"Submitting email {mask_email(self.email)}")
        email_input = await self._first_visible(_EMAIL_INPUT_SELECTORS)
        if email_input is None:
            raise Exception("Could not find email input.")

        await email_input.fill(self.email)
        await email_input.dispatch_event("input")

        await self._click_submit()

        # Check for OTP or Password requirements
        otp_status = await self._check_otp_screen()
        if otp_status:
            return otp_status

        # Password fallback (unlikely for Oura's current flow but retained for
        # robustness)
        password_input = self.page.locator("input[type='password']").first
        if await password_input.is_visible():
            if not self.password:
                raise Exception("Password required but not configured.")
            await password_input.fill(self.password)
            await self.page.keyboard.press("Enter")

        # Final Verification
        await self.page.wait_for_load_state("networkidle")
        if not self._is_logged_in():
            # Re-check OTP in case of network lag
            otp_status = await self._check_otp_screen()
            if otp_status:
                return otp_status
            raise Exception("Login failed or incomplete.")

        logger.info("Login process completed successfully.")
        await self.save_context()
        return {"status": "success", "message": "Login successful"}

    async def _click_submit(self):
        """Clicks the submit button, handling various potential selectors."""
        submit_btn = await self._first_visible(_SUBMIT_SELECTORS)
        if submit_btn is not None:
            await submit_btn.click()
        else:
            await self.page.keyboard.press("Enter")

        await self.page.wait_for_timeout(3000)

    async def _find_verification_option(self) -> Optional[Locator]:
        """
        Returns the e-mail code button on Oura's "choose a verification method"
        screen, or None when that screen isn't shown.

        Every method button shares name='selectedId', so an unqualified locator
        matches several elements and trips Playwright's strict mode.
        """
        buttons = await self.page.locator("button[name='selectedId']").all()

        visible: List[Locator] = []
        labels: List[str] = []
        for btn in buttons:
            try:
                if not await btn.is_visible():
                    continue
                labels.append(
                    await btn.evaluate(
                        "b => [b.innerText, b.value, b.id, b.title,"
                        " b.getAttribute('aria-label'), b.dataset.testid]"
                        ".filter(Boolean).join(' ')"
                    )
                )
                visible.append(btn)
            except Exception:
                continue

        if not visible:
            return None

        index = pick_verification_option(labels)
        if index is None:
            raise Exception(
                "Oura only offered passkey sign-in, which can't be automated. "
                "Choose 'Email me a code' as a sign-in option and try again."
            )
        logger.info(f"Verification method: option {index + 1} of {len(visible)}.")
        return visible[index]

    async def _check_otp_screen(self) -> Optional[Dict[str, str]]:
        """
        Checks if OTP screen is active and handles the "choose a verification
        method" intermediate step if present.
        """
        if await self._find_otp_input() is None:
            option = await self._find_verification_option()
            if option is not None:
                logger.info("Requesting an email verification code...")
                await option.click()
                await self.page.wait_for_timeout(3000)

        # Check for OTP input visibility
        if await self._find_otp_input() is not None:
            logger.info("OTP Login required.")
            return self._otp_required()
        return None

    async def _otp_error_visible(self) -> bool:
        """Language-independent signs (plus known texts) that a code was rejected."""
        checks = (
            self.page.locator("input[aria-invalid='true']").first,
            self.page.get_by_text(_INVALID_CODE_TEXT_RE).first,
        )
        for locator in checks:
            try:
                if await locator.is_visible():
                    return True
            except Exception:
                continue
        return False

    async def _wait_for_login(self, timeout_s: float = 10) -> bool:
        """Waits briefly for the post-login redirect; stops early on an error."""
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            if self._is_logged_in():
                return True
            if await self._otp_error_visible():
                return False
            await self.page.wait_for_timeout(500)
        return self._is_logged_in()

    async def submit_otp(self, otp: str) -> Dict[str, str]:
        """Submits the provided OTP code to the active session."""
        if not self.page:
            return {"status": "error", "message": "Page not initialized"}

        logger.info("Submitting verification code.")
        self._report_progress("logging_in", "Verifying the code...")
        try:
            otp_input = await self._find_otp_input()
            if otp_input is None:
                raise Exception("Could not find OTP input field")

            await otp_input.fill(otp.strip())
            await otp_input.dispatch_event("input")

            await self._click_submit()
            try:
                await self.page.wait_for_load_state("networkidle", timeout=15000)
            except Exception:
                pass  # _wait_for_login below decides

            # Verify success
            if await self._wait_for_login():
                self._otp_requested_at = None
                logger.info("OTP Accepted. Login successful.")
                await self.save_context()
                return {"status": "success", "message": "Login successful!"}

            # Still asking for a code (or showing an error): it was not accepted.
            if (
                await self._find_otp_input() is not None
                or await self._otp_error_visible()
            ):
                logger.info("Verification code was rejected.")
                self._otp_rejected = True
                return {
                    "status": "error",
                    "message": "Invalid or expired verification code.",
                }
            return {"status": "error", "message": "Login failed (Unknown state)."}

        except Exception as e:
            logger.error(f"OTP submission error: {e}")
            return {"status": "error", "message": str(e)}

    # --- Data Export Logic ---

    async def request_new_export_and_download(self, save_dir: str):
        """
        Orchestrates the entire data export flow:
        1. Navigate to export page.
        2. Request a new export (if not already processing).
        3. Wait for Oura to generate the export (polling).
        4. Download the file.

        Returns the downloaded file path, None on failure, or
        {"status": "otp_required"} when a verification code is needed.
        """
        logger.info("Starting Data Request Flow...")
        # True only when the export was requested but Oura hadn't finished it within the wait
        # window (the caller can then check back later instead of reporting a failure).
        self.export_wait_timed_out = False
        if not self._is_initialized:
            await self.initialize()

        if not self.page:
            self.page = await self.context.new_page()

        try:
            # 1. Navigate
            if not await self._navigate_to_export_page():
                # Check if stuck on Login/OTP
                if "login" in self.page.url or "authn" in self.page.url:
                    return {"status": "otp_required"}
                return None

            # 2. Click Request Button (if available)
            self._report_progress(
                "requesting_export", "Requesting a new data export from Oura..."
            )
            if await self._click_request_export_button():
                logger.info("Export requested. Waiting for processing...")
            else:
                logger.info("Export might already be requested or button not found.")

            # 3. Wait for Processing
            is_ready = await self._wait_for_processing()
            if not is_ready:
                logger.warning("Timed out waiting for export processing.")
                self.export_wait_timed_out = True
                return None

            # 4. Download
            return await self._download_file(save_dir)

        except Exception as e:
            logger.error(f"Request automation failed: {e}")
            return None

    async def download_existing_export(self, save_dir: str):
        """
        Attempts to download an existing export without requesting a new one.
        Useful for quick checks or retrying a download.

        Returns the downloaded file path, None if no download was available,
        {"status": "otp_required"} or {"status": "error", "message": ...}.
        """
        logger.info("Starting Download Only Flow...")
        if not self._is_initialized:
            await self.initialize()

        if not self.page:
            self.page = await self.context.new_page()

        try:
            if not await self._navigate_to_export_page():
                return {"status": "otp_required"}

            return await self._download_file(save_dir)

        except Exception as e:
            logger.error(f"Download automation failed: {e}")
            return {"status": "error", "message": str(e)}

    async def _navigate_to_export_page(self) -> bool:
        """
        Navigates to the export page, handling potential login redirects and
        re-tries.
        """
        logger.info(f"Navigating to {self.export_url}")
        await self.page.goto(self.export_url, timeout=60000)

        # Poll for URL correctness (handling redirects)
        for _ in range(10):  # 10s timeout
            try:
                await self.page.wait_for_load_state("networkidle", timeout=2000)
            except Exception:
                pass

            current_url = self.page.url
            if "/data-export" in current_url:
                logger.info("Successfully arrived at data-export page.")
                return True

            # Handle Login Redirect
            if "login" in current_url or "authn" in current_url:
                logger.info("Redirected to login. Logging in...")
                login_result = await self.login()
                if login_result and login_result.get("status") == "otp_required":
                    return False
                # Retry nav after login
                await self.page.goto(self.export_url, timeout=30000)

            # Handle Home Page redirect (sometimes happens on first load)
            elif current_url.rstrip("/") == self.base_url:
                logger.info("Landed on Home Page. Retrying navigation to Export...")
                await self.page.goto(self.export_url, timeout=30000)

            await self.page.wait_for_timeout(1000)

        # Final check
        if "/data-export" not in self.page.url:
            # Drop the query string: auth URLs can carry tokens or the email.
            current = self.page.url.split("?")[0]
            logger.warning(f"Failed to reach export page. Current URL: {current}")
            return False

        return True

    async def _click_request_export_button(self) -> bool:
        """
        Finds and clicks the 'Request data export' button, handling various
        states (disabled, aria attributes).
        """
        # Find Request Button (Try likely selectors)
        target_btn = self.page.locator('[data-testid="pageSubtitle"] + button').first
        try:
            await target_btn.wait_for(state="visible", timeout=5000)
        except Exception:
            pass

        if not await target_btn.is_visible():
            target_btn = self.page.locator("main button").first
            try:
                await target_btn.wait_for(state="visible", timeout=5000)
            except Exception:
                pass

        if not await target_btn.is_visible():
            return False

        # Wait briefly for hydration
        await self.page.wait_for_timeout(5000)

        # Check if explicitly disabled in DOM
        is_disabled = await target_btn.get_attribute("disabled") is not None
        aria_disabled = await target_btn.get_attribute("aria-disabled") == "true"

        if is_disabled or aria_disabled:
            return False

        # Attempt Click
        try:
            # We try to wait for enabled state, but don't strictly block on it in
            # case of UI quirks
            try:
                await target_btn.wait_for(state="enabled", timeout=3000)
            except Exception:
                pass

            logger.info("Found Request button. Clicking...")
            await target_btn.click(timeout=5000)

            # Wait for state change confirmation
            await self.page.wait_for_timeout(2000)
            return True
        except Exception as e:
            logger.error(f"Click failed: {e}")
            return False

    async def _download_button(self) -> Optional[Locator]:
        """Returns a visible download control on the export page, or None."""
        return await self._first_visible(_DOWNLOAD_SELECTORS)

    async def _wait_for_processing(self) -> bool:
        """
        Polls until the export is actually downloadable.

        Oura leaves the Request button enabled right after it is clicked, so
        "button enabled again" is not a readiness signal; the download control
        is the only sign that the archive exists.
        """
        max_retries = self.EXPORT_POLL_ATTEMPTS
        poll_interval = self.EXPORT_POLL_INTERVAL

        for i in range(max_retries):
            if await self._download_button() is not None:
                logger.info("Export is ready for download.")
                return True

            self._report_progress(
                "waiting_for_export",
                f"Waiting for Oura to prepare the export (attempt {i + 1}/"
                f"{max_retries}, checking every {poll_interval // 60} min)...",
            )
            logger.info(
                f"Export still processing... (Attempt {i + 1}/{max_retries}) "
                f"- Next check in {poll_interval}s"
            )
            await self.page.wait_for_timeout(poll_interval * 1000)
            try:
                await self.page.reload()
                await self.page.wait_for_load_state("networkidle", timeout=30000)
                if self._on_authenticated_page():
                    await self.save_context()  # keep the refreshed cookies (see cleanup)
            except Exception as e:
                logger.warning(f"Reload while waiting for export failed: {e}")

        logger.warning("Export did not become downloadable within the wait window.")
        return False

    async def _download_file(self, save_dir: str) -> Optional[str]:
        """Finds the download button and handles the file save dialog."""
        download_btn = await self._download_button()
        if download_btn is None:
            # Give a slow-rendering page one more chance before giving up.
            await self.page.wait_for_timeout(10000)
            download_btn = await self._download_button()

        if download_btn is None:
            logger.warning("Download button not found.")
            return None

        logger.info("Download button found. Clicking...")
        self._report_progress("downloading", "Downloading the data export...")
        # The archive can be large; allow well over Playwright's 30s default.
        async with self.page.expect_download(timeout=600000) as download_info:
            await download_btn.click()

        download = await download_info.value
        filename = os.path.basename(download.suggested_filename)
        save_path = os.path.join(save_dir, filename)
        await download.save_as(save_path)
        logger.info(f"Downloaded to {save_path}")
        return save_path


automator = OuraAutomator()
