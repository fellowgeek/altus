#!/usr/bin/env python3
"""Run the production Rust engine against a temporary HTTPS Altus library."""
import argparse
import contextlib
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import secrets
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time


class Proxy(BaseHTTPRequestHandler):
    """TLS frontend with two one-shot transport faults for reconciliation tests."""
    def log_message(self, *_):
        pass

    def forward(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.php_port)
        try:
            headers = dict(self.headers.items())
            size = int(self.headers.get("Content-Length", "0"))
            connection.request(self.command, self.path, self.rfile.read(size), headers)
            response = connection.getresponse()
            if self.path.endswith("/upload") and self.server.consume("lose-receipt"):
                response.read()
                return
            if self.path.endswith("/upload") and self.server.consume("hold-receipt"):
                # The server has committed; let the test change modes before
                # the client can observe the receipt or dequeue a second write.
                (self.server.fixture / "upload-committed").touch()
                for _ in range(500):
                    if self.server.consume("release-receipt"):
                        break
                    time.sleep(0.02)
            self.send_response(response.status)
            for key, value in response.getheaders():
                if key.lower() not in {"server", "date", "connection"}:
                    self.send_header(key, value)
            self.end_headers()
            if self.path.endswith("/download") and self.server.consume("cut-download"):
                self.wfile.write(response.read(1))
                return
            shutil.copyfileobj(response, self.wfile)
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError):
            pass
        finally:
            connection.close()

    do_GET = do_POST = do_PUT = do_DELETE = forward


class Server(ThreadingHTTPServer):
    def consume(self, name):
        try:
            (self.fixture / name).unlink()
            return True
        except FileNotFoundError:
            return False


def run(source, mount_test, binary, cli_binary):
    with tempfile.TemporaryDirectory(prefix="altus-linux-test-") as directory:
        root = Path(directory)
        for name in ["public", "local", "storage", "logs", "sessions", "mountpoint"]:
            (root / name).mkdir()
        for name in ["app", "ohcrud", "vendor"]:
            shutil.copytree(source / "public" / name, root / "public" / name)
        for name in ["index.php", "routes.php"]:
            shutil.copy(source / "public" / name, root / "public")
        settings = (source / "public/settings.docker.sample.php").read_text()
        for original, replacement in {
            "/data/data.sqlite3": str(root / "database.sqlite3"),
            "'/storage/'": repr(str(root / "storage") + "/"),
            "'/logs/'": repr(str(root / "logs") + "/"),
            "CHANGE_ME_WITH_SETUP": secrets.token_hex(16),
        }.items():
            assert original in settings
            settings = settings.replace(original, replacement)
        (root / "public/settings.php").write_text(settings)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-keyout", str(root / "key"), "-out", str(root / "ca.pem"),
                        "-days", "1", "-subj", "/CN=localhost",
                        "-addext", "subjectAltName=IP:127.0.0.1"], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            php_port = probe.getsockname()[1]
        with (root / "php.log").open("wb") as log, contextlib.ExitStack() as cleanup:
            php = subprocess.Popen(["php", "-d", f"session.save_path={root}/sessions",
                                    "-S", f"127.0.0.1:{php_port}", "-t", str(root / "public"),
                                    str(root / "public/index.php")], stdout=log, stderr=log)
            cleanup.callback(php.wait)
            cleanup.callback(php.terminate)
            for _ in range(100):
                try:
                    socket.create_connection(("127.0.0.1", php_port), 1).close()
                    break
                except ConnectionRefusedError:
                    time.sleep(0.03)
            server = Server(("127.0.0.1", 0), Proxy)
            server.php_port, server.fixture = php_port, root
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(root / "ca.pem", root / "key")
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            cleanup.callback(server.server_close)
            cleanup.callback(server.shutdown)
            if mount_test:
                subprocess.run(["mount", "-t", "tmpfs", "tmpfs", str(root / "mountpoint")], check=True)
                cleanup.callback(lambda: subprocess.run(["umount", "-q", str(root / "mountpoint")],
                                                        stderr=subprocess.DEVNULL))
            # Only the child test process trusts this fixture CA.
            env = dict(os.environ, ALTUS_FIXTURE=str(root), ALTUS_TEST_PORT=str(server.server_port),
                       SSL_CERT_FILE=str(root / "ca.pem"), ALTUS_MOUNT_TEST=str(int(mount_test)))
            if cli_binary:
                from cli_smoke import verify

                verify(cli_binary.resolve(), root, server.server_port, env)
                return
            command = ([str(binary.resolve())] if binary else
                       ["cargo", "test", "--locked", "--test", "integration", "--"])
            subprocess.run(command + ["--ignored", "--nocapture"], check=True, env=env,
                           cwd=Path(__file__).resolve().parents[1])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=(Path(__file__).parent / "../../..").resolve())
    parser.add_argument("--mount-test", action="store_true",
                        help="mount and unmount a temporary tmpfs (requires mount capability)")
    binaries = parser.add_mutually_exclusive_group()
    binaries.add_argument("--binary", type=Path, help="Run a precompiled integration test binary")
    binaries.add_argument("--cli-binary", type=Path, help="Exercise the headless client in a PTY")
    args = parser.parse_args()
    run(args.source.resolve(), args.mount_test, args.binary, args.cli_binary)
