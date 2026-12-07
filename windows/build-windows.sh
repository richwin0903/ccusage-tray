#!/bin/zsh
set -euo pipefail
ROOT="${0:A:h}"
DOTNET="${DOTNET:-$(command -v dotnet || echo "$ROOT/../.tools/dotnet/dotnet")}"
cd "$ROOT"
"$DOTNET" publish -c Release -r win-x64 --self-contained true \
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true \
  -o "$ROOT/dist/win-x64"
echo "$ROOT/dist/win-x64"
