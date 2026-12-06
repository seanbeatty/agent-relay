#!/usr/bin/env bash
# Plain test runner for fileshare, relay and pad. No sandbox, no network, no credentials.
# The live round trip against a real bucket is opt-in: FILESHARE_LIVE=1 tests/run.sh
cd "$(dirname "$0")/.." || exit 1
rc=0
for t in tests/test-fileshare.sh tests/test-fileshare-relay.sh tests/test-fileshare-live.sh \
         tests/test-pad.sh tests/test-relay.sh tests/test-relay-v2.sh tests/test-relay-v3.sh \
         tests/test-relay-check.sh tests/test-relay-codex.sh tests/test-relay-split.sh \
         tests/test-relay-config.sh tests/test-relay-stalled.sh tests/test-relay-stalled-prompt.sh tests/test-relay-reroute.sh tests/test-relay-attest.sh tests/test-relay-notify-outage.sh tests/test-install-service.sh tests/test-install-service-render.sh tests/test-relay-ingest.sh tests/test-fileshare-store.sh tests/test-relay-delivery-state.sh tests/test-relay-delivery-trust.sh tests/test-courier-real-shape.sh tests/test-relay-s6.sh tests/test-relay-s7.sh; do
  echo "######## $t"
  # each suite sources tests/lib/scrub-env.sh itself, so a bare run and this runner behave alike
  bash "$t"; r=$?
  echo "######## $t exit=$r"
  [ "$r" = 0 ] || rc=1
done
exit $rc
