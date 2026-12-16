#!/bin/sh
# zigharness installer: builds from the local checkout (or clones it)
# and installs the binaries + an example env file into ~/.zigharness,
# linking the binaries into ~/.local/bin.
set -e

# Default to the checkout this script lives in, so installing from any
# clone works; ZIGHARNESS_REPO overrides (the old ~/repos/zigharness
# guess is the fallback when the script is run from somewhere odd).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="${ZIGHARNESS_REPO:-$SCRIPT_DIR}"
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

echo "building (zig 0.17.1+, ReleaseSafe)..."
cd "$REPO"
if ! command -v zig >/dev/null 2>&1; then
  echo "zig not on PATH — install 0.17.1+ from https://ziglang.org/download first." >&2
  exit 1
fi
zig build -Doptimize=ReleaseSafe

mkdir -p "$BIN_DIR" "$DATA_DIR"
# Install by rename, never by overwriting in place: `cp` over an existing
# binary truncates and rewrites the same inode, and macOS then kills the
# result on exec with "Code Signature Invalid" (the kernel's signature
# cache is keyed to the inode). A temp file + mv gives a fresh inode.
install_bin() {
  src="$1"; dst="$2"
  tmp="$dst.new.$$"
  cp "$src" "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$dst" || { rm -f "$tmp"; return 1; }
}
install_bin zig-out/bin/zigharness "$BIN_DIR/zigharness"
if [ -f zig-out/bin/mcp-echo-server ]; then install_bin zig-out/bin/mcp-echo-server "$DATA_DIR/mcp-echo-server"; fi

# Run the installed binary once: a bad install (macOS signature cache, wrong
# arch) must fail here, not on the user's first launch.
"$BIN_DIR/zigharness" list >/dev/null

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
