#!/usr/bin/env bash
# Install ztask from the latest (or a given) GitHub release.
#
#   curl -fsSL https://raw.githubusercontent.com/githiago-f/ztask/main/install.sh | bash
#   curl -fsSL .../install.sh | bash -s -- v0.1.0        # a specific version
#
# Run it again to update: it exits early when that version is already installed
# (FORCE=1 reinstalls anyway).
#
# Arch Linux (and derivatives with makepkg): builds and installs the ztask-bin package
# with pacman, so `pacman -R ztask-bin` removes it.
# Other distros: installs the static binary to $PREFIX/bin (default ~/.local/bin,
# or /usr/local/bin when run as root). Override with PREFIX=/some/dir.
set -euo pipefail

REPO="githiago-f/ztask"
BASE="https://github.com/$REPO/releases"

die() { echo "ztask install: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required"; }
need curl
need tar

case "$(uname -s)" in Linux) ;; *) die "this script is for Linux; on Windows download the .exe from $BASE/latest" ;; esac
case "$(uname -m)" in
  x86_64 | amd64) ARCH=x86_64 ;;
  aarch64 | arm64) ARCH=aarch64 ;;
  *) die "unsupported CPU: $(uname -m) (x86_64 and aarch64 only)" ;;
esac

TAG="${1:-}"
if [ -z "$TAG" ]; then
  # /releases/latest redirects to /releases/tag/<tag>; no API token or rate limit involved
  TAG="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$BASE/latest")"
  TAG="${TAG##*/}"
fi
[[ "$TAG" == v* ]] || die "could not determine the release tag (got '$TAG')"
if [ -z "${FORCE:-}" ] && command -v ztask >/dev/null 2>&1; then
  CUR="$(ztask version 2>/dev/null || true)"
  CUR="v${CUR##* }"
  if [ "$CUR" = "$TAG" ]; then
    echo "==> ztask $TAG is already installed ($(command -v ztask)); FORCE=1 reinstalls"
    exit 0
  fi
  echo "==> updating ztask $CUR -> $TAG"
fi
echo "==> ztask $TAG for linux-$ARCH"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"

if command -v makepkg >/dev/null 2>&1 && command -v pacman >/dev/null 2>&1; then
  [ "$(id -u)" -ne 0 ] || die "on Arch run this as your normal user (makepkg refuses root; pacman asks for sudo)"
  echo "==> Arch Linux detected: building the ztask-bin package"
  curl -fsSLO "$BASE/download/$TAG/PKGBUILD"
  makepkg -si --noconfirm --needed
  echo "==> installed: $(command -v ztask) ($(ztask version))"
  exit 0
fi

PKG="ztask-$TAG-linux-$ARCH"
curl -fsSLO "$BASE/download/$TAG/$PKG.tar.gz"
curl -fsSLO "$BASE/download/$TAG/SHA256SUMS.txt"
if command -v sha256sum >/dev/null 2>&1; then
  grep " $PKG.tar.gz\$" SHA256SUMS.txt | sha256sum -c - >/dev/null || die "checksum mismatch for $PKG.tar.gz"
  echo "==> checksum OK"
fi
tar xzf "$PKG.tar.gz"

if [ -z "${PREFIX:-}" ]; then
  if [ "$(id -u)" -eq 0 ]; then PREFIX=/usr/local; else PREFIX="$HOME/.local"; fi
fi
install -Dm755 "$PKG/ztask" "$PREFIX/bin/ztask"
echo "==> installed: $PREFIX/bin/ztask ($("$PREFIX/bin/ztask" version))"
case ":$PATH:" in
  *":$PREFIX/bin:"*) ;;
  *) echo "note: $PREFIX/bin is not on your PATH; add it, e.g. echo 'export PATH=\"$PREFIX/bin:\$PATH\"' >> ~/.bashrc" ;;
esac
