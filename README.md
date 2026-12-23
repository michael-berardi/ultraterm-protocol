# UltraTerm Protocol

UltraTerm Protocol, or UTP, lets scripts and AI agents see and control the terminals open in the UltraTerm app.

[Website](https://paretocybernetics.com/projects/ultraterm-protocol/) · [Guide](docs/usage.md) · [Specification](protocols/v2.md) · [Releases](https://github.com/michael-berardi/ultraterm-protocol/releases) · [Changelog](CHANGELOG.md)

With agents in several terminals, you end up carrying messages between them. With UTP, one agent can check what another terminal is doing, send it a message or hand work over to it. It works only on your computer and for your own user account.

This repository has the command-line client and the specification. You also need UltraTerm, which is a separate app.

## Install

If UltraTerm is installed, you already have the client at `~/.ultraterm/bin/utp`.

To download it yourself, you need Python 3.7 or newer on macOS or Linux:

```sh
curl -fsSL https://raw.githubusercontent.com/michael-berardi/ultraterm-protocol/v2.9.0/clients/python/utp -o utp
echo "10919f0b7c5849471b3fdff5294b1e17197495f37d2adb5fc470975c1f1e1360  utp" | shasum -a 256 -c
python3 utp --version
```

The second line checks that the download is intact. The client is one file and needs nothing else.

## First use

With UltraTerm open, list your terminals, then look at one by its number. These commands only read. If UltraTerm installed the client for you, write `~/.ultraterm/bin/utp` instead of `python3 utp`:

```sh
python3 utp list
python3 utp inspect --slot 2 --lines 80
```

Closing a terminal takes two steps. The first command shows the terminal and its ID. Check them, then close it with the second:

```sh
python3 utp close --slot 3
python3 utp close --slot 3 --expected-id SESSION_ID --confirm
```

Commands, messages and reports are sent at once, without a second step, so let an agent use them only when you have said so. [All commands](docs/usage.md)

## Good to know

- Anyone who can use your account can control your terminals this way. Never make the connection available over a network.
- If a command fails halfway, check what happened before you try again. The client never repeats a command by itself.

[Security](SECURITY.md)

## Privacy

- No telemetry. The client talks only to UltraTerm, but a message or report can go further through the agents and services you connected.
- A client you downloaded yourself looks for a new version in a terminal, anonymously and at most once a day.
- Turn it off with `UTP_NO_UPDATE_CHECK=1` or `utp update --checks off`.
- It keeps a small update file, plus a log and one backup with automatic updates. `utp update --auto off` clears the history and log. Details: [PRIVACY.md](PRIVACY.md)

## License

[MIT](LICENSE). See [Updates](docs/updates.md) and [Contributing](CONTRIBUTING.md). UTP is part of [Pareto Cybernetics](https://paretocybernetics.com/projects/ultraterm-protocol/).
