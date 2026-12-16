#!/usr/bin/env python3
"""Fake WAHA local para E2E: imita as rotas que o workshop_rest_api consome, sem rede externa.

Contrato coberto (WahaSessionClient/WahaWhatsAppNotificationProvider):
  GET  /api/sessions/{session}           -> {name, status, me} (404 quando a sessao nao existe)
  POST /api/sessions/{session}/start     -> 201 com a sessao (404 ate a sessao existir)
  POST /api/sessions/{session}/stop      -> 200, status STOPPED
  POST /api/sessions/{session}/logout    -> 200, status STOPPED
  POST /api/sessions                     -> 201, cria a sessao ({name, start})
  GET  /api/{session}/auth/qr            -> JSON {mimetype, data(base64)} (ou PNG cru com format=image)
  POST /api/sendText                     -> 201 {id, timestamp, session, chatId, text}
  GET  /api/contacts/check-exists?phone=&session= -> 200 {numberExists, chatId}

Endpoints de controle (fora de /api, nunca exigem X-Api-Key):
  GET  /_mock/health                     -> 200 ok
  GET  /_mock/state                      -> estado atual (debug)
  POST /_mock/state                      -> forca status/erros/latencia (ver STATE_FIELDS)
  GET  /_mock/messages                   -> mensagens registradas por sendText
  POST /_mock/reset                      -> limpa mensagens e volta ao estado padrao

Somente stdlib. Configuracao por ambiente (ou flags equivalentes):
  E2E_WAHA_HOST, E2E_WAHA_PORT, E2E_WAHA_SESSION, E2E_WAHA_API_KEY,
  E2E_WAHA_PHONE, E2E_WAHA_PUSH_NAME, E2E_WAHA_START_STATUS,
  E2E_WAHA_MESSAGES_FILE (JSONL opcional; vazio = nao grava).
"""

import argparse
import base64
import functools
import hashlib
import hmac
import json
import os
import random
import re
import signal
import struct
import sys
import threading
import time
import zlib
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any
from urllib.parse import parse_qs, unquote, urlsplit

STATUSES = ("STOPPED", "STARTING", "SCAN_QR_CODE", "WORKING", "FAILED")
WAHA_VERSION = "2026.1.0-e2e-mock"
MAX_BODY_BYTES = 1024 * 1024

DEFAULT_API_KEY = "workshop-e2e-stack-waha-key-synthetic"
DEFAULT_PHONE = "5511987654321"
DEFAULT_PUSH_NAME = "Oficina E2E"

SESSION_RE = re.compile(r"^/api/sessions/([^/]+)$")
SESSION_ACTION_RE = re.compile(r"^/api/sessions/([^/]+)/(start|stop|logout)$")
QR_RE = re.compile(r"^/api/([^/]+)/auth/qr$")

JSON_CT = "application/json; charset=utf-8"


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def http_reason(code: int) -> str:
    try:
        from http import HTTPStatus

        return HTTPStatus(code).phrase
    except ValueError:
        return f"HTTP {code}"


def _png_chunk(tag: bytes, data: bytes) -> bytes:
    return (
        struct.pack(">I", len(data))
        + tag
        + data
        + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    )


def _qr_matrix(seed: str, size: int = 33) -> list[list[int]]:
    """Matriz pseudo-QR deterministica (nao decodificavel): visual de QR para a tela do front."""
    rng = random.Random(int.from_bytes(hashlib.sha256(seed.encode("utf-8")).digest(), "big"))
    matrix = [[rng.getrandbits(1) for _ in range(size)] for _ in range(size)]

    def finder(top: int, left: int) -> None:
        # Separador branco de 1 modulo ao redor do padrao 7x7.
        for r in range(top - 1, top + 8):
            for c in range(left - 1, left + 8):
                if 0 <= r < size and 0 <= c < size:
                    matrix[r][c] = 0
        for r in range(7):
            for c in range(7):
                border = r in (0, 6) or c in (0, 6)
                core = 2 <= r <= 4 and 2 <= c <= 4
                matrix[top + r][left + c] = 1 if border or core else 0

    finder(0, 0)
    finder(0, size - 7)
    finder(size - 7, 0)

    # Timing patterns (linha/coluna 6), como num QR real.
    for i in range(8, size - 8):
        matrix[6][i] = 1 if i % 2 == 0 else 0
        matrix[i][6] = 1 if i % 2 == 0 else 0

    return matrix


def _png_from_matrix(matrix: list[list[int]], scale: int = 8, quiet: int = 4) -> bytes:
    size = len(matrix)
    pixels = (size + quiet * 2) * scale
    bytes_per_row = (pixels + 7) // 8
    raw = bytearray()
    for y in range(pixels):
        row = bytearray(bytes_per_row)
        my = y // scale - quiet
        if 0 <= my < size:
            for x in range(pixels):
                mx = x // scale - quiet
                if 0 <= mx < size and matrix[my][mx]:
                    row[x >> 3] |= 0x80 >> (x & 7)
        raw.append(0)  # filtro None
        raw.extend(row)
    header = struct.pack(">IIBBBBB", pixels, pixels, 1, 0, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", header)
        + _png_chunk(b"IDAT", zlib.compress(bytes(raw), 9))
        + _png_chunk(b"IEND", b"")
    )


@functools.lru_cache(maxsize=8)
def qr_png(session: str, seed: int) -> bytes:
    return _png_from_matrix(_qr_matrix(f"{session}:{seed}"))


class MockState:
    """Estado compartilhado; toda leitura/escrita passa pelo lock."""

    def __init__(self, session: str, api_key: str, phone: str, push_name: str) -> None:
        self.lock = threading.Lock()
        self.session = session
        self.api_key = api_key
        self.phone = phone
        self.push_name = push_name
        self.messages_file = ""
        self._reset_locked()

    def _reset_locked(self) -> None:
        self.exists = False
        self.status = "STOPPED"
        self.error_code: int | None = None
        self.send_error_code: int | None = None
        self.send_status = 201
        self.number_exists = True
        self.start_status = "SCAN_QR_CODE"
        self.start_error_code: int | None = None
        self.logout_error_code: int | None = None
        self.latency_ms = 0
        self.qr_seed = 0
        self.messages: list[dict[str, Any]] = []
        self.started_count = 0
        self.logout_count = 0

    def reset(self) -> None:
        with self.lock:
            self._reset_locked()
            if self.messages_file:
                try:
                    with open(self.messages_file, "w", encoding="utf-8"):
                        pass
                except OSError:
                    pass

    def session_payload(self) -> dict[str, Any]:
        """Payload de GET /api/sessions/{session}; chamar com o lock adquirido."""
        me = None
        if self.status == "WORKING":
            me = {"id": f"{self.phone}@c.us", "pushName": self.push_name}
        return {
            "name": self.session,
            "status": self.status,
            "me": me,
            "engine": "NOWEB",
            "config": {},
        }

    def snapshot(self) -> dict[str, Any]:
        with self.lock:
            return {
                "session": self.session,
                "status": self.status,
                "exists": self.exists,
                "me": self.session_payload()["me"],
                "phone": self.phone,
                "pushName": self.push_name,
                "errorCode": self.error_code,
                "numberExists": self.number_exists,
                "sendErrorCode": self.send_error_code,
                "sendStatus": self.send_status,
                "startStatus": self.start_status,
                "startErrorCode": self.start_error_code,
                "logoutErrorCode": self.logout_error_code,
                "latencyMs": self.latency_ms,
                "qrSeed": self.qr_seed,
                "messagesCount": len(self.messages),
                "startedCount": self.started_count,
                "logoutCount": self.logout_count,
            }

    def apply(self, payload: dict[str, Any]) -> None:
        with self.lock:
            if "status" in payload:
                self.status = str(payload["status"]).upper()
                self.exists = True
            if "exists" in payload:
                self.exists = bool(payload["exists"])
            if "errorCode" in payload:
                self.error_code = payload["errorCode"]
            if "sendErrorCode" in payload:
                self.send_error_code = payload["sendErrorCode"]
            if "numberExists" in payload:
                self.number_exists = payload["numberExists"]
            if "sendStatus" in payload:
                self.send_status = payload["sendStatus"]
            if "startStatus" in payload:
                self.start_status = str(payload["startStatus"]).upper()
            if "startErrorCode" in payload:
                self.start_error_code = payload["startErrorCode"]
            if "logoutErrorCode" in payload:
                self.logout_error_code = payload["logoutErrorCode"]
            if "latencyMs" in payload:
                self.latency_ms = payload["latencyMs"]
            if "qrSeed" in payload:
                self.qr_seed = payload["qrSeed"]
            if "phone" in payload:
                self.phone = payload["phone"]
            if "pushName" in payload:
                self.push_name = payload["pushName"]

    def record_message(self, session: str, chat_id: str, text: str) -> dict[str, Any]:
        now = datetime.now(timezone.utc)
        payload = {
            "id": f"true_{chat_id}_{hashlib.sha1(f'{chat_id}:{text}:{time.time_ns()}'.encode()).hexdigest()[:18].upper()}",
            "session": session,
            "chatId": chat_id,
            "text": text,
            "timestamp": now.isoformat(timespec="milliseconds").replace("+00:00", "Z"),
            "epochMs": int(now.timestamp() * 1000),
        }
        with self.lock:
            self.messages.append(payload)
            if self.messages_file:
                try:
                    with open(self.messages_file, "a", encoding="utf-8") as fh:
                        fh.write(json.dumps(payload, ensure_ascii=False) + "\n")
                except OSError:
                    pass
        return payload


STATE: MockState


def validate_state_payload(payload: Any) -> dict[str, Any]:
    """Valida e normaliza POST /_mock/state; levanta ValueError com mensagem para o cliente."""
    if payload is None:
        raise ValueError("body JSON obrigatorio (use {} para no-op)")
    if not isinstance(payload, dict):
        raise ValueError("body deve ser um objeto JSON")
    known = {
        "status",
        "exists",
        "errorCode",
        "sendErrorCode",
        "sendStatus",
        "numberExists",
        "startStatus",
        "startErrorCode",
        "logoutErrorCode",
        "latencyMs",
        "qrSeed",
        "phone",
        "pushName",
    }
    unknown = sorted(set(payload) - known)
    if unknown:
        raise ValueError(f"campos desconhecidos: {', '.join(unknown)}")

    def as_int(value: Any, field: str, minimum: int, maximum: int) -> int:
        if isinstance(value, bool) or not isinstance(value, int):
            raise ValueError(f"{field} deve ser inteiro")
        if value < minimum or value > maximum:
            raise ValueError(f"{field} deve estar entre {minimum} e {maximum}")
        return value

    out: dict[str, Any] = {}
    if "status" in payload:
        status = str(payload["status"]).upper()
        if status not in STATUSES:
            raise ValueError(f"status invalido: {payload['status']} (use {', '.join(STATUSES)})")
        out["status"] = status
    if "startStatus" in payload:
        status = str(payload["startStatus"]).upper()
        if status not in STATUSES:
            raise ValueError(f"startStatus invalido: {payload['startStatus']}")
        out["startStatus"] = status
    for field in ("exists", "numberExists"):
        if field in payload:
            if not isinstance(payload[field], bool):
                raise ValueError(f"{field} deve ser booleano")
            out[field] = payload[field]
    for field in ("errorCode", "sendErrorCode", "startErrorCode", "logoutErrorCode"):
        if field in payload:
            value = payload[field]
            out[field] = None if value is None else as_int(value, field, 100, 599)
    if "sendStatus" in payload:
        out["sendStatus"] = as_int(payload["sendStatus"], "sendStatus", 100, 599)
    if "latencyMs" in payload:
        out["latencyMs"] = as_int(payload["latencyMs"], "latencyMs", 0, 60_000)
    if "qrSeed" in payload:
        out["qrSeed"] = as_int(payload["qrSeed"], "qrSeed", 0, 1_000_000_000)
    if "phone" in payload:
        phone = str(payload["phone"])
        if not phone.isdigit() or not 8 <= len(phone) <= 15:
            raise ValueError("phone deve ter 8..15 digitos")
        out["phone"] = phone
    if "pushName" in payload:
        push_name = str(payload["pushName"]).strip()
        if not push_name or len(push_name) > 128:
            raise ValueError("pushName deve ter 1..128 caracteres")
        out["pushName"] = push_name
    return out


class FakeWahaHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "E2E-FakeWAHA/1.0"
    sys_version = ""

    # --- envio de respostas -------------------------------------------------

    def _send(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status, http_reason(status))
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_json(self, status: int, payload: Any) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self._send(status, JSON_CT, body)

    def _send_error(self, status: int, message: str, **extra: Any) -> None:
        payload = {"status": "error", "error": http_reason(status), "message": message}
        payload.update(extra)
        self._send_json(status, payload)

    def _send_text(self, status: int, text: str) -> None:
        self._send(status, "text/plain; charset=utf-8", text.encode("utf-8"))

    # --- leitura de request -------------------------------------------------

    def _read_body(self) -> bytes:
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            return self._read_chunked_body()
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length > MAX_BODY_BYTES:
            # Sem ler o corpo, a conexão keep-alive ficaria dessincronizada.
            self.close_connection = True
            raise ValueError(f"body maior que {MAX_BODY_BYTES} bytes")
        return self.rfile.read(length) if length > 0 else b""

    def _read_chunked_body(self) -> bytes:
        chunks: list[bytes] = []
        total = 0
        while True:
            line = self.rfile.readline(128).strip()
            if not line:
                break
            try:
                size = int(line.split(b";")[0], 16)
            except ValueError as exc:
                self.close_connection = True
                raise ValueError("chunk invalido no Transfer-Encoding") from exc
            if size == 0:
                self.rfile.readline(1024)
                break
            total += size
            if total > MAX_BODY_BYTES:
                self.close_connection = True
                raise ValueError(f"body maior que {MAX_BODY_BYTES} bytes")
            chunks.append(self.rfile.read(size))
            self.rfile.read(2)  # CRLF do chunk
        return b"".join(chunks)

    def _read_json(self) -> Any:
        raw = self._read_body()
        if not raw:
            return None
        try:
            return json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise ValueError(f"JSON invalido: {exc}") from exc

    def _authorized(self) -> bool:
        if not STATE.api_key:
            return True
        provided = self.headers.get("X-Api-Key") or ""
        if not provided:
            auth = self.headers.get("Authorization") or ""
            if auth.lower().startswith("bearer "):
                provided = auth[7:].strip()
        return bool(provided) and hmac.compare_digest(provided, STATE.api_key)

    # --- roteamento ---------------------------------------------------------

    def do_GET(self) -> None:
        self._dispatch("GET")

    def do_POST(self) -> None:
        self._dispatch("POST")

    def _dispatch(self, method: str) -> None:
        parsed = urlsplit(self.path)
        path = parsed.path.rstrip("/") or "/"
        query = parse_qs(parsed.query)
        try:
            if path.startswith("/_mock/"):
                self._handle_mock(method, path)
            else:
                self._handle_waha(method, path, query)
        except ValueError as exc:
            self._send_error(400, str(exc))
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _handle_mock(self, method: str, path: str) -> None:
        if path == "/_mock/health":
            self._send_text(200, "ok")
            return
        if path == "/_mock/messages":
            if method != "GET":
                self._send_error(405, "use GET")
                return
            with STATE.lock:
                messages = list(STATE.messages)
            self._send_json(200, {"count": len(messages), "messages": messages})
            return
        if path == "/_mock/state":
            if method == "GET":
                self._send_json(200, STATE.snapshot())
                return
            if method == "POST":
                STATE.apply(validate_state_payload(self._read_json()))
                self._send_json(200, STATE.snapshot())
                return
            self._send_error(405, "use GET ou POST")
            return
        if path == "/_mock/reset":
            if method != "POST":
                self._send_error(405, "use POST")
                return
            STATE.reset()
            self._send_json(200, STATE.snapshot())
            return
        self._send_error(404, f"rota de controle desconhecida: {path}")

    def _handle_waha(
        self, method: str, path: str, query: dict[str, list[str]]
    ) -> None:
        with STATE.lock:
            latency_ms = STATE.latency_ms
            forced_error = STATE.error_code
        if latency_ms > 0:
            time.sleep(latency_ms / 1000.0)
        if forced_error is not None:
            self._send_error(forced_error, f"erro simulado por /_mock/state (HTTP {forced_error})")
            return
        if not self._authorized():
            self._send_error(401, "X-Api-Key ausente ou invalida")
            return

        if path == "/":
            self._send_json(
                200,
                {"name": "Fake WAHA (workshop-e2e-stack)", "status": "ok", "version": WAHA_VERSION},
            )
            return
        if path == "/api/version":
            self._send_json(200, {"version": WAHA_VERSION, "engine": "NOWEB"})
            return
        if path == "/api/sessions":
            if method == "GET":
                with STATE.lock:
                    payload = [STATE.session_payload()] if STATE.exists else []
                self._send_json(200, payload)
            elif method == "POST":
                self._create_session()
            else:
                self._send_error(405, "use GET ou POST")
            return
        if path == "/api/sendText":
            if method != "POST":
                self._send_error(405, "use POST")
                return
            self._send_text_message()
            return

        if path == "/api/contacts/check-exists":
            if method != "GET":
                self._send_error(405, "use GET")
                return
            self._check_exists(query)
            return

        action_match = SESSION_ACTION_RE.match(path)
        if action_match:
            name, action = unquote(action_match.group(1)), action_match.group(2)
            if method != "POST":
                self._send_error(405, "use POST")
                return
            self._session_action(name, action)
            return

        session_match = SESSION_RE.match(path)
        if session_match:
            name = unquote(session_match.group(1))
            if method != "GET":
                self._send_error(405, "use GET")
                return
            with STATE.lock:
                if name != STATE.session or not STATE.exists:
                    found, payload = False, None
                else:
                    found, payload = True, STATE.session_payload()
            if not found:
                self._send_error(404, f"sessao '{name}' nao encontrada")
            else:
                self._send_json(200, payload)
            return

        qr_match = QR_RE.match(path)
        if qr_match:
            name = unquote(qr_match.group(1))
            if method != "GET":
                self._send_error(405, "use GET")
                return
            self._send_qr(name, query)
            return

        self._send_error(404, f"rota nao encontrada: {method} {path}")

    # --- handlers WAHA ------------------------------------------------------

    def _create_session(self) -> None:
        body = self._read_json()
        if not isinstance(body, dict):
            raise ValueError("body deve ser um objeto JSON com 'name'")
        name = body.get("name")
        if not isinstance(name, str) or not name.strip():
            raise ValueError("'name' e obrigatorio")
        start = bool(body.get("start", False))
        error = None
        with STATE.lock:
            if name != STATE.session:
                error = f"sessao '{name}' nao suportada pelo mock (use '{STATE.session}')"
            else:
                STATE.exists = True
                STATE.status = STATE.start_status if start else "STOPPED"
                payload = STATE.session_payload()
        if error is not None:
            self._send_error(422, error)
            return
        self._send_json(201, payload)

    def _check_exists(self, query: dict[str, list[str]]) -> None:
        phone = (query.get("phone") or [""])[0]
        name = (query.get("session") or [""])[0]
        if not phone.isdigit():
            self._send_error(400, "'phone' deve conter apenas digitos")
            return
        with STATE.lock:
            found = name == STATE.session and STATE.exists
            number_exists = STATE.number_exists
        if not found:
            self._send_error(404, f"sessao '{name}' nao encontrada")
            return
        self._send_json(
            200,
            {"numberExists": number_exists, "chatId": f"{phone}@c.us" if number_exists else None},
        )

    def _session_action(self, name: str, action: str) -> None:
        error: tuple[int, str] | None = None
        with STATE.lock:
            if name != STATE.session or not STATE.exists:
                error = (404, f"sessao '{name}' nao encontrada")
            elif action == "start":
                if STATE.start_error_code is not None:
                    error = (STATE.start_error_code, "falha simulada no start")
                elif STATE.status == "WORKING":
                    error = (409, "sessao ja esta WORKING")
                else:
                    STATE.status = STATE.start_status
                    STATE.started_count += 1
                    payload = STATE.session_payload()
            else:
                if action == "logout" and STATE.logout_error_code is not None:
                    error = (STATE.logout_error_code, "falha simulada no logout")
                else:
                    STATE.status = "STOPPED"
                    if action == "logout":
                        STATE.logout_count += 1
                    payload = STATE.session_payload()
        if error is not None:
            self._send_error(*error)
            return
        self._send_json(201 if action == "start" else 200, payload)

    def _send_qr(self, name: str, query: dict[str, list[str]]) -> None:
        with STATE.lock:
            if name != STATE.session or not STATE.exists:
                missing, status, seed = True, None, 0
            else:
                missing, status, seed = False, STATE.status, STATE.qr_seed
        if missing:
            self._send_error(404, f"sessao '{name}' nao encontrada")
            return
        if status != "SCAN_QR_CODE":
            self._send_error(
                409,
                "QR Code indisponivel: a sessao nao esta em SCAN_QR_CODE",
                session=name,
                sessionStatus=status,
            )
            return

        png = qr_png(name, seed)
        fmt = (query.get("format") or [""])[0].lower()
        accept = (self.headers.get("Accept") or "").lower()
        wants_image = fmt in {"image", "raw", "png"} or ("image/" in accept and "json" not in accept)
        if wants_image:
            self._send(200, "image/png", png)
            return
        self._send_json(
            200,
            {"mimetype": "image/png", "data": base64.b64encode(png).decode("ascii")},
        )

    def _send_text_message(self) -> None:
        body = self._read_json()
        if not isinstance(body, dict):
            raise ValueError("body deve ser um objeto JSON")
        session = body.get("session")
        chat_id = body.get("chatId")
        text = body.get("text")
        if not isinstance(session, str) or not session:
            raise ValueError("'session' e obrigatorio")
        if not isinstance(chat_id, str) or not chat_id:
            raise ValueError("'chatId' e obrigatorio")
        if not isinstance(text, str):
            raise ValueError("'text' e obrigatorio")

        with STATE.lock:
            if session != STATE.session:
                missing, error_code, send_status = True, None, 201
            else:
                missing, error_code, send_status = False, STATE.send_error_code, STATE.send_status
        if missing:
            self._send_error(404, f"sessao '{session}' nao encontrada")
            return

        if error_code is not None:
            self._send_error(error_code, "falha simulada no sendText")
            return
        if not 200 <= send_status <= 299:
            self._send_error(send_status, "status de envio simulado por /_mock/state")
            return

        message = STATE.record_message(session, chat_id, text)
        payload = {
            "id": message["id"],
            "timestamp": int(message["epochMs"] / 1000),
            "session": session,
            "chatId": chat_id,
            "text": text,
            "ack": 1,
            "ackName": "SENT",
        }
        self._send_json(send_status, payload)

    # --- log ----------------------------------------------------------------

    def log_message(self, fmt: str, *args: Any) -> None:
        sys.stderr.write(f"[waha-mock] {utc_now_iso()} {fmt % args}\n")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Fake WAHA local para a stack E2E.")
    parser.add_argument(
        "--host", default=os.environ.get("E2E_WAHA_HOST", "127.0.0.1"), help="host de escuta"
    )
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("E2E_WAHA_PORT", "3010")),
        help="porta de escuta (default: E2E_WAHA_PORT ou 3010)",
    )
    parser.add_argument(
        "--session", default=os.environ.get("E2E_WAHA_SESSION", "default"), help="nome da sessao"
    )
    parser.add_argument(
        "--api-key",
        default=os.environ.get("E2E_WAHA_API_KEY", DEFAULT_API_KEY),
        help="X-Api-Key esperada (vazio desliga a validacao)",
    )
    parser.add_argument("--phone", default=os.environ.get("E2E_WAHA_PHONE", DEFAULT_PHONE))
    parser.add_argument("--push-name", default=os.environ.get("E2E_WAHA_PUSH_NAME", DEFAULT_PUSH_NAME))
    parser.add_argument(
        "--start-status",
        default=os.environ.get("E2E_WAHA_START_STATUS", "SCAN_QR_CODE"),
        choices=STATUSES,
        help="status assumido apos POST /api/sessions/{session}/start",
    )
    parser.add_argument(
        "--messages-file",
        default=os.environ.get("E2E_WAHA_MESSAGES_FILE", ""),
        help="arquivo JSONL opcional para registrar cada sendText",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    global STATE
    args = parse_args(argv if argv is not None else sys.argv[1:])
    STATE = MockState(args.session, args.api_key, args.phone, args.push_name)
    STATE.messages_file = args.messages_file
    STATE.start_status = args.start_status

    server = ThreadingHTTPServer((args.host, args.port), FakeWahaHandler)
    server.daemon_threads = True
    auth = "X-Api-Key obrigatoria" if args.api_key else "sem X-Api-Key (validacao desligada)"
    print(
        f"[waha-mock] ouvindo em http://{args.host}:{args.port} "
        f"(sessao={args.session}, {auth})",
        flush=True,
    )

    def shutdown(_signum: int, _frame: Any) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)
    try:
        server.serve_forever(poll_interval=0.2)
    finally:
        server.server_close()
        print("[waha-mock] encerrado.", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
