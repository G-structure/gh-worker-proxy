#!/usr/bin/env bash
set -euo pipefail

# ── Dependency check ──────────────────────────────────────────────
for cmd in chisel cloudflared; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "ERROR: '$cmd' not found."
    if [[ "$(uname)" == "Darwin" ]]; then
      if [[ "$cmd" == "chisel" ]]; then
        echo "  Install: curl -sL https://github.com/jpillora/chisel/releases/latest/download/chisel_\$(uname -s | tr A-Z a-z)_\$(uname -m).gz | gunzip > /usr/local/bin/chisel && chmod +x /usr/local/bin/chisel"
      else
        echo "  Install: brew install cloudflared"
      fi
    fi
    exit 1
  fi
done

# ── Generate auth credentials ────────────────────────────────────
AUTH_USER="user"
AUTH_PASS="$(openssl rand -hex 16)"
AUTH="${AUTH_USER}:${AUTH_PASS}"

# ── Temp files / cleanup ─────────────────────────────────────────
CF_LOG="$(mktemp)"
CHISEL_PID=""
CF_PID=""

cleanup() {
  echo ""
  echo "Shutting down..."
  [[ -n "$CHISEL_PID" ]] && kill "$CHISEL_PID" 2>/dev/null && echo "  chisel server stopped (pid $CHISEL_PID)"
  [[ -n "$CF_PID" ]]     && kill "$CF_PID"     2>/dev/null && echo "  cloudflared stopped   (pid $CF_PID)"
  rm -f "$CF_LOG"
  exit 0
}
trap cleanup SIGINT SIGTERM EXIT

# ── Start chisel server ──────────────────────────────────────────
echo "Starting chisel server on :8080 ..."
chisel server --port 8080 --socks5 --auth "$AUTH" &
CHISEL_PID=$!
sleep 1

if ! kill -0 "$CHISEL_PID" 2>/dev/null; then
  echo "ERROR: chisel server failed to start"
  exit 1
fi
echo "  chisel server running (pid $CHISEL_PID)"

# ── Start cloudflared quick tunnel ────────────────────────────────
echo "Starting cloudflared tunnel → localhost:8080 ..."
cloudflared tunnel --url http://localhost:8080 2>"$CF_LOG" &
CF_PID=$!

# ── Poll for tunnel URL ──────────────────────────────────────────
TUNNEL_URL=""
TIMEOUT=30
ELAPSED=0
while [[ $ELAPSED -lt $TIMEOUT ]]; do
  TUNNEL_URL="$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$CF_LOG" 2>/dev/null | head -1 || true)"
  if [[ -n "$TUNNEL_URL" ]]; then
    break
  fi
  sleep 1
  ((ELAPSED++))
done

if [[ -z "$TUNNEL_URL" ]]; then
  echo "ERROR: timed out waiting for cloudflared tunnel URL (${TIMEOUT}s)"
  echo "  cloudflared log: $CF_LOG"
  cat "$CF_LOG"
  exit 1
fi

# ── Print connection info ─────────────────────────────────────────
echo ""
echo "════════════════════════════════════════════════════════════"
echo "  Tunnel is live!"
echo ""
echo "  TUNNEL_URL : $TUNNEL_URL"
echo "  PROXY_AUTH : $AUTH"
echo ""
echo "  Paste these into the GitHub Actions workflow_dispatch inputs."
echo "════════════════════════════════════════════════════════════"
echo ""
echo "Press Ctrl-C to stop."

# ── Wait forever (until Ctrl-C) ──────────────────────────────────
while true; do
  sleep 60
done
