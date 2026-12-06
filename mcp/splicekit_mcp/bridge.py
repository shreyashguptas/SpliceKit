"""The JSON-RPC connection to the bridge inside Final Cut Pro, and call helpers."""

import socket
import select
import json
import atexit
import threading

from .config import SPLICEKIT_HOST, SPLICEKIT_PORT, bridge_answer


class BridgeConnection:
    """Persistent TCP connection to the SpliceKit JSON-RPC server inside FCP.

    Keeps the socket open between calls so we don't pay the connect overhead
    on every tool invocation. Auto-reconnects if the connection drops (FCP
    restarted, socket timed out, etc).
    """

    def __init__(self):
        self.sock = None
        self._buf = b""  # leftover bytes from previous recv (newline-delimited protocol)
        self._id = 0     # monotonically increasing JSON-RPC request ID
        self._nonce = ""  # this connection's bridge.hello challenge
        # The mcp 2.x SDK runs synchronous tools in worker threads, so two tool calls
        # can be in flight at once (a client sending parallel calls, or a call that is
        # still running after the client gave up on it). One socket, one read buffer and
        # one id counter must not be shared between them: serialize every round trip.
        self._lock = threading.Lock()

    CONNECT_TIMEOUT = 5    # loopback either accepts at once or refuses
    HELLO_TIMEOUT = 2      # the bridge sends its challenge as soon as it accepts
    READ_TIMEOUT = 30      # some bridge calls wait on FCP's main thread (20 s watchdog inside)

    def _peer_closed(self) -> bool:
        """True when the bridge has closed this socket (Final Cut Pro quit or restarted
        since the last call). Checked before each request so that the first call after a
        restart reconnects instead of failing with "Connection closed". Event frames that
        arrived in the meantime are moved into the read buffer (the reply loop skips
        them), so a close queued behind them is still seen."""
        try:
            while True:
                readable, _, _ = select.select([self.sock], [], [], 0)
                if not readable:
                    return False
                chunk = self.sock.recv(65536)
                if not chunk:
                    return True
                self._buf += chunk
        except (OSError, ValueError):
            return True   # a socket that cannot even be polled is dead
        except TypeError:
            return False  # not a real socket (the offline tests' stand-in)

    def ensure_connected(self):
        if self.sock is not None and self._peer_closed():
            self._drop_socket()
        if self.sock is None:
            # Assign only after connect() succeeds: a refused connect must not leave
            # a dead socket behind, or the next call fails once before reconnecting.
            sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            sock.settimeout(self.CONNECT_TIMEOUT)
            try:
                sock.connect((SPLICEKIT_HOST, SPLICEKIT_PORT))
            except OSError:
                sock.close()
                raise
            self.sock = sock
            self._buf = b""
            self._nonce = self._read_hello()
            sock.settimeout(self.READ_TIMEOUT)

    def _read_hello(self) -> str:
        """The nonce from the bridge.hello that opens every connection ("" if none came;
        the bridge then refuses the first request and says why). A first line that is not
        the hello is left in the buffer for the reply loop."""
        self.sock.settimeout(self.HELLO_TIMEOUT)
        try:
            while b"\n" not in self._buf:
                chunk = self.sock.recv(65536)
                if not chunk:
                    return ""
                self._buf += chunk
        except OSError:
            return ""
        line, rest = self._buf.split(b"\n", 1)
        try:
            frame = json.loads(line)
        except ValueError:
            return ""
        if isinstance(frame, dict) and frame.get("method") == "bridge.hello":
            self._buf = rest
            return str((frame.get("params") or {}).get("nonce") or "")
        return ""

    def reset(self):
        """Drop the connection (the next call reconnects). Safe to call from any thread;
        deploy_and_restart uses it around killing and relaunching Final Cut Pro."""
        with self._lock:
            self._drop_socket()

    def _drop_socket(self):
        sock, self.sock, self._buf, self._nonce = self.sock, None, b"", ""
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass

    def call(self, method: str, params_dict=None, /, *, timeout: float = None, **params) -> dict:
        """Send a JSON-RPC request and wait for the response.

        Accepts params as keyword args OR as a single dict positional arg:
            bridge.call("method", key="value")       # kwargs
            bridge.call("method", {"key": "value"})  # dict

        `method` and `params_dict` are positional-only so that an RPC parameter of
        the same name cannot collide with them. bridge.describe takes a parameter
        literally called "method", and before this that call raised
        "got multiple values for argument 'method'" instead of reaching the bridge.
        An RPC parameter named "timeout" still has to go through the dict form.

        `timeout` (seconds) bounds this one round trip instead of the usual READ_TIMEOUT;
        the import-time plugin probe uses it so a Final Cut Pro whose main thread is busy
        cannot hold up the MCP handshake.

        Returns the result dict on success, or {"error": "..."} on failure.
        Handles connection errors gracefully — the next call will auto-reconnect.
        """
        # Merge positional dict and kwargs so callers can use either style
        if params_dict is not None:
            if isinstance(params_dict, dict):
                params = {**params_dict, **params}
            # else ignore non-dict positional (shouldn't happen)
        # One round trip at a time: the lock is held across the read, so a call that
        # waits on FCP's main thread delays the calls queued behind it (by design: there
        # is one bridge and one socket, and interleaving frames would be worse).
        with self._lock:
            result = self._call_locked(method, params, timeout)
        _remember_pending_dialog(method, result)
        return result

    def _call_locked(self, method: str, params: dict, timeout: float = None) -> dict:
        try:
            self.ensure_connected()
        except (ConnectionRefusedError, OSError) as e:
            return {"error": f"Cannot connect to SpliceKit at {SPLICEKIT_HOST}:{SPLICEKIT_PORT}. "
                    f"Is the modded FCP running? Error: {e}"}
        if timeout is not None:
            self.sock.settimeout(timeout)

        self._id += 1
        expected_id = self._id
        # The answer to this connection's challenge on every request: the first one
        # authenticates the connection, and the key itself never leaves this process.
        req = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": expected_id,
                          "auth": bridge_answer(self._nonce)})
        try:
            # Protocol: newline-delimited JSON, one request/response per line.
            # The server may also emit unsolicited `method:"event"` frames
            # (JSON-RPC notifications) on the same socket. Those must NOT be
            # consumed as the response. Loop until we see a frame with a
            # matching `id`; drop anything else.
            self.sock.sendall(req.encode() + b"\n")
            while True:
                while b"\n" not in self._buf:
                    chunk = self.sock.recv(16777216)  # 16MB — FCPXML responses can be large
                    if not chunk:
                        # The bridge closed the connection mid-call (Final Cut Pro quit or
                        # crashed). The request may have run, so it is not resent; the
                        # next call reconnects.
                        self._drop_socket()
                        return {"error": "Connection closed by SpliceKit before it answered "
                                         f"{method}. Final Cut Pro may have quit or crashed; "
                                         "check bridge_status before retrying."}
                    self._buf += chunk
                line, self._buf = self._buf.split(b"\n", 1)
                if not line.strip():
                    continue
                try:
                    resp = json.loads(line)
                except json.JSONDecodeError:
                    # Corrupt frame — skip it and keep reading
                    continue
                # Skip notifications (no id, or has a method field)
                if "method" in resp or "id" not in resp:
                    continue
                # Skip responses whose id doesn't match (stale from a prior
                # call that timed out or got interrupted)
                if resp.get("id") != expected_id:
                    continue
                if "error" in resp:
                    return {"error": _explain_bridge_error(method, resp["error"])}
                return resp.get("result", {})
        except Exception as e:
            self._drop_socket()  # toss the broken socket so the next call reconnects
            return {"error": f"Bridge communication error: {e}"}
        finally:
            if timeout is not None and self.sock is not None:
                self.sock.settimeout(self.READ_TIMEOUT)


def _explain_bridge_error(method: str, error):
    """The bridge's error, with the fix spelled out for the two that mean this MCP server
    and the SpliceKit inside Final Cut Pro do not match."""
    if not isinstance(error, dict):
        return error
    message = str(error.get("message") or "")
    if message.startswith("Method not found"):
        return {**error, "message": (
            f"{message}. The SpliceKit build running in Final Cut Pro has no '{method}': it is "
            "older than this MCP server. Run `make deploy` in the SpliceKit checkout, then "
            "restart Final Cut Pro (deploy_and_restart(skip_build=True)).")}
    if message.startswith("Unauthorized"):
        return {**error, "message": (
            f"{message}. This MCP server could not answer the bridge's challenge: check that "
            "~/Library/Application Support/SpliceKit/bridge-key exists, and reconnect the "
            "splicekit MCP server if it was started before that key or before SpliceKit "
            "added bridge authentication.")}
    return error


# -- The pop-up note --
#
# The bridge adds `pendingDialog` (message, buttons) to any answer given while Final Cut
# Pro shows an alert, sheet or modal window. Every bridge call a tool makes records it
# here, per thread (the SDK runs each tool call in its own worker thread), and the tool
# wrapper in registry.py puts one plain line at the top of the tool's text, so a caller
# that only reads still learns that FCP is waiting on an answer.

_PENDING = threading.local()

# Answer off the main thread without looking for pop-ups: they say nothing either way.
# Keep in step with `answersOffMain` in Sources/Bridge/SpliceKitServer.m.
_NO_DIALOG_CHECK_PREFIXES = ("bridge.", "events.", "async.")
_NO_DIALOG_CHECK_METHODS = {"fcpxml.importStatus", "dialog.detect"}


def _remember_pending_dialog(method: str, result) -> None:
    if method.startswith(_NO_DIALOG_CHECK_PREFIXES) or method in _NO_DIALOG_CHECK_METHODS:
        return
    pending = result.get("pendingDialog") if isinstance(result, dict) else None
    _PENDING.dialog = pending if isinstance(pending, dict) else None


def reset_pending_dialog() -> None:
    _PENDING.dialog = None


def pending_dialog():
    """The pendingDialog of this thread's last bridge call that looked, or None."""
    return getattr(_PENDING, "dialog", None)


def pending_dialog_note(pending: dict) -> str:
    """One line naming the pop-up: its text and buttons, and where to read more."""
    text = pending.get("text")
    if not text:   # an older dylib sends no "text": build what SpliceKitDialog_oneLine does
        message = str(pending.get("message") or pending.get("title") or "a dialog").strip()
        info = " ".join(str(pending.get("informativeText") or "").split())
        buttons = ", ".join(str(b) for b in pending.get("buttons") or []) or "(none)"
        text = f'"{message}"' + (f" ({info})" if info else "") + f" — buttons: {buttons}"
    count = pending.get("dialogCount")
    more = f" ({count} pop-ups are open)" if isinstance(count, int) and count > 1 else ""
    text = " ".join(str(text).split())   # one line, whatever the pop-up's line breaks
    if pending.get("isFilePanel") and not pending.get("buttons"):
        return (f"NOTE: Final Cut Pro is showing a pop-up{more}: {text}. It waits for an answer: "
                "detect_dialog() for details; dismiss_dialog() cancels it.")
    return (f"NOTE: Final Cut Pro is showing a pop-up{more}: {text}. It waits for an answer: "
            "detect_dialog() for details, then click_dialog_button() to answer it.")


bridge = BridgeConnection()  # singleton -- shared by all tool functions below
atexit.register(bridge.reset)


# -- Helpers used by every tool function --

def _err(r):
    """Check if a bridge response contains an error."""
    return "error" in r


def _fmt(r):
    """Pretty-print a bridge response as indented JSON."""
    return json.dumps(r, indent=2, default=str)


def _error_text(error) -> str:
    """A bridge error as text. One refused because a pop-up is open carries the pop-up
    (`dialog`): its message is the sentence, and the pop-up's buttons follow, numbered
    as click_dialog_button takes them."""
    if isinstance(error, dict) and isinstance(error.get("dialog"), dict) and error.get("message"):
        d = error["dialog"]
        buttons = "; ".join(
            f"{b.get('index')} \"{b.get('title')}\""
            + (" (default)" if b.get("isDefault") else "") + (" (cancel)" if b.get("isCancel") else "")
            for b in d.get("buttons") or [] if isinstance(b, dict))
        lines = [str(error["message"])]
        text = str(d.get("text") or "").strip()
        if text:
            lines.append("Pop-up text:\n  " + text.replace("\n", "\n  "))
        if buttons:
            lines.append("Buttons: " + buttons)
        return "\n".join(lines)
    if isinstance(error, dict) and isinstance(error.get("message"), str) and error["message"]:
        # A JSON-RPC error: its message is the sentence. Anything besides the code
        # follows as JSON, so no field is lost.
        extra = {k: v for k, v in error.items() if k not in ("message", "code")}
        if extra:
            return f"{error['message']} {json.dumps(extra, default=str)}"
        return error["message"]
    return str(error)


def _call_or_error(method: str, /, **params) -> str:
    """Call the bridge and return formatted JSON, or an error string.

    `method` is positional-only: an RPC parameter of the same name would otherwise
    collide with it (see BridgeConnection.call).

    This is the common pattern used by most tools — call the bridge,
    check for errors, format the result. Having it in one place means
    we don't repeat the same 4 lines in every tool function.
    """
    r = bridge.call(method, **params)
    if _err(r):
        return f"Error: {_error_text(r.get('error', r))}"
    if isinstance(r, dict) and r.get("dialogPending") and r.get("note"):
        # A sheet or modal dialog is open after the action: nothing has happened on the
        # timeline yet, so say that before the JSON (whose key order is not fixed).
        return f"DIALOG PENDING: {r['note']}\n\n{_fmt(r)}"
    return _fmt(r)
