"""The key script of LiteLLM against a fake LiteLLM: an HTTP server in a thread that keeps keys by value."""

import importlib.util
import json
import threading
from collections.abc import Iterator
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from types import ModuleType

import pytest

ROOT = Path(__file__).resolve().parent.parent
MASTER = "sk-master-key-for-tests"
KEY = "sk-opencode-key-for-tests-0001"


def _module() -> ModuleType:
    spec = importlib.util.spec_from_file_location(name="ensure_key", location=ROOT / "config" / "litellm_keys" /
                                                  "ensure_key.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@dataclass
class FakeLiteLLM:
    keys: dict[str, dict[str, object]] = field(default_factory=dict)  # value -> settings
    paths: list[str] = field(default_factory=list)
    fail_generate: bool = False


def _handler(state: FakeLiteLLM) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:  # noqa: A002
            return

        def _reply(self, status: int, body: dict[str, object]) -> None:
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self) -> None:
            state.paths.append(self.path)
            if self.headers.get("Authorization") != "Bearer " + MASTER:
                self._reply(status=401, body={"error": "auth"})
                return
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))))
            if self.path == "/key/update":
                if body["key"] not in state.keys:
                    self._reply(status=404, body={"error": "not found"})
                    return
                state.keys[body["key"]] = body
                self._reply(status=200, body={})
            elif self.path == "/key/delete":
                aliases = body["key_aliases"]
                gone = [value for value, settings in state.keys.items() if settings["key_alias"] in aliases]
                for value in gone:
                    del state.keys[value]
                self._reply(status=200 if gone else 404, body={})
            elif self.path == "/key/generate":
                if state.fail_generate:
                    self._reply(status=400, body={"error": f"bad key {body['key']}"})
                    return
                if any(settings["key_alias"] == body["key_alias"] for settings in state.keys.values()):
                    self._reply(status=400, body={"error": "alias exists"})
                    return
                state.keys[body["key"]] = body
                self._reply(status=200, body={})
            else:
                self._reply(status=404, body={})

    return Handler


@pytest.fixture
def litellm() -> Iterator[tuple[FakeLiteLLM, str]]:
    state = FakeLiteLLM()
    server = HTTPServer(server_address=("127.0.0.1", 0), RequestHandlerClass=_handler(state=state))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    yield state, f"http://127.0.0.1:{server.server_address[1]}"
    server.shutdown()


def _ensure(url: str) -> tuple[bool, str]:
    result: tuple[bool, str] = _module().ensure_key(url=url, master_key=MASTER, key=KEY, models=["opencode"])
    return result


def test_a_missing_key_is_made(litellm: tuple[FakeLiteLLM, str]) -> None:
    state, url = litellm
    ok, message = _ensure(url=url)
    assert ok, message
    assert state.keys[KEY]["models"] == ["opencode"] and state.keys[KEY]["key_alias"] == "opencode"


def test_an_existing_key_is_updated(litellm: tuple[FakeLiteLLM, str]) -> None:
    state, url = litellm
    state.keys[KEY] = {"key": KEY, "key_alias": "opencode", "models": ["other"]}
    ok, message = _ensure(url=url)
    assert ok and message.startswith("updated"), message
    assert state.keys[KEY]["models"] == ["opencode"]
    assert "/key/generate" not in state.paths


def test_a_key_with_the_alias_and_another_value_is_replaced(litellm: tuple[FakeLiteLLM, str]) -> None:
    state, url = litellm
    state.keys["sk-old-value-of-the-key-0002"] = {"key": "sk-old-value-of-the-key-0002", "key_alias": "opencode",
                                                  "models": ["opencode"]}
    ok, message = _ensure(url=url)
    assert ok, message
    assert list(state.keys) == [KEY]


def test_a_failure_gives_no_key_in_the_message(litellm: tuple[FakeLiteLLM, str]) -> None:
    state, url = litellm
    state.fail_generate = True
    ok, message = _ensure(url=url)
    assert not ok
    assert KEY not in message and "<key>" in message
    assert all("?" not in path for path in state.paths)
