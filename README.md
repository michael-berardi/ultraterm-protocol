# UltraTerm Protocol

Stop carrying messages between AI agents. Let them read each other’s terminals, exchange messages and hand off work inside UltraTerm.

**The client is a single Python file that talks to UltraTerm over a local socket, with no network listener.**

[Website](https://paretocybernetics.com/projects/ultraterm-protocol/) · [Guide](docs/usage.md) · [Specification](protocols/v2.md) · [Releases](https://github.com/michael-berardi/ultraterm-protocol/releases) · [Changelog](CHANGELOG.md)

## Why UTP

- **See the other terminal.** One agent reads what another is doing without you copying it across.
- **Messages with receipts.** Check whether a message was recorded, read or acknowledged by the receiving model.
- **Handoffs that hit the right target.** Work is pinned to one session ID, so a changed terminal is refused.
- **Careful with destructive steps.** Opening and closing terminals is a dry run until you confirm.
- **No silent repeats.** The client never retries a command by itself.

## Install

You need UltraTerm, a separate app. It already places the client at `~/.ultraterm/bin/utp`.

To download the client yourself, with Python 3.7 or newer on macOS or Linux:

```sh
curl -fsSL https://raw.githubusercontent.com/michael-berardi/ultraterm-protocol/v2.9.0/clients/python/utp -o utp
echo "10919f0b7c5849471b3fdff5294b1e17197495f37d2adb5fc470975c1f1e1360  utp" | shasum -a 256 -c
python3 utp --version
```

The second line checks that the download is intact.

## First use

With UltraTerm open, list your terminals, then look at one by its number. These commands only read:

```sh
python3 utp list
python3 utp inspect --slot 2 --lines 80
```

You get the attached terminals, then the recent output of terminal 2. If UltraTerm installed the client, write `~/.ultraterm/bin/utp` instead of `python3 utp`.

Closing takes two steps. The first shows the terminal and its ID; the second closes it:

```sh
python3 utp close --slot 3
python3 utp close --slot 3 --expected-id SESSION_ID --confirm
```

## What you can do

- Send input to a terminal, or a message to the agent in it.
- Start a new worker terminal with a private handoff packet, and have it report back when done.
- Send yourself a report, file or image through a delivery script you supply.
- Build your own client from the [specification](protocols/v2.md). See every command in the [guide](docs/usage.md).

## Limits

- UTP needs the UltraTerm app. It does not control other terminal apps.
- Anyone who can use your account can control your terminals. Never forward the socket over a network.
- Commands, messages and reports are sent at once. Let an agent send them only when you have said so.
- If a change fails halfway, check what happened before trying again. See [Security](SECURITY.md).

## Privacy

- No telemetry. The client talks to UltraTerm; agents and report scripts you connect can send content further.
- A self-downloaded client checks for a new version in a terminal, anonymously, at most once a day.
- `UTP_NO_UPDATE_CHECK=1` or `utp update --checks off` turns that off.
- Local files and how to delete them: [PRIVACY.md](PRIVACY.md)

## License

[MIT](LICENSE). See [Updates](docs/updates.md) and [Contributing](CONTRIBUTING.md). UTP is part of [Pareto Cybernetics](https://paretocybernetics.com/projects/ultraterm-protocol/).
