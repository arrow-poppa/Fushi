#!/usr/bin/env bash
set -euo pipefail
symbols=$("${2:-nm}" -D --defined-only "$1")
for sym in ftw_open ftw_call ftw_poll_events ftw_cancel ftw_free ftw_close; do
  grep -Eq "[[:space:]]$sym$" <<<"$symbols"
done
wc -c "$1"
