#!/usr/bin/env bash
# usage: live.sh <proxy-base-url> [username ...]     (a proxy pointed at the real Docker Hub; a smoke test for TLS verification, token JSON shape, and so on)
# if the proxy has credentials, the usernames of them are the rest of the arguments, and Docker Hub must say it saw one of them
B=$1 T=$(mktemp -d)
shift
trap 'rm -rf $T' EXIT
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/tap.sh"
hdr() { grep -i "^$1:" $T/hdr | head -1 | sed 's/^[^:]*: *//' | tr -d '\r'; }

code=$(curl -s -o /dev/null -D $T/hdr -w '%{http_code}' $B/v2/library/hello-world/manifests/latest)
is "tag redirects" "$code" 302
loc=$(hdr location); digest=${loc##*/}

# Docker Hub says who it thinks is pulling: the account, or (anonymously) an IP address
ratelimit_source=$(hdr docker-ratelimit-source)
if [ "$#" -gt 0 ]; then
	is "rate limit source is one of our credentials' accounts" "$(printf '%s\n' "$@" | grep -cFx -- "$ratelimit_source")" 1
else
	is "rate limit source is an IP address (anonymous)" "$(grep -cE '^[0-9a-fA-F:.]+$' <<<"$ratelimit_source")" 1
fi
is "tag redirect points at a digest" "$(grep -cE '^/v2/library/hello-world/manifests/sha256:[a-f0-9]{64}$' <<<"$loc")" 1

code=$(curl -s -o $T/body -D $T/hdr -w '%{http_code}' "$B$loc")
is "digest manifest" "$code" 200
is "digest manifest hashes to its digest" "sha256:$(sha256sum <$T/body | cut -d' ' -f1)" "$digest"
is "digest manifest cache-control" "$(hdr cache-control)" "public, max-age=31536000"

blob=$(jq -r '.manifests[0].digest' $T/body)
code=$(curl -s -o /dev/null -D $T/hdr -w '%{http_code}' $B/v2/library/hello-world/blobs/$blob)
is "blob redirects to the CDN" "$code" 307
is "blob redirect is not followed or rewritten" "$(hdr location | grep -c '^https://')" 1

code=$(curl -s -o /dev/null -D $T/hdr -w '%{http_code}' $B/v2/library/hello-world/manifests/this-tag-does-not-exist-zzz)
is "missing tag" "$code" 404

tap_done
