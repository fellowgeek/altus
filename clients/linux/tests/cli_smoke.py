"""Exercise the production CLI through a terminal and through its daemon entry point."""
import errno
import json
import os
import pty
import select
import signal
import stat
import subprocess
import termios
import time
from http.cookiejar import CookieJar
from ssl import create_default_context
from urllib.request import HTTPSHandler, HTTPCookieProcessor, Request, build_opener


def wait_until(check, message, seconds=10):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(0.03)
    raise AssertionError(message)


def wizard(command, env, prompts):
    pid, terminal = pty.fork()
    if pid == 0:
        os.execve(command[0], command, env)
    output = bytearray()
    deadline = time.monotonic() + 20
    finished = False
    secrets = []
    try:
        while time.monotonic() < deadline:
            if not select.select([terminal], [], [], 0.1)[0]:
                continue
            try:
                chunk = os.read(terminal, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                chunk = b""
            if not chunk:
                _, status = os.waitpid(pid, 0)
                finished = True
                assert os.waitstatus_to_exitcode(status) == 0, output.decode(errors="replace")
                break
            output.extend(chunk)
            if prompts and prompts[0][0] in output:
                _, answer, hidden = prompts.pop(0)
                answer = answer() if callable(answer) else answer
                if hidden:
                    wait_until(lambda: not (termios.tcgetattr(terminal)[3] & termios.ECHO),
                               "Secret prompt did not turn off terminal echo.")
                    secrets.append(answer)
                os.write(terminal, answer + b"\n")
            if b"systemd user service at boot? [y/N]:" in chunk:
                os.write(terminal, b"n\n")
        assert finished and not prompts and b"Connected to " in output, output.decode(errors="replace")
        assert all(secret not in output for secret in secrets)
    finally:
        os.close(terminal)
        if not finished:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)


def verify(binary, root, port, env):
    for name in ("DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR"):
        env.pop(name, None)
    state = root / "state"
    local = root / "local"
    storage = root / "storage"
    address = f"https://127.0.0.1:{port}"
    client = build_opener(HTTPSHandler(context=create_default_context(cafile=env["SSL_CERT_FILE"])),
                          HTTPCookieProcessor(CookieJar()))
    csrf = ""

    def api(path, body=None):
        request = Request(f"{address}/api/v1/{path}", None if body is None else json.dumps(body).encode(),
                          headers={"Content-Type": "application/json", "X-CSRF-Token": csrf})
        with client.open(request, timeout=10) as response:
            return json.load(response)["data"]

    # Use a distinct fixture password so the username echo cannot match it.
    csrf = api("auth/csrfToken")["csrf_token"]
    csrf = api("auth/login", {"username": "user", "password": "user"})["csrf_token"]
    password = b"fixture-cli-password"
    api("user/password", {"current_password": "user", "new_password": password.decode()})
    seed = api("user/totp/setup", {})["secret"]

    def code():
        return subprocess.check_output(
            ["php", "-r",
             r"""$GLOBALS['OHCRUD'] = true; require $argv[1]; echo OTPHP\TOTP::createFromSecret($argv[2])->now();""",
             str(root / "public/vendor/autoload.php"), seed],
            timeout=5,
        )

    api("user/totp/verify", {"code": code().decode()})
    api("desktop/?after=0")
    (storage / "cloud.txt").write_text("from the server")
    api("sync/", {})
    command = [str(binary), "--state-dir", str(state)]

    def cli(*args, check=True):
        return subprocess.run(command + list(args), env=env, stdin=subprocess.DEVNULL, timeout=15,
                              capture_output=True, check=check)

    assert cli("run", check=False).returncode != 0
    wizard(command, env, [
        (b"server address: ", address.encode(), False),
        (b"empty sync folder: ", os.fsencode(local), False),
        (b"[receive-only]: ", b"", False),
        (b"Username: ", b"user", False),
        (b"Password: ", password, True),
        (b"Authenticator code: ", code, True),
    ])
    credential = state / "credential.json"
    assert stat.S_IMODE(state.stat().st_mode) == 0o700
    assert stat.S_IMODE(credential.stat().st_mode) == 0o600
    assert set(json.loads(credential.read_text())) == {"account", "token"}
    assert password not in credential.read_bytes()
    assert b"receive-only" in cli("status").stdout
    cli("sync")
    assert (local / "cloud.txt").read_text() == "from the server"
    (local / "cloud.txt").write_text("local edit")
    cli("sync")
    assert (storage / "cloud.txt").read_text() == (local / "cloud.txt").read_text() == "from the server"
    assert any(file.read_text() == "local edit" for file in (state / "Recovered Files").iterdir())

    cli("mode", "two-way")
    with (root / "daemon.log").open("w") as log:
        daemon = subprocess.Popen(command + ["run"], env=env, stdin=subprocess.DEVNULL,
                                  stderr=log)
        try:
            wait_until(lambda: b"Up to date." in (root / "daemon.log").read_bytes(),
                       "The daemon did not start syncing.")
            duplicate = cli("sync", check=False)
            assert duplicate.returncode != 0 and b"Stop the service" in duplicate.stderr
            (local / "local.txt").write_text("from Linux")
            wait_until(lambda: (storage / "local.txt").is_file(), "Watcher did not upload a file.")
            assert (storage / "local.txt").read_text() == "from Linux"
        finally:
            daemon.terminate()
            try:
                assert daemon.wait(timeout=15) == 0
            except subprocess.TimeoutExpired:
                daemon.kill()
                daemon.wait()
                raise
    credential.unlink()
    unsigned = cli("sync", check=False)
    assert unsigned.returncode != 0 and b"no saved token" in unsigned.stderr
    wizard(command + ["setup"], env, [
        (b"Username: ", b"user", False),
        (b"Password: ", password, True),
        (b"Authenticator code: ", code, True),
    ])
    assert b"two-way" in cli("status").stdout
    cli("sync")
    cli("disconnect")
    assert not credential.exists() and not (local / ".altus-pairing").exists()
    assert (local / "local.txt").is_file() and (storage / "local.txt").is_file()
    print("Headless CLI completed TOTP setup, receive-only recovery, two-way sync, shutdown and disconnect.")
