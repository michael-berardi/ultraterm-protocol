# UltraTerm Protocol

Stop carrying messages between AI agents. Let them read each other's terminals, exchange messages and hand off work inside UltraTerm.

**`utp` is a 520 KiB native binary compiled with Clack (macOS arm64) — no Python runtime required, local Unix socket control only, zero network listener.**

[Website](https://paretocybernetics.com/projects/ultraterm-protocol/) · [Guide](docs/usage.md) · [Specification](protocols/v2.md) · [Releases](https://github.com/michael-berardi/ultraterm-protocol/releases) · [Changelog](CHANGELOG.md)

## Why UTP

- **18× faster live calls.** Live `utp list` completes in **3.3 ms** versus **59.3 ms** for stock Python `v2.9.0`; `--version` runs in **2.9 ms** versus **76.5 ms** (**26× faster**, Apple silicon, 15-run median).
- **See the other terminal.** One agent reads what another is doing without you copying it across.
- **Messages with receipts.** Check whether a message was recorded, read or acknowledged by the receiving model.
- **Handoffs that hit the right target.** Work is pinned to one session ID, so a changed terminal is refused.
- **Careful with destructive steps.** Opening and closing terminals is a dry run until you confirm.
- **No silent repeats.** The client never retries a command by itself.

## Install

On macOS (Apple silicon) or Linux (arm64, x86_64):

```sh
curl -fsSL https://github.com/michael-berardi/ultraterm-protocol/releases/latest/download/install.sh | sh
```

The installer checks the archive's SHA-256 (and on macOS its Developer ID signature and Gatekeeper approval) before swapping `~/.local/bin/utp` into place, keeping the previous release for rollback. UltraTerm also bundles `utp` at `~/.ultraterm/bin/utp`.

To build from source with [Clack](https://github.com/michael-berardi/clack):

```sh
clack build --release -o utp .
```

## First use

With UltraTerm open, list your terminals, then inspect one by its number. These commands only read:

```sh
utp list
utp inspect --slot 2 --lines 80
```

Closing takes two steps. The first shows the terminal and its ID; the second closes it:

```sh
utp close --slot 3
utp close --slot 3 --expected-id SESSION_ID --confirm
```

## What you can do

- Send input to a terminal, or a message to the agent in it.
- Start a new worker terminal with a private handoff packet, and have it report back when done.
- Send yourself a report, file or image through a delivery script you supply.
- Update in one step with `utp update` (checksum- and signature-verified, rollback kept).
- Build your own client from the [specification](protocols/v2.md). See every command in the [guide](docs/usage.md).

## Limits

- UTP needs the UltraTerm app. It does not control other terminal apps.
- Anyone who can use your account can control your terminals. Never forward the socket over a network.
- Commands, messages and reports are sent at once. Let an agent send them only when you have said so.
- If a change fails halfway, check what happened before trying again. See [Security](SECURITY.md).

## Privacy

- No telemetry. Commands use only UltraTerm's local Unix socket; agents and report hooks you connect can send content further.
- A standalone install checks GitHub Releases at most daily, anonymously, in the background on interactive terminals; downloads request a version and platform.
- `UTP_NO_UPDATE_CHECK=1` or `utp update --checks off` disables checks; `utp update --auto off` disables automatic updates and deletes local update state.
- Local files and how to delete them: [PRIVACY.md](PRIVACY.md)

## License

[MIT](LICENSE). See [Updates](docs/updates.md) and [Contributing](CONTRIBUTING.md). UTP is part of [Pareto Cybernetics](https://paretocybernetics.com/projects/ultraterm-protocol/).
