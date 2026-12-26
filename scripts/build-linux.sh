#!/bin/sh
# Builds static musl Linux binaries of utp into <out>/arm64/utp and <out>/x86_64/utp.
# Under Linack on macOS, builds each architecture natively inside its own Alpine container
# using musl gcc -static (no Zig download, no slow cross-compiler cache). Falls back to
# Docker with Zig if LINUX_RUNNER=docker or Linack is unavailable.
set -eu
cd "$(dirname "$0")/.."
NAME=utp
PACKAGE=.
IMAGE=alpine:3.20
die() { printf 'build-linux: %s\n' "$*" >&2; exit 1; }

[ $# = 1 ] || die "usage: scripts/build-linux.sh <out>"
RUNNER="${LINUX_RUNNER:-}"
if [ -z "$RUNNER" ]; then
  RUNNER=docker
  if [ "$(uname -s)" = Darwin ] && command -v linack >/dev/null 2>&1; then RUNNER=linack; fi
fi
case "$RUNNER" in
  linack) command -v linack >/dev/null 2>&1 || die "LINUX_RUNNER=linack, but linack is not installed" ;;
  docker) docker info >/dev/null 2>&1 || die "Docker is not running (start it, or on a Mac install Linack)" ;;
  *) die "LINUX_RUNNER must be linack or docker, not $RUNNER" ;;
esac
CLACK="${CLACK_BIN:-$(command -v clack)}" || die "needs clack (or set CLACK_BIN)"
TAG="v$("$CLACK" --version | sed -n 's/^clack \([0-9.]*\)$/\1/p')"
[ "$TAG" != v ] || die "cannot read the version of $CLACK"
mkdir -p "$1"; OUT=$(cd "$1" && pwd -P)

WORK=$(mktemp -d "$PWD/.linux-build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/src" "$WORK/out"
git archive HEAD | tar -x -C "$WORK/src"
git clone -q --depth 1 --branch "$TAG" "${CLACK_REPO:-https://github.com/michael-berardi/clack}" "$WORK/clack" 2>/dev/null ||
  die "cannot fetch Clack $TAG"

cat > "$WORK/static-cc" <<'CC'
#!/bin/sh
# Strip any cross-target flags and link statically against musl.
out=""
n=$#
while [ "$n" -gt 0 ]; do
  a=$1; shift; n=$((n - 1))
  case "$a" in
    -target|--target) shift; n=$((n - 1)) ;;
    --target=*) ;;
    *) set -- "$@" "$a" ;;
  esac
done
exec gcc -static "$@"
CC

if [ "$RUNNER" = linack ]; then
  cat > "$WORK/build-native" <<'BUILD'
set -eu
echo "[linux:$ARCH_LABEL] installing build packages..."
apk add -q --no-cache gcc make musl-dev linux-headers bash curl
echo "[linux:$ARCH_LABEL] building clack compiler..."
cp -r /work/clack /work/src /root/
make -s -C /root/clack install PREFIX=/usr/local >/tmp/clack.log 2>&1 || { tail -20 /tmp/clack.log; exit 1; }
cd /root/src
echo "[linux:$ARCH_LABEL] running clack test..."
clack test "$PACKAGE"
echo "[linux:$ARCH_LABEL] compiling static binary..."
mkdir -p /opt/static-cc
install -m 755 /work/static-cc /opt/static-cc/cc
CC=/opt/static-cc/cc clack build --release --strip -o "/out/$ARCH_LABEL" "$PACKAGE"
"/out/$ARCH_LABEL" --version
"/out/$ARCH_LABEL" version
BUILD
  for pair in arm64:linux/arm64 x86_64:linux/amd64; do
    arch=${pair%%:*}; plat=${pair##*:}
    linack run --rm --platform "$plat" --memory 4g \
      -v "$WORK:/work:ro" -v "$WORK/out:/out" \
      -e PACKAGE="$PACKAGE" -e ARCH_LABEL="$arch" \
      "$IMAGE" sh /work/build-native
  done
else
  cat > "$WORK/zig-cc" <<'CC'
#!/bin/sh
n=$#
while [ "$n" -gt 0 ]; do
  a=$1; shift; n=$((n - 1))
  case "$a" in
    -target|--target) shift; n=$((n - 1)) ;;
    --target=*) ;;
    *) set -- "$@" "$a" ;;
  esac
done
exec zig cc -target "$ZIG_CPU-linux-musl" -fno-sanitize=all "$@"
CC
  cat > "$WORK/build-docker" <<'BUILD'
set -eu
own=$(uname -m)
case "$own" in x86_64) other=aarch64 ;; *) other=x86_64 ;; esac
apk add -q --no-cache gcc make musl-dev linux-headers bash zig curl "qemu-$other"
cp -r /work/clack /work/src /root/
make -s -C /root/clack install PREFIX=/usr/local >/tmp/clack.log 2>&1 || { tail -20 /tmp/clack.log; exit 1; }
mkdir /opt/zig-cc; install -m 755 /work/zig-cc /opt/zig-cc/cc
export PATH="/opt/zig-cc:$PATH" CC=/opt/zig-cc/cc
cd /root/src
ZIG_CPU=$own clack test "$PACKAGE"
for cpu in aarch64 x86_64; do
  ZIG_CPU=$cpu clack build --release --strip --target "$cpu-unknown-linux-gnu" -o "/out/$cpu" "$PACKAGE"
  if [ "$cpu" = "$own" ]; then "/out/$cpu" --version; else "qemu-$cpu" "/out/$cpu" --version; fi
done
BUILD
  docker run --rm -v "$WORK:/work:ro" -v "$WORK/out:/out" -e PACKAGE="$PACKAGE" "$IMAGE" sh /work/build-docker
  mv "$WORK/out/aarch64" "$WORK/out/arm64"
fi

for arch in arm64 x86_64; do
  built="$WORK/out/$arch"
  file -b "$built" | grep -q 'statically linked' || die "the $arch program is not static"
  mkdir -p "$OUT/$arch"; mv -f "$built" "$OUT/$arch/$NAME"; chmod 755 "$OUT/$arch/$NAME"
done
