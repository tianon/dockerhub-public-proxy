# a minimal TAP (https://testanything.org/) producer, sourced by the other scripts in this directory
# (the plan goes last, which TAP allows, and the exit status of "tap_done" says whether everything passed)

tap_count=0
tap_failed=0

# ok DESCRIPTION CONDITION      passes if CONDITION is "1"
ok() {
	tap_count=$(( tap_count + 1 ))
	if [ "$2" = 1 ]; then
		echo "ok $tap_count - ${1//#/\\#}"
	else
		tap_failed=$(( tap_failed + 1 ))
		echo "not ok $tap_count - ${1//#/\\#}"
	fi
}

# is DESCRIPTION GOT WANT       passes if GOT is exactly WANT
is() {
	tap_count=$(( tap_count + 1 ))
	if [ "$2" = "$3" ]; then
		echo "ok $tap_count - ${1//#/\\#}"
	else
		tap_failed=$(( tap_failed + 1 ))
		echo "not ok $tap_count - ${1//#/\\#}"
		sed 's/^/# got:  /' <<<"$2"
		sed 's/^/# want: /' <<<"$3"
	fi
}

tap_done() {
	echo "1..$tap_count"
	[ "$tap_failed" = 0 ]
}
