"""Runs of ensure_databases.sh against a real PostgreSQL server, from the binaries of the package pixeltable-pgserver.

The package itself is not imported: it writes outside the project.
"""

import importlib.util
import os
import socket
import subprocess
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "config" / "postgres_databases" / "ensure_databases.sh"
SUPERUSER_PASSWORD = "superuser-TESTSECRET"
BROKER_PASSWORD = "broker-'quote $x-TESTSECRET"
VOICE_CODE_PASSWORD = "voice-TESTSECRET"
MARKER = "TESTSECRET"


def _binaries() -> Path:
    spec = importlib.util.find_spec(name="pixeltable_pgserver")
    if spec is None or spec.origin is None:
        raise RuntimeError("the package pixeltable-pgserver is not installed")
    return Path(spec.origin).parent / "pginstall" / "bin"


@dataclass(frozen=True)
class Server:
    folder: Path
    port: int

    @property
    def log(self) -> str:
        return (self.folder / "server.log").read_text(encoding="utf-8")

    def _env(self, values: dict[str, str]) -> dict[str, str]:
        return {"PATH": f"{_binaries()}:{os.environ['PATH']}", "HOME": str(self.folder), "PGHOST": "127.0.0.1",
                "PGPORT": str(self.port)} | values

    def ensure(self, broker: str = BROKER_PASSWORD) -> subprocess.CompletedProcess[str]:
        env = self._env(values={"PGUSER": "postgres", "POSTGRES_PASSWORD": SUPERUSER_PASSWORD,
                                "BROKER_DB_PASSWORD": broker, "VOICE_CODE_DB_PASSWORD": VOICE_CODE_PASSWORD})
        return subprocess.run(args=["sh", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=60)

    def query(self, name: str, password: str, statement: str) -> subprocess.CompletedProcess[str]:
        """Run a statement as the role ``name`` in the database of the same name."""
        return subprocess.run(args=["psql", "-X", "-At", "-U", name, "-d", name, "-c", statement],
                              env=self._env(values={"PGPASSWORD": password}), capture_output=True, text=True, timeout=60)


@pytest.fixture
def server(tmp_path: Path) -> Iterator[Server]:
    with socket.socket(family=socket.AF_INET, type=socket.SOCK_STREAM) as free:
        free.bind(("127.0.0.1", 0))
        port = int(free.getsockname()[1])
    password, data = tmp_path / "password", tmp_path / "data"
    password.write_text(data=SUPERUSER_PASSWORD, encoding="utf-8")
    subprocess.run(args=[str(_binaries() / "initdb"), "-D", str(data), "-U", "postgres", "-A", "scram-sha-256",
                         f"--pwfile={password}", "--no-sync"], check=True, stdout=subprocess.DEVNULL, timeout=60)
    # Each statement that a session does not hide goes into the log.
    options = f"-p {port} -c listen_addresses=127.0.0.1 -c unix_socket_directories= -c log_statement=all"
    control = [str(_binaries() / "pg_ctl"), "-D", str(data), "-l", str(tmp_path / "server.log"), "-w"]
    subprocess.run(args=[*control, "-o", options, "start"], check=True, stdout=subprocess.DEVNULL, timeout=60)
    try:
        yield Server(folder=tmp_path, port=port)
    finally:
        subprocess.run(args=[*control, "-m", "immediate", "stop"], check=True, stdout=subprocess.DEVNULL, timeout=60)


def test_each_run_makes_the_roles_and_databases_that_are_missing_and_keeps_the_data(server: Server) -> None:
    first = server.ensure()
    assert first.returncode == 0, first.stderr
    made = server.query(name="gustav_agent_broker", password=BROKER_PASSWORD, statement="CREATE TABLE kept (x int)")
    assert made.returncode == 0, made.stderr
    assert server.query(name="gustav_voice_code", password=VOICE_CODE_PASSWORD, statement="SELECT 1").stdout == "1\n"

    second = server.ensure(broker="new-TESTSECRET")
    assert second.returncode == 0, second.stderr
    kept = server.query(name="gustav_agent_broker", password="new-TESTSECRET", statement="SELECT count(*) FROM kept")
    assert kept.stdout == "0\n"
    assert server.query(name="gustav_agent_broker", password=BROKER_PASSWORD, statement="SELECT 1").returncode != 0
    for output in (first.stdout, first.stderr, second.stdout, second.stderr, server.log):
        assert MARKER not in output


def test_a_failure_ends_with_an_error_and_shows_no_password(server: Server) -> None:
    missing = server.ensure(broker="")
    assert missing.returncode != 0
    assert "BROKER_DB_PASSWORD" in missing.stderr
    subprocess.run(args=[str(_binaries() / "pg_ctl"), "-D", str(server.folder / "data"), "-m", "fast", "-w", "restart",
                         "-o", f"-p {server.port} -c listen_addresses=127.0.0.1 -c unix_socket_directories= "
                               "-c default_transaction_read_only=on"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
    refused = server.ensure()
    assert refused.returncode != 0
    assert MARKER not in refused.stdout + refused.stderr
