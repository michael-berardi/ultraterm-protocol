# Updates

<!-- update-contract: v1 -->

`utp` says when a newer release exists and updates itself in one step.
Updating never changes the wire protocol, and `utp update` never uses the UltraTerm socket.

## Install

```sh
curl -fsSL https://github.com/michael-berardi/ultraterm-protocol/releases/latest/download/install.sh | sh
```

The installer checks the archive's SHA-256, and on macOS its Developer ID signature, before it
installs anything. A release ships a signed and notarized macOS executable, SHA-256 checksums
and this shell installer script. It puts the release under `~/.local/share/utp` (`UTP_HOME`), swaps it in
atomically (keeping the replaced release as `previous`) and links `~/.local/bin/utp`. To build from source, run `clack build --release .`
in a clone.

## Commands

| Command | Result |
|---|---|
| `utp update` | Shows current → new and the first release-note lines, asks `Install <new> now? [Y/n]` on a terminal, then installs. Off a terminal it installs without asking. |
| `utp update --check` | Report only. Exit `0` current, `10` update available, `1` check failed (the cause is printed). |
| `utp update --skip` | No notice for this version; a newer one notifies again. |
| `utp update --auto on\|off\|status` | Automatic installation, off by default. `off` also deletes the update state and log; only a `--checks off` choice is kept. |
| `utp update --checks on\|off\|status` | The daily check, on by default. |
| `utp update --rollback` | Restores the client replaced by the last update and skips the version it removed. |
| `utp version` | Prints the bare version, for example `3.0.0`. |
| `utp --version` | Prints `utp 3.0.0`. |

After an interactive install, if automatic installation is off, `utp update` asks once:
`Install future updates automatically? [y/N]`. The answer is remembered.

## Notice

After a command succeeds on a terminal, at most once a day per version, stderr shows:

```text
utp 3.1.0 available (you have 3.0.0) · run: utp update
turn on automatic updates: utp update --auto on · skip: utp update --skip
```

It is never written to stdout, so JSON Lines output stays clean. There is no check and no
notice when stdout or stderr is not a terminal, when `CI` or `CLAUDECODE` is set, with
`UTP_NO_UPDATE_CHECK=1`, or after `utp update --checks off`.

With automatic installation on, the check that finds a release installs it instead, in a
detached low-priority process; the new client applies on the next run. A failed automatic
install leaves the current client working, is reported by `utp update --auto status`, and
the notice returns.

## The check

The check never blocks your command: when the cached result is stale, a detached background
process refreshes it, and the foreground command reads cached state only. The refresh is one anonymous GET of `https://api.github.com/repos/michael-berardi/ultraterm-protocol/releases/latest`, with the fixed User-Agent `utp-update-check` (4 s timeout). It sends no version, identifier or machine data. Only stable
`x.y.z` releases newer than yours count; drafts, prereleases and unparseable tags are ignored.
The result, or the failure cause, is kept in one `0600` file:
`$XDG_CACHE_HOME/utp/update.json` if `XDG_CACHE_HOME` is set, else
`~/Library/Caches/utp/update.json` on macOS, else `~/.cache/utp/update.json`.

Commands themselves talk only to the local Unix socket. Update checks use the GitHub API, and
downloads use the release download URL, whose path includes the requested version and platform. See [PRIVACY.md](../PRIVACY.md).

## Install safety

`utp update` downloads `utp-<version>-<platform>.tar.gz` and `SHA256SUMS` from the release tag,
using `curl` (`--proto =https --tlsv1.2`).
It verifies the archive's SHA-256, and on macOS the Developer ID signature, and only then swaps
the client atomically. The replaced client is kept for `--rollback`
(the `previous` release in an installer layout, else `utp.previous` beside the client) and deleted after
the new client's first successful run, or after seven days at most. Expiry is applied when `utp` is invoked. The temporary
download directory is removed on success and on failure. The automatic-install log
(`update.log` beside the state file) stays at or under 256 KB.

| Install | `utp update` |
|---|---|
| Release installer or downloaded binary | Verified in-place update, as above. |
| Git checkout (built from source) | Does not overwrite the build; update the checkout and rebuild. |
| Homebrew | Leaves the files to Homebrew and uses `brew upgrade`. |
| UltraTerm's copy (`~/.ultraterm/bin/utp`) | No notice; `utp update` tells you to update UltraTerm. |

## Uninstall

Run `utp update --auto off`, which deletes the update state and log, then remove the client:

```sh
rm -rf ~/.local/share/utp ~/.local/bin/utp
```

## Releasing

`scripts/build-release.sh` builds the archives (with the signed and notarized macOS executable), `install.sh` and `SHA256SUMS` into
`dist/release`. Publish that whole folder with the `v<version>` release.
