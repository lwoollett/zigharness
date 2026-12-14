#!/bin/sh
# zigharness installer: builds from the local checkout (or clones it)
# and installs the binaries + an example env file into ~/.zigharness,
# linking the binaries into ~/.local/bin.
set -e

REPO="${ZIGHARNESS_REPO:-$HOME/repos/zigharness}"
BIN_DIR="$HOME/.local/bin"
DATA_DIR="$HOME/.zigharness"

if [ ! -d "$REPO" ]; then
  echo "cloning zigharness into $REPO"
  git clone git@github.com:lwoollett/zigharness.git "$REPO"
fi

# The zom dependency resolves as ../zom relative to the harness clone.
if [ ! -d "$(dirname "$REPO")/zom" ]; then
  echo "cloning zom (harness dep) into $(dirname "$REPO")/zom"
  git clone git@github.com:lwoollett/zom.git "$(dirname "$REPO")/zom"
fi

echo "building (zig 0.17.1+, ReleaseFast)..."
cd "$REPO"
if ! command -v zig >/dev/null 2>&1; then
  echo "zig not on PATH — install 0.17.1+ from https://ziglang.org/download first." >&2
  exit 1
fi
zig build -Doptimize=ReleaseFast

mkdir -p "$BIN_DIR" "$DATA_DIR"
cp zig-out/bin/zigharness "$BIN_DIR/"
cp zig-out/bin/mcp-echo-server "$DATA_DIR/" 2>/dev/null || true

# Example env on first install only (never overwrite a real key).
if [ ! -f "$DATA_DIR/.env" ]; then
  cat > "$DATA_DIR/.env" <<ENVEOF
ZIGHARNESS_BASE_URL=https://api.openai.com/v1
ZIGHARNESS_API_KEY=
ZIGHARNESS_MODEL=gpt-4o-mini
ENVEOF
  echo "wrote $DATA_DIR/.env — set ZIGHARNESS_API_KEY before first use."
fi

case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) echo "NOTE: $BIN_DIR is not on your PATH." ;;
esac
echo "installed: $BIN_DIR/zigharness  (config: $DATA_DIR/.env)"
