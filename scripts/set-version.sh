#!/usr/bin/env bash
# Set the ztask version everywhere it is written down:
#   build.zig.zon, gemini-extension.json, .claude-plugin/plugin.json, .codex-plugin/plugin.json
# Usage: scripts/set-version.sh 1.2.3      (a leading "v" is accepted and dropped)
set -euo pipefail
V="${1:?usage: $0 <version>}"
V="${V#v}"
[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$ ]] || { echo "not a semver version: $V" >&2; exit 1; }
cd "$(dirname "$0")/.."

sed -i -E "s/^(    \.version = \")[^\"]*(\",)/\1$V\2/" build.zig.zon
for f in gemini-extension.json .claude-plugin/plugin.json .codex-plugin/plugin.json; do
  sed -i -E "0,/\"version\": *\"[^\"]*\"/s//\"version\": \"$V\"/" "$f"
done

grep -H -E '\.version = |"version":' build.zig.zon gemini-extension.json .claude-plugin/plugin.json .codex-plugin/plugin.json
