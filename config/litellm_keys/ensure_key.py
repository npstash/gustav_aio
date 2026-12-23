"""Make sure that the virtual key of opencode exists in LiteLLM, with the models of its access group.

The service litellm_keys of compose.yaml runs this script once at each start of the stack, after LiteLLM is healthy.
The value of the key comes from LITELLM_OPENCODE_KEY, so a new database gets the same key again. The script prints no
key, and it never puts the key into a URL.
"""

import json
import os
import sys
import urllib.error
import urllib.request
from typing import Final

ALIAS: Final = "opencode"


def call(url: str, master_key: str, path: str, body: dict[str, object]) -> tuple[int, str]:
    """Send one POST request with the master key. Give the status and the response body."""
    request = urllib.request.Request(
        url=url + path,
        method="POST",
        data=json.dumps(body).encode(),
        headers={"Authorization": "Bearer " + master_key, "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return int(response.status), response.read().decode(errors="replace")
    except urllib.error.HTTPError as error:
        return int(error.code), error.read().decode(errors="replace")


def ensure_key(url: str, master_key: str, key: str, models: list[str]) -> tuple[bool, str]:
    """Update the key, or make it when it does not exist. Give the result and a message without the key."""
    settings: Final[dict[str, object]] = {"key": key, "key_alias": ALIAS, "models": models}
    status, text = call(url=url, master_key=master_key, path="/key/update", body=settings)
    action = "updated"
    if status == 404:
        # A key with the alias and another value, e.g. after a new value in the vault, blocks the alias: delete it.
        call(url=url, master_key=master_key, path="/key/delete", body={"key_aliases": [ALIAS]})
        status, text = call(url=url, master_key=master_key, path="/key/generate", body=settings)
        action = "made"
    if status != 200:
        return False, f"the key {ALIAS} is not {action}: HTTP {status}: {text.replace(key, '<key>')[:300]}"
    return True, f"{action} the key {ALIAS} for the models {' '.join(models)}"


def main() -> int:
    ok, message = ensure_key(
        url=os.environ.get("LITELLM_URL", "http://litellm:4000"),
        master_key=os.environ["LITELLM_MASTER_KEY"],
        key=os.environ["LITELLM_OPENCODE_KEY"],
        models=os.environ.get("LITELLM_OPENCODE_MODELS", ALIAS).split(),
    )
    print(f"litellm_keys: {message}", file=sys.stdout if ok else sys.stderr)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
