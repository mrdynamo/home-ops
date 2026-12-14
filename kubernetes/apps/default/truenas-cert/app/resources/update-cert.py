"""Push the cert-manager wildcard certificate into TrueNAS and apply it to the web UI.

Idempotent: leaves the active UI certificate alone when it already matches the mounted
one, so it is safe to run on a frequent schedule. Every run also deletes certificates
stored in TrueNAS whose notAfter date is in the past (never the one in use; certificates
TrueNAS refuses to delete, e.g. still used by a service, are logged and left in place).

Talks to the JSON-RPC 2.0 API over a WebSocket (wss://<host>/api/current), which needs
TrueNAS 25.04 or later. The REST API (/api/v2.0) raises a daily deprecation alert from
25.10.1 and is removed in 27.

Stdlib only (no pip), configured through the environment:
  TRUENAS_HOST       FQDN of the NAS
  CERT_NAME_PREFIX   prefix for the imported certificate name
  CERT_DIR           directory holding tls.crt / tls.key (default /certs)
  API_KEY_FILE       file holding the TrueNAS API key (default /secrets/api-key)
  ADDRESS_FILE       optional file holding the NAS IP (default /secrets/address). When
                     set, connect to that IP instead of resolving TRUENAS_HOST, while
                     still sending SNI and verifying the certificate for TRUENAS_HOST.
"""

import base64
import hashlib
import json
import os
import re
import socket
import ssl
import struct
import sys
import time
from datetime import datetime, timezone

HOST = os.environ["TRUENAS_HOST"]
PREFIX = os.environ["CERT_NAME_PREFIX"]
CERT_DIR = os.environ.get("CERT_DIR", "/certs")
API_KEY_FILE = os.environ.get("API_KEY_FILE", "/secrets/api-key")
ADDRESS_FILE = os.environ.get("ADDRESS_FILE", "/secrets/address")
PORT = 443
WS_PATH = "/api/current"
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"  # RFC 6455 handshake constant
TIMEOUT = 30


def log(message):
    print(f"[truenas-cert-update] {message}", flush=True)


class ApiError(Exception):
    pass


def fail(message):
    log(f"ERROR: {message}")
    sys.exit(1)


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def _tlv(buf, pos):
    """Return (tag, content_start, content_length) of the DER element at pos."""
    tag, length = buf[pos], buf[pos + 1]
    pos += 2
    if length & 0x80:
        n = length & 0x7F
        length = int.from_bytes(buf[pos : pos + n], "big")
        pos += n
    return tag, pos, length


def _parse_time(tag, raw):
    """Parse a DER UTCTime (0x17) or GeneralizedTime (0x18) into an aware UTC datetime."""
    fmt = "%y%m%d%H%M%S" if tag == 0x17 else "%Y%m%d%H%M%S"
    return datetime.strptime(raw.rstrip("Z"), fmt).replace(tzinfo=timezone.utc)


def cert_info(pem):
    """Return (notBefore, notAfter, sha256 hex) of the first certificate in a PEM chain."""
    block = re.search(r"-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----", pem, re.S)
    if not block:
        raise ValueError("no certificate found")
    der = base64.b64decode("".join(block.group(1).split()))

    _, pos, _ = _tlv(der, 0)  # Certificate
    _, pos, _ = _tlv(der, pos)  # tbsCertificate
    tag, start, length = _tlv(der, pos)
    if tag == 0xA0:  # optional explicit version
        pos = start + length
    for _ in range(3):  # serialNumber, signature, issuer
        _, start, length = _tlv(der, pos)
        pos = start + length
    _, pos, _ = _tlv(der, pos)  # validity
    tag, start, length = _tlv(der, pos)  # notBefore
    not_before = _parse_time(tag, der[start : start + length].decode("ascii"))
    tag, start, length = _tlv(der, start + length)  # notAfter
    not_after = _parse_time(tag, der[start : start + length].decode("ascii"))
    return not_before, not_after, hashlib.sha256(der).hexdigest()


CERT = read(f"{CERT_DIR}/tls.crt").strip()
KEY = read(f"{CERT_DIR}/tls.key").strip()
API_KEY = read(API_KEY_FILE).strip()
ADDRESS = read(ADDRESS_FILE).strip() if os.path.exists(ADDRESS_FILE) else ""
# Tolerate a pasted URL: only the bare IP/host is wanted (scheme and path are ignored).
ADDRESS = re.sub(r"^[A-Za-z][A-Za-z0-9+.-]*://", "", ADDRESS).split("/")[0]


def scrub(text, limit=500):
    """Make API error text safe to log: no key material, bounded length."""
    text = re.sub(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)", "[REDACTED KEY]", str(text), flags=re.S)
    text = text.replace(API_KEY, "[REDACTED]") if API_KEY else text
    return text[:limit]


class RpcError(Exception):
    """The middleware answered the call with a JSON-RPC error object."""


def describe_error(error):
    """Turn a JSON-RPC error object into one line: the reason, plus validation details."""
    data = error.get("data") if isinstance(error.get("data"), dict) else {}
    text = data.get("reason") or error.get("message") or "unknown error"
    extra = data.get("extra")
    if extra:
        text += f" {extra}"
    return text


class WebSocketRpc:
    """Minimal RFC 6455 client (text frames, one call at a time) for the TrueNAS JSON-RPC API.

    Dials ADDRESS when set (else TRUENAS_HOST) but keeps TLS SNI and hostname
    verification on TRUENAS_HOST.
    """

    def __init__(self):
        raw = socket.create_connection((ADDRESS or HOST, PORT), TIMEOUT)
        self.sock = ssl.create_default_context().wrap_socket(raw, server_hostname=HOST)
        self.buf = b""
        self.next_id = 0
        self._handshake()

    def _fill(self):
        chunk = self.sock.recv(65536)
        if not chunk:
            raise ConnectionError("TrueNAS closed the connection")
        self.buf += chunk

    def _take(self, n):
        while len(self.buf) < n:
            self._fill()
        data, self.buf = self.buf[:n], self.buf[n:]
        return data

    def _handshake(self):
        key = base64.b64encode(os.urandom(16)).decode()
        request = (
            f"GET {WS_PATH} HTTP/1.1\r\n"
            f"Host: {HOST}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(request.encode())
        while b"\r\n\r\n" not in self.buf:
            if len(self.buf) > 65536:
                raise ConnectionError("oversized WebSocket handshake response")
            self._fill()
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        status, *lines = head.decode("latin-1").split("\r\n")
        if status.split(" ")[1:2] != ["101"]:
            raise ConnectionError(f"WebSocket upgrade on {WS_PATH} refused ({status.strip()}); the JSON-RPC API needs TrueNAS 25.04 or later")
        headers = {k.strip().lower(): v.strip() for k, _, v in (line.partition(":") for line in lines)}
        accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
        if headers.get("sec-websocket-accept") != accept:
            raise ConnectionError("WebSocket handshake returned a wrong Sec-WebSocket-Accept")

    def _send_frame(self, opcode, payload):
        n = len(payload)
        if n < 126:
            header = struct.pack("!BB", 0x80 | opcode, 0x80 | n)
        elif n < 65536:
            header = struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, n)
        else:
            header = struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, n)
        mask = os.urandom(4)  # clients must mask every frame
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self.sock.sendall(header + mask + masked)

    def _recv_message(self):
        parts = []
        while True:
            b0, b1 = self._take(2)
            opcode, n = b0 & 0x0F, b1 & 0x7F
            if n == 126:
                (n,) = struct.unpack("!H", self._take(2))
            elif n == 127:
                (n,) = struct.unpack("!Q", self._take(8))
            mask = self._take(4) if b1 & 0x80 else None
            payload = self._take(n)
            if mask:
                payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
            if opcode == 0x9:  # ping
                self._send_frame(0xA, payload)
            elif opcode == 0x8:  # close
                raise ConnectionError("TrueNAS closed the WebSocket")
            elif opcode in (0x0, 0x1, 0x2):  # continuation, text, binary
                parts.append(payload)
                if b0 & 0x80:
                    return b"".join(parts).decode()

    def call(self, method, *params):
        self.next_id += 1
        call_id = self.next_id
        request = {"jsonrpc": "2.0", "id": call_id, "method": method, "params": list(params)}
        self._send_frame(0x1, json.dumps(request).encode())
        while True:
            message = json.loads(self._recv_message())
            if message.get("id") != call_id:
                continue  # notifications carry no id
            if "error" in message:
                raise RpcError(describe_error(message["error"]))
            return message.get("result")

    def close(self):
        try:
            self._send_frame(0x8, struct.pack("!H", 1000))
            self.sock.close()
        except OSError:
            pass


RPC = None


def api(method, *params, tolerate_disconnect=False, fatal=True):
    log(f"API {method}")
    try:
        return RPC.call(method, *params)
    except RpcError as e:
        message = f"{method} failed: {scrub(e)}"
    except (OSError, ValueError) as e:  # socket, TLS, timeout, closed connection, bad JSON
        if tolerate_disconnect:
            log(f"Connection dropped ({scrub(e)}); expected while the web UI restarts")
            return None
        message = f"{method} failed: {scrub(e)}"
    if not fatal:
        raise ApiError(message)
    fail(message)


def cert_id_of(value):
    """ui_certificate is an object on current releases and a bare id on older ones."""
    return value.get("id") if isinstance(value, dict) else value


def wait_for_job(job_id, fatal=True):
    log(f"Waiting for job {job_id} to finish")
    for _ in range(60):
        jobs = api("core.get_jobs", [["id", "=", job_id]], fatal=fatal)
        if jobs:
            state = jobs[0].get("state")
            if state == "SUCCESS":
                log(f"Job {job_id} succeeded")
                return True
            if state in ("FAILED", "ABORTED"):
                message = f"Job {job_id} {state}: {scrub(jobs[0].get('error'))}"
                if not fatal:
                    raise ApiError(message)
                fail(message)
        time.sleep(1)
    message = f"Timed out waiting for job {job_id}"
    if not fatal:
        raise ApiError(message)
    fail(message)


def list_certs():
    return api("certificate.query") or []


def delete_expired(keep_id):
    """Delete stored certificates whose notAfter is in the past; never touch keep_id."""
    now = datetime.now(timezone.utc)
    expired = 0
    removed = 0
    for c in list_certs():
        name, cid = c.get("name"), c.get("id")
        pem = (c.get("certificate") or "").strip()
        if not pem or cid == keep_id:
            continue
        try:
            _, not_after, _ = cert_info(pem)
        except Exception as e:  # unreadable entries are left alone, never deleted
            log(f"WARNING: could not read the validity of '{name}' (id {cid}): {e}; leaving it in place")
            continue
        if not_after >= now:
            continue
        expired += 1
        log(f"Deleting expired certificate '{name}' (id {cid}, expired {not_after:%Y-%m-%d})")
        try:
            result = api("certificate.delete", cid, fatal=False)
            if isinstance(result, int):
                wait_for_job(result, fatal=False)
            removed += 1
            log(f"Deleted '{name}' (id {cid})")
        except ApiError as e:
            log(f"WARNING: could not delete '{name}' (id {cid}); leaving it in place: {e}")
    if expired == 0:
        log("No expired certificates found")
    else:
        log(f"Removed {removed} of {expired} expired certificate(s)")


log(f"Starting certificate sync for {HOST}")
not_before, not_after, sha256 = cert_info(CERT)
log(f"Step 1/6: Loaded local certificate (valid {not_before:%Y-%m-%d} to {not_after:%Y-%m-%d}, sha256 {sha256[:8]})")
if not_after < datetime.now(timezone.utc):
    fail("The local certificate is already expired; refusing to install it")
if ADDRESS:
    log(f"Connecting to {HOST} via pinned address from secret (DNS lookup skipped)")
else:
    log(f"Connecting to {HOST} via DNS (no pinned address configured)")
try:
    RPC = WebSocketRpc()
except (OSError, ValueError) as e:
    fail(f"Could not open the TrueNAS API WebSocket: {scrub(e)}")
if api("auth.login_with_api_key", API_KEY) is not True:
    fail("TrueNAS rejected the API key (revoked, expired, or its user lacks access)")
log("Authenticated with the API key")

log("Step 2/6: Checking the certificate currently active on TrueNAS")
general = api("system.general.config")
active_id = cert_id_of(general.get("ui_certificate"))
certs = list_certs()
log(f"TrueNAS has {len(certs)} certificate(s) stored")

active = next((c for c in certs if c.get("id") == active_id), None)
if active and (active.get("certificate") or "").strip() == CERT:
    log(f"SKIPPED update: active UI certificate '{active.get('name')}' (id {active_id}) already matches the local certificate")
    log("Steps 3-4/6 skipped (nothing to import or activate)")
    log("Step 5/6: Removing expired certificates")
    delete_expired(keep_id=active_id)
    log("Step 6/6 skipped (no web UI restart needed)")
    RPC.close()
    log("COMPLETED: no changes to the active certificate")
    sys.exit(0)
if active:
    log(f"Active UI certificate '{active.get('name')}' (id {active_id}) differs from the local certificate; update required")
else:
    log(f"No active UI certificate found (ui_certificate={active_id}); update required")

# <prefix>-<notBefore date>-<short fingerprint>; the fingerprint keeps two
# certificates issued on the same day from colliding.
name = f"{PREFIX}-{not_before:%Y-%m-%d}-{sha256[:8]}"

# Match by content, not name, so a re-run after a partial failure (imported but
# not yet activated) reuses the import even if the date has rolled over.
log("Step 3/6: Importing the certificate into TrueNAS")
existing = next((c for c in certs if (c.get("certificate") or "").strip() == CERT), None)
if existing:
    log(f"Certificate already imported as '{existing.get('name')}' (id {existing['id']}); reusing it instead of importing again")
    new_id = existing["id"]
else:
    log(f"Importing certificate as '{name}'")
    result = api(
        "certificate.create",
        {
            "create_type": "CERTIFICATE_CREATE_IMPORTED",
            "name": name,
            "certificate": CERT,
            "privatekey": KEY,
        },
    )
    if isinstance(result, int):
        wait_for_job(result)
    new_id = None
    for _ in range(10):
        match = next((c for c in list_certs() if c.get("name") == name), None)
        if match:
            new_id = match["id"]
            break
        time.sleep(1)
    if new_id is None:
        fail(f"Certificate '{name}' not found after import")
    log(f"Imported certificate '{name}' (id {new_id})")

log(f"Step 4/6: Setting certificate id {new_id} as the web UI certificate")
api("system.general.update", {"ui_certificate": new_id})
log("Web UI certificate updated")

# Cleanup runs before the restart: the API is not reliably reachable right after it.
log("Step 5/6: Removing expired certificates")
delete_expired(keep_id=new_id)

log("Step 6/6: Restarting the TrueNAS web UI to apply the certificate")
api("system.general.ui_restart", tolerate_disconnect=True)
RPC.close()
log("Web UI restart requested")
log(f"COMPLETED: TrueNAS now serves certificate id {new_id}")
