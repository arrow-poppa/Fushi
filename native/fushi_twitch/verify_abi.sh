#!/usr/bin/env bash
set -euo pipefail
symbols=$("${2:-nm}" -D --defined-only "$1")
# ABI v2: the six v1 functions plus the four of the DartPort + FTB1 event transport.
for sym in ftw_open ftw_call ftw_poll_events ftw_cancel ftw_free ftw_close \
  ftw_attach_port ftw_rearm_events ftw_poll_events_bin ftw_free_bin; do
  grep -Eq "[[:space:]]$sym$" <<<"$symbols"
done
wc -c "$1"
