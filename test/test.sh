#!/usr/bin/env bash
# usage: test.sh <proxy-base-url> <mock-admin-url>
BASE=$1 A=$2 T=$(mktemp -d)
trap 'rm -rf $T' EXIT
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/tap.sh"
# req <curl args...>: fills $T/hdr $T/body, sets $CODE
req() { CODE=$(curl -s -o $T/body -D $T/hdr -w '%{http_code}' "$@"); }
hdr() { grep -i "^$1:" $T/hdr | head -1 | sed 's/^[^:]*: *//' | tr -d '\r'; }
ntok() { curl -s $A/stats | jq '.token|length'; }
nreg() { curl -s $A/stats | jq '.registry|length'; }
curl -s $A/reset; curl -s $A/delay?ms=0; curl -s $A/ttl?s=300

req $BASE/;                  is "/ redirects to github" "$CODE $(hdr location)" "302 https://github.com/tianon/dockerhub-public-proxy"
req $BASE/v2/;               is "/v2/ body" "$(cat $T/body)" "{}"; is "/v2/ cache-control" "$(hdr cache-control)" "public, max-age=86400, stale-while-revalidate=86400, stale-if-error=86400"
curl -s $A/expire; curl -s $A/reset

# tag -> digest redirect, token fetched exactly once for 3 requests on the same repo
R=$BASE/v2/library/hello/manifests
req $R/latest;               is "tag GET is 302" "$CODE" 302
LOC=$(hdr location); DIG=${LOC##*/}
is "tag GET Location is relative digest URL" "$LOC" "/v2/library/hello/manifests/$DIG"
is "tag GET cache-control" "$(hdr cache-control)" "no-cache"
is "tag GET content-length" "$(hdr content-length)" "0"
is "tag GET has Docker-Content-Digest" "$(hdr docker-content-digest)" "$DIG"
req -I $R/latest;            is "tag HEAD is 302" "$CODE $(hdr location)" "302 $LOC"
req $R/1.2.3-rc_1;           is "another tag (same repo) 302" "$CODE" 302
is "one token fetch for same repo" "$(ntok)" 1

# digest GET/HEAD
req $BASE$LOC;               is "digest GET 200" "$CODE" 200
is "digest GET cache-control" "$(hdr cache-control)" "public, max-age=31536000"
is "digest body hashes to digest" "sha256:$(sha256sum <$T/body | cut -d' ' -f1)" "$DIG"
is "digest GET content-length matches body" "$(hdr content-length)" "$(wc -c <$T/body)"
req -I $BASE$LOC;            is "digest HEAD 200" "$CODE $(hdr cache-control)" "200 public, max-age=31536000"
is "digest HEAD has content-length" "$([ -n "$(hdr content-length)" ] && echo y)" y

# blobs: 307 passthrough, not followed
req $BASE/v2/library/hello/blobs/sha256:0123456789abcdef; is "blob 307" "$CODE" 307
is "blob location passthrough" "$(hdr location)" "http://cdn.invalid/library/hello/sha256:0123456789abcdef?sig=abc"
is "blob cache-control (other 3xx)" "$(hdr cache-control)" "public, max-age=1800"
req $BASE/v2/library/hello/blobs/uploads;     is "non-digest path is no-cache" "$(hdr cache-control)" "no-cache"

# errors
req $R/missing;              is "missing tag 404" "$CODE" 404
is "missing tag cache-control" "$(hdr cache-control)" "no-cache"
is "missing tag empty body" "$(wc -c <$T/body)" 0
is "missing tag content-length 0" "$(hdr content-length)" 0
req $BASE/v2/library/hello/manifests/sha256:$(printf 'f%.0s' {1..64}); is "unknown digest 404" "$CODE $(hdr cache-control)" "404 no-cache"
req $BASE/v2/ratelimit/test/manifests/latest;  is "tag 429 passthrough" "$CODE" 429
req $BASE/v2/ratelimit/test/manifests/sha256:$(printf 'a%.0s' {1..64}); is "digest 429 passthrough" "$CODE $(hdr cache-control)" "429 no-cache"
is "429 retry-after passthrough" "$(hdr retry-after)" 60

# client headers must not leak upstream, and our fixed Accept is used
curl -s $A/reset
req -H 'Authorization: Bearer evil' -H 'Cookie: secret=1' -H 'Accept: application/json' -H 'User-Agent: curl-evil' $BASE/v2/library/hello/manifests/sha256:$(printf 'a%.0s' {1..64}) 
S=$(curl -s $A/stats | jq -c '.registry[-1]')
is "upstream Authorization is ours" "$(jq -r '.auth|startswith("Bearer ey")' <<<"$S")" true
is "upstream Accept is ours" "$(jq -r '.accept|startswith("application/vnd.docker.distribution.manifest.list.v2+json")' <<<"$S")" true
is "upstream UA is ours" "$(jq -r .ua <<<"$S")" "https://github.com/tianon/dockerhub-public-proxy"
# ... and that goes for the token service too (a subrequest shares the client's headers, so this is easy to get wrong)
req -H 'Authorization: Basic ZXZpbDpldmls' -H 'Cookie: secret=1' $BASE/v2/leak$RANDOM/cold/manifests/latest
S=$(curl -s $A/stats | jq -c '.token[-1]')
is "token request has no Authorization (no credentials configured)" "$(jq -r .auth <<<"$S")" ""
is "token request has no Cookie" "$(jq -r .cookie <<<"$S")" ""
is "token request UA is ours" "$(jq -r .ua <<<"$S")" "https://github.com/tianon/dockerhub-public-proxy"

# token expiry mid-flight: mock revokes all tokens; proxy must refresh+retry transparently
curl -s $A/expire; curl -s $A/reset
req $BASE/v2/library/hello/manifests/sha256:$(printf 'f%.0s' {1..64}); is "after revoke: digest request still answered (404 from upstream, not 401)" "$CODE" 404
is "after revoke: a new token was fetched" "$(ntok)" 1
curl -s $A/expire; curl -s $A/reset
req $R/latest;               is "after revoke: tag request still 302" "$CODE" 302

# input hygiene
curl -s $A/reset
req "$BASE/v2/a%26scope=x/b/manifests/latest";     is "encoded & in repo rejected" "$CODE" 404
req "$BASE/v2/library/hello/manifests/lat%3Fx=1";  is "encoded ? in tag rejected" "$CODE" 404
is "no upstream traffic for rejected requests" "$(nreg)/$(ntok)" "0/0"
req -X POST $BASE/v2/library/hello/manifests/latest; is "POST rejected" "$CODE" 405

tap_done
