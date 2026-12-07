#!/usr/bin/env python3
"""Servidor HTTP estático do bundle `flutter build web --profile` (WORKS-68).

Serve o diretório de um build em cache (`$E2E_WEB_CACHE_DIR/<sha>`) na porta do worker
e injeta, **em memória**, o config de runtime do app:

    <script>window.__E2E_CONFIG__ = {...};</script>

O `index.html` do cache nunca é reescrito — o mesmo build atende qualquer worker, com
`baseUrl`/`devApiKey`/`storageNamespace`/`resetStorageOnBoot`/`enableWebSemantics`
diferentes por worker (`AppConfig.fromEnvironment` lê esse objeto fora do release).

Segurança: o config (que pode conter `devApiKey`) vem de `E2E_WEB_RUNTIME_CONFIG_JSON`
ou de um arquivo 0600 apontado por `E2E_WEB_RUNTIME_CONFIG_FILE` — nunca de argumentos
de linha de comando (não aparece em `ps`) e nunca é logado; o log lista só as chaves.

Uso:
    E2E_WEB_RUNTIME_CONFIG_FILE=$RUNS_DIR/web.runtime-config.json \
      python3 scripts/web-server.py --dir ~/.cache/e2e-maestro/web-builds/<sha> \
        --host 127.0.0.1 --port 3002

Só biblioteca padrão: `http.server` + `socketserver.ThreadingTCPServer`.
"""

import argparse
import http.server
import json
import mimetypes
import os
import re
import signal
import socketserver
import sys
import urllib.parse

INDEX = "index.html"

# O `mimetypes` do sistema não cobre (ou cobre errado) o que o Flutter Web usa: sem
# `application/wasm` o Chrome se recusa a instanciar o main.dart.wasm.
_MIME = {
    ".html": "text/html; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
    ".mjs": "text/javascript; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".map": "application/json; charset=utf-8",
    ".wasm": "application/wasm",
    ".css": "text/css; charset=utf-8",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".gif": "image/gif",
    ".webp": "image/webp",
    ".svg": "image/svg+xml",
    ".ico": "image/x-icon",
    ".ttf": "font/ttf",
    ".otf": "font/otf",
    ".woff": "font/woff",
    ".woff2": "font/woff2",
    ".bin": "application/octet-stream",
    ".symbols": "text/plain; charset=utf-8",
    ".txt": "text/plain; charset=utf-8",
}

# Arquivos de boot: `no-store` para o Chrome nunca reaproveitar o bundle (ou o config
# injetado) de um start anterior na mesma porta. O resto do bundle pode ficar em cache
# curto — canvaskit/fontes respondem por boa parte do boot de cada flow.
_NO_STORE = {
    INDEX,
    "flutter_bootstrap.js",
    "flutter_service_worker.js",
    "main.dart.js",
    "main.dart.mjs",
    "main.dart.wasm",
}
_ASSET_CACHE_CONTROL = "max-age=300"

_HEAD_RE = re.compile(rb"<head[^>]*>", re.IGNORECASE)
_SCRIPT_RE = re.compile(rb"<script", re.IGNORECASE)


def load_runtime_config():
    """Config de runtime do app; objeto vazio quando nada foi configurado."""
    raw = os.environ.get("E2E_WEB_RUNTIME_CONFIG_JSON", "")
    path = os.environ.get("E2E_WEB_RUNTIME_CONFIG_FILE", "")
    if not raw.strip() and path:
        with open(path, "r", encoding="utf-8") as fh:
            raw = fh.read()
    if not raw.strip():
        return {}
    data = json.loads(raw)
    if not isinstance(data, dict):
        raise ValueError("config de runtime precisa ser um objeto JSON")
    return data


def config_script(config):
    """`<script>` a injetar; vazio quando não há config."""
    if not config:
        return b""
    payload = json.dumps(config, separators=(",", ":"), ensure_ascii=False)
    # `</script>` dentro de uma string encerraria o bloco no parser HTML.
    payload = payload.replace("&", "\\u0026").replace("<", "\\u003c").replace(">", "\\u003e")
    return ("<script>window.__E2E_CONFIG__ = " + payload + ";</script>").encode("utf-8")


def inject_config(html, script):
    """Insere o `<script>` logo depois de `<head>` (ou antes do 1º script)."""
    if not script:
        return html
    match = _HEAD_RE.search(html)
    if match:
        return html[: match.end()] + script + html[match.end():]
    match = _SCRIPT_RE.search(html)
    if match:
        return html[: match.start()] + script + html[match.start():]
    return script + html


def content_type(path):
    ext = os.path.splitext(path)[1].lower()
    if ext in _MIME:
        return _MIME[ext]
    guessed, _ = mimetypes.guess_type(path)
    return guessed or "application/octet-stream"


class StaticHandler(http.server.BaseHTTPRequestHandler):
    # Content-Length sempre presente: o HTTP/1.1 pode manter a conexão viva.
    protocol_version = "HTTP/1.1"
    server_version = "e2e-maestro-web/1.0"

    def do_GET(self):  # noqa: N802 (API do BaseHTTPRequestHandler)
        self._serve(head_only=False)

    def do_HEAD(self):  # noqa: N802
        self._serve(head_only=True)

    def log_message(self, fmt, *args):
        # Silêncio por padrão (um boot do Flutter baixa dezenas de assets); o
        # `E2E_WEB_SERVER_VERBOSE=1` liga o log de cada request no web.log.
        if os.environ.get("E2E_WEB_SERVER_VERBOSE") == "1":
            sys.stderr.write("[web-server] " + (fmt % args) + "\n")

    def _resolve(self, url_path):
        path = urllib.parse.unquote(urllib.parse.urlsplit(url_path).path)
        if "\x00" in path:
            return None
        rel = os.path.normpath(os.path.join("/", path)).lstrip("/")
        candidate = os.path.realpath(os.path.join(self.server.root, rel))
        root = self.server.root
        if candidate != root and not candidate.startswith(root + os.sep):
            return None
        return candidate

    def _load(self, url_path):
        """(bytes, content-type, cache-control) do arquivo, ou None (404)."""
        target = self._resolve(url_path)
        if target is None:
            return None
        if os.path.isdir(target):
            target = os.path.join(target, INDEX)
        if not os.path.isfile(target):
            # Rota de SPA (sem extensão): o app decide a tela a partir da URL.
            if os.path.splitext(target)[1]:
                return None
            target = os.path.join(self.server.root, INDEX)
        try:
            with open(target, "rb") as fh:
                data = fh.read()
        except OSError:
            return None
        name = os.path.basename(target)
        cache_control = "no-store" if name in _NO_STORE else _ASSET_CACHE_CONTROL
        if name == INDEX:
            data = inject_config(data, self.server.config_script)
        return data, content_type(target), cache_control

    def _serve(self, head_only):
        loaded = self._load(self.path)
        if loaded is None:
            body = b"404: not found\n"
            self.send_response(404)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            if not head_only:
                self._write(body)
            sys.stderr.write("[web-server] 404 %s\n" % urllib.parse.urlsplit(self.path).path)
            return
        data, ctype, cache_control = loaded
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", cache_control)
        self.end_headers()
        if not head_only:
            self._write(data)

    def _write(self, body):
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            # Chrome cancela requests o tempo todo (nova navegação/troca de aba).
            pass


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def main(argv=None):
    parser = argparse.ArgumentParser(description="Servidor estático do Flutter Web do E2E.")
    parser.add_argument("--dir", required=True, help="diretório do build (cache web-builds/<sha>)")
    parser.add_argument("--host", default="127.0.0.1", help="host de bind (default 127.0.0.1)")
    parser.add_argument("--port", type=int, required=True, help="porta de bind")
    args = parser.parse_args(argv)

    root = os.path.realpath(args.dir)
    if not os.path.isfile(os.path.join(root, INDEX)):
        print("[web-server] ERRO: %s ausente em %s" % (INDEX, root), file=sys.stderr)
        return 1
    try:
        config = load_runtime_config()
    except (OSError, ValueError) as exc:
        # Nunca ecoa o conteúdo do config (pode conter devApiKey): só o tipo do erro.
        print("[web-server] ERRO: config de runtime inválida (%s): %s" % (type(exc).__name__, exc),
              file=sys.stderr)
        return 1

    httpd = Server((args.host, args.port), StaticHandler)
    httpd.root = root
    httpd.config_script = config_script(config)

    def terminate(signum, _frame):
        print("[web-server] sinal %d: encerrando." % signum, file=sys.stderr)
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, terminate)
    signal.signal(signal.SIGINT, terminate)

    # Linha que o web-start.sh usa como sinal de prontidão; lista só as CHAVES do
    # config (nunca os valores).
    print("[web-server] ouvindo em http://%s:%d (raiz: %s, config: %s)"
          % (args.host, args.port, root, ",".join(sorted(config)) or "vazio"),
          file=sys.stderr, flush=True)
    try:
        httpd.serve_forever()
    finally:
        httpd.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
