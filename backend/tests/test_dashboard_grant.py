"""
The dashboard token's delivery (amendment 30): `cli ring grant-dashboard` allows a phone one token and prints a
one-time code, and POST /api/ring/v1/dashboard-token uses the code up. Every token and code here is made up by the
code under test, in the test data directory.
"""

import json
import logging
import re
import threading

import pytest
from fastapi.testclient import TestClient

from backend.src import cli
from backend.src.api import auth
from backend.src.ring import devices

from test_ring_api import BASE, CERT, OTHER_CERT, api, assert_error

FIXTURES = (api,)  # pytest finds the fixture by its name in this module
URL = f"{BASE}/dashboard-token"
FACADE = "/api/app/v1/today"
REFUSED = (409, "dashboard_not_granted")


class Seconds:
    def __init__(self) -> None:
        self.now = 1_800_000_000

    def __call__(self) -> int:
        return self.now


@pytest.fixture
def clock(monkeypatch):
    seconds = Seconds()
    monkeypatch.setattr(devices, "_clock_s", seconds)
    return seconds


@pytest.fixture
def phone(api, clock):
    """(device id, client) of a phone whose first use is recorded, so a refusal leaves the file as it is."""
    device_id, client = api.device()
    assert client.get(f"{BASE}/status").status_code == 200
    return device_id, client


def _ask(client, code):
    return client.post(URL, content=json.dumps({"code": code}).encode())


def _grant(name="phone") -> str:
    return devices.grant_dashboard(name)[0]


def _token(client) -> str:
    res = _ask(client, _grant())
    assert res.status_code == 200, res.text
    return res.json()["token"]


def _raw() -> bytes:
    return devices._path().read_bytes()


def _edit(device_id, **fields) -> None:
    """Writes these fields into the device's entry, as another program could."""
    data = json.loads(_raw())
    data["devices"][device_id].update(fields)
    devices._path().write_text(json.dumps(data), encoding="utf-8")
    devices._reset_for_tests()


def _wrong(code: str) -> str:
    return ("B" if code[0] == "A" else "A") + code[1:]


def _entries() -> list:
    return [(d["name"], d["scope"], d["revoked"]) for d in devices.list_devices()]


def _dashboard(app, token, cert=CERT) -> TestClient:
    headers = {"Authorization": f"Bearer {token}", "X-Client-Fingerprint": cert}
    return TestClient(app, headers=headers)


# --- one code, one token ---------------------------------------------------------------------------


def test_the_right_code_gives_a_token_that_opens_the_facade(api, app, phone):
    _, client = phone
    code, replaces = devices.grant_dashboard("phone")
    assert devices.GRANT_CODE_RE.fullmatch(code) and not replaces
    assert code.encode() not in _raw()
    res = _ask(client, code)
    assert res.status_code == 200 and set(res.json()) == {"contract", "token"}
    assert res.json()["contract"] == 1 and res.headers["cache-control"] == "no-store"
    token = res.json()["token"]
    assert token.startswith("cod1_") and token.encode() not in _raw()
    assert devices.GRANT_KEY.encode() not in _raw()
    assert _entries() == [("phone", "ring", False), ("phone-dash", "dashboard", False)]
    assert _dashboard(app, token).get(FACADE).status_code in (200, 404)  # 404: no data
    assert_error(_dashboard(app, token, OTHER_CERT).get(FACADE), 401, "bad_token")
    assert client.get(f"{BASE}/status").status_code == 200  # the ring token still works


def test_a_code_works_once(phone):
    _, client = phone
    code = _grant()
    token = _ask(client, code).json()["token"]
    before = _raw()
    assert_error(_ask(client, code), *REFUSED)
    assert _raw() == before and devices.verify_dashboard(token, CERT)


def test_no_grant_and_a_wrong_code_change_nothing(phone):
    _, client = phone
    before = _raw()
    assert_error(_ask(client, "ABCDEFGH"), *REFUSED)
    assert _raw() == before
    code = _grant()
    before = _raw()
    assert_error(_ask(client, _wrong(code)), *REFUSED, code)
    assert _raw() == before
    assert _ask(client, code).status_code == 200


@pytest.mark.parametrize(
    "seconds, status", [(0, 200), (599, 200), (600, 409), (601, 409), (-1, 409)]
)
def test_a_grant_lasts_ten_minutes_and_not_over_a_clock_set_back(
    phone, clock, seconds, status
):
    code = _grant()
    clock.now += seconds
    assert _ask(phone[1], code).status_code == status


def test_parallel_requests_get_one_token(phone):
    device_id, _ = phone
    code, results, gate = _grant(), [], threading.Barrier(8)

    def work():
        gate.wait()
        results.append(devices.redeem_dashboard_grant(device_id, code))

    threads = [threading.Thread(target=work) for _ in range(8)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(60)
    won = [token for token in results if token is not None]
    assert len(results) == 8 and len(won) == 1
    assert devices.verify_dashboard(won[0], CERT) and len(devices.list_devices()) == 2


def test_the_checks_are_made_on_the_file_under_the_lock(phone, monkeypatch):
    """A grant used up between the request and the lock gives nothing: no check rests on an earlier read."""
    device_id, _ = phone
    code, real = _grant(), devices._mutate

    def late(fn, wait=True):
        monkeypatch.setattr(devices, "_mutate", real)
        assert devices.redeem_dashboard_grant(device_id, code) is not None
        return real(fn, wait)

    monkeypatch.setattr(devices, "_mutate", late)
    assert devices.redeem_dashboard_grant(device_id, code) is None


def test_a_new_grant_replaces_the_old_code(phone):
    _, client = phone
    first, second = _grant(), _grant()
    assert_error(_ask(client, first), *REFUSED)
    assert _ask(client, second).status_code == 200


def test_a_new_token_replaces_a_live_and_a_revoked_one(phone):
    _, client = phone
    first = _token(client)
    code, replaces = devices.grant_dashboard("phone")
    assert replaces and devices.verify_dashboard(
        first, CERT
    )  # live until the code is used
    second = _ask(client, code).json()["token"]
    assert devices.verify_dashboard(first, CERT) is None
    assert devices.verify_dashboard(second, CERT)
    assert devices.revoke_device("phone-dash") is True
    code, replaces = devices.grant_dashboard("phone")
    assert not replaces
    third = _ask(client, code).json()["token"]
    assert devices.verify_dashboard(second, CERT) is None
    assert devices.verify_dashboard(third, CERT)
    assert _entries() == [("phone", "ring", False), ("phone-dash", "dashboard", False)]


def test_a_failed_write_changes_nothing_and_the_code_still_works(phone, monkeypatch):
    _, client = phone
    code = _grant()
    before = _raw()

    def full(*_):
        raise OSError(28, "No space left on device")

    with monkeypatch.context() as patch:
        patch.setattr(devices, "write_private", full)
        res = _ask(client, code)
    assert res.status_code == 500 and res.json()["code"] == "internal"
    assert _raw() == before
    assert _ask(client, code).status_code == 200


# --- whose grant it is -----------------------------------------------------------------------------


def test_another_phone_cannot_use_the_code(api, phone):
    _, tablet = api.device("tablet", OTHER_CERT)
    code = _grant()
    assert_error(_ask(tablet, code), *REFUSED)
    assert _ask(phone[1], code).status_code == 200
    assert "tablet-dash" not in [name for name, _, _ in _entries()]


def test_another_certificate_is_a_bad_token_and_the_grant_stays(phone):
    _, client = phone
    code = _grant()
    body = json.dumps({"code": code}).encode()
    res = client.post(URL, content=body, headers={"X-Client-Fingerprint": OTHER_CERT})
    assert_error(res, 401, "bad_token")
    assert _ask(client, code).status_code == 200


def test_only_a_ring_token_may_ask(api, app, phone):
    _, client = phone
    token, code = _token(client), _grant()
    session = api.anon()
    auth.set_password("made-up passphrase for this test")
    login = session.post(
        "/api/auth/login", json={"password": "made-up passphrase for this test"}
    )
    assert login.status_code == 200, login.text
    for other in (session, api.owner(), _dashboard(app, token)):
        assert_error(_ask(other, code), 403, "scope")
    assert_error(_ask(api.anon(), code), 401, "no_credentials")
    assert_error(client.get(URL), 404, "not_found")
    assert_error(client.get(FACADE), 403, "scope")  # a ring token reads no health data
    assert _ask(client, code).status_code == 200


# --- revoking --------------------------------------------------------------------------------------


@pytest.mark.parametrize("had_token", [False, True])
@pytest.mark.parametrize("name", ["phone", "phone-dash"])
def test_either_revoke_withdraws_an_open_grant(phone, capsys, name, had_token):
    device_id, client = phone
    if had_token:
        _token(client)
    code = _grant()
    assert cli.main(["ring", "revoke-device", name]) == 0
    said = f"Device {name} is revoked: its token is no longer accepted.\n"
    assert capsys.readouterr().out.startswith(said)
    assert devices.GRANT_KEY.encode() not in _raw()
    assert devices.redeem_dashboard_grant(device_id, code) is None
    assert _entries()[0] == ("phone", "ring", name == "phone")
    assert all(revoked for _, scope, revoked in _entries() if scope == "dashboard")


def test_revoke_names_a_dashboard_token_made_just_before_its_lock(
    phone, capsys, monkeypatch
):
    """The phone uses its code after the command has started and before the command's write has the lock."""
    _, client = phone
    code, made = _grant(), []
    real = devices._mutate

    def mutate(fn, *args, **kwargs):
        if not made:
            made.append(None)  # the phone's own write comes through here too
            made[0] = _ask(client, code).json()["token"]
        return real(fn, *args, **kwargs)

    monkeypatch.setattr(devices, "_mutate", mutate)
    assert cli.main(["ring", "revoke-device", "phone"]) == 0
    out = capsys.readouterr().out
    assert "Its dashboard token phone-dash is revoked too." in out
    assert devices.verify_dashboard(made[0], CERT) is None


def test_revoking_a_revoked_dashboard_again_withdraws_a_new_grant(phone):
    """The grant is then the only thing that changes in the file, so it alone must cause the write."""
    device_id, client = phone
    _token(client)
    assert devices.revoke_device("phone-dash") is True
    code = _grant()
    assert devices.revoke_device("phone-dash") is True
    assert devices.GRANT_KEY.encode() not in _raw()
    assert devices.redeem_dashboard_grant(device_id, code) is None


def test_revoking_one_phone_leaves_the_grant_of_another(api, phone):
    api.device("tablet", OTHER_CERT)
    code = _grant()
    assert devices.revoke_device("tablet") is True
    assert devices.revoke_device("tablet-dash") is False  # no such entry and no grant
    assert _ask(phone[1], code).status_code == 200


def test_a_revoked_phone_with_a_grant_left_over_gets_nothing(phone):
    """An older server revokes without withdrawing the grant, which it does not know."""
    device_id, _ = phone
    code = _grant()
    _edit(device_id, revoked_at="2027-01-01T00:00:00+00:00")
    assert devices.redeem_dashboard_grant(device_id, code) is None


# --- what is refused -------------------------------------------------------------------------------


@pytest.mark.parametrize(
    "body",
    [
        b"",
        b"{}",
        b"[]",
        b'{"code": 7}',
        b'{"code": "abcdefgh"}',
        b'{"code": "ABCD-EFGH"}',
        b'{"code": "ABCDEFGHJ"}',
        b'{"code": "ABCDEFGH", "x": 1}',
        b'{"code": "ABCDEFGH\\n"}',
    ],
)
def test_a_bad_body_is_refused(phone, body):
    assert_error(phone[1].post(URL, content=body), 400, "bad_body")


def test_the_body_is_capped_by_its_declared_length(phone):
    _, client = phone
    code = _grant()
    body = json.dumps({"code": code}).encode()
    before = _raw()
    assert_error(client.post(URL, content=iter([body])), 411, "length_required")
    assert_error(client.post(URL, content=body.ljust(4097)), 413, "too_large")
    assert _raw() == before
    assert client.post(URL, content=body.ljust(4096)).status_code == 200


@pytest.mark.parametrize(
    "damaged",
    [
        7,
        None,
        [],
        {},
        {"code_sha256": 1, "expires_at": 1_800_000_100},
        {"code_sha256": "\ud800", "expires_at": 1_800_000_100},
        {"code_sha256": "0" * 64, "expires_at": True},
        {"code_sha256": "0" * 64, "expires_at": "soon"},
    ],
)
def test_a_damaged_grant_is_no_grant_and_uploads_go_on(phone, damaged):
    device_id, client = phone
    _edit(device_id, dashboard_grant=damaged)
    assert_error(_ask(client, "ABCDEFGH"), *REFUSED)
    assert client.get(f"{BASE}/status").status_code == 200
    assert _ask(client, _grant()).status_code == 200  # a new grant repairs it


def test_who_cannot_be_granted(api, clock):
    api.role("scratch")
    api.device("bare", None)
    api.device("phone")
    api.device("tablet")
    tablet_id = next(d["id"] for d in devices.list_devices() if d["name"] == "tablet")
    _edit(tablet_id, name="phone-dash")  # an older server allowed such a ring device
    before = _raw()
    for name, why in (
        ("bare", "not an unrevoked ring device with a certificate"),
        ("missing", "not an unrevoked ring device with a certificate"),
        ("x" * 28, "at most 27 characters"),
        ("phone", "'phone-dash' is taken"),
    ):
        with pytest.raises(devices.DeviceError, match=why):
            devices.grant_dashboard(name)
    assert _raw() == before


def test_a_ring_device_that_took_the_dashboard_name_refuses_the_code(api, phone):
    """An older server allows a ring device named "phone-dash" while the grant is open."""
    code = _grant()
    tablet_id, _ = api.device("tablet")
    _edit(tablet_id, name="phone-dash")
    before = _raw()
    assert_error(_ask(phone[1], code), *REFUSED)
    assert _raw() == before


def test_a_dashboard_entry_cannot_be_granted(phone):
    _token(phone[1])
    with pytest.raises(devices.DeviceError, match="not an unrevoked ring device"):
        devices.grant_dashboard("phone-dash")


def test_three_hundred_guesses_then_the_rate_limit(api, clock):
    _, client = api.device()
    code = _grant()
    assert {_ask(client, _wrong(code)).status_code for _ in range(300)} == {409}
    res = _ask(client, code)
    assert res.status_code == 429 and res.json()["code"] == "rate"


# --- listings, logs and the command ----------------------------------------------------------------


def test_the_status_lists_upload_devices_only(api, phone):
    _token(phone[1])
    listed = api.owner().get(f"{BASE}/status").json()["devices"]
    assert [d["name"] for d in listed] == ["phone"]


def test_neither_code_nor_token_is_logged(phone, caplog):
    caplog.set_level(logging.DEBUG)
    code = _grant()
    _ask(phone[1], _wrong(code))
    token = _ask(phone[1], code).json()["token"]
    for secret in (code, _wrong(code), token, token[14:]):
        assert secret not in caplog.text


def test_the_command_prints_the_code_and_what_to_do(phone, capsys):
    instructions = (
        "On that phone, open Today, tap Get access and type the code. It works once, within 10 minutes, and only "
        "on that phone. Running this command again replaces it.\n"
    )
    form = r"Dashboard code for phone: ([A-Z2-9]{4})-([A-Z2-9]{4})\n"
    assert cli.main(["ring", "grant-dashboard", "phone"]) == 0
    out, err = capsys.readouterr()
    shown = re.fullmatch(form + re.escape(instructions), out)
    assert shown and err == ""
    assert _ask(phone[1], shown[1] + shown[2]).status_code == 200

    assert cli.main(["ring", "grant-dashboard", "phone"]) == 0
    stops = "The dashboard access phone has now stops when the code is used.\n"
    assert re.fullmatch(form + re.escape(instructions + stops), capsys.readouterr().out)


def test_the_command_refuses_with_the_reason(phone, capsys):
    before = _raw()
    assert cli.main(["ring", "grant-dashboard", "ipad"]) == 1
    assert capsys.readouterr() == (
        "",
        "Error: 'ipad' is not an unrevoked ring device with a certificate. Nothing was changed.\n",
    )
    assert cli.main(["ring", "grant-dashboard", "x" * 28]) == 1
    assert capsys.readouterr() == (
        "",
        "Error: A device with a dashboard token has a name of at most 27 characters. Nothing was changed.\n",
    )
    assert _raw() == before
