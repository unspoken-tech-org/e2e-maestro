#!/usr/bin/env python3
"""Proxy HTTP leve para E2E: injeta falhas de infra, garante CORS e loga sem segredos."""

import gzip
import http.client
import http.server
import json
import os
import sys
import threading
import time
import urllib.parse
from datetime import datetime, timezone
from typing import Any

LISTEN_HOST = os.environ.get("E2E_PROXY_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("E2E_PROXY_PORT", "8086"))
UPSTREAM_HOST = os.environ.get("E2E_API_HOST", "127.0.0.1")
UPSTREAM_PORT = int(os.environ.get("E2E_API_PORT", "8085"))
MODE_FILE = os.environ.get("E2E_PROXY_MODE_FILE", ".runs/proxy.mode")
LOG_FILE = os.environ.get("E2E_PROXY_LOG_FILE", ".runs/proxy.log")
TRACE_FILE = os.environ.get("E2E_PROXY_TRACE_FILE", ".runs/proxy-trace.jsonl")
TRACE_MAX_BODY_BYTES = int(os.environ.get("E2E_PROXY_TRACE_MAX_BODY", "8192"))
LOG_LOCK = threading.Lock()

SENSITIVE_HEADERS = {
    "authorization",
    "x-api-key",
    "cookie",
    "set-cookie",
    "proxy-authorization",
}
SENSITIVE_KEYS = {
    "apikey",
    "api_key",
    "accesstoken",
    "access_token",
    "refreshtoken",
    "refresh_token",
    "token",
    "password",
    "secret",
    "jwt",
}

WEB_PORT = os.environ.get("E2E_WEB_PORT", "3000")
ALLOWED_ORIGINS = {
    f"http://localhost:{WEB_PORT}",
    f"http://127.0.0.1:{WEB_PORT}",
}
# Origens extras (CSV): no modo portless o Flutter Web é servido em
# https://w<k>-web.<sessão>.localhost e as respostas sintéticas (502/403/preflight)
# precisam devolver CORS para essa origem, senão o navegador não entrega o erro
# ao app. proxy-start.sh passa a URL do web da stack atual.
for _origin in os.environ.get("E2E_PROXY_EXTRA_ORIGINS", "").split(","):
    _origin = _origin.strip()
    if _origin:
        ALLOWED_ORIGINS.add(_origin)
# Headers de requisição permitidos no preflight CORS. O _forward repassa qualquer
# header (exceto hop-by-hop/Host) intacto; X-Workshop-Label-Fixture (WORKS-169)
# precisa constar aqui para clientes web/WebView conseguirem enviá-lo via CORS.
ALLOWED_HEADERS = (
    "Authorization, Content-Type, X-API-Key, X-Request-Id, Idempotency-Key, "
    "X-Workshop-Label-Fixture"
)
ALLOWED_METHODS = "GET, POST, PUT, DELETE, PATCH, OPTIONS"
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
}


def current_mode() -> str:
    try:
        with open(MODE_FILE, "r", encoding="utf-8") as f:
            mode = f.read().strip()
            return mode or "pass"
    except FileNotFoundError:
        return "pass"


def _sanitize_headers(headers: Any) -> dict[str, str]:
    sanitized: dict[str, str] = {}
    items = headers.items() if hasattr(headers, "items") else headers
    for k, v in items:
        kl = k.lower()
        sanitized[k] = "[REDACTED]" if kl in SENSITIVE_HEADERS else v
    return sanitized


def _sanitize_query(raw_query: str) -> str:
    if not raw_query:
        return ""
    pairs = urllib.parse.parse_qsl(raw_query, keep_blank_values=True)
    safe = [
        (k, "[REDACTED]" if k.lower() in SENSITIVE_KEYS else v)
        for k, v in pairs
    ]
    return urllib.parse.urlencode(safe)


def _redact_json(value: Any) -> Any:
    if isinstance(value, dict):
        out = {}
        for k, v in value.items():
            if str(k).lower() in SENSITIVE_KEYS:
                out[k] = "[REDACTED]"
            else:
                out[k] = _redact_json(v)
        return out
    if isinstance(value, list):
        return [_redact_json(item) for item in value]
    return value


def _format_body(
    raw: bytes | None, content_type: str, content_encoding: str = ""
) -> tuple[Any, bool]:
    if not raw:
        return None, False
    if "gzip" in (content_encoding or "").lower():
        try:
            raw = gzip.decompress(raw)
        except OSError:
            pass
    ct = (content_type or "").lower()
    if any(b in ct for b in ("image/", "octet-stream", "application/pdf", "font/")):
        return f"[binary {len(raw)} bytes]", False
    truncated = len(raw) > TRACE_MAX_BODY_BYTES
    sample = raw[:TRACE_MAX_BODY_BYTES]
    try:
        text = sample.decode("utf-8")
    except UnicodeDecodeError:
        return f"[binary {len(raw)} bytes]", truncated
    if not truncated and ("json" in ct or text.lstrip().startswith(("{", "["))):
        try:
            parsed = json.loads(text)
            return _redact_json(parsed), False
        except json.JSONDecodeError:
            pass
    return text, truncated


def record_traffic(
    *,
    method: str,
    raw_path: str,
    status: int,
    mode: str,
    duration_ms: float,
    req_headers: Any,
    req_body: bytes | None,
    resp_headers: Any,
    resp_body: bytes | None,
) -> None:
    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    split = urllib.parse.urlsplit(raw_path)
    clean_path = split.path
    safe_query = _sanitize_query(split.query)
    path_with_query = f"{clean_path}?{safe_query}" if safe_query else clean_path

    with LOG_LOCK:
        try:
            with open(LOG_FILE, "a", encoding="utf-8") as f:
                f.write(
                    f"{ts} mode={mode} {method} {path_with_query} -> {status} ({duration_ms:.1f}ms)\n"
                )
        except OSError:
            pass

    safe_req_headers = _sanitize_headers(req_headers)
    safe_resp_headers = _sanitize_headers(resp_headers)
    req_ct = next(
        (v for k, v in safe_req_headers.items() if k.lower() == "content-type"),
        "",
    )
    resp_ct = next(
        (v for k, v in safe_resp_headers.items() if k.lower() == "content-type"),
        "",
    )
    req_ce = next(
        (v for k, v in safe_req_headers.items() if k.lower() == "content-encoding"),
        "",
    )
    resp_ce = next(
        (v for k, v in safe_resp_headers.items() if k.lower() == "content-encoding"),
        "",
    )
    req_parsed, req_trunc = _format_body(req_body, req_ct, req_ce)
    resp_parsed, resp_trunc = _format_body(resp_body, resp_ct, resp_ce)

    entry = {
        "ts": ts,
        "mode": mode,
        "method": method,
        "path": clean_path,
        "query": safe_query,
        "status": status,
        "duration_ms": round(duration_ms, 1),
        "request": {
            "headers": safe_req_headers,
            "body": req_parsed,
            "body_truncated": req_trunc,
        },
        "response": {
            "headers": safe_resp_headers,
            "body": resp_parsed,
            "body_truncated": resp_trunc,
        },
    }
    with LOG_LOCK:
        try:
            with open(TRACE_FILE, "a", encoding="utf-8") as f:
                f.write(json.dumps(entry, ensure_ascii=False) + "\n")
        except OSError:
            pass


class E2EProxyHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args) -> None:
        # Silencia log padrão do BaseHTTPRequestHandler; usamos LOG_FILE estruturado.
        pass

    def _add_synthetic_cors(self) -> list[tuple[str, str]]:
        origin = self.headers.get("Origin", "")
        cors_headers: list[tuple[str, str]] = []
        if origin in ALLOWED_ORIGINS:
            cors_headers = [
                ("Access-Control-Allow-Origin", origin),
                ("Vary", "Origin"),
                ("Access-Control-Allow-Methods", ALLOWED_METHODS),
                ("Access-Control-Allow-Headers", ALLOWED_HEADERS),
                ("Access-Control-Expose-Headers", "X-Request-Id"),
                ("Access-Control-Max-Age", "3600"),
            ]
            for k, v in cors_headers:
                self.send_header(k, v)
        return cors_headers

    def _send_synthetic(
        self,
        status: int,
        content_type: str,
        body: bytes,
        mode: str,
        started: float,
        req_body: bytes | None = None,
    ) -> None:
        self.send_response(status)
        cors_headers = self._add_synthetic_cors()
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        record_traffic(
            method=self.command,
            raw_path=self.path,
            status=status,
            mode=mode,
            duration_ms=(time.monotonic() - started) * 1000.0,
            req_headers=self.headers,
            req_body=req_body,
            resp_headers=cors_headers
            + [
                ("Content-Type", content_type),
                ("Content-Length", str(len(body))),
            ],
            resp_body=body if self.command != "HEAD" else None,
        )

    def _maybe_intercept(
        self, mode: str, started: float, req_body: bytes | None = None
    ) -> bool:
        if mode == "pass":
            return False

        clean_path = urllib.parse.urlsplit(self.path).path

        # Preflight OPTIONS em modos sintéticos precisa responder 204 com CORS
        # para que o navegador entregue o erro sintético ao cliente HTTP (Dio).
        if self.command == "OPTIONS":
            self._send_synthetic(204, "text/plain; charset=utf-8", b"", mode, started)
            return True

        if mode == "502" and clean_path.startswith("/v1/"):
            body = b"<html><body><h1>502 Bad Gateway</h1></body></html>"
            self._send_synthetic(
                502, "text/html; charset=utf-8", body, mode, started, req_body=req_body
            )
            return True

        # Modo seletivo: 502:<METHOD>:<path-substring> (ex.: 502:POST:/v1/service-orders)
        if mode.startswith("502:"):
            parts = mode.split(":", 2)
            if len(parts) == 3:
                target_method, target_sub = parts[1].upper(), parts[2]
                if (target_method in ("*", self.command.upper())) and (
                    target_sub in clean_path
                ):
                    body = b"<html><body><h1>502 Bad Gateway</h1></body></html>"
                    self._send_synthetic(
                        502,
                        "text/html; charset=utf-8",
                        body,
                        mode,
                        started,
                        req_body=req_body,
                    )
                    return True

        if mode == "403html" and clean_path.startswith("/v1/"):
            body = b"<html><body><h1>403 Forbidden (WAF)</h1></body></html>"
            self._send_synthetic(
                403, "text/html; charset=utf-8", body, mode, started, req_body=req_body
            )
            return True

        if mode == "403json" and clean_path.startswith("/v1/"):
            body = json.dumps(
                {
                    "type": "about:blank",
                    "title": "Acesso Negado",
                    "status": 403,
                    "detail": "Permissao insuficiente (simulado pelo proxy E2E)",
                    "code": "auth.access.denied",
                }
            ).encode("utf-8")
            self._send_synthetic(
                403,
                "application/problem+json; charset=utf-8",
                body,
                mode,
                started,
                req_body=req_body,
            )
            return True

        if mode == "403revoked" and clean_path.startswith("/v1/"):
            body = json.dumps(
                {
                    "type": "about:blank",
                    "title": "Token Invalido",
                    "status": 403,
                    "detail": "Credencial revogada (simulado pelo proxy E2E)",
                    "code": "auth.invalid.token",
                }
            ).encode("utf-8")
            self._send_synthetic(
                403,
                "application/problem+json; charset=utf-8",
                body,
                mode,
                started,
                req_body=req_body,
            )
            return True

        if mode == "refresh400":
            if clean_path.startswith("/v1/"):
                body = json.dumps(
                    {
                        "type": "about:blank",
                        "title": "Nao Autorizado",
                        "status": 401,
                        "detail": "Access token expirado (simulado pelo proxy E2E)",
                        "code": "auth.token.expired",
                    }
                ).encode("utf-8")
                self._send_synthetic(
                    401,
                    "application/problem+json; charset=utf-8",
                    body,
                    mode,
                    started,
                    req_body=req_body,
                )
                return True
            if clean_path == "/api/auth/refresh":
                body = json.dumps(
                    {
                        "type": "about:blank",
                        "title": "Requisicao Invalida",
                        "status": 400,
                        "detail": "Falha transitoria no refresh (simulado pelo proxy E2E)",
                        "code": "request.invalid",
                    }
                ).encode("utf-8")
                self._send_synthetic(
                    400,
                    "application/problem+json; charset=utf-8",
                    body,
                    mode,
                    started,
                    req_body=req_body,
                )
                return True

        return False

    def _forward(self) -> None:
        started = time.monotonic()
        mode = current_mode()
        try:
            content_length = max(0, int(self.headers.get("Content-Length", "0")))
        except ValueError:
            content_length = 0
        body = self.rfile.read(content_length) if content_length > 0 else None

        if self._maybe_intercept(mode, started, req_body=body):
            return

        forward_headers = {}
        for k, v in self.headers.items():
            if k.lower() in HOP_BY_HOP or k.lower() == "host":
                continue
            forward_headers[k] = v
        forward_headers["Host"] = f"{UPSTREAM_HOST}:{UPSTREAM_PORT}"

        conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=30)
        try:
            conn.request(self.command, self.path, body=body, headers=forward_headers)
            resp = conn.getresponse()
            resp_body = resp.read()
        except OSError as exc:
            err_body = f"Upstream indisponivel: {exc}".encode("utf-8")
            self._send_synthetic(
                502,
                "text/plain; charset=utf-8",
                err_body,
                f"{mode}:upstream_down",
                started,
                req_body=body,
            )
            return
        finally:
            conn.close()

        resp_headers = resp.getheaders()
        self.send_response(resp.status, resp.reason)
        # Repassa headers da API sem duplicar CORS nem hop-by-hop.
        for k, v in resp_headers:
            kl = k.lower()
            if kl in HOP_BY_HOP or kl == "content-length":
                continue
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(resp_body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(resp_body)
        record_traffic(
            method=self.command,
            raw_path=self.path,
            status=resp.status,
            mode=mode,
            duration_ms=(time.monotonic() - started) * 1000.0,
            req_headers=self.headers,
            req_body=body,
            resp_headers=resp_headers,
            resp_body=resp_body if self.command != "HEAD" else None,
        )

    do_GET = _forward
    do_POST = _forward
    do_PUT = _forward
    do_DELETE = _forward
    do_PATCH = _forward
    do_OPTIONS = _forward
    do_HEAD = _forward


def main() -> None:
    server = http.server.ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), E2EProxyHandler)
    print(f"[proxy] ouvindo em http://{LISTEN_HOST}:{LISTEN_PORT} -> http://{UPSTREAM_HOST}:{UPSTREAM_PORT}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
