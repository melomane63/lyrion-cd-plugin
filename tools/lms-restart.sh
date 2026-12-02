#!/usr/bin/env bash
# Restarts Lyrion over JSON-RPC and waits until it answers again (at most 120 s).
set -euo pipefail

rpc() {
    ssh -o BatchMode=yes lyrion "curl -s -m 5 -X POST -H 'Content-Type: application/json' -d '{\"id\":1,\"method\":\"slim.request\",\"params\":[\"\",$1]}' http://localhost:9000/jsonrpc.js"
}

rpc '["restartserver"]' || true
sleep 5
for i in $(seq 1 115); do
    if rpc '["serverstatus",0,1]' 2>/dev/null | grep -q '"version"'; then
        echo "Lyrion is up (after ~$((i + 5)) s)"
        exit 0
    fi
    sleep 1
done
echo "Lyrion did not answer within 120 s" >&2
exit 1
