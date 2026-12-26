# UltraTerm Protocol guide

The details behind the [README](../README.md).

## Install

```sh
curl -fsSL https://github.com/michael-berardi/ultraterm-protocol/releases/latest/download/install.sh | sh
```

The installer verifies the SHA-256, and on macOS the Developer ID signature, then
swaps the release into `~/.local/share/utp` and links `~/.local/bin/utp`.

### From source

```sh
git clone https://github.com/michael-berardi/ultraterm-protocol.git
cd ultraterm-protocol
clack build --release .
```

UltraTerm also manages a client at `~/.ultraterm/bin/utp`; you can run that path
directly. See [Updates](updates.md) for updating and removal.

## First use

With UltraTerm running, these commands only read session state:

```sh
utp list
utp inspect --slot 2 --lines 80
utp diagnose
```

Use the slot returned by `list`. Closing or replacing a session starts with a
dry run; confirmation must bind to the session ID it printed:

```sh
utp close --slot 3
utp close --slot 3 --expected-id SESSION_ID --confirm
```

`send`, native messages and reports are not dry runs. Use them only with
explicit authority. Opening a terminal requires a harness choice:

```sh
utp open --harness HARNESS --profile PROFILE
```

That command is a dry run; add `--confirm` only after approval. `UTP_HARNESS`
can supply the harness instead.
