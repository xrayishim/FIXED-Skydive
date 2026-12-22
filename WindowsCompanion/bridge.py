"""Skydive PC Companion. Visible, opt-in, local-network, single-session bridge."""
import base64
import datetime
import hashlib
import hmac
import io
import ipaddress
import json
import secrets
import ssl
import threading
import time
import uuid
from urllib.parse import urlencode
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8765
MAX_BODY = 8192
LEASE_SECONDS = 60
ARM_SECONDS = 30 * 60
REMEMBER_SECONDS = 12 * 60 * 60
FRAME_SECONDS = 3
KEYS = {"enter", "return", "esc", "escape", "tab", "backspace", "space", "up",
        "down", "left", "right", "home", "end", "pageup", "pagedown", "win"}
HOTKEYS = {("alt", "tab"), ("ctrl", "a"), ("ctrl", "f"), ("ctrl", "l"),
           ("ctrl", "t"), ("ctrl", "shift", "tab"), ("ctrl", "tab")}


class Rejected(Exception):
    def __init__(self, status=400):
        self.status = status


class Bridge:
    """All state and desktop operations are serialized; no filesystem/shell API."""
    def __init__(self, desktop, now=time.monotonic):
        self.desktop, self.now = desktop, now
        self.lock = threading.RLock()
        self.token = secrets.token_urlsafe(32)
        self.arm_until = 0
        self.session_until = 0
        self.remember = False
        self.session = None
        self.last_seen = 0
        self.frame = None
        self.frame_time = 0
        self.frame_size = None
        self.paired = False
        self.capture_ready_at = float("inf")
        self.protected_area = None
        self.stop_flag = threading.Event()

    def arm(self, remember=False):
        with self.lock:
            self.token = secrets.token_urlsafe(32)
            self.arm_until = self.now() + ARM_SECONDS
            self.session_until = 0
            self.remember = remember
            self.session = None
            self.frame = None
            self.paired = False
            self.capture_ready_at = float("inf")
            self.stop_flag.clear()

    def disarm(self):
        self.stop_flag.set()
        with self.lock:
            self.arm_until = 0
            self.session_until = 0
            self.remember = False
            self.session = None
            self.frame = None
            self.paired = False
            self.capture_ready_at = float("inf")
            self.token = secrets.token_urlsafe(32)

    def end_session(self):
        # Phone stop/lease expiry ends sharing, not the explicitly authorized
        # reconnect window. Local Stop and unexpected desktop errors revoke all.
        if not self.remember or not self.paired:
            self.disarm()
            return
        self.session = None
        self.session_until = 0
        self.frame = None
        self.capture_ready_at = float("inf")

    def tick(self):
        now = self.now()
        if self.arm_until and now >= self.arm_until:
            self.disarm()
        elif self.session and (now >= self.session_until or now - self.last_seen > LEASE_SECONDS):
            self.end_session()

    def check_token(self, auth):
        if not isinstance(auth, str) or not hmac.compare_digest(auth, "Bearer " + self.token):
            raise Rejected(401)
        self.tick()
        if self.stop_flag.is_set() or self.now() >= self.arm_until:
            raise Rejected(403)

    def check_session(self, session):
        if not self.session or not isinstance(session, str) or not hmac.compare_digest(self.session, session):
            raise Rejected(409)
        self.last_seen = self.now()
        if not self.desktop.unlocked():
            self.disarm()
            raise Rejected(403)

    def start(self):
        if self.session or (self.paired and not self.remember):
            raise Rejected(409)
        if not self.desktop.unlocked():
            raise Rejected(403)
        self.session = uuid.uuid4().hex
        self.last_seen = self.now()
        self.frame = None
        self.capture_ready_at = float("inf")
        response = {"session": self.session}
        # Exchange the single-use QR secret for a different, high-entropy
        # reconnect credential over the already pinned TLS connection.
        if self.remember and not self.paired:
            self.token = secrets.token_urlsafe(32)
            self.arm_until = self.now() + REMEMBER_SECONDS
            response["reconnect_token"] = self.token
        self.session_until = min(self.arm_until, self.now() + ARM_SECONDS)
        self.paired = True
        return response

    def stop_session(self, session):
        if self.remember:
            # Old/in-flight stops must not terminate a later session.
            self.check_session(session)
        self.end_session()

    def screen(self):
        if self.now() < self.capture_ready_at or self.protected_area is None:
            raise Rejected(425)
        image, full_size = self.desktop.capture(self.protected_area)
        if len(image) > 3_000_000:
            raise Rejected(413)
        self.frame = uuid.uuid4().hex
        self.frame_time = self.now()
        self.frame_size = full_size
        return image, self.frame

    def point(self, x, y):
        if type(x) not in (int, float) or type(y) not in (int, float) or not (0 <= x < 1 and 0 <= y < 1):
            raise Rejected()
        w, h = self.frame_size
        p = int(w*x), int(h*y)
        if self.desktop.size() != self.frame_size:
            raise Rejected(409)
        if self.protected_area:
            x0, y0, x1, y1 = self.protected_area
            if x0 <= p[0] <= x1 and y0 <= p[1] <= y1:
                raise Rejected(403)
        return p

    def input(self, data):
        if not self.frame or data.get("frame") != self.frame or self.now()-self.frame_time > FRAME_SECONDS:
            raise Rejected(409)
        if self.desktop.size() != self.frame_size:
            raise Rejected(409)
        kind = data.get("kind")
        if not self.desktop.input_allowed(kind):
            raise Rejected(403)
        # Consume the frame before performing input. Never replay a command.
        self.frame = None
        if self.stop_flag.is_set():
            raise Rejected(403)
        if kind == "browser":
            browser = data.get("browser")
            query = data.get("query", "")
            if browser not in ("chrome", "default") or not isinstance(query,str) or len(query)>96 or any(not 32<=ord(c)<=126 for c in query):
                raise Rejected()
            url = "https://www.google.com/" + ("search?" + urlencode({"q":query}) if query else "")
            self.desktop.browser(browser,url)
        elif kind == "click":
            button = data.get("button", "left")
            count = data.get("count", 1)
            if button not in ("left", "right") or type(count) is not int or count not in (1, 2):
                raise Rejected()
            self.desktop.click(self.point(data.get("x"), data.get("y")), button, count)
        elif kind == "drag":
            a = self.point(data.get("x"), data.get("y"))
            b = self.point(data.get("toX"), data.get("toY"))
            if self.protected_area:
                x0,y0,x1,y1 = self.protected_area
                # Conservative: block drags whose bounding box crosses the control panel.
                if not (max(a[0],b[0]) < x0 or min(a[0],b[0]) > x1 or max(a[1],b[1]) < y0 or min(a[1],b[1]) > y1):
                    raise Rejected(403)
            self.desktop.drag(a, b)
        elif kind == "scroll":
            steps = data.get("steps")
            if type(steps) is not int or not -12 <= steps <= 12 or not steps:
                raise Rejected()
            self.desktop.scroll(self.point(data.get("x"), data.get("y")), steps)
        elif kind == "text":
            value = data.get("text")
            if not isinstance(value, str) or not 1 <= len(value) <= 500 or any(not 32 <= ord(c) <= 126 for c in value):
                raise Rejected()
            self.desktop.text(value)
        elif kind == "key":
            key = data.get("key")
            if not isinstance(key, str) or key not in KEYS:
                raise Rejected()
            self.desktop.key(key)
        elif kind == "hotkey":
            keys = data.get("keys")
            if not isinstance(keys, list) or any(not isinstance(k, str) for k in keys) or tuple(keys) not in HOTKEYS:
                raise Rejected()
            self.desktop.hotkey(keys)
        else:
            raise Rejected()
        return {"ok": True}


def make_certificate(address, folder):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID, ExtendedKeyUsageOID
    now = datetime.datetime.now(datetime.timezone.utc)
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Skydive PC Companion")])
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number()).not_valid_before(now-datetime.timedelta(minutes=2))
            .not_valid_after(now+datetime.timedelta(days=2))
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address(address))]), False)
            .add_extension(x509.BasicConstraints(ca=False,path_length=None), True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), False)
            .sign(key, hashes.SHA256()))
    cert_file, key_file = folder / "cert.pem", folder / "key.pem"
    cert_file.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    key_file.write_bytes(key.private_bytes(serialization.Encoding.PEM,serialization.PrivateFormat.PKCS8,serialization.NoEncryption()))
    fingerprint = hashlib.sha256(cert.public_bytes(serialization.Encoding.DER)).hexdigest()
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(str(cert_file), str(key_file))
    return ctx, fingerprint


def pairing_string(address, fingerprint, token, remember=False):
    raw = json.dumps({"v":2 if remember else 1,"host":address,"port":PORT,"pin":fingerprint,"token":token},separators=(",",":")).encode()
    return "skydivepc:" + base64.urlsafe_b64encode(raw).decode().rstrip("=")


def ranked_addresses(addresses, preferred):
    return sorted({a for a in addresses if local_ipv4(a)}, key=lambda a:(a != preferred,a))


def local_ipv4(address):
    try: ip = ipaddress.IPv4Address(address)
    except ValueError: return False
    return any(ip in ipaddress.IPv4Network(net) for net in ("10.0.0.0/8","172.16.0.0/12","192.168.0.0/16"))


class LocalServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 8

    tls_context = None
    def get_request(self):
        sock, addr = self.socket.accept()
        sock.settimeout(5)
        try:
            if not local_ipv4(addr[0]):
                raise OSError("Non-LAN peer")
            return sock, addr
        except Exception:
            sock.close()
            raise

    def process_request_thread(self, request, client_address):
        # TLS handshakes happen off the listener thread, with a socket timeout.
        try:
            request = self.tls_context.wrap_socket(request, server_side=True)
        except (OSError, ssl.SSLError):
            request.close()
            return
        super().process_request_thread(request, client_address)


def handler_for(bridge):
    class Handler(BaseHTTPRequestHandler):
        server_version = "SkydivePC/1"
        def log_message(self, *_): pass
        def reply(self, status, body=b"", content="application/json", headers=None):
            self.send_response(status)
            self.send_header("Content-Type", content)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            for k,v in (headers or {}).items():
                self.send_header(k,v)
            try:
                self.end_headers()
                self.wfile.write(body)
            except OSError:
                pass
            self.close_connection = True

        def do_GET(self):
            self.handle_request()

        def do_POST(self):
            self.handle_request()

        def handle_request(self):
            try:
                # No query strings, browser CORS, or redirects; no token in URL.
                path = self.path
                if (self.command,path) not in {("POST","/v1/start"),("GET","/v1/frame"),("POST","/v1/input"),("POST","/v1/stop")}:
                    raise Rejected(404)
                if self.headers.get("Transfer-Encoding"):
                    raise Rejected(400)
                size = int(self.headers.get("Content-Length","0"))
                if not 0 <= size <= MAX_BODY or (self.command=="GET" and size):
                    raise Rejected(400)
                data = json.loads(self.rfile.read(size)) if size else {}
                if not isinstance(data,dict): raise Rejected()
                with bridge.lock:
                    bridge.check_token(self.headers.get("Authorization"))
                    if path == "/v1/start":
                        response = bridge.start()
                    elif path == "/v1/stop":
                        bridge.stop_session(self.headers.get("X-Skydive-Session"))
                        response = {"ok": True}
                    else:
                        bridge.check_session(self.headers.get("X-Skydive-Session"))
                        if path == "/v1/frame":
                            image, frame = bridge.screen()
                            response = None
                        if path == "/v1/input":
                            response = bridge.input(data)
                if path == "/v1/frame":
                    self.reply(200,image,"image/jpeg",{"X-Frame-ID":frame})
                else:
                    self.reply(200,json.dumps(response).encode())
            except Rejected as e:
                self.reply(e.status,b'{"error":"request unavailable"}')
            except (ValueError, TypeError, KeyError):
                self.reply(400,b'{"error":"invalid request"}')
            except Exception:
                # Fail closed on any desktop/capture/input error.
                bridge.disarm()
                try: self.reply(503,b'{"error":"companion stopped"}')
                except OSError: pass
    return Handler
