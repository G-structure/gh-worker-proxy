# gh-worker-proxy

Route GitHub Actions HTTP traffic through your local machine's IP using chisel + cloudflared.

## Architecture

```
GHA Runner                        Your Mac (behind NAT)           Internet
┌──────────────────┐              ┌──────────────────────┐        ┌──────────┐
│ chisel client    │  WebSocket   │ cloudflared          │        │          │
│  SOCKS5 on :1080 │ ──────────→ │   ↓                  │        │          │
│                  │  via HTTPS   │ chisel server (:8080)│        │ target   │
│ ALL_PROXY=       │              │   SOCKS5 exit ───────│──────→ │ servers  │
│  socks5h://…:1080│              │                      │        │          │
└──────────────────┘              └──────────────────────┘        └──────────┘
```

**Flow:** GHA runner connects to your local chisel server via a Cloudflare quick tunnel (zero accounts needed). All proxied HTTP requests exit from your home IP.

## Prerequisites

**jpillora/chisel** (not the LLDB debugger):
```bash
# macOS ARM64
curl -sL "https://github.com/jpillora/chisel/releases/download/v1.11.4/chisel_1.11.4_darwin_arm64.gz" \
  | gunzip > /usr/local/bin/chisel && chmod +x /usr/local/bin/chisel

# verify
chisel --version  # should print 1.11.4
```

**cloudflared:**
```bash
brew install cloudflared
```

## Quick Start

### 1. Start the local proxy server

```bash
./scripts/local-start.sh
```

This starts chisel + cloudflared and prints a tunnel URL and auth credentials.

### 2. Trigger the GitHub Actions workflow

Go to **Actions** > **Proxy Test** > **Run workflow**, then paste:
- `tunnel_url`: the `https://xxx.trycloudflare.com` URL
- `proxy_auth`: the `user:hexstring` auth string

### 3. Verify

The workflow will compare the runner's direct IP with the proxied IP. If they differ, the proxy is working.

### 4. Stop

Press `Ctrl-C` in the terminal running `local-start.sh`, or run:
```bash
./scripts/local-stop.sh
```

## Documentation

See [DOCS.md](DOCS.md) for detailed documentation covering the background and motivation, how the data flows end-to-end, design decisions and alternatives we evaluated, security model, and ideas for extending this beyond experimentation.
