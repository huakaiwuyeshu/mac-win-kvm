#!/usr/bin/env python3
"""
Mac + Windows 单屏软 KVM 远程诊断日志接收器（v3 安全加固版，运行在 Mac 端）
- 仅绑定本机回环 (127.0.0.1) 与当前活动局域网私有地址（或 KVM_LOG_BIND 指定地址），默认拒绝公网来源
- 所有敏感端点 (GET /, GET /latest, POST /upload) 强制随机 Token 鉴权（hmac.compare_digest）
- GET /health 仅返回最小健康状态，不暴露路径或配置
- 严格校验 Content-Length（非数字 / 负数 / 过大拒绝）、请求超时、并发上限、线程锁 + 原子文件替换
- 自动合并 Mac 端 Deskflow / BetterDisplay / 切屏日志 / 服务健康状态，保存权限 0600，保留最近 20 份归档
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import hmac
import html
import http.server
import ipaddress
import json
import os
import pathlib
import secrets
import select
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

DF_DIR = pathlib.Path.home() / "Library/Deskflow"
MANIFEST_PATH = DF_DIR / "kvm-manifest.json"
OUT_DIR = DF_DIR / "diagnostics"
WIN_LATEST = OUT_DIR / "latest-win.txt"
FULL_LATEST = OUT_DIR / "latest-report.txt"
SWITCH_LOG = DF_DIR / "logs/switch-to-win.log"
SWITCH_TO_MAC_LOG = DF_DIR / "logs/switch-to-mac.log"
LEGACY_SWITCH_LOG = pathlib.Path("/tmp/deskflow-switch-to-win.log")
FOCUS_STATE_PATH = DF_DIR / "state/focus.json"
SWITCH_TO_MAC_SCRIPT = DF_DIR / "switch-to-mac.sh"

MAX_BODY_BYTES = 2 * 1024 * 1024  # 2 MiB
REQUEST_TIMEOUT_SEC = 10
MAX_CONCURRENT_REQUESTS = 4

# 严格白名单：仅允许 Windows 端热更新拉取以下托管脚本与引导配置，杜绝目录穿越
ALLOWED_BUNDLE_FILES = (
    "setup-win.ps1",
    "win-templates/switch-to-mac.vbs",
    "win-templates/send-logs-to-mac.ps1",
    "win-templates/update-from-mac.ps1",
    "win-bootstrap.json",
)

_WRITE_LOCK = threading.Lock()
_REQ_SEM = threading.BoundedSemaphore(MAX_CONCURRENT_REQUESTS)


def ensure_secure_dir(path: pathlib.Path) -> None:
    path.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(path, 0o700)
    except OSError:
        pass


def atomic_write_text(dest: pathlib.Path, content: str, mode: int = 0o600) -> None:
    ensure_secure_dir(dest.parent)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{dest.name}.", dir=str(dest.parent))
    tmp_path = pathlib.Path(tmp_name)
    try:
        os.chmod(tmp_path, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, dest)
    except Exception:
        try:
            tmp_path.unlink()
        except OSError:
            pass
        raise


def load_manifest() -> dict:
    if not MANIFEST_PATH.exists():
        return {}
    try:
        return json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    except Exception:
        return {}


def resolve_token_and_port() -> tuple[str, int]:
    manifest = load_manifest()
    port_raw = os.environ.get("KVM_LOG_PORT") or str(manifest.get("log_port", 24899))
    try:
        port = int(port_raw)
        if not (1024 <= port <= 65535):
            raise ValueError
    except ValueError:
        port = 24899

    token = os.environ.get("KVM_LOG_TOKEN", "").strip() or str(manifest.get("log_token", "")).strip()
    if not token:
        # 拒绝退回硬编码弱口令：自动生成随机 token 并写回 manifest（仅本人可读）
        token = secrets.token_hex(24)
        manifest["log_token"] = token
        manifest["log_port"] = port
        atomic_write_text(MANIFEST_PATH, json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", mode=0o600)
        sys.stderr.write(f"[INFO] Generated new random log token in {MANIFEST_PATH}\n")
    return token, port


def is_private_or_loopback(ip_str: str) -> bool:
    try:
        ip = ipaddress.ip_address(ip_str)
        # 排除 Clash/Mihomo TUN 常用基准网段 198.18.0.0/15
        if ip in ipaddress.ip_network("198.18.0.0/15"):
            return False
        return ip.is_loopback or ip.is_private or ip.is_link_local
    except ValueError:
        return False


def is_real_lan_ipv4(ip_str: str) -> bool:
    try:
        ip = ipaddress.ip_address(ip_str)
        if ip.version != 4 or ip.is_loopback or ip.is_link_local:
            return False
        if ip in ipaddress.ip_network("198.18.0.0/15"):
            return False
        return ip.is_private
    except ValueError:
        return False


def detect_lan_ipv4s_zero_fork() -> list[str]:
    """零子进程 fork 获取本机所有真实局域网 RFC1918 IPv4（排除回环与 Clash/TUN 198.18/15）。"""
    found: list[str] = []
    # 1) 优先用纯 Python UDP 路由表探测默认私有出口（0.03ms，不发包，不 fork）
    for probe in ("192.168.255.254", "10.255.255.254", "172.16.255.254"):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect((probe, 80))
            ip = s.getsockname()[0]
            if is_real_lan_ipv4(ip) and ip not in found:
                found.append(ip)
        except OSError:
            pass
        finally:
            s.close()

    # 2) 通过 macOS libc getifaddrs 零 fork 枚举其余物理网卡私有 IP（如同时连网线 en7 + Wi-Fi en0）
    try:
        import ctypes
        import ctypes.util

        class _SockAddrIn(ctypes.Structure):
            _fields_ = [
                ("sin_len", ctypes.c_uint8),
                ("sin_family", ctypes.c_uint8),
                ("sin_port", ctypes.c_uint16),
                ("sin_addr", ctypes.c_ubyte * 4),
            ]

        class _IfAddrs(ctypes.Structure):
            pass

        _IfAddrs._fields_ = [
            ("ifa_next", ctypes.POINTER(_IfAddrs)),
            ("ifa_name", ctypes.c_char_p),
            ("ifa_flags", ctypes.c_uint),
            ("ifa_addr", ctypes.POINTER(_SockAddrIn)),
        ]

        libc = ctypes.CDLL(ctypes.util.find_library("c") or "/usr/lib/libSystem.B.dylib")
        libc.getifaddrs.argtypes = [ctypes.POINTER(ctypes.POINTER(_IfAddrs))]
        libc.getifaddrs.restype = ctypes.c_int
        libc.freeifaddrs.argtypes = [ctypes.POINTER(_IfAddrs)]
        libc.freeifaddrs.restype = None
        ptr = ctypes.POINTER(_IfAddrs)()
        if libc.getifaddrs(ctypes.byref(ptr)) == 0:
            try:
                cur = ptr
                while cur:
                    ifa = cur.contents
                    name = (ifa.ifa_name or b"").decode("ascii", errors="ignore")
                    if bool(ifa.ifa_addr) and ifa.ifa_addr.contents.sin_family == socket.AF_INET:
                        if not name.startswith(("lo", "utun", "awdl", "llw", "bridge")):
                            ip_s = socket.inet_ntoa(bytes(ifa.ifa_addr.contents.sin_addr))
                            if is_real_lan_ipv4(ip_s) and ip_s not in found:
                                found.append(ip_s)
                    cur = ifa.ifa_next
            finally:
                libc.freeifaddrs(ptr)
    except Exception:
        pass
    return found


def detect_default_lan_ip() -> str:
    ips = detect_lan_ipv4s_zero_fork()
    return ips[0] if ips else ""


def run_cmd(cmd: list[str], timeout: int = 5) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        out = (r.stdout or "") + (("\n" + r.stderr) if r.stderr else "")
        return out.strip()
    except Exception as e:
        return f"(error: {e})"


def collect_mac_snapshot() -> str:
    now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    manifest = load_manifest()
    parts = [f"========== MAC DIAGNOSTICS ({now}) =========="]
    parts.append(f"Host: {socket.gethostname()} | DefaultLAN: {detect_default_lan_ip() or '(none)'}")

    parts.append("\n--- [Mac] Deskflow Processes & Port 24800 ---")
    parts.append(run_cmd(["pgrep", "-fl", "Deskflow|deskflow"]) or "(none)")
    parts.append(run_cmd(["lsof", "-nP", "-iTCP:24800"]) or "(port 24800 not open)")

    parts.append("\n--- [Mac] External Display & DDC ---")
    m1ddc = DF_DIR / "bin/m1ddc"
    bd = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"
    if m1ddc.exists() and os.access(m1ddc, os.X_OK):
        parts.append("[m1ddc display list detailed]\n" + run_cmd([str(m1ddc), "display", "list", "detailed"]))
        disp_uuid = str(manifest.get("display_uuid", "") or "")
        cmd = [str(m1ddc), "display", f"uuid={disp_uuid}", "get", "input"] if disp_uuid else [str(m1ddc), "get", "input"]
        parts.append(f"m1ddc VCP 0x60 current={run_cmd(cmd)}")
    elif os.path.exists(bd):
        ids_raw = run_cmd([bd, "get", "-identifiers"])
        parts.append(ids_raw[:1500] if ids_raw else "(empty)")
        try:
            items = json.loads("[" + ids_raw + "]") if ids_raw and not ids_raw.startswith("[") else json.loads(ids_raw or "[]")
            for d in items:
                if d.get("deviceType") == "Display" and d.get("originalName") != "Color LCD":
                    uid = str(d.get("UUID", ""))
                    did = str(d.get("displayID", ""))
                    selector = f"-UUID={uid}" if uid else (f"-displayID={did}" if did else "")
                    if selector:
                        cur = run_cmd([bd, "get", selector, "-vcp=inputSelect", "-ddc"])
                        parts.append(
                            f"External Display {d.get('name')} (UUID={uid}, ID={did}) VCP 0x60 current={cur}"
                        )
        except Exception as e:
            parts.append(f"(parse err: {e})")
    else:
        parts.append("No DDC tool installed (m1ddc / BetterDisplay)")

    parts.append("\n--- [Mac] Switch-to-Win Script Log (last 40 lines) ---")
    if SWITCH_LOG.exists():
        parts.append("\n".join(SWITCH_LOG.read_text(errors="ignore").splitlines()[-40:]))
    elif LEGACY_SWITCH_LOG.exists():
        parts.append("\n".join(LEGACY_SWITCH_LOG.read_text(errors="ignore").splitlines()[-40:]))
    else:
        parts.append("(no log yet)")

    parts.append("\n--- [Mac] Focus State & Auto-Reclaim Log (last 20 lines) ---")
    if FOCUS_STATE_PATH.exists():
        parts.append("focus.json: " + FOCUS_STATE_PATH.read_text(errors="ignore").strip())
    if SWITCH_TO_MAC_LOG.exists():
        parts.append("\n".join(SWITCH_TO_MAC_LOG.read_text(errors="ignore").splitlines()[-20:]))
    else:
        parts.append("(no reclaim log yet)")

    parts.append("\n--- [Mac] Deskflow File Log (last 60 lines) ---")
    df_log = DF_DIR / "deskflow.log"
    parts.append("\n".join(df_log.read_text(errors="ignore").splitlines()[-60:]) if df_log.exists() else "(file logging empty)")

    parts.append("\n--- [Mac] Deskflow.conf & deskflow-server.conf ---")
    for fn in ("Deskflow.conf", "deskflow-server.conf"):
        p = DF_DIR / fn
        parts.append(f"[{fn}]\n" + (p.read_text(errors="ignore") if p.exists() else "(missing)"))

    parts.append("\n--- [Mac] Manifest (redacted) ---")
    safe_manifest = {k: ("***" if "token" in k.lower() else v) for k, v in manifest.items()}
    parts.append(json.dumps(safe_manifest, ensure_ascii=False, indent=2))

    return "\n".join(parts)


def get_mac_tls_fingerprint() -> str:
    pem = DF_DIR / "tls/deskflow.pem"
    if not pem.exists():
        return ""
    try:
        r = subprocess.run(
            ["openssl", "x509", "-in", str(pem), "-noout", "-fingerprint", "-sha256"],
            capture_output=True, text=True, timeout=3,
        )
        if r.returncode == 0 and "=" in r.stdout:
            hx = r.stdout.split("=", 1)[1].strip().replace(":", "").lower()
            if len(hx) == 64:
                return f"v2:sha256:{hx}"
    except Exception:
        pass
    return ""


def resolve_bundle_dir() -> pathlib.Path | None:
    manifest = load_manifest()
    src = str(manifest.get("source_dir", "")).strip()
    if src:
        p = pathlib.Path(src).resolve()
        if (p / "setup-win.ps1").is_file():
            return p
    return None


def get_bundle_file_bytes(rel_path: str) -> bytes | None:
    if rel_path not in ALLOWED_BUNDLE_FILES:
        return None
    if rel_path == "win-bootstrap.json":
        manifest = load_manifest()
        live_ip = detect_default_lan_ip() or str(manifest.get("mac_ip", ""))
        live_fp = get_mac_tls_fingerprint() or str(manifest.get("mac_tls_fingerprint", ""))
        bootstrap = {
            "schema_version": 3,
            "mac_ip": live_ip,
            "mac_hostname": str(manifest.get("mac_hostname", "")),
            "win_name": str(manifest.get("win_name", "win-pc")),
            "mac_ddc": int(manifest.get("mac_ddc", 17)),
            "win_ddc": int(manifest.get("win_ddc", 15)),
            "log_port": int(manifest.get("log_port", 24899)),
            "log_token": str(manifest.get("log_token", "")),
            "mac_tls_fingerprint": live_fp,
        }
        return (json.dumps(bootstrap, ensure_ascii=False, indent=2) + "\n").encode("utf-8")

    bdir = resolve_bundle_dir()
    if bdir is None:
        return None
    target = (bdir / rel_path).resolve()
    try:
        target.relative_to(bdir)
    except ValueError:
        return None
    if not target.is_file():
        return None
    return target.read_bytes()


def build_bundle_manifest() -> dict | None:
    bdir = resolve_bundle_dir()
    if bdir is None:
        return None
    files_meta = {}
    for rel in ALLOWED_BUNDLE_FILES:
        data = get_bundle_file_bytes(rel)
        if data is None:
            return None
        files_meta[rel] = {
            "sha256": hashlib.sha256(data).hexdigest(),
            "size": len(data),
        }
    return {
        "schema_version": 3,
        "generated_at": datetime.datetime.now().isoformat(timespec="seconds"),
        "files": files_meta,
    }


def save_combined_report(win_text: str, client_ip: str) -> pathlib.Path:
    with _WRITE_LOCK:
        ensure_secure_dir(OUT_DIR)
        ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")
        header = (
            f"Uploaded from Windows ({client_ip}) at "
            f"{datetime.datetime.now().strftime('%Y-%m-%d %H:%M:%S')}\n"
        )
        atomic_write_text(WIN_LATEST, header + win_text, mode=0o600)

        mac_text = collect_mac_snapshot()
        combined = mac_text + "\n\n" + header + win_text + "\n"
        atomic_write_text(FULL_LATEST, combined, mode=0o600)

        archive = OUT_DIR / f"report-{ts}.txt"
        atomic_write_text(archive, combined, mode=0o600)

        archives = sorted(OUT_DIR.glob("report-*.txt"))
        for old in archives[:-20]:
            try:
                old.unlink()
            except OSError:
                pass
        return archive


class ReusableThreadingHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def make_handler(expected_token: str):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def setup(self):
            super().setup()
            self.connection.settimeout(REQUEST_TIMEOUT_SEC)

        def log_message(self, fmt, *args):
            sys.stderr.write(
                f"[{datetime.datetime.now().strftime('%H:%M:%S')}] {self.client_address[0]} {fmt % args}\n"
            )

        def _send_bytes(self, code: int, body: bytes, content_type: str = "application/json; charset=utf-8"):
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def _check_client_allowed(self) -> bool:
            client_ip = self.client_address[0]
            if not is_private_or_loopback(client_ip):
                self._send_bytes(403, b'{"error":"forbidden network"}')
                return False
            return True

        def _extract_token(self, parsed_url) -> str:
            hdr = self.headers.get("X-KVM-Token", "").strip()
            if hdr:
                return hdr
            qs = urllib.parse.parse_qs(parsed_url.query)
            vals = qs.get("token", [])
            return vals[0].strip() if vals else ""

        def _check_auth(self, parsed_url) -> bool:
            supplied = self._extract_token(parsed_url)
            if not supplied or not hmac.compare_digest(supplied, expected_token):
                self._send_bytes(403, b'{"error":"invalid or missing token"}')
                return False
            return True

        def do_GET(self):
            if not _REQ_SEM.acquire(blocking=False):
                self._send_bytes(503, b'{"error":"server busy"}')
                return
            try:
                if not self._check_client_allowed():
                    return
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path == "/health":
                    self._send_bytes(200, b'{"status":"ok"}')
                    return

                if parsed.path in ("/", "/latest"):
                    if not self._check_auth(parsed):
                        return
                    if FULL_LATEST.exists():
                        body = FULL_LATEST.read_text(encoding="utf-8", errors="ignore")
                    else:
                        body = (
                            collect_mac_snapshot()
                            + "\n\n(尚未收到 Windows 上报的日志，请在 Win 桌面双击【一键上报日志到Mac.bat】)"
                        )
                    if parsed.path == "/latest":
                        self._send_bytes(200, body.encode("utf-8"), "text/plain; charset=utf-8")
                        return
                    page = (
                        "<!doctype html><html><head><meta charset='utf-8'><title>Mac+Win KVM 诊断日志</title>"
                        "<style>body{font-family:ui-monospace,Menlo,monospace;background:#111;color:#eee;padding:16px}"
                        "pre{white-space:pre-wrap;word-break:break-word;background:#1c1c1e;padding:16px;border-radius:8px;line-height:1.45}</style>"
                        "</head><body><h2>Mac + Win KVM 双端诊断日志</h2>"
                        f"<p>保存路径: {html.escape(str(FULL_LATEST))} · <a style='color:#60a5fa' href='javascript:location.reload()'>刷新</a></p>"
                        f"<pre>{html.escape(body)}</pre></body></html>"
                    )
                    self._send_bytes(200, page.encode("utf-8"), "text/html; charset=utf-8")
                    return

                if parsed.path == "/bundle/manifest.json":
                    if not self._check_auth(parsed):
                        return
                    bm = build_bundle_manifest()
                    if bm is None:
                        self._send_bytes(503, b'{"error":"bundle source not configured or incomplete"}')
                        return
                    self._send_bytes(200, json.dumps(bm, ensure_ascii=False, indent=2).encode("utf-8"))
                    return

                if parsed.path.startswith("/bundle/file/"):
                    if not self._check_auth(parsed):
                        return
                    rel = urllib.parse.unquote(parsed.path[len("/bundle/file/"):])
                    data = get_bundle_file_bytes(rel)
                    if data is None:
                        self._send_bytes(404, b'{"error":"bundle file not found"}')
                        return
                    digest = hashlib.sha256(data).hexdigest()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(data)))
                    self.send_header("X-Content-SHA256", digest)
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("X-Content-Type-Options", "nosniff")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(data)
                    return

                self._send_bytes(404, b'{"error":"not found"}')
            finally:
                _REQ_SEM.release()

        def do_POST(self):
            if not _REQ_SEM.acquire(blocking=False):
                self._send_bytes(503, b'{"error":"server busy"}')
                return
            try:
                if not self._check_client_allowed():
                    return
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path != "/upload":
                    self._send_bytes(404, b'{"error":"not found"}')
                    return
                if not self._check_auth(parsed):
                    return

                raw_len = self.headers.get("Content-Length")
                if raw_len is None:
                    self._send_bytes(411, b'{"error":"missing Content-Length"}')
                    return
                try:
                    length = int(raw_len.strip())
                except ValueError:
                    self._send_bytes(400, b'{"error":"invalid Content-Length"}')
                    return
                if length <= 0:
                    self._send_bytes(400, b'{"error":"empty or negative Content-Length"}')
                    return
                if length > MAX_BODY_BYTES:
                    self._send_bytes(413, b'{"error":"payload too large"}')
                    return

                try:
                    payload = self.rfile.read(length)
                except socket.timeout:
                    self._send_bytes(408, b'{"error":"request timeout"}')
                    return
                if len(payload) != length:
                    self._send_bytes(400, b'{"error":"incomplete request body"}')
                    return

                raw_text = payload.decode("utf-8", errors="replace")
                archive = save_combined_report(raw_text, self.client_address[0])
                resp = {"status": "ok", "saved": archive.name}
                self._send_bytes(200, json.dumps(resp, ensure_ascii=False).encode("utf-8"))
            finally:
                _REQ_SEM.release()

    return Handler


def load_focus_state() -> tuple[str, float]:
    """读取 Deskflow 当前键鼠焦点状态（由 switch-to-win.sh 与 on-enter-mac.sh 原子维护）。"""
    if not FOCUS_STATE_PATH.exists():
        return "mac", 0.0
    try:
        data = json.loads(FOCUS_STATE_PATH.read_text(encoding="utf-8"))
        focus = str(data.get("focus", "mac")).strip().lower()
        ts = float(data.get("ts", 0.0) or 0.0)
        return (focus if focus in ("mac", "win") else "mac"), ts
    except Exception:
        return "mac", 0.0


class DisplayReclaimWatcher:
    """
    零轮询、纯事件驱动的外接屏重插与解锁恢复监听（基于 macOS CoreGraphics + CFRunLoop）：
    - 场景：拔掉 Mac HDMI 去开会 -> 外接屏自动切到 Windows -> 回来插回 HDMI 后外接屏仍停在 Windows，
      而 Mac 键鼠焦点在 Mac（出现画面/键鼠脑裂）。
    - 机制：监听 CGDisplayRegisterReconfigurationCallback（外接屏拔出->插回 / 唤醒启用）与
      com.apple.screenIsUnlocked（解锁），经过防抖、防 DarkWake 与 Deskflow 焦点防误切保护后，
      调用 switch-to-mac.sh 自动通过 m1ddc 把显示器切回 Mac 信号源。
    """

    kCGDisplayBeginConfigurationFlag = 1 << 0
    kCGDisplayAddFlag = 1 << 4
    kCGDisplayEnabledFlag = 1 << 6

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._pending_timer: threading.Timer | None = None
        self._last_reclaim_mono: float = 0.0
        self._had_ext: bool = False
        self._ext_absent_since: float | None = None
        self._cg = None
        self._cf = None
        self._main_rl = None
        self._dist_center = None
        # 持有 C 回调引用防止被 Python GC 回收
        self._cg_cb = None
        self._unlock_cb = None
        self._unlock_name = None
        self._registered = False

    def _get_online_external_displays(self) -> list[int]:
        if self._cg is None:
            return []
        import ctypes

        arr = (ctypes.c_uint32 * 8)()
        cnt = ctypes.c_uint32(0)
        if self._cg.CGGetOnlineDisplayList(8, arr, ctypes.byref(cnt)) != 0:
            return []
        return [int(arr[i]) for i in range(cnt.value) if self._cg.CGDisplayIsBuiltin(arr[i]) == 0]

    def _any_external_awake(self, ext_ids: list[int]) -> bool:
        if self._cg is None or not ext_ids:
            return False
        return any(self._cg.CGDisplayIsAsleep(did) == 0 for did in ext_ids)

    def _schedule_reclaim(self, reason: str, delay_sec: float, absence_sec: float) -> None:
        with self._lock:
            if self._pending_timer is not None:
                self._pending_timer.cancel()
            t = threading.Timer(delay_sec, self._run_reclaim_check, args=(reason, absence_sec))
            t.daemon = True
            self._pending_timer = t
            t.start()

    def _run_reclaim_check(self, reason: str, absence_sec: float) -> None:
        if not SWITCH_TO_MAC_SCRIPT.is_file() or not os.access(SWITCH_TO_MAC_SCRIPT, os.X_OK):
            return

        now_mono = time.monotonic()
        with self._lock:
            if now_mono - self._last_reclaim_mono < 8.0:
                return

        ext_ids = self._get_online_external_displays()
        if not ext_ids or not self._any_external_awake(ext_ids):
            # 拦截 DarkWake / 外接屏未点亮状态，绝不干扰正在使用 Windows 的用户
            return

        focus, focus_ts = load_focus_state()
        since_focus = max(0.0, time.time() - focus_ts)
        if focus == "win":
            if since_focus < 15.0:
                return
            # 仅当外接屏确实经历了 >=10s 物理拔线再重插（如开会回来插线），才覆盖陈旧的 win 焦点
            if not (reason == "replug" and absence_sec >= 10.0):
                return

        with self._lock:
            self._last_reclaim_mono = time.monotonic()

        try:
            r = subprocess.run(
                [str(SWITCH_TO_MAC_SCRIPT), "--reason", reason],
                capture_output=True,
                text=True,
                timeout=15,
            )
            print(
                f"[INFO] Auto-reclaim ({reason}, absent={absence_sec:.1f}s, focus={focus}) -> rc={r.returncode}",
                flush=True,
            )
        except Exception as e:
            sys.stderr.write(f"[WARN] Auto-reclaim ({reason}) failed: {e}\n")

    def register(self) -> bool:
        if sys.platform != "darwin":
            return False
        try:
            import ctypes

            cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
            cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

            cg.CGGetOnlineDisplayList.argtypes = [
                ctypes.c_uint32,
                ctypes.POINTER(ctypes.c_uint32),
                ctypes.POINTER(ctypes.c_uint32),
            ]
            cg.CGGetOnlineDisplayList.restype = ctypes.c_int32
            cg.CGDisplayIsBuiltin.argtypes = [ctypes.c_uint32]
            cg.CGDisplayIsBuiltin.restype = ctypes.c_uint32
            cg.CGDisplayIsAsleep.argtypes = [ctypes.c_uint32]
            cg.CGDisplayIsAsleep.restype = ctypes.c_uint32

            CG_CB_TYPE = ctypes.CFUNCTYPE(None, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_void_p)
            cg.CGDisplayRegisterReconfigurationCallback.argtypes = [CG_CB_TYPE, ctypes.c_void_p]
            cg.CGDisplayRegisterReconfigurationCallback.restype = ctypes.c_int32
            cg.CGDisplayRemoveReconfigurationCallback.argtypes = [CG_CB_TYPE, ctypes.c_void_p]
            cg.CGDisplayRemoveReconfigurationCallback.restype = ctypes.c_int32

            cf.CFRunLoopGetMain.restype = ctypes.c_void_p
            cf.CFRunLoopRun.argtypes = []
            cf.CFRunLoopRun.restype = None
            cf.CFRunLoopStop.argtypes = [ctypes.c_void_p]
            cf.CFRunLoopStop.restype = None

            cf.CFNotificationCenterGetDistributedCenter.restype = ctypes.c_void_p
            cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
            cf.CFStringCreateWithCString.restype = ctypes.c_void_p
            NOTIF_CB_TYPE = ctypes.CFUNCTYPE(
                None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p
            )
            cf.CFNotificationCenterAddObserver.argtypes = [
                ctypes.c_void_p,
                ctypes.c_void_p,
                NOTIF_CB_TYPE,
                ctypes.c_void_p,
                ctypes.c_void_p,
                ctypes.c_long,
            ]
            cf.CFNotificationCenterRemoveObserver.argtypes = [
                ctypes.c_void_p,
                ctypes.c_void_p,
                ctypes.c_void_p,
                ctypes.c_void_p,
            ]

            self._cg = cg
            self._cf = cf
            self._main_rl = cf.CFRunLoopGetMain()
            self._had_ext = bool(self._get_online_external_displays())

            @CG_CB_TYPE
            def _on_display_reconfig(_display_id: int, flags: int, _user_info) -> None:
                # 仅在配置完成阶段检查（忽略 BeginConfiguration）
                if flags & self.kCGDisplayBeginConfigurationFlag:
                    return
                cur_exts = self._get_online_external_displays()
                now_mono = time.monotonic()
                with self._lock:
                    if not cur_exts:
                        if self._had_ext:
                            self._had_ext = False
                            self._ext_absent_since = now_mono
                            print("[INFO] External display disconnected", flush=True)
                        return
                    was_absent = not self._had_ext
                    absence_sec = (now_mono - self._ext_absent_since) if self._ext_absent_since is not None else 0.0
                    self._had_ext = True
                    self._ext_absent_since = None

                if was_absent:
                    print(f"[INFO] External display re-attached after {absence_sec:.1f}s", flush=True)
                    self._schedule_reclaim("replug", delay_sec=1.6, absence_sec=absence_sec)
                elif flags & (self.kCGDisplayAddFlag | self.kCGDisplayEnabledFlag):
                    self._schedule_reclaim("replug_wake", delay_sec=1.6, absence_sec=0.0)

            @NOTIF_CB_TYPE
            def _on_screen_unlocked(_center, _obs, _name, _obj, _user_info) -> None:
                self._schedule_reclaim("unlock", delay_sec=1.2, absence_sec=0.0)

            self._cg_cb = _on_display_reconfig
            self._unlock_cb = _on_screen_unlocked

            if cg.CGDisplayRegisterReconfigurationCallback(self._cg_cb, None) != 0:
                return False

            self._dist_center = cf.CFNotificationCenterGetDistributedCenter()
            # kCFStringEncodingUTF8 = 0x08000100; CFNotificationSuspensionBehaviorDeliverImmediately = 4
            self._unlock_name = cf.CFStringCreateWithCString(None, b"com.apple.screenIsUnlocked", 0x08000100)
            if self._dist_center and self._unlock_name:
                cf.CFNotificationCenterAddObserver(
                    self._dist_center, None, self._unlock_cb, self._unlock_name, None, 4
                )

            self._registered = True
            print(
                f"[OK] Event-driven display reclaim watcher active (ext_online={self._had_ext}, zero-polling)",
                flush=True,
            )
            return True
        except Exception as e:
            sys.stderr.write(f"[WARN] DisplayReclaimWatcher unavailable: {e}\n")
            return False

    def stop_runloop(self) -> None:
        with self._lock:
            if self._pending_timer is not None:
                self._pending_timer.cancel()
                self._pending_timer = None
        if self._cf is not None and self._main_rl:
            try:
                self._cf.CFRunLoopStop(self._main_rl)
            except Exception:
                pass

    def run(self) -> None:
        if self._cf is not None and self._registered:
            self._cf.CFRunLoopRun()

    def unregister(self) -> None:
        with self._lock:
            if self._pending_timer is not None:
                self._pending_timer.cancel()
                self._pending_timer = None
        if not self._registered:
            return
        try:
            if self._cg is not None and self._cg_cb is not None:
                self._cg.CGDisplayRemoveReconfigurationCallback(self._cg_cb, None)
            if self._cf is not None and self._dist_center and self._unlock_name:
                self._cf.CFNotificationCenterRemoveObserver(self._dist_center, None, self._unlock_name, None)
        except Exception:
            pass
        self._registered = False


def main() -> int:
    parser = argparse.ArgumentParser(description="Mac + Win KVM hardened diagnostic log receiver")
    parser.add_argument("--bind", default=os.environ.get("KVM_LOG_BIND", ""), help="Bind address (default: 127.0.0.1 + active LAN IP)")
    parser.add_argument("--port", type=int, default=0, help="Listen port (default from env/manifest or 24899)")
    args = parser.parse_args()

    token, manifest_port = resolve_token_and_port()
    port = args.port if (1024 <= args.port <= 65535) else manifest_port
    ensure_secure_dir(OUT_DIR)

    handler_cls = make_handler(token)
    servers: dict[str, ReusableThreadingHTTPServer] = {}
    servers_lock = threading.Lock()

    def bind_addr(addr: str) -> bool:
        with servers_lock:
            if addr in servers:
                return True
            try:
                srv = ReusableThreadingHTTPServer((addr, port), handler_cls)
            except OSError as e:
                sys.stderr.write(f"[WARN] Failed to bind {addr}:{port}: {e}\n")
                return False
            servers[addr] = srv
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            print(f"[OK] KVM Log Collector listening on http://{addr}:{port}", flush=True)
            return True

    def unbind_addr(addr: str) -> None:
        with servers_lock:
            srv = servers.pop(addr, None)
        if srv is not None:
            try:
                srv.shutdown()
                srv.server_close()
                print(f"[INFO] Closed stale listener on {addr}:{port}", flush=True)
            except Exception:
                pass

    if args.bind:
        bind_addr(args.bind)
    else:
        bind_addr("127.0.0.1")
        for lan_ip in detect_lan_ipv4s_zero_fork():
            bind_addr(lan_ip)

    if not servers:
        sys.stderr.write("[ERR] Could not bind any listen address.\n")
        return 1

    stop_event = threading.Event()
    reclaim_watcher = DisplayReclaimWatcher()
    use_runloop = reclaim_watcher.register()

    def _shutdown(_signum, _frame):
        stop_event.set()
        reclaim_watcher.stop_runloop()
        with servers_lock:
            active = list(servers.values())
        for srv in active:
            threading.Thread(target=srv.shutdown, daemon=True).start()

    # 零唤醒管道通知：确保 SIGTERM/SIGINT 能立刻唤醒阻塞在 C 层 CFRunLoopRun() 的主线程
    sig_r_fd = sig_w_fd = -1
    if use_runloop:
        try:
            sig_r_fd, sig_w_fd = os.pipe()
            os.set_blocking(sig_r_fd, False)
            os.set_blocking(sig_w_fd, False)
            signal.set_wakeup_fd(sig_w_fd)

            def _watch_signal_pipe() -> None:
                try:
                    select.select([sig_r_fd], [], [])
                except Exception:
                    pass
                stop_event.set()
                reclaim_watcher.stop_runloop()

            threading.Thread(target=_watch_signal_pipe, daemon=True).start()
        except Exception:
            pass

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    # 低频零 fork 跟踪 DHCP / 多网卡变化（180s 间隔，大幅降低空闲唤醒与 CPU 占用）
    def _lan_refresh_loop() -> None:
        while not stop_event.is_set():
            stop_event.wait(180.0)
            if stop_event.is_set() or args.bind:
                continue
            cur_lans = set(detect_lan_ipv4s_zero_fork())
            with servers_lock:
                existing_non_loop = [a for a in servers if a != "127.0.0.1"]
            for old_ip in existing_non_loop:
                if old_ip not in cur_lans:
                    unbind_addr(old_ip)
            for new_ip in cur_lans:
                bind_addr(new_ip)

    if use_runloop:
        threading.Thread(target=_lan_refresh_loop, daemon=True).start()
        reclaim_watcher.run()
        reclaim_watcher.unregister()
    else:
        _lan_refresh_loop()

    for fd in (sig_r_fd, sig_w_fd):
        if fd >= 0:
            try:
                if fd == sig_w_fd:
                    signal.set_wakeup_fd(-1)
                os.close(fd)
            except Exception:
                pass

    with servers_lock:
        for srv in list(servers.values()):
            try:
                srv.shutdown()
                srv.server_close()
            except Exception:
                pass
        servers.clear()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
