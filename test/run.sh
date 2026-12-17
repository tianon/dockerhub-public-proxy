#!/usr/bin/env bash
set -Eeuo pipefail

# Runs inside the image (docker run --rm IMAGE dockerhub-public-proxy-test): starts a mock Docker Hub (registry and token service) and then starts the real, as-shipped nginx through the image's own entrypoint (so the templates get rendered exactly like they do in real use), pointed at the mock, and runs the other scripts in this directory against it.
#
# LIVE=1 (docker run --rm -e LIVE=1 ...) adds a short smoke test against the real Docker Hub too, and LIVE=only runs just that.
# That smoke test uses DOCKERHUB_PUBLIC_PROXY_CREDENTIALS (docker run --rm -e DOCKERHUB_PUBLIC_PROXY_CREDENTIALS ...) if it is set, and then also checks that Docker Hub really did see those credentials.

here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" # (it is usually run via the symlink in /usr/local/bin)

# (the real thing, if the environment has it, must not leak into the mock tests, and the mock would see it, so only the live smoke test gets it)
live_credentials="${DOCKERHUB_PUBLIC_PROXY_CREDENTIALS:-}"
unset DOCKERHUB_PUBLIC_PROXY_CREDENTIALS

admin=http://127.0.0.1:19003
base=http://127.0.0.1:19080
pidfile=/run/nginx.pid
log="$(mktemp)"

stop_nginx() {
	[ -f "$pidfile" ] || return 0
	nginx -s quit
	for _ in $(seq 100); do [ -f "$pidfile" ] || return 0; sleep 0.1; done
	return 1
}
cleanup() {
	set +e
	stop_nginx
	[ -z "${mock:-}" ] || kill "$mock"
	rm -f "$log"
}
trap cleanup EXIT

"$here/mock" &
mock=$!
for _ in $(seq 50); do curl -fs "$admin/reset" > /dev/null 2>&1 && break; sleep 0.1; done

# start_nginx mock|live [VAR=value ...]
start_nginx() {
	local upstream="$1"; shift
	local env=( "DOCKERHUB_PUBLIC_PROXY_LISTEN=${base#http://}" )
	if [ "$upstream" = mock ]; then
		env+=( DOCKERHUB_PUBLIC_PROXY_REGISTRY=http://127.0.0.1:19001 DOCKERHUB_PUBLIC_PROXY_AUTH=http://127.0.0.1:19002 )
	fi
	stop_nginx
	# (the entrypoint renders the templates and then execs nginx, which forks into the background because there is no "daemon off;" here; it must not inherit our stdout)
	if ! env "${env[@]}" "$@" /docker-entrypoint.sh nginx > "$log" 2>&1; then
		cat "$log" >&2
		return 1
	fi
	for _ in $(seq 100); do curl -fs "$base/v2/" > /dev/null 2>&1 && return 0; sleep 0.1; done
	echo >&2 'nginx did not come up'
	cat "$log" >&2
	return 1
}

# the output is TAP (https://testanything.org/): one subtest per script, each of which is TAP itself
phases=0
failed=0
subtest() {
	local name="$1"; shift
	phases=$(( phases + 1 ))
	echo "# Subtest: $name"
	# (with pipefail, the status of this pipeline is the script's own)
	if "$@" | sed 's/^/    /'; then
		echo "ok $phases - $name"
	else
		failed=$(( failed + 1 ))
		echo "not ok $phases - $name"
	fi
}

echo 'TAP version 13'

if [ "${LIVE:-}" != only ]; then
	start_nginx mock
	subtest 'functional tests (as shipped)' "$here/test.sh" "$base" "$admin"

	# a blocked worker has to be a blocked proxy for the concurrency tests to mean anything, so exactly one
	sed -i 's/^worker_processes .*/worker_processes 1;/' /etc/nginx/nginx.conf

	start_nginx mock
	subtest 'concurrency tests (1 worker)' "$here/concurrency.sh" "$base" "$admin"

	start_nginx mock DOCKERHUB_PUBLIC_PROXY_CREDENTIALS=$'alice:pw one\nbob:pw:two' DOCKERHUB_PUBLIC_PROXY_USER_AGENT='custom-agent/1.0 (testing)'
	subtest 'credentials and a custom user agent' "$here/credentials.sh" "$base" "$admin" 'custom-agent/1.0 (testing)'
fi

if [ -n "${LIVE:-}" ]; then
	live_env=()
	usernames=()
	live='real Docker Hub, anonymous'
	if [ -n "$live_credentials" ]; then
		live='real Docker Hub, with credentials'
		live_env+=( "DOCKERHUB_PUBLIC_PROXY_CREDENTIALS=$live_credentials" )
		while IFS= read -r line; do
			[ -z "$line" ] || usernames+=( "${line%%:*}" )
		done <<<"$live_credentials"
	fi
	start_nginx live "${live_env[@]}"
	subtest "live smoke test ($live)" "$here/live.sh" "$base" "${usernames[@]}"
fi

echo "1..$phases"
[ "$failed" = 0 ]
