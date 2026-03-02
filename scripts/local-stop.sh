#!/usr/bin/env bash
set -euo pipefail

stopped=0

for proc in chisel cloudflared; do
  if pgrep -x "$proc" &>/dev/null; then
    pkill -x "$proc"
    echo "Stopped $proc"
    ((stopped++))
  else
    echo "$proc not running"
  fi
done

if [[ $stopped -eq 0 ]]; then
  echo "Nothing to stop."
fi
