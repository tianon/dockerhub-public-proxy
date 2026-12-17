#!/usr/bin/env bash
# usage: concurrency.sh <proxy-base-url> <mock-admin-url>
# (meant to be run against a proxy with exactly one worker, so a blocked worker is a blocked proxy)
B=$1 A=$2
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/tap.sh"
D=sha256:$(printf 'f%.0s' {1..64})
lt() { awk -v a="$1" -v b="$2" 'BEGIN { print (a < b) ? 1 : 0 }'; }

curl -s $A/delay?ms=0 >/dev/null; curl -s $A/ttl?s=300 >/dev/null

# 20 concurrent requests for a repository we have no token for yet should make exactly one token request
curl -s $A/delay?ms=800 >/dev/null; curl -s $A/reset >/dev/null
r=herd$RANDOM
codes=$(for i in $(seq 20); do curl -s -o /dev/null -w '%{http_code}\n' $B/v2/$r/x/manifests/latest & done; wait)
ok "20 concurrent cold requests all get redirected" "$([ "$(sort -u <<<"$codes")" = 302 ] && echo 1)"
is "20 concurrent cold requests make one token request" "$(curl -s $A/stats | jq '.token|length')" 1

# a slow token endpoint must not hold up anything else
curl -s $A/delay?ms=0 >/dev/null
curl -s -o /dev/null $B/v2/library/hello/manifests/$D # warm a token for library/hello
curl -s $A/delay?ms=2000 >/dev/null
curl -s -o /dev/null $B/v2/slow$RANDOM/repo/manifests/latest &
sleep 0.3
static=$(curl -s -o /dev/null -w '%{time_total}' $B/v2/)
cached=$(curl -s -o /dev/null -w '%{time_total}' $B/v2/library/hello/manifests/$D)
ok "static request is not held up by a slow token fetch (took ${static}s)" "$(lt $static 0.5)"
ok "cached-token request is not held up by a slow token fetch (took ${cached}s)" "$(lt $cached 0.5)"
wait
curl -s $A/delay?ms=0 >/dev/null

tap_done
