#!/bin/bash
# The nearby join over real Bonjour, on this Mac (docs/design/nearby-join.md "Testing the link"): `just nearby-test`.
#
#   scripts/nearby-test.sh          # Mac Catalyst test host: Add Device's listener and the joining device's browser, two
#                                   # NWNearbyTransport in .bonjour mode, a whole join (hello, proof, request, sealed reply)
#   scripts/nearby-test.sh --sim    # the same suite in an iPhone/iPad simulator (iOS build of the app, Info.plist as shipped)
#
# Proves: the service type the listener registers is the one the browser finds and the one in NSBonjourServices (the sandbox
# and the entitlements let a Catalyst app listen and browse), a browse result resolves to a connection, the framing, the
# handshake and the sealed reply cross a real NWConnection, and the nearby log (NearbyLog) tells the story.
# Cannot prove: the peer-to-peer Wi-Fi (AWDL) link between two physical devices, the first-run Local Network prompt on iOS,
# a device in the background or asleep, Wi-Fi client isolation. Those stay with the owner's devices: copy the log off both
# ("Copy Nearby Log" on the join and Add Device screens) and compare.
#
# Run it under the build lock: xc-lock.sh scripts/nearby-test.sh
set -euo pipefail
cd "$(dirname "$0")/.."
export TEST_RUNNER_SEMPERE_NEARBY_BONJOUR=1
case "${1:-}" in
  --sim) exec scripts/app.sh test -only-testing:SempereAppTests/NearbyBonjourAppTests ;;
  "") exec scripts/app.sh test-mac -only-testing:SempereAppTests/NearbyBonjourAppTests ;;
  *) echo "usage: scripts/nearby-test.sh [--sim]" >&2; exit 2 ;;
esac
