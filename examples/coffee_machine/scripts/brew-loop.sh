#!/usr/bin/env bash
# Drive the coffee-brewer simulator through a continuous run of brews so the
# anomaly detector has varying, normal data to learn from.
#
# Each cycle waits for the machine to be READY, fires one brew whose type and
# volume are chosen at random, confirms the brew actually started, then pauses
# for a random dwell before the next one. The dwell is deliberately not
# constant and volumes vary: the detector is looking for variation, and a
# perfectly periodic loop would look as flat as a machine sitting idle. The
# tank is topped up via /refill when it runs low so a long run does not end in
# an empty-tank fault.
#
# Requires the backend to be running (see run.sh) and jq + curl.
#
# Usage:
#   ./brew-loop.sh [--url URL] [--count N] [--min-dwell S] [--max-dwell S]
#
#   --url        backend base URL            (default: http://localhost:9080)
#   --count      brews to make, 0 = forever  (default: 0)
#   --min-dwell  shortest gap between brews  (default: 3)
#   --max-dwell  longest base gap            (default: 12)
set -euo pipefail

URL="http://localhost:9080"
COUNT=0
MIN_DWELL=3
MAX_DWELL=12

# Percent chance that a dwell gets an extra long pause, so the gaps between
# brews have a wide spread rather than a uniform band.
LONG_PAUSE_PERCENT=8
POLL_INTERVAL=0.5
READY_TIMEOUT=300
ACCEPT_TIMEOUT=10
REFILL_BELOW=0.15

usage() {
	cat <<'EOF'
Usage: ./brew-loop.sh [--url URL] [--count N] [--min-dwell S] [--max-dwell S]

  --url        backend base URL            (default: http://localhost:9080)
  --count      brews to make, 0 = forever  (default: 0)
  --min-dwell  shortest gap between brews  (default: 3)
  --max-dwell  longest base gap            (default: 12)
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	--url) URL="${2%/}"; shift 2 ;;
	--count) COUNT="$2"; shift 2 ;;
	--min-dwell) MIN_DWELL="$2"; shift 2 ;;
	--max-dwell) MAX_DWELL="$2"; shift 2 ;;
	-h | --help)
		usage
		exit 0
		;;
	*)
		echo "unknown argument: $1" >&2
		usage >&2
		exit 2
		;;
	esac
done

if [ "$MIN_DWELL" -gt "$MAX_DWELL" ]; then
	echo "--min-dwell must not exceed --max-dwell" >&2
	exit 2
fi

# get_state prints the machine state, or fails if the backend is unreachable.
get_state() {
	curl -fsS "$URL/state" | jq -r '.state'
}

# post sends an optional JSON body and prints the HTTP status code. It never
# fails the caller on a 4xx/5xx: the callers decide what to do with the code.
post() {
	local path="$1"
	if [ "$#" -gt 1 ]; then
		curl -sS -X POST "$URL$path" -H 'Content-Type: application/json' \
			--data "$2" -o /dev/null -w '%{http_code}'
	else
		curl -sS -X POST "$URL$path" -o /dev/null -w '%{http_code}'
	fi
}

tank_low() {
	curl -fsS "$URL/state" | jq -e ".water_tank < $REFILL_BELOW" >/dev/null 2>&1
}

# wait_ready blocks until the machine reads READY, recovering from an
# empty-tank ERROR (refill, then the reset "stop" provides) on the way.
wait_ready() {
	local deadline=$((SECONDS + READY_TIMEOUT))
	local state
	while :; do
		if ! state="$(get_state)"; then
			echo "cannot reach $URL/state" >&2
			exit 1
		fi
		case "$state" in
		READY)
			if tank_low; then
				# Topping up while idle keeps the change out of a brew's
				# sensor trace, and a refill itself is normal upkeep.
				echo "  water tank low; refilling"
				post /refill >/dev/null
			fi
			return 0
			;;
		ERROR)
			echo "  machine in ERROR; refilling and resetting"
			post /refill >/dev/null
			post /stop >/dev/null
			;;
		esac
		if [ "$SECONDS" -ge "$deadline" ]; then
			echo "timed out after ${READY_TIMEOUT}s waiting for READY (last state: $state)" >&2
			exit 1
		fi
		sleep "$POLL_INTERVAL"
	done
}

# wait_brewing returns as soon as the machine leaves READY for a brewing state.
# The simulator answers 202 to a brew it then drops (it only brews from READY),
# so the caller must see the transition rather than trust the status code.
wait_brewing() {
	local deadline=$((SECONDS + ACCEPT_TIMEOUT))
	local state
	while :; do
		if ! state="$(get_state)"; then
			return 1
		fi
		case "$state" in
		BREWING_ESPRESSO | BREWING_AMERICANO | STEAMING) return 0 ;;
		ERROR) return 1 ;;
		esac
		if [ "$SECONDS" -ge "$deadline" ]; then
			return 1
		fi
		sleep "$POLL_INTERVAL"
	done
}

# start_brew picks a random drink and volume, fires it, and confirms it began.
start_brew() {
	local roll=$((RANDOM % 100))
	local payload code
	if [ "$roll" -lt 60 ]; then
		local vol=$((25 + RANDOM % 21)) # 25..45 ml
		payload=$(printf '{"type":"espresso","volume_ml":%d}' "$vol")
		echo "  brewing espresso (${vol} ml)"
	elif [ "$roll" -lt 90 ]; then
		local total=$((150 + RANDOM % 111)) # 150..260 ml
		payload=$(printf '{"type":"americano","total_ml":%d}' "$total")
		echo "  brewing americano (${total} ml)"
	else
		payload='{"type":"steam"}'
		echo "  steaming"
	fi

	local attempts=0
	while :; do
		code="$(post /brew "$payload")"
		if [ "$code" = "202" ]; then
			break
		fi
		attempts=$((attempts + 1))
		if [ "$code" != "429" ] || [ "$attempts" -ge 3 ]; then
			echo "  brew rejected (HTTP $code)" >&2
			return 1
		fi
		echo "  command queue full; retrying"
		sleep 1
	done

	if ! wait_brewing; then
		# A dropped command is the common cause and the machine is still
		# READY, so let the caller's next cycle try again.
		echo "  brew did not start" >&2
		return 1
	fi
	return 0
}

random_dwell() {
	local span=$((MAX_DWELL - MIN_DWELL + 1))
	local dwell=$((MIN_DWELL + RANDOM % span))
	if [ $((RANDOM % 100)) -lt "$LONG_PAUSE_PERCENT" ]; then
		dwell=$((dwell + 15 + RANDOM % 31)) # occasional +15..45s
	fi
	printf '%s' "$dwell"
}

target="until Ctrl-C"
if [ "$COUNT" -gt 0 ]; then
	target="$COUNT brews"
fi
echo "Brew loop against $URL: $target, dwell ${MIN_DWELL}-${MAX_DWELL}s"

brew_n=0
while :; do
	if [ "$COUNT" -gt 0 ] && [ "$brew_n" -ge "$COUNT" ]; then
		break
	fi

	wait_ready

	if ! start_brew; then
		echo "  retrying after a short pause"
		sleep 2
		continue
	fi
	brew_n=$((brew_n + 1))
	echo "  brew $brew_n started"

	dwell="$(random_dwell)"
	echo "  waiting ${dwell}s"
	sleep "$dwell"
done

echo "Done: $brew_n brew(s)."
