#!/usr/bin/env python3
"""Testes de contrato do Fake WAHA (scripts/waha-mock.py), somente stdlib.

Uso:
    python3 workshop-e2e-stack/scripts/tests/test_waha_mock.py -v
"""

import base64
import http.client
import json
import os
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
import zlib

TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
SCRIPTS_DIR = os.path.dirname(TESTS_DIR)
SERVER = os.path.join(SCRIPTS_DIR, "waha-mock.py")

SESSION = "oficina"
API_KEY = "test-key"


def free_port() -> int:
    sock = socket.socket()
    try:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]
    finally:
        sock.close()


def png_dimensions(png: bytes) -> tuple[int, int, int, int]:
    assert png.startswith(b"\x89PNG\r\n\x1a\n"), "assinatura PNG invalida"
    width = height = bit_depth = color_type = 0
    offset = 8
    idat = b""
    chunks = []
    while offset < len(png):
        length = struct.unpack(">I", png[offset : offset + 4])[0]
        tag = png[offset + 4 : offset + 8]
        data = png[offset + 8 : offset + 8 + length]
        chunks.append(tag)
        if tag == b"IHDR":
            width, height, bit_depth, color_type = struct.unpack(">IIBB", data[:10])
        elif tag == b"IDAT":
            idat += data
        offset += 12 + length
    assert chunks[0] == b"IHDR" and chunks[-1] == b"IEND", f"chunks inesperados: {chunks}"
    raw = zlib.decompress(idat)
    assert len(raw) == height * (1 + (width + 7) // 8), "scanlines do PNG inconsistentes"
    return width, height, bit_depth, color_type


class WahaMockTest(unittest.TestCase):
    proc: subprocess.Popen
    log_path: str
    messages_file: str

    @classmethod
    def setUpClass(cls) -> None:
        cls.port = free_port()
        cls.tmp = tempfile.TemporaryDirectory(prefix="waha-mock-test-")
        cls.log_path = os.path.join(cls.tmp.name, "server.log")
        cls.messages_file = os.path.join(cls.tmp.name, "messages.jsonl")
        env = os.environ.copy()
        env.update(
            {
                "E2E_WAHA_HOST": "127.0.0.1",
                "E2E_WAHA_PORT": str(cls.port),
                "E2E_WAHA_SESSION": SESSION,
                "E2E_WAHA_API_KEY": API_KEY,
                "E2E_WAHA_PHONE": "5511987654321",
                "E2E_WAHA_PUSH_NAME": "Oficina Teste",
                "E2E_WAHA_MESSAGES_FILE": cls.messages_file,
            }
        )
        cls.log = open(cls.log_path, "w", encoding="utf-8")
        cls.proc = subprocess.Popen(
            [sys.executable, SERVER],
            env=env,
            stdout=cls.log,
            stderr=subprocess.STDOUT,
        )
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            if cls.proc.poll() is not None:
                raise RuntimeError(f"waha-mock encerrou no boot:\n{cls.read_log()}")
            try:
                status, _, body = cls.http("GET", "/_mock/health", api_key=None)
                if status == 200 and body == b"ok":
                    return
            except OSError:
                pass
            time.sleep(0.1)
        raise RuntimeError(f"waha-mock nao respondeu em 15s:\n{cls.read_log()}")

    @classmethod
    def read_log(cls) -> str:
        try:
            cls.log.flush()
            with open(cls.log_path, "r", encoding="utf-8") as fh:
                return fh.read()[-4000:]
        except OSError:
            return "<sem log>"

    @classmethod
    def tearDownClass(cls) -> None:
        cls.proc.terminate()
        try:
            cls.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            cls.proc.kill()
            cls.proc.wait(timeout=5)
        cls.log.close()
        cls.tmp.cleanup()

    @classmethod
    def http(
        cls,
        method: str,
        path: str,
        body: object | None = None,
        api_key: str | None = API_KEY,
        headers: dict[str, str] | None = None,
    ) -> tuple[int, dict[str, str], bytes]:
        data = None
        request_headers: dict[str, str] = {}
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            request_headers["Content-Type"] = "application/json"
        if api_key is not None:
            request_headers["X-Api-Key"] = api_key
        if headers:
            request_headers.update(headers)
        request = urllib.request.Request(
            f"http://127.0.0.1:{cls.port}{path}",
            data=data,
            headers=request_headers,
            method=method,
        )
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, dict(response.headers), response.read()
        except urllib.error.HTTPError as error:
            try:
                return error.code, dict(error.headers), error.read()
            finally:
                error.close()

    def setUp(self) -> None:
        status, _, _ = self.http("POST", "/_mock/reset", api_key=None)
        self.assertEqual(200, status, self.read_log())

    def json(self, method: str, path: str, body: object | None = None, **kwargs: object) -> tuple[int, object]:
        status, _, raw = self.http(method, path, body, **kwargs)
        return status, (json.loads(raw) if raw else None)

    def create_session(self, start: bool = False) -> None:
        status, _ = self.json("POST", "/api/sessions", {"name": SESSION, "start": start})
        self.assertEqual(201, status)

    def set_state(self, **payload: object) -> None:
        status, _ = self.json("POST", "/_mock/state", payload, api_key=None)
        self.assertEqual(200, status, self.read_log())

    # --- health/auth --------------------------------------------------------

    def test_health_needs_no_auth(self) -> None:
        status, headers, body = self.http("GET", "/_mock/health", api_key=None)
        self.assertEqual(200, status)
        self.assertEqual(b"ok", body)
        self.assertIn("text/plain", headers.get("Content-Type", ""))

    def test_api_requires_valid_x_api_key(self) -> None:
        status, _, _ = self.http("GET", f"/api/sessions/{SESSION}", api_key=None)
        self.assertEqual(401, status)
        status, _, _ = self.http("GET", f"/api/sessions/{SESSION}", api_key="wrong")
        self.assertEqual(401, status)

        status, _, _ = self.http(
            "GET",
            f"/api/sessions/{SESSION}",
            api_key=None,
            headers={"Authorization": f"Bearer {API_KEY}"},
        )
        # Autenticado, mas a sessao ainda nao existe.
        self.assertEqual(404, status)

    # --- sessoes ------------------------------------------------------------

    def test_session_lifecycle(self) -> None:
        status, body = self.json("GET", f"/api/sessions/{SESSION}")
        self.assertEqual(404, status)

        status, body = self.json("POST", "/api/sessions", {"name": SESSION, "start": True})
        self.assertEqual(201, status)
        self.assertEqual(SESSION, body["name"])
        self.assertEqual("SCAN_QR_CODE", body["status"])
        self.assertIsNone(body["me"])

        status, body = self.json("GET", f"/api/sessions/{SESSION}")
        self.assertEqual(200, status)
        self.assertEqual("SCAN_QR_CODE", body["status"])

        status, body = self.json("POST", f"/api/sessions/{SESSION}/logout")
        self.assertEqual(200, status)
        self.assertEqual("STOPPED", body["status"])
        status, body = self.json("GET", f"/api/sessions/{SESSION}")
        self.assertEqual("STOPPED", body["status"])

    def test_start_on_missing_session_returns_404_for_client_create_fallback(self) -> None:
        status, _ = self.json("POST", f"/api/sessions/{SESSION}/start")
        self.assertEqual(404, status)

        self.create_session()
        status, body = self.json("POST", f"/api/sessions/{SESSION}/start")
        self.assertEqual(201, status)
        self.assertEqual("SCAN_QR_CODE", body["status"])

    def test_start_reports_conflict_when_already_working(self) -> None:
        self.set_state(status="WORKING", phone="5511987654321")
        status, body = self.json("POST", f"/api/sessions/{SESSION}/start")
        self.assertEqual(409, status)
        self.assertEqual("error", body["status"])

    def test_working_session_exposes_me_as_phone(self) -> None:
        self.set_state(status="WORKING", phone="5511987654321", pushName="Oficina Teste")
        status, body = self.json("GET", f"/api/sessions/{SESSION}")
        self.assertEqual(200, status)
        self.assertEqual("WORKING", body["status"])
        self.assertEqual("5511987654321@c.us", body["me"]["id"])
        self.assertEqual("Oficina Teste", body["me"]["pushName"])

        status, snapshot = self.json("GET", "/_mock/state", api_key=None)
        self.assertEqual(200, status)
        self.assertTrue(snapshot["exists"])
        self.assertEqual(0, snapshot["messagesCount"])

    def test_logout_error_is_simulated(self) -> None:
        self.create_session()
        self.set_state(logoutErrorCode=500)
        status, _ = self.json("POST", f"/api/sessions/{SESSION}/logout")
        self.assertEqual(500, status)
        status, body = self.json("GET", f"/api/sessions/{SESSION}")
        self.assertEqual("STOPPED", body["status"])

    # --- QR Code ------------------------------------------------------------

    def test_qr_json_contains_valid_png_base64(self) -> None:
        self.create_session(start=True)
        status, headers, raw = self.http(
            "GET", f"/api/{SESSION}/auth/qr", headers={"Accept": "application/json"}
        )
        self.assertEqual(200, status)
        self.assertIn("application/json", headers.get("Content-Type", ""))
        payload = json.loads(raw)
        self.assertEqual("image/png", payload["mimetype"])
        png = base64.b64decode(payload["data"], validate=True)
        width, height, bit_depth, color_type = png_dimensions(png)
        self.assertEqual((328, 328, 1, 0), (width, height, bit_depth, color_type))

    def test_qr_raw_png_matches_json_payload(self) -> None:
        self.create_session(start=True)
        _, _, raw_json = self.http(
            "GET", f"/api/{SESSION}/auth/qr", headers={"Accept": "application/json"}
        )
        expected = base64.b64decode(json.loads(raw_json)["data"])

        status, headers, png = self.http(
            "GET", f"/api/{SESSION}/auth/qr", headers={"Accept": "image/png"}
        )
        self.assertEqual(200, status)
        self.assertEqual("image/png", headers.get("Content-Type"))
        self.assertEqual(expected, png)

        status, _, png_by_query = self.http("GET", f"/api/{SESSION}/auth/qr?format=image")
        self.assertEqual(200, status)
        self.assertEqual(expected, png_by_query)

    def test_qr_is_409_outside_scan_state(self) -> None:
        self.set_state(status="WORKING")
        status, body = self.json("GET", f"/api/{SESSION}/auth/qr")
        self.assertEqual(409, status)
        self.assertEqual("WORKING", body["sessionStatus"])

    # --- sendText -----------------------------------------------------------

    def test_check_exists_resolves_chat_id(self) -> None:
        self.create_session()
        status, body = self.json("GET", f"/api/contacts/check-exists?phone=5511999991111&session={SESSION}")
        self.assertEqual(200, status)
        self.assertEqual({"numberExists": True, "chatId": "5511999991111@c.us"}, body)

        self.set_state(numberExists=False)
        status, body = self.json("GET", f"/api/contacts/check-exists?phone=5511999991111&session={SESSION}")
        self.assertEqual(200, status)
        self.assertEqual({"numberExists": False, "chatId": None}, body)

    def test_check_exists_rejects_unknown_session_and_bad_phone(self) -> None:
        status, _ = self.json("GET", "/api/contacts/check-exists?phone=5511999991111&session=outra")
        self.assertEqual(404, status)
        self.create_session()
        status, _ = self.json("GET", f"/api/contacts/check-exists?phone=abc&session={SESSION}")
        self.assertEqual(400, status)
        status, _ = self.json("GET", "/api/contacts/check-exists?phone=1", api_key="errada")
        self.assertEqual(401, status)

    def test_send_text_records_message_and_jsonl(self) -> None:
        self.create_session()
        payload = {"session": SESSION, "chatId": "5511999999999@c.us", "text": "OS 123 pronta"}
        status, body = self.json("POST", "/api/sendText", payload)
        self.assertEqual(201, status)
        self.assertTrue(body["id"].startswith("true_5511999999999@c.us_"))
        self.assertEqual("SENT", body["ackName"])

        status, listing = self.json("GET", "/_mock/messages", api_key=None)
        self.assertEqual(200, status)
        self.assertEqual(1, listing["count"])
        message = listing["messages"][0]
        self.assertEqual(SESSION, message["session"])
        self.assertEqual(payload["chatId"], message["chatId"])
        self.assertEqual(payload["text"], message["text"])
        self.assertTrue(message["timestamp"].endswith("Z"))

        with open(self.messages_file, "r", encoding="utf-8") as fh:
            lines = [json.loads(line) for line in fh if line.strip()]
        self.assertEqual(1, len(lines))
        self.assertEqual(payload["text"], lines[0]["text"])

    def test_send_text_validates_payload(self) -> None:
        self.create_session()
        for bad in (
            {},
            {"session": SESSION},
            {"session": SESSION, "chatId": "5511999999999@c.us"},
            {"session": "", "chatId": "5511999999999@c.us", "text": "x"},
        ):
            status, _ = self.json("POST", "/api/sendText", bad)
            self.assertEqual(400, status, f"payload deveria falhar: {bad}")

        status, _, _ = self.http(
            "POST",
            "/api/sendText",
            api_key=None,
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(401, status)

    def test_send_text_accepts_chunked_body(self) -> None:
        self.create_session()
        body = json.dumps(
            {"session": SESSION, "chatId": "5511999999999@c.us", "text": "chunked"}
        ).encode("utf-8")
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        try:
            conn.request(
                "POST",
                "/api/sendText",
                body=body,
                headers={"X-Api-Key": API_KEY, "Content-Type": "application/json"},
                encode_chunked=True,
            )
            response = conn.getresponse()
            response.read()
            self.assertEqual(201, response.status)
        finally:
            conn.close()

        _, listing = self.json("GET", "/_mock/messages", api_key=None)
        self.assertEqual(1, listing["count"])

    def test_send_text_honors_error_and_status_overrides(self) -> None:
        self.create_session()
        payload = {"session": SESSION, "chatId": "5511999999999@c.us", "text": "falha"}

        self.set_state(sendErrorCode=500)
        status, _ = self.json("POST", "/api/sendText", payload)
        self.assertEqual(500, status)
        status, listing = self.json("GET", "/_mock/messages", api_key=None)
        self.assertEqual(0, listing["count"])

        self.set_state(sendErrorCode=None, sendStatus=202)
        status, _ = self.json("POST", "/api/sendText", payload)
        self.assertEqual(202, status)
        status, listing = self.json("GET", "/_mock/messages", api_key=None)
        self.assertEqual(1, listing["count"])

    # --- controles do mock --------------------------------------------------

    def test_global_error_and_latency(self) -> None:
        self.set_state(errorCode=503)
        status, _ = self.json("GET", f"/api/sessions/{SESSION}")
        self.assertEqual(503, status)
        status, _, _ = self.http("GET", "/_mock/health", api_key=None)
        self.assertEqual(200, status, "controle nao pode ser afetado por errorCode")

        self.set_state(errorCode=None, latencyMs=200)
        started = time.monotonic()
        self.json("GET", f"/api/sessions/{SESSION}")
        elapsed = time.monotonic() - started
        self.assertGreaterEqual(elapsed, 0.15, f"latencia simulada nao aplicada ({elapsed:.3f}s)")

    def test_state_validation(self) -> None:
        for bad in (
            {"status": "CONNECTED"},
            {"unknownField": 1},
            {"latencyMs": -1},
            {"sendStatus": "201"},
            {"errorCode": 99},
            {"phone": "abc"},
        ):
            status, _ = self.json("POST", "/_mock/state", bad, api_key=None)
            self.assertEqual(400, status, f"estado deveria ser rejeitado: {bad}")

        status, _, _ = self.http(
            "POST",
            "/_mock/state",
            api_key=None,
            headers={"Content-Type": "application/json"},
        )
        self.assertEqual(400, status, "JSON vazio nao e objeto")

    def test_reset_clears_messages_and_state(self) -> None:
        self.create_session(start=True)
        self.json(
            "POST",
            "/api/sendText",
            {"session": SESSION, "chatId": "5511999999999@c.us", "text": "oi"},
        )
        self.set_state(latencyMs=100, sendErrorCode=500)

        status, snapshot = self.json("POST", "/_mock/reset", api_key=None)
        self.assertEqual(200, status)
        self.assertFalse(snapshot["exists"])
        self.assertEqual("STOPPED", snapshot["status"])
        self.assertEqual(0, snapshot["messagesCount"])
        self.assertEqual(0, snapshot["latencyMs"])
        self.assertIsNone(snapshot["sendErrorCode"])

        status, _ = self.json("GET", f"/api/sessions/{SESSION}")
        self.assertEqual(404, status, "reset volta a sessao ao estado 'nao existe'")
        status, listing = self.json("GET", "/_mock/messages", api_key=None)
        self.assertEqual(0, listing["count"])

    def test_unknown_routes_and_sessions(self) -> None:
        status, _ = self.json("GET", "/api/desconhecido")
        self.assertEqual(404, status)
        status, _ = self.json("GET", "/api/sessions/outra")
        self.assertEqual(404, status)
        status, _ = self.json("POST", "/api/sessions/outra/start")
        self.assertEqual(404, status)
        status, _ = self.json("POST", "/api/sessions", {"name": "outra", "start": True})
        self.assertEqual(422, status)
        status, _ = self.json("GET", "/_mock/desconhecido", api_key=None)
        self.assertEqual(404, status)

    def test_version_and_root(self) -> None:
        status, body = self.json("GET", "/api/version")
        self.assertEqual(200, status)
        self.assertEqual("NOWEB", body["engine"])
        status, body = self.json("GET", "/")
        self.assertEqual(200, status)
        self.assertEqual("ok", body["status"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
