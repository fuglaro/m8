#!/usr/bin/env python3
"""In-memory unit tests for the HTTP fixture; these do not bind sockets."""
import email.message
import importlib.util
import io
import json
import pathlib
import tempfile
import unittest
from unittest import mock

HERE = pathlib.Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("mcp_http_fixture", HERE / "fixtures" / "mcp_http.py")
mcp_http = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mcp_http)


class MemoryHandler:
    """Small socket-free request/response harness for the fixture handler."""
    def __init__(self, handler_type, state, method, body=b"", extra_headers=None):
        self.handler = handler_type.__new__(handler_type)
        h = self.handler
        h.rfile = io.BytesIO(body)
        h.wfile = io.BytesIO()
        h.path = "/mcp"
        h.command = method
        h.request_version = "HTTP/1.1"
        h.close_connection = False
        h.headers = email.message.Message()
        initial = method == "POST" and body and json.loads(body).get("method") == "initialize"
        headers = {
            "Content-Length": str(len(body)),
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "Authorization": "Bearer " + mcp_http.TOKEN,
        }
        if not initial:
            headers["MCP-Protocol-Version"] = mcp_http.PROTOCOL
            headers["MCP-Session-Id"] = mcp_http.SESSION + "-1"
        headers.update(extra_headers or {})
        for key, value in headers.items():
            h.headers[key] = value
        h.log_request = lambda *_args, **_kwargs: None
        h.log_error = lambda *_args, **_kwargs: None

    def invoke(self):
        getattr(self.handler, "do_" + self.handler.command)()
        return self.handler.wfile.getvalue()


def request_body(method, ident="test-id"):
    return json.dumps({"jsonrpc": "2.0", "id": ident, "method": method}).encode()


class FixtureHandlerTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.state = str(pathlib.Path(self.temp.name) / "state")
        self.handler_type = mcp_http.handler_class(self.state)
        pathlib.Path(self.state + ".active").write_text(mcp_http.SESSION + "-1")
        pathlib.Path(self.state + ".ready." + mcp_http.SESSION + "-1").touch()
        pathlib.Path(self.state + ".pending." + mcp_http.SESSION + "-1").touch()
        pathlib.Path(self.state + ".initializes").write_text("1")
        pathlib.Path(self.state + ".initialized-notifications").write_text("1")

    def tearDown(self):
        self.temp.cleanup()

    def post(self, method, ident="test-id", session=None):
        headers = None if session is None else {
            "MCP-Session-Id": session, "MCP-Protocol-Version": mcp_http.PROTOCOL}
        return MemoryHandler(self.handler_type, self.state, "POST", request_body(method, ident), headers)

    def test_http_status_responses_and_validated_headers(self):
        for method, status in (("fixture/unauthorized", 401), ("fixture/forbidden", 403),
                               ("fixture/expired", 404)):
            with self.subTest(status=status):
                wire = self.post(method).invoke()
                self.assertIn(("HTTP/1.1 %d " % status).encode(), wire)
                self.assertIn(b"Content-Length:", wire)
        self.assertEqual("1", pathlib.Path(self.state + ".unauthorized").read_text())
        self.assertEqual("1", pathlib.Path(self.state + ".forbidden").read_text())
        self.assertEqual("1", pathlib.Path(self.state + ".expired").read_text())

    def test_timeout_disconnect_is_expected_but_normal_reply_errors_propagate(self):
        for failure in (BrokenPipeError, ConnectionResetError):
            with self.subTest(failure=failure.__name__):
                timeout = self.post("fixture/timeout")
                with mock.patch.object(mcp_http.time, "sleep"), mock.patch.object(
                        timeout.handler, "reply_json", side_effect=failure):
                    timeout.invoke()
                self.assertTrue(timeout.handler.close_connection)
                normal = self.post("fixture/json")
                with mock.patch.object(normal.handler, "reply_json", side_effect=failure):
                    with self.assertRaises(failure):
                        normal.invoke()
        timeout = self.post("fixture/timeout")
        with mock.patch.object(mcp_http.time, "sleep"), mock.patch.object(
                timeout.handler, "reply_json", side_effect=ValueError):
            with self.assertRaises(ValueError):
                timeout.invoke()

    def test_sse_has_only_parseable_data_and_echoes_request_id(self):
        wire = self.post("fixture/sse", "correlation-id").invoke()
        headers, body = wire.split(b"\r\n\r\n", 1)
        self.assertIn(b"200 OK", headers)
        events = body.decode().split("\r\n\r\n")
        data = [line[6:] for event in events for line in event.split("\r\n")
                if line.startswith("data: ")]
        values = [json.loads(value) for value in data]
        self.assertEqual("correlation-id", values[-1]["id"])
        self.assertTrue(any(value["id"] == 999 for value in values))
        self.assertIn(b": keepalive", body)

    def test_wrong_id_response_and_delete(self):
        wire = self.post("fixture/wrong-id").invoke()
        self.assertIn(b"not-the-request-id", wire)
        delete = MemoryHandler(self.handler_type, self.state, "DELETE").invoke()
        self.assertIn(b"HTTP/1.1 200 OK", delete)
        self.assertEqual("1", pathlib.Path(self.state + ".deletes").read_text())

    def test_ping_requires_actual_broker_response(self):
        with mock.patch.object(mcp_http.time, "monotonic", side_effect=[0, 9]):
            missing = self.post("fixture/ping").invoke()
        self.assertIn(b'"error"', missing)
        response = json.dumps({"jsonrpc": "2.0", "id": "fixture-ping", "result": {}}).encode()
        accepted = MemoryHandler(self.handler_type, self.state, "POST", response).invoke()
        self.assertIn(b"202 Accepted", accepted)
        self.assertTrue(pathlib.Path(self.state + ".ping").exists())
        successful = self.post("fixture/ping").invoke()
        self.assertIn(b"http-ok", successful)
        self.assertNotIn(b'"error"', successful)

    def test_bad_authorization_and_session_are_not_accepted(self):
        bad_auth = MemoryHandler(self.handler_type, self.state, "POST", request_body("fixture/json"),
                                 {"Authorization": "Bearer wrong"}).invoke()
        self.assertIn(b"401 Unauthorized", bad_auth)
        bad_session = MemoryHandler(self.handler_type, self.state, "POST", request_body("fixture/json"),
                                    {"MCP-Session-Id": "wrong"}).invoke()
        self.assertIn(b"404 Not Found", bad_session)

    def test_initialize_and_initialized_counters(self):
        initialize = self.post("initialize").invoke()
        self.assertIn(b"200 OK", initialize)
        notification = self.post("notifications/initialized", session=mcp_http.SESSION + "-2").invoke()
        self.assertIn(b"202 Accepted", notification)
        self.assertEqual("2", pathlib.Path(self.state + ".initializes").read_text())
        self.assertEqual("2", pathlib.Path(self.state + ".initialized-notifications").read_text())

    def test_expiry_retires_session_and_requires_fresh_initialized_session(self):
        old = mcp_http.SESSION + "-1"
        expired = self.post("fixture/expired", session=old).invoke()
        self.assertIn(b"404 Not Found", expired)
        rejected = self.post("fixture/json", session=old).invoke()
        self.assertIn(b"404 Not Found", rejected)

        initialize = self.post("initialize").invoke()
        self.assertIn(b"offline-session-2", initialize)
        fresh = mcp_http.SESSION + "-2"
        before_barrier = self.post("fixture/json", session=fresh).invoke()
        self.assertIn(b"400 Bad Request", before_barrier)
        barrier = self.post("notifications/initialized", session=fresh).invoke()
        self.assertIn(b"202 Accepted", barrier)
        later = self.post("fixture/json", session=fresh).invoke()
        self.assertIn(b"200 OK", later)
        self.assertIn(b"http-ok", later)
        self.assertEqual("2", pathlib.Path(self.state + ".initializes").read_text())
        self.assertEqual("2", pathlib.Path(self.state + ".initialized-notifications").read_text())


if __name__ == "__main__":
    unittest.main()
