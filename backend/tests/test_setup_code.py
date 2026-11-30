import pytest

from backend.src.api import auth


@pytest.fixture(autouse=True)
def fresh_auth_state(app):
    auth._reset_state_for_tests()
    yield
    auth._reset_state_for_tests()


def test_pending_setup_code_is_reused_across_processes(data_dir):
    """Dev auto-reload imports the app twice; both processes must agree on one code."""
    path = auth._setup_code_path()
    written = path.read_text(encoding="utf-8").strip()

    auth._setup_code = None  # simulate a second process that hasn't issued a code yet
    auth._reuse_or_issue_setup_code()

    assert auth._setup_code == written
    assert path.read_text(encoding="utf-8").strip() == written


def test_new_code_is_issued_when_the_file_is_missing_or_garbage(data_dir):
    path = auth._setup_code_path()
    old = path.read_text(encoding="utf-8").strip()

    path.unlink()
    auth._reuse_or_issue_setup_code()
    fresh = path.read_text(encoding="utf-8").strip()
    assert auth._setup_code == fresh and fresh != old

    path.write_text("not-a-code\n", encoding="utf-8")
    auth._reuse_or_issue_setup_code()
    assert auth._setup_code != "not-a-code"
    assert len(auth._normalize_code(auth._setup_code)) == 12
