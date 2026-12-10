#!/bin/sh
# bootstrap.sh: keeps the lab's demo prerequisites in place next to zeus.
#
# zeus holds every dataset in memory, so a zeus restart forgets the demo
# dataset. This script runs as the `bootstrap` container in the zeus pod and,
# every INTERVAL_S seconds, makes sure that:
#
#   1. zeus has a dataset named DATASET_NAME with rows in it. An empty shell of
#      that name is deleted and re-created; a missing one is created and filled
#      from `gen-dataset -users DATASET_USERS`. An upload that reports errors or
#      whose generator failed is deleted, so the next pass starts over.
#   2. manteion has a workflow WORKFLOW_ID (skipped when MANTEION_URL is empty),
#      built from WORKFLOW_FILE with base_url and think_scale overridden.
#
# The workflow step is create-if-absent only: once the workflow exists this
# script never changes it. To roll out a changed DSL, PUT it to
# $MANTEION_URL/api/v1/workflows/$WORKFLOW_ID by hand.
#
# Every request is time-bound, so a peer that accepts and never answers fails
# the pass with a log line instead of stalling it.
#
# With ONESHOT=1 it runs one pass and exits 0 only if every item it ensures is
# ready (1 otherwise). SIGTERM and SIGINT end it at once with status 0.
# Written for POSIX sh (busybox ash); needs curl and jq.

set -u

ZEUS_URL=${ZEUS_URL:-http://127.0.0.1:8080}
MANTEION_URL=${MANTEION_URL:-}
DATASET_NAME=${DATASET_NAME:-demo-products}
DATASET_USERS=${DATASET_USERS:-50}
DATASET_TTL_S=${DATASET_TTL_S:-31536000}
WORKFLOW_ID=${WORKFLOW_ID:-demo-browse}
WORKFLOW_FILE=${WORKFLOW_FILE:-/k6/flows/online-boutique/browse.json}
WORKFLOW_BASE_URL=${WORKFLOW_BASE_URL:-http://frontend:80}
WORKFLOW_THINK_SCALE=${WORKFLOW_THINK_SCALE:-0.25}
INTERVAL_S=${INTERVAL_S:-30}
ONESHOT=${ONESHOT:-0}

# Shared by every curl call (word-split on purpose). The upload appends a
# longer --max-time; curl uses the last one given.
CURL_TIMEOUTS="--connect-timeout 5 --max-time 30"
UPLOAD_MAX_TIME=60

TMP_BODY=${TMPDIR:-/tmp}/bootstrap.$$.body
TMP_ROWS=${TMPDIR:-/tmp}/bootstrap.$$.ndjson
SLEEP_PID=
trap 'rm -f "$TMP_BODY" "$TMP_ROWS"' EXIT
trap '[ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null; exit 0' TERM INT

# Last reported state, so the loop logs "ready" when something changes rather
# than on every pass.
LAST_DATASET_ID=
WORKFLOW_REPORTED=0

log() { echo "bootstrap: $*"; }

delete_dataset() {
	# shellcheck disable=SC2086
	curl $CURL_TIMEOUTS -fsS -o /dev/null -X DELETE "$ZEUS_URL/api/v1/datasets/$1" ||
		log "dataset $DATASET_NAME: delete of $1 failed"
}

dataset_ready() {
	if [ "$1" != "$LAST_DATASET_ID" ]; then
		log "dataset $DATASET_NAME ready id=$1"
		LAST_DATASET_ID=$1
	fi
}

# shellcheck disable=SC2086
ensure_dataset() {
	list=$(curl $CURL_TIMEOUTS -fsS "$ZEUS_URL/api/v1/datasets") || {
		log "dataset $DATASET_NAME: listing datasets failed"
		return 1
	}
	matches=$(printf '%s' "$list" | jq -c --arg n "$DATASET_NAME" \
		'[.datasets[] | select(.name == $n) | {id, size_bytes}]') || {
		log "dataset $DATASET_NAME: unreadable dataset list"
		return 1
	}

	# Keep the first dataset with rows; any further one with rows is a
	# duplicate and goes.
	full=$(printf '%s' "$matches" | jq -r '.[] | select(.size_bytes > 0) | .id')
	if [ -n "$full" ]; then
		keep=
		for id in $full; do
			if [ -z "$keep" ]; then
				keep=$id
			else
				log "dataset $DATASET_NAME: deleting duplicate id=$id (keeping id=$keep)"
				delete_dataset "$id"
			fi
		done
		dataset_ready "$keep"
		return 0
	fi

	# Only empty shells (or nothing) carry the name: clear them, then create.
	for id in $(printf '%s' "$matches" | jq -r '.[].id'); do
		log "dataset $DATASET_NAME: deleting empty shell id=$id"
		delete_dataset "$id"
	done
	LAST_DATASET_ID=

	body=$(jq -nc --arg n "$DATASET_NAME" --argjson ttl "$DATASET_TTL_S" \
		'{name: $n, source: "upload", ttl_s: $ttl}')
	created=$(curl $CURL_TIMEOUTS -fsS -H 'Content-Type: application/json' -d "$body" \
		"$ZEUS_URL/api/v1/datasets") || {
		log "dataset $DATASET_NAME: create failed"
		return 1
	}
	id=$(printf '%s' "$created" | jq -r '.id // empty')
	if [ -z "$id" ]; then
		log "dataset $DATASET_NAME: create returned no id: $created"
		return 1
	fi

	# Generate to a file first so a generator failure is seen, not hidden
	# behind the pipeline's curl status.
	if ! gen-dataset -users "$DATASET_USERS" >"$TMP_ROWS"; then
		log "dataset $DATASET_NAME: gen-dataset failed; deleting id=$id"
		delete_dataset "$id"
		return 1
	fi
	uploaded=$(curl $CURL_TIMEOUTS --max-time "$UPLOAD_MAX_TIME" -fsS \
		--data-binary "@$TMP_ROWS" -H 'Content-Type: application/x-ndjson' \
		"$ZEUS_URL/api/v1/datasets/$id/upload") || uploaded=
	rm -f "$TMP_ROWS"
	verdict=$(printf '%s' "$uploaded" | jq -r '
		if (.errors // [] | length) > 0 then "errors"
		elif (.total // 0) > 0 then "ok"
		else "empty" end' 2>/dev/null) || verdict=unreadable
	[ -n "$uploaded" ] || verdict="no response"
	if [ "$verdict" = ok ]; then
		dataset_ready "$id"
		return 0
	fi
	log "dataset $DATASET_NAME: upload into id=$id failed ($verdict): $uploaded"
	delete_dataset "$id"
	return 1
}

workflow_ready() {
	if [ "$WORKFLOW_REPORTED" != 1 ]; then
		log "workflow $WORKFLOW_ID ready"
		WORKFLOW_REPORTED=1
	fi
}

# get_workflow prints the HTTP status of GET /workflows/$WORKFLOW_ID (000 when
# the request itself failed).
get_workflow() {
	# shellcheck disable=SC2086
	status=$(curl $CURL_TIMEOUTS -sS -o "$TMP_BODY" -w '%{http_code}' \
		"$MANTEION_URL/api/v1/workflows/$WORKFLOW_ID") || status=000
	echo "$status"
}

ensure_workflow() {
	code=$(get_workflow)
	case $code in
	200)
		workflow_ready
		return 0
		;;
	404) ;;
	*)
		WORKFLOW_REPORTED=0
		log "workflow $WORKFLOW_ID: GET answered $code"
		return 1
		;;
	esac

	WORKFLOW_REPORTED=0
	body=$(jq -c --arg id "$WORKFLOW_ID" --arg base "$WORKFLOW_BASE_URL" \
		--argjson ts "$WORKFLOW_THINK_SCALE" \
		'{id:$id, name:$id, dsl:(. + {base_url:$base, think_scale:$ts})}' \
		"$WORKFLOW_FILE") || {
		log "workflow $WORKFLOW_ID: cannot build the body from $WORKFLOW_FILE"
		return 1
	}
	# shellcheck disable=SC2086
	code=$(printf '%s' "$body" | curl $CURL_TIMEOUTS -sS -o "$TMP_BODY" \
		-w '%{http_code}' -H 'Content-Type: application/json' --data-binary @- \
		"$MANTEION_URL/api/v1/workflows") || code=000
	case $code in
	201)
		workflow_ready
		return 0
		;;
	409)
		# 409 means the name is taken; only a workflow under our id counts.
		code=$(get_workflow)
		if [ "$code" = 200 ]; then
			workflow_ready
			return 0
		fi
		log "workflow $WORKFLOW_ID: id $WORKFLOW_ID is missing although the name is taken (GET answered $code)"
		return 1
		;;
	esac
	log "workflow $WORKFLOW_ID: create answered $code: $(cat "$TMP_BODY" 2>/dev/null)"
	return 1
}

run_pass() {
	# shellcheck disable=SC2086
	if ! curl $CURL_TIMEOUTS -fsS -o /dev/null "$ZEUS_URL/api/v1/status"; then
		log "zeus at $ZEUS_URL is not answering; retrying next pass"
		LAST_DATASET_ID=
		return 1
	fi
	rc=0
	ensure_dataset || rc=1
	if [ -n "$MANTEION_URL" ]; then
		ensure_workflow || rc=1
	fi
	return $rc
}

if [ "$ONESHOT" = 1 ]; then
	run_pass
	exit $?
fi

while :; do
	run_pass || true
	# Backgrounded and waited on, so a TERM interrupts the sleep at once.
	sleep "$INTERVAL_S" &
	SLEEP_PID=$!
	wait "$SLEEP_PID"
	SLEEP_PID=
done
