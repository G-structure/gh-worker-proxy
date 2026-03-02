# gh-worker-proxy: Deep Documentation

## Table of Contents

- [Background and Motivation](#background-and-motivation)
- [The Problem in Detail](#the-problem-in-detail)
- [Solution Architecture](#solution-architecture)
- [How the Data Flows](#how-the-data-flows)
- [Design Decisions](#design-decisions)
- [Component Deep Dive](#component-deep-dive)
- [The Workflow File](#the-workflow-file)
- [The Local Scripts](#the-local-scripts)
- [Security Model](#security-model)
- [Verified Test Results](#verified-test-results)
- [Limitations and Caveats](#limitations-and-caveats)
- [Extending This for Real Use](#extending-this-for-real-use)

---

## Background and Motivation

GitHub Actions runners execute in Microsoft/GitHub datacenters. Every HTTP request
a workflow makes originates from a datacenter IP address — one that belongs to
GitHub's well-known IP ranges. This is usually fine, but there are situations where
you need workflow traffic to appear as though it's coming from a different IP:

- **IP-restricted APIs**: Some services allowlist specific IPs. Your home or office
  IP is on the list; GitHub's datacenter IPs are not.
- **Rate limiting by IP**: Services that rate-limit by source IP may have already
  exhausted their budget for GitHub's shared ranges, since thousands of other
  workflows share those same egress IPs.
- **Geo-restricted content**: You need to hit an endpoint that only responds to
  requests from a specific country or region, and the GitHub runner happens to
  egress from a different one.
- **Testing with realistic source IPs**: You're testing firewall rules, WAF
  behavior, or geo-routing logic and need to control the apparent source.
- **Avoiding datacenter IP blocklists**: Some services outright block known
  datacenter/cloud IP ranges to prevent bot traffic, and GitHub's ranges are
  often on these lists.

The goal of this project: make a GitHub Actions workflow's HTTP requests appear
to originate from your local machine's public IP, not from GitHub's datacenter.

## The Problem in Detail

A standard GitHub Actions workflow runs on an `ubuntu-latest` VM hosted in one
of GitHub's datacenter regions. When that VM runs `curl http://ifconfig.me`, it
gets back something like `20.29.134.x` — an IP in Microsoft's Azure range.

You cannot control this IP. GitHub does not offer static egress IPs for Actions
(unless you use GitHub-hosted larger runners with static IPs, which are a paid
enterprise feature). Self-hosted runners solve the problem but require you to
maintain infrastructure.

What we want is a middle ground: keep using GitHub's free hosted runners, but
route selected traffic through our own machine. This is exactly what a proxy does.

The challenge is **connectivity**. Your local machine is behind NAT (your home
router). The GitHub runner can't reach you directly — it doesn't know your IP,
and even if it did, your router would block inbound connections. We need a way
for the runner to connect *out* to something that relays traffic *back* to your
machine.

This is where tunneling comes in.

## Solution Architecture

```
GHA Runner (Ubuntu VM)              Your Mac (behind NAT)              Internet
┌────────────────────────┐          ┌────────────────────────┐         ┌──────────┐
│                        │          │                        │         │          │
│  ┌──────────────────┐  │  WSS    │  ┌──────────────────┐  │         │          │
│  │ chisel client    │──│─────────│─→│ chisel server    │  │  TCP    │  target  │
│  │ (SOCKS5 :1080)   │  │  thru   │  │ (:8080, SOCKS5)  │──│────────→│  servers │
│  └──────────────────┘  │  CF     │  └──────────────────┘  │         │          │
│         ↑               │  tunnel │         ↑               │         │          │
│         │               │         │         │               │         └──────────┘
│  curl ──┘               │         │  cloudflared ──┘        │
│  (via ALL_PROXY or      │         │  (quick tunnel to       │
│   --socks5-hostname)    │         │   trycloudflare.com)    │
│                        │         │                        │
└────────────────────────┘         └────────────────────────┘

         Step 1: GHA curl sends request to chisel client's local SOCKS5 port
         Step 2: chisel client wraps it in WebSocket, sends to tunnel URL
         Step 3: Cloudflare edge routes WebSocket to cloudflared on your Mac
         Step 4: cloudflared forwards to chisel server on localhost:8080
         Step 5: chisel server resolves the SOCKS5 request and dials the target
         Step 6: Response travels back the same path in reverse
```

Two tools make this work:

1. **chisel** (github.com/jpillora/chisel) — a tunnel that speaks HTTP/WebSocket
   natively. The server runs on your Mac and acts as a SOCKS5 exit node. The
   client runs on the GHA runner and exposes a local SOCKS5 port.

2. **cloudflared** (Cloudflare's tunnel client) — exposes your local chisel
   server to the internet via Cloudflare's edge network. The "quick tunnel"
   mode (`--url`) requires zero configuration, zero accounts, and gives you a
   random `*.trycloudflare.com` hostname instantly.

## How the Data Flows

Here is the exact sequence of events for a single proxied HTTP request, e.g.
`curl --socks5-hostname 127.0.0.1:1080 http://httpbin.org/ip`:

### On the GHA runner:

1. `curl` connects to `127.0.0.1:1080` (the chisel client's SOCKS5 listener).
2. curl sends a SOCKS5 CONNECT request: "please connect me to httpbin.org:80".
3. The chisel client receives this SOCKS5 request. Instead of dialing
   httpbin.org directly, it encapsulates the connection into a WebSocket message
   and sends it to the chisel server.
4. The WebSocket connection goes to the tunnel URL, e.g.
   `wss://bye-fails-cio-resident.trycloudflare.com`. This is a normal outbound
   HTTPS connection — no firewall issues, no NAT issues.

### On the Cloudflare edge:

5. Cloudflare's edge network receives the WebSocket connection at
   `bye-fails-cio-resident.trycloudflare.com`.
6. It looks up which cloudflared instance registered that hostname and proxies
   the WebSocket frames to it.

### On your Mac:

7. `cloudflared` receives the proxied WebSocket connection and forwards it to
   `localhost:8080` (the chisel server).
8. The chisel server unwraps the WebSocket frames, sees a SOCKS5 CONNECT
   request for `httpbin.org:80`, and dials `httpbin.org:80` directly from
   your Mac's network.
9. The TCP connection to httpbin.org exits from your Mac's public IP
   (your home IP, e.g. `98.97.61.54`).
10. httpbin.org sees the request as coming from `98.97.61.54`.

### Return path:

11. httpbin.org responds with `{"origin": "98.97.61.54"}`.
12. The response flows back: httpbin → chisel server → cloudflared →
    Cloudflare edge → chisel client → curl.
13. curl prints the response.

The key insight: **DNS resolution happens on your Mac, not on the runner.** This
is because we use `socks5h://` (note the `h`) which tells the client to send
the hostname to the SOCKS5 server for resolution, rather than resolving it
locally. This matters for DNS-based geo-routing and split-horizon DNS.

## Design Decisions

### Why chisel + cloudflared (and not alternatives)?

We evaluated several approaches before settling on this combination:

#### Option 1: SSH reverse tunnel + cloud VPS
```
Runner → SSH → VPS → SOCKS5 → your Mac (another SSH tunnel)
```
**Rejected.** Requires a VPS (costs money, needs an account), two hops, and
SSH key management. Too much infrastructure for an experiment.

#### Option 2: ngrok + SOCKS proxy (e.g. Dante, microsocks)
```
Runner → ngrok tunnel → Dante SOCKS server on Mac
```
**Rejected.** ngrok requires an account and auth token for TCP tunnels. Also,
Dante/microsocks are separate from the tunnel tool — two moving pieces to
configure instead of one.

#### Option 3: Tailscale / WireGuard mesh
```
Runner → Tailscale → your Mac (direct mesh connection)
```
**Rejected.** Tailscale requires an account, installing the client on the
ephemeral GHA runner, and joining a tailnet. Overkill for short-lived
experiments. Also, installing WireGuard kernel modules on a GHA runner is
fragile.

#### Option 4: frp (fast reverse proxy)
```
Runner → frp client → frp server on Mac (via cloudflared)
```
**Considered.** frp is a solid reverse proxy, but its SOCKS5 support is
less mature than chisel's. chisel's SOCKS5 mode is a first-class feature,
built-in with `--socks5`, whereas frp would require more configuration.

#### Winner: chisel + cloudflared
```
Runner → chisel client → cloudflared tunnel → chisel server on Mac
```
**Why this wins:**
- **Zero accounts needed.** cloudflared's quick tunnel mode (trycloudflare.com)
  requires no Cloudflare account, no API keys, nothing. Just run it.
- **chisel speaks HTTP/WebSocket natively.** This is critical because
  cloudflared tunnels only proxy HTTP(S) and WebSocket traffic. Tools that use
  raw TCP (like plain SSH) won't traverse a cloudflared tunnel without extra
  wrapping. chisel was designed to tunnel over HTTP — it's a perfect match.
- **Built-in SOCKS5.** chisel server has `--socks5` as a flag. No separate
  SOCKS daemon needed.
- **Built-in auth.** chisel has `--auth user:pass` on both server and client.
  No SSH keys, no certificates, no token files.
- **Single binary per side.** chisel is a single Go binary (~11MB). cloudflared
  is a single Go binary (~37MB). No runtimes, no dependencies, no pip/npm
  install chains.
- **Ephemeral by design.** Quick tunnels are disposable — a new random hostname
  every time you start cloudflared. Perfect for short-lived experiments where
  you don't want persistent infrastructure.

### Why SOCKS5 (not HTTP CONNECT proxy)?

SOCKS5 is more versatile than an HTTP CONNECT proxy:
- It supports any TCP protocol, not just HTTP(S).
- `socks5h://` mode delegates DNS to the proxy server, which matters for
  geo-DNS and split-horizon DNS scenarios.
- curl, wget, git, and most CLI tools support SOCKS5 natively via the
  `ALL_PROXY` environment variable.

### Why `workflow_dispatch` (not automatic trigger)?

The tunnel URL and auth credentials change every time you start the local
server. There's no persistent endpoint. So the workflow must be triggered
manually with the current tunnel URL and auth as inputs. This is by design:

1. You start the local server, get a URL and auth string.
2. You paste them into the workflow dispatch form.
3. The workflow runs, connects back to your machine.
4. When you stop the local server, the tunnel dies, and nobody can connect.

This makes it impossible for the proxy to be running unattended — you must
be actively serving the tunnel for it to work.

### Why random auth credentials every time?

`local-start.sh` generates a fresh 32-character hex password on each run
using `openssl rand -hex 16`. This means:

- No hardcoded secrets in the repo.
- No secret rotation to worry about.
- If someone intercepts a tunnel URL, they still can't use it without the
  password (and the password is only shown in your terminal + the workflow
  dispatch input, which is not logged in cleartext by GitHub).
- Each session is cryptographically isolated from previous sessions.

### Why `socks5h://` (with the h)?

The `h` suffix in `socks5h://` tells the client to send the **hostname** to
the SOCKS5 server for DNS resolution, rather than resolving it locally on the
runner. This is important because:

- DNS resolution happens on your Mac, using your ISP's DNS or whatever you
  have configured. This means DNS-based geo-routing will see your location.
- If the target hostname resolves to different IPs depending on where you are
  (split-horizon DNS), you'll get the answer appropriate for your Mac's
  network, not for GitHub's datacenter.
- Without the `h`, the runner would resolve the hostname first and then send
  the raw IP through the SOCKS proxy. The connection would still exit from
  your IP, but DNS would reflect GitHub's datacenter location.

### Why poll cloudflared's stderr for the URL?

cloudflared prints the tunnel URL to stderr (not stdout) as a log message.
There's no `--output-url-to-file` flag or machine-readable output mode for
quick tunnels. So we redirect stderr to a temp file and grep for the
`*.trycloudflare.com` pattern in a polling loop:

```bash
cloudflared tunnel --url http://localhost:8080 2>"$CF_LOG" &
# poll...
grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$CF_LOG"
```

This is the standard approach used by most projects that automate quick
tunnels. The 30-second timeout is generous — in practice the URL appears
within 3-5 seconds.

### Why not use GitHub Actions secrets for the auth?

We deliberately pass the auth as a `workflow_dispatch` input rather than
storing it as a GitHub Actions secret because:

- The auth credentials are ephemeral — they change every run.
- Storing them as a secret would require an API call to update the secret
  before each workflow run, adding complexity.
- `workflow_dispatch` inputs marked as `type: string` are not printed in
  logs by default (GitHub masks them if you use `${{ inputs.proxy_auth }}`
  in the right contexts). This is sufficient for an experimental tool.

For a production setup, you'd want to automate the secret rotation or use
a more persistent authentication mechanism.

## Component Deep Dive

### chisel (jpillora/chisel)

chisel is a TCP/UDP tunnel, transported over HTTP and secured via SSH. It was
designed specifically for scenarios where you need to traverse HTTP proxies and
firewalls — which is exactly what Cloudflare's tunnel provides.

**Server mode** (`chisel server --port 8080 --socks5 --auth user:pass`):
- Listens on port 8080 for incoming HTTP/WebSocket connections from clients.
- `--socks5` enables the built-in SOCKS5 proxy. When a client connects and
  requests a SOCKS5 tunnel, the server dials the target host directly.
- `--auth` requires clients to authenticate with the given credentials.
- Under the hood, chisel negotiates an SSH channel over the WebSocket
  connection, so all traffic is encrypted end-to-end (in addition to the
  TLS provided by Cloudflare's tunnel).

**Client mode** (`chisel client --auth user:pass <url> socks`):
- Connects to the chisel server via the given URL (our cloudflared tunnel URL).
- `socks` is a "remote" definition that tells chisel to create a local SOCKS5
  listener. By default this binds to `127.0.0.1:1080`.
- All SOCKS5 requests received on :1080 are forwarded through the WebSocket
  tunnel to the server, which executes them.

**Important:** There is another tool called `chisel` in Homebrew — it's
Facebook's LLDB debugging plugin. `brew install chisel` installs the wrong
thing. The tunnel tool must be installed from jpillora/chisel's GitHub
releases as a standalone binary.

### cloudflared (Cloudflare Tunnel)

cloudflared is Cloudflare's official tunnel client. It has two modes:

1. **Named tunnels** — persistent, require a Cloudflare account, configured
   via dashboard or CLI. Used in production.
2. **Quick tunnels** — ephemeral, require no account, just run
   `cloudflared tunnel --url http://localhost:PORT`. Cloudflare assigns a
   random `*.trycloudflare.com` hostname that routes to your local port.

We use quick tunnels. When you run:
```bash
cloudflared tunnel --url http://localhost:8080
```

cloudflared:
1. Connects to Cloudflare's edge network.
2. Gets assigned a random hostname (e.g. `bye-fails-cio-resident.trycloudflare.com`).
3. Establishes a persistent connection to Cloudflare's edge.
4. Any request to that hostname is proxied back through the connection to
   your local port 8080.

This is how we punch through NAT without port forwarding, dynamic DNS, or
a public IP.

## The Workflow File

`.github/workflows/proxy-test.yml` is a `workflow_dispatch`-triggered workflow
with two required inputs: `tunnel_url` and `proxy_auth`.

**Step 1: Install chisel**
Downloads the linux/amd64 chisel binary from GitHub releases. We pin to v1.11.4
for reproducibility. The binary is ~11MB compressed and installs in under 2
seconds.

**Step 2: Start chisel client**
Launches chisel client in the background (`&`), connecting to the tunnel URL
with the provided auth. Then polls with curl through the SOCKS proxy until it
gets a response, confirming the tunnel is live. Timeout: 15 seconds.

**Step 3: Verify proxy works**
The core test. Makes two requests to `ifconfig.me`:
- One direct (no proxy) — returns the GHA runner's datacenter IP.
- One through the SOCKS5 proxy — returns your home IP.
If the IPs differ, the proxy is working. If they match, something is wrong
and the step fails with exit code 1.

**Step 4: Example proxied requests**
Demonstrates using `ALL_PROXY=socks5h://127.0.0.1:1080` as an environment
variable, which makes curl (and many other tools) automatically route all
traffic through the SOCKS proxy without per-command flags. Hits httpbin.org
to show the proxied IP and headers.

## The Local Scripts

### `scripts/local-start.sh`

Orchestrates the local side of the tunnel:

1. **Dependency check** — verifies both `chisel` and `cloudflared` are in PATH,
   with install instructions if not.
2. **Auth generation** — creates a random 32-hex-char password via
   `openssl rand -hex 16`. Fresh every run.
3. **Trap setup** — registers a cleanup function on SIGINT/SIGTERM/EXIT that
   kills both background processes and removes the temp log file. This ensures
   clean shutdown whether you Ctrl-C or the script exits unexpectedly.
4. **Start chisel server** — launches on port 8080 with SOCKS5 enabled and
   auth required. Verifies it started successfully by checking the PID.
5. **Start cloudflared** — launches a quick tunnel pointing at localhost:8080.
   Stderr goes to a temp file for URL extraction.
6. **Poll for tunnel URL** — greps the cloudflared log for the trycloudflare.com
   URL every second, up to 30 seconds.
7. **Print credentials** — displays the tunnel URL and auth string in a
   formatted box for easy copy-paste.
8. **Wait loop** — sleeps forever until interrupted. The trap handles cleanup.

### `scripts/local-stop.sh`

Emergency stop script. Uses `pkill -x` to kill chisel and cloudflared by
exact process name. Useful if you backgrounded `local-start.sh` or it
didn't clean up properly.

## Security Model

This tool is designed for **experimentation**, not production. That said,
it has several layers of security:

### Encryption in transit
- chisel negotiates an SSH channel inside the WebSocket connection. Traffic
  between the chisel client and server is encrypted even if the transport
  were plain HTTP.
- cloudflared tunnels use TLS to Cloudflare's edge. The connection from the
  runner to `*.trycloudflare.com` is HTTPS.
- Combined: the traffic is double-encrypted (SSH inside TLS).

### Authentication
- chisel's `--auth` requires a username and password. Without correct
  credentials, the server rejects the connection.
- The password is randomly generated (128 bits of entropy) and only lives
  in your terminal output and the GitHub Actions workflow run inputs.

### Ephemeral by nature
- Quick tunnel hostnames are random and unpredictable.
- Credentials change every run.
- Nothing persists after you stop the local server.

### What this does NOT protect against
- **GitHub Actions logs**: The tunnel URL appears in workflow logs. Someone
  with access to the repo's Actions logs could see it. The auth credentials
  are passed as inputs, which GitHub masks in logs, but this isn't airtight.
- **Cloudflare can see the traffic**: Cloudflare terminates TLS at their edge.
  The SSH encryption inside the WebSocket means Cloudflare can't read the
  *tunneled* traffic content, but they can see connection metadata.
- **Your Mac is the exit node**: All proxied traffic exits from your network.
  If a workflow makes malicious requests, they appear to come from your IP.

## Verified Test Results

On 2026-03-01, we ran the full end-to-end test:

```
=== Direct IP (GitHub runner) ===
  172.215.216.193

=== Proxied IP (your machine) ===
  98.97.61.54

SUCCESS: IPs differ — proxy is working!

=== Proxied curl to httpbin ===
{
  "origin": "98.97.61.54"
}
```

- Runner's real IP: `172.215.216.193` (GitHub/Azure datacenter)
- Proxied IP: `98.97.61.54` (home network)
- httpbin confirmed the same proxied IP via `ALL_PROXY` env var

## Limitations and Caveats

### Quick tunnel reliability
trycloudflare.com quick tunnels are free and best-effort. Cloudflare provides
no SLA. They occasionally take longer to provision or may be rate-limited if
you create too many in a short period. For production use, create a named
tunnel with a Cloudflare account.

### Latency
Every request takes a detour: runner → Cloudflare edge → your Mac → target →
and back. Expect 50-200ms of added latency depending on geography. This is
fine for API calls but would be painful for high-throughput data transfers.

### Bandwidth
Your home upload speed is the bottleneck. If your Mac has 10 Mbps upload,
that's the ceiling for all proxied traffic from the runner.

### Not transparent
This is a SOCKS5 proxy, not a VPN or transparent proxy. Applications must be
explicitly configured to use it, either via `--socks5-hostname` flags,
`ALL_PROXY` environment variable, or application-specific proxy settings.
Some tools don't respect `ALL_PROXY` (notably, `go` commands require
`GOPROXY` or explicit HTTP client configuration).

### Single tunnel, single session
The quick tunnel URL changes every time you restart `local-start.sh`. You
can't resume a tunnel. If your Mac sleeps or the network drops, the tunnel
dies and the runner loses connectivity. The workflow would need to be re-run
with a fresh tunnel URL.

### NAT hairpin (not an issue here)
If you're trying to access services running on the same network as your Mac,
be aware that some routers have issues with NAT hairpinning. But since the
traffic exits from your Mac's network stack, local network services should
be accessible without issues.

## Extending This for Real Use

If you want to move beyond experimentation:

### Persistent tunnel
Replace the quick tunnel with a named Cloudflare tunnel:
```bash
cloudflared tunnel create my-proxy
cloudflared tunnel route dns my-proxy proxy.yourdomain.com
cloudflared tunnel --config config.yml run my-proxy
```
This gives you a stable hostname that survives restarts.

### Automate the dispatch
Instead of manually copying the tunnel URL, have `local-start.sh` trigger the
workflow via `gh workflow run` automatically:
```bash
gh workflow run proxy-test.yml \
  -f tunnel_url="$TUNNEL_URL" \
  -f proxy_auth="$AUTH"
```

### Use GitHub Actions secrets
For a fixed tunnel URL, store it as a repository secret so workflows don't
need manual input:
```bash
gh secret set TUNNEL_URL --body "https://proxy.yourdomain.com"
gh secret set PROXY_AUTH --body "user:fixed-strong-password"
```

### Transparent proxying with tun2socks
If you need all traffic (not just SOCKS-aware tools) to go through the proxy,
install `tun2socks` on the runner to create a virtual network interface that
routes all traffic through the SOCKS5 proxy:
```bash
tun2socks -device tun0 -proxy socks5://127.0.0.1:1080
ip route add default dev tun0
```
This makes the proxy transparent to all applications.

### Multiple runners
chisel server supports multiple simultaneous clients. If you run multiple
workflow jobs in parallel, they can all connect to the same tunnel and share
the exit IP.
