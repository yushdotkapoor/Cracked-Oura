"""conftest's guard: each test process (each xdist worker) has its own data directory, HOME and GNUPGHOME."""
import os

import pytest

import conftest
from conftest import _claim, _outside_real_home, _own_dir

VARIABLES = ("CRACKED_OURA_DATA_DIR", "HOME", "GNUPGHOME")


def test_this_process_holds_its_own_directories_outside_the_real_home():
    paths = [os.environ[name] for name in VARIABLES]
    assert paths[0] == conftest._DATA_DIR and len(set(paths)) == 3
    for path in paths:
        assert os.path.isdir(path) and os.stat(path).st_mode & 0o777 == 0o700
        assert _outside_real_home(path) == path
        # Held by this process, so any other claim fails: one from another worker as this one from a second descriptor.
        with pytest.raises(RuntimeError, match="another test process uses it"):
            _claim(path)


def test_the_real_home_and_anything_in_it_are_refused(tmp_path):
    link = tmp_path / "link"
    link.symlink_to(conftest._REAL_HOME)
    # ~/.local/share/CrackedOura is in the home too; a made-up name stands for it, so the real one is never looked at.
    for path in (conftest._REAL_HOME, str(link), os.path.join(conftest._REAL_HOME, "cracked-oura-test-never-made")):
        with pytest.raises(RuntimeError, match="in the real home"):
            _outside_real_home(path)


def test_a_new_directory_is_made_inside_the_given_one(tmp_path, monkeypatch):
    given = tmp_path / "given"                                   # made if missing
    monkeypatch.setenv("CRACKED_OURA_TEST_SCRATCH", str(given))
    path = _own_dir("CRACKED_OURA_TEST_SCRATCH")
    assert os.path.dirname(path) == os.path.realpath(given) and os.environ["CRACKED_OURA_TEST_SCRATCH"] == path
    with pytest.raises(RuntimeError, match="another test process uses it"):
        _claim(path)
