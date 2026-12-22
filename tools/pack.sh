#!/usr/bin/env bash
# pack.sh - pack a project directory into a project.zip with the entries at the
# zip root, which is the layout build.sh expects.
#
#   bash tools/pack.sh sample work/project.zip
set -euo pipefail
src="${1:?usage: pack.sh <project-dir> <out.zip>}"
out="${2:?usage: pack.sh <project-dir> <out.zip>}"
[ -d "$src" ] || { echo "pack: $src is not a directory" >&2; exit 1; }
mkdir -p "$(dirname "$out")"
out="$(cd "$(dirname "$out")" && pwd)/$(basename "$out")"
rm -f "$out"
( cd "$src" && zip -q -X -r "$out" . -x '.git/*' -x '*/.DS_Store' -x '*/build/*' )
echo "packed $(unzip -Z1 "$out" | wc -l) entries into $out ($(du -h "$out" | cut -f1))"
