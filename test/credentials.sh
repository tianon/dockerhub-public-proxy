#!/usr/bin/env bash
# usage: credentials.sh <proxy-base-url> <mock-admin-url> <user-agent>
# (meant to be run against a proxy with DOCKERHUB_PUBLIC_PROXY_CREDENTIALS set to the two lines below, and DOCKERHUB_PUBLIC_PROXY_USER_AGENT set to the third argument)
B=$1 A=$2 UA=$3
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/tap.sh"

curl -s $A/delay?ms=0 >/dev/null; curl -s $A/reset >/dev/null

# every repository we have not seen before is a token request (which is the only time credentials are used)
n=30
for i in $(seq $n); do
	curl -s -o /dev/null $B/v2/creds$i/x/manifests/latest
done
stats=$(curl -s $A/stats)

is "one token request per repository" "$(jq '.token|length' <<<"$stats")" "$n"
is "every token request carries Basic credentials" "$(jq '[.token[] | select(.auth | startswith("Basic "))] | length' <<<"$stats")" "$n"

used=$(jq -r '.token[].auth | ltrimstr("Basic ")' <<<"$stats" | while read -r b; do base64 -d <<<"$b"; echo; done | sort | uniq -c | awk '{ $1 = ""; print }' | tr '\n' '|')
is "credentials in use (both, and only these two)" "$used" " alice:pw one| bob:pw:two|"

is "token requests have the configured User-Agent" "$(jq -r '[.token[].ua] | unique | join(",")' <<<"$stats")" "$UA"
is "registry requests have the configured User-Agent" "$(jq -r '[.registry[].ua] | unique | join(",")' <<<"$stats")" "$UA"
is "registry requests never carry the credentials" "$(jq '[.registry[] | select(.auth | startswith("Basic"))] | length' <<<"$stats")" 0

# and a revoked token (the retry path) still uses them
curl -s $A/expire >/dev/null; curl -s $A/reset >/dev/null
curl -s -o /dev/null $B/v2/creds1/x/manifests/latest
is "token refresh after a revoke carries credentials" "$(curl -s $A/stats | jq '[.token[] | select(.auth | startswith("Basic "))] | length')" 1

tap_done
