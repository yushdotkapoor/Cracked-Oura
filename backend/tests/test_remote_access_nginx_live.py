"""
Live traffic through the nginx site oura-access.sh renders (audit PKG-10, critic-fu-nginx-e2e-and-ipv4-host-2).

A throwaway PKI made by oura-access.sh itself (init, add-device), the site rendered by its own `render`, run by
a scratch nginx as this user (`nginx -p <scratch>`, daemon off, nothing under /etc) on a free 28xxx port, in
front of a stub backend on another. Then real TLS clients check the promise of the template's header: a client
without one of our device certificates gets no HTTP answer at all, and a certified one gets the backend's
answers unchanged. Skipped when nginx is not installed. nginx and the stub are stopped by PID at the end.
"""
import random
import shutil
import socket
import ssl
import subprocess
import sys
import time
from pathlib import Path

import pytest

from test_remote_access_script import NGINX, SCRIPT, TEMPLATE, Sandbox

pytestmark = pytest.mark.skipif(not NGINX, reason="nginx is not installed")

LIVE_HOST = "ring.test"

# The stub backend: answers GET /status/<code> with that code and a body naming it and the
# X-Client-Fingerprint it was sent, so a test sees exactly what the backend got and gave.
STUB = r'''
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        code = int(self.path.rsplit("/", 1)[-1]) if self.path.startswith("/status/") else 404
        body = f"stub {code} fp={self.headers.get('X-Client-Fingerprint')}\n".encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("X-Stub", "yes")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

server = HTTPServer(("127.0.0.1", 0), Handler)   # port 0: the kernel picks a free one, no race
print(server.server_address[1], flush=True)
server.serve_forever()
'''


def _free_port() -> int:
    for port in random.sample(range(28100, 29000), 900):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", port))
            except OSError:
                continue
        return port
    raise RuntimeError("no free port in 28100-28999")


def _nginx_started(proc: subprocess.Popen, pid_file: Path) -> bool:
    """
    True once this nginx has bound its port: it writes its pid file only after that. False when it exited, as it
    does when another process took the port after _free_port let it go. Not a connect: that may reach the other
    process.
    """
    for _ in range(150):
        if proc.poll() is not None:
            return False
        if pid_file.exists() and pid_file.read_text().strip() == str(proc.pid):
            return True
        time.sleep(0.1)
    raise RuntimeError("nginx neither started nor exited")


class Site:
    def __init__(self, port: int, devices: Path, fingerprints: dict, backend_port: int):
        self.port, self.devices, self.fingerprints, self.backend_port = port, devices, fingerprints, backend_port

    def ask(self, request: bytes, sni=LIVE_HOST, device=None) -> tuple:
        """("alert", reason) when the TLS handshake fails, else ("closed", every byte nginx sent until it closed)."""
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE   # the server is under test, not the client
        if device:
            ctx.load_cert_chain(self.devices / f"{device}.crt", self.devices / f"{device}.key")
        with socket.create_connection(("127.0.0.1", self.port), timeout=10) as raw:
            try:
                conn = ctx.wrap_socket(raw, server_hostname=sni)
            except ssl.SSLError as e:
                return "alert", str(e)
            data = b""
            try:
                conn.sendall(request)
                while chunk := conn.recv(65536):
                    data += chunk
            except (ssl.SSLError, ConnectionResetError, BrokenPipeError):
                pass   # a reset after 444 is a close too; what counts is the bytes that came before it
            return "closed", data


@pytest.fixture(scope="module")
def site(tmp_path_factory):
    box = Sandbox(tmp_path_factory.mktemp("ra-live"))
    box.add_tree("new", SCRIPT.read_bytes(), TEMPLATE.read_bytes())
    prefix = box.root / "ngx"
    temp_paths = "".join(
        f"    {kind}_temp_path {prefix}/tmp-{kind};\n" for kind in ("client_body", "proxy", "fastcgi", "uwsgi", "scgi")
    )
    env = {"PATH": "/usr/bin:/bin", "HOME": str(box.home)}
    procs = []
    try:
        procs.append(subprocess.Popen([sys.executable, "-c", STUB], env=env, text=True,
                                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL))
        backend_port = int(procs[-1].stdout.readline())
        # access.env's PORT is not used: render takes the address to listen on.
        done = box.run("new", "init", LIVE_HOST, "28100", BACKEND_PORT=str(backend_port))
        assert done.returncode == 0, done.stderr
        for name in ("mac", "gone"):
            assert box.run("new", "add-device", name).returncode == 0
        pki = box.pki("new")
        conf_dir = box.root / "ngx" / "cracked-oura"
        conf_dir.mkdir(parents=True)
        for name in ("ca.crt", "server.crt", "server.key"):
            shutil.copy(pki / name, conf_dir / name)
        lines = (pki / "devices.map").read_text().splitlines()
        fingerprints = {line.rsplit("# ", 1)[1]: line.split()[0] for line in lines}
        # "gone" is signed by our CA but off the device list, as after revoke-device.
        (conf_dir / "devices.map").write_text("".join(f"{line}\n" for line in lines if not line.endswith("# gone")))
        (prefix / "nginx.conf").write_text(
            f"daemon off;\npid {prefix}/nginx.pid;\nerror_log {prefix}/error.log;\nevents {{}}\n"
            f"http {{\n    access_log off;\n{temp_paths}    include {prefix}/site.conf;\n}}\n"
        )
        assert str(prefix).startswith("/tmp/"), "nginx runs only with a throwaway prefix under /tmp"
        for _ in range(5):   # another process may take the free port before nginx binds it: try another
            port = _free_port()
            rendered = box.run("new", "render", f"127.0.0.1:{port}", str(conf_dir))
            assert rendered.returncode == 0, rendered.stderr
            (prefix / "site.conf").write_text(rendered.stdout)
            procs.append(subprocess.Popen(
                [NGINX, "-p", str(prefix), "-c", str(prefix / "nginx.conf"), "-e", str(prefix / "error.log")],
                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
            if _nginx_started(procs[-1], prefix / "nginx.pid"):
                break
        else:
            raise RuntimeError(f"nginx did not start; see {prefix}/error.log")
        yield Site(port, pki / "devices", fingerprints, backend_port)
    finally:
        for proc in procs:
            proc.terminate()   # SIGTERM to the nginx master stops its workers too
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


def _get(path: str = "/", host: str = LIVE_HOST, extra: str = "") -> bytes:
    return f"GET {path} HTTP/1.1\r\nHost: {host}\r\n{extra}Connection: close\r\n\r\n".encode()


NO_CERT_REQUESTS = {
    "right host": _get(),
    "other host": _get(host="elsewhere.test"),
    "host with port": _get(host=f"{LIVE_HOST}:1"),
    "http/1.0 without host": b"GET / HTTP/1.0\r\n\r\n",
    "http/1.1 without host": b"GET / HTTP/1.1\r\n\r\n",
    "trace": f"TRACE / HTTP/1.1\r\nHost: {LIVE_HOST}\r\n\r\n".encode(),
    "trace, other host": b"TRACE / HTTP/1.1\r\nHost: elsewhere.test\r\n\r\n",
    "unknown method": f"BREW / HTTP/1.1\r\nHost: {LIVE_HOST}\r\n\r\n".encode(),
    "garbage": b"\x01\x02 nonsense\r\n\r\n",
    "bad header": f"GET / HTTP/1.1\r\nHost: {LIVE_HOST}\r\nBad Header\r\n\r\n".encode(),
    "bad host": b"GET / HTTP/1.1\r\nHost: a/b\r\n\r\n",
    "http/2.0": f"GET / HTTP/2.0\r\nHost: {LIVE_HOST}\r\n\r\n".encode(),
    "unknown transfer-encoding": f"POST / HTTP/1.1\r\nHost: {LIVE_HOST}\r\nTransfer-Encoding: gzip\r\n\r\n".encode(),
    "uri too long": f"GET /{'a' * 9000} HTTP/1.1\r\nHost: {LIVE_HOST}\r\n\r\n".encode(),
    "plain http": None,
}


def test_without_sni_the_handshake_is_refused(site):
    kind, why = site.ask(_get(), sni=None)
    assert kind == "alert" and "UNRECOGNIZED_NAME" in why.upper().replace(" ", "_"), why
    kind, why = site.ask(_get(), sni="elsewhere.test")
    assert kind == "alert", why


@pytest.mark.parametrize("device", [None, "gone"])
@pytest.mark.parametrize("case", sorted(NO_CERT_REQUESTS))
def test_a_client_without_a_listed_certificate_gets_no_http_bytes(site, case, device):
    request = NO_CERT_REQUESTS[case]
    if request is None:
        with socket.create_connection(("127.0.0.1", site.port), timeout=10) as raw:
            raw.sendall(_get())
            data = b""
            try:
                while chunk := raw.recv(65536):
                    data += chunk
            except ConnectionResetError:
                pass
        assert data == b"", data
        return
    assert site.ask(request, device=device) == ("closed", b"")


def _answer(data: bytes) -> tuple:
    """(status code and reason, the header lines a proxy passes on, body) of one HTTP response."""
    head, _, body = data.partition(b"\r\n\r\n")
    status, *headers = head.split(b"\r\n")
    # nginx sets its own Server, Date and Connection: hop-by-hop or nginx's, not the backend's answer.
    own = (b"server:", b"date:", b"connection:")
    # Sorted: nginx writes Content-Type and Content-Length itself, ahead of the others; their order means nothing.
    return status.split(b" ", 1)[1], sorted(h for h in headers if not h.lower().startswith(own)), body


@pytest.mark.parametrize("code", [200, 400, 401, 404, 405, 409, 413, 429, 501, 507])
def test_a_certified_client_gets_the_backend_answer_unchanged(site, code):
    fp = site.fingerprints["mac"]
    kind, data = site.ask(_get(f"/status/{code}", extra="X-Client-Fingerprint: forged\r\n"), device="mac")
    assert kind == "closed" and data.startswith(f"HTTP/1.1 {code} ".encode()), data
    # What the stub answers when asked directly with the fingerprint nginx should have set.
    with socket.create_connection(("127.0.0.1", site.backend_port), timeout=10) as raw:
        raw.sendall(_get(f"/status/{code}", extra=f"X-Client-Fingerprint: {fp}\r\n"))
        direct = b""
        while chunk := raw.recv(65536):
            direct += chunk
    assert direct.endswith(f"stub {code} fp={fp}\n".encode()), direct
    # Status, every header but nginx's own, and the body, byte for byte: so the forged
    # fingerprint was replaced too.
    assert _answer(data) == _answer(direct)
