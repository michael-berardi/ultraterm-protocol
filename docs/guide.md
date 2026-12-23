# UltraTerm Protocol guide

The details behind the [README](../README.md).

## Install

Download the single-file client; no package installation is needed:

```sh
curl -fsSL https://raw.githubusercontent.com/michael-berardi/ultraterm-protocol/v2.9.0/clients/python/utp -o utp
python3 - <<'PY'
import hashlib
from pathlib import Path

expected = "10919f0b7c5849471b3fdff5294b1e17197495f37d2adb5fc470975c1f1e1360"
actual = hashlib.sha256(Path("utp").read_bytes()).hexdigest()
if actual != expected:
    raise SystemExit(f"utp checksum mismatch: expected {expected}, got {actual}")
PY
python3 utp --version
```

The URL is pinned to release **2.9.0**; the SHA-256 check verifies the downloaded client before you run it.

### From source

```sh
git clone https://github.com/michael-berardi/ultraterm-protocol.git
python3 ultraterm-protocol/clients/python/utp --version
```

For a checkout, use that client path in place of `utp` below. UltraTerm also
manages a client at `~/.ultraterm/bin/utp`; you can run that path directly.

## First use

With UltraTerm running, these commands only read session state:

```sh
python3 utp list
python3 utp inspect --slot 2 --lines 80
python3 utp diagnose
```

Use the slot returned by `list`. Closing or replacing a session starts with a
dry run; confirmation must bind to the session ID it printed:

```sh
python3 utp close --slot 3
python3 utp close --slot 3 --expected-id SESSION_ID --confirm
```

`send`, native messages and reports are not dry runs. Use them only with
explicit authority. Opening a terminal requires a harness choice:

```sh
python3 utp open --harness HARNESS --profile PROFILE
```

That command is a dry run; add `--confirm` only after approval. `UTP_HARNESS`
can supply the harness instead.
