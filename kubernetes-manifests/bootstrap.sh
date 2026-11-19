#!/bin/sh
# bootstrap.sh: keeps the lab's demo prerequisites in place next to zeus.
#
# zeus holds every dataset in memory, so a zeus restart forgets the demo
# dataset. This script runs as the `bootstrap` container in the zeus pod and,
# every INTERVAL_S seconds, makes sure that:
#
#   1. zeus has a dataset named DATASET_NAME with rows in it. An empty shell of
#      that name is deleted and re-created; a missing one is created and filled
#      from `gen-dataset -users DATASET_USERS`.
#   2. manteion has a workflow WORKFLOW_ID (skipped when MANTEION_URL is empty),
#      built from WORKFLOW_FILE with base_url and think_scale overridden.
#
# The workflow step is create-if-absent only: once the workflow exists this
# script never changes it. To roll out a changed DSL, PUT it to
# $MANTEION_URL/api/v1/workflows/$WORKFLOW_ID by hand.
#
# With ONESHOT=1 it runs one pass and exits 0 only if every item it ensures is
# ready (1 otherwise). Written for POSIX sh (busybox ash); needs curl and jq.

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

TMP_BODY=${TMPDIR:-/tmp}/bootstrap.$$.body
trap 'rm -f "$TMP_BODY"' EXIT

# Last reported state, so the loop logs "ready" when something changes rather
# than on every pass.
LAST_DATASET_ID=
WORKFLOW_REPORTED=0

log() { echo "bootstrap: $*"; }

delete_dataset() {
	curl -fsS -o /dev/null -X DELETE "$ZEUS_URL/api/v1/datasets/$1" ||
		log "dataset $DATASET_NAME: delete of $1 failed"
}

dataset_ready() {
	if [ "$1" != "$LAST_DATASET_ID" ]; then
		log "dataset $DATASET_NAME ready id=$1"
		LAST_DATASET_ID=$1
	fi
}

ensure_dataset() {
	list=$(curl -fsS "$ZEUS_URL/api/v1/datasets") || {
		log "dataset $DATASET_NAME: listing datasets failed"
		return 1
	}
	matches=$(printf '%s' "$list" | jq -c --arg n "$DATASET_NAME" \
		'[.datasets[] | select(.name == $n) | {id, size_bytes}]') || {
		log "dataset $DATASET_NAME: unreadable dataset list"
		return 1
	}

	id=$(printf '%s' "$matches" | jq -r '[.[] | select(.size_bytes > 0)][0].id // empty')
	if [ -n "$id" ]; then
		dataset_ready "$id"
		return 0
	fi

	# Only empty shells (or nothing) carry the name: clear them, then create.
	for id in $(printf '%s' "$matches" | jq -r '.[].id'); do
		log "dataset $DATASET_NAME: deleting empty shell id=$id"
		delete_dataset "$id"
	done

	body=$(jq -nc --arg n "$DATASET_NAME" --argjson ttl "$DATASET_TTL_S" \
		'{name: $n, source: "upload", ttl_s: $ttl}')
	created=$(curl -fsS -H 'Content-Type: application/json' -d "$body" \
		"$ZEUS_URL/api/v1/datasets") || {
		log "dataset $DATASET_NAME: create failed"
		return 1
	}
	id=$(printf '%s' "$created" | jq -r '.id // empty')
	if [ -z "$id" ]; then
		log "dataset $DATASET_NAME: create returned no id: $created"
		return 1
	fi

	uploaded=$(gen-dataset -users "$DATASET_USERS" |
		curl -fsS --data-binary @- -H 'Content-Type: application/x-ndjson' \
			"$ZEUS_URL/api/v1/datasets/$id/upload") || uploaded=
	total=$(printf '%s' "$uploaded" | jq -r '.total // 0' 2>/dev/null) || total=0
	case $total in '' | *[!0-9]*) total=0 ;; esac
	if [ "$total" -gt 0 ]; then
		dataset_ready "$id"
		return 0
	fi
	log "dataset $DATASET_NAME: upload into id=$id took no rows: $uploaded"
	delete_dataset "$id"
	return 1
}

workflow_ready() {
	if [ "$WORKFLOW_REPORTED" != 1 ]; then
		log "workflow $WORKFLOW_ID ready"
		WORKFLOW_REPORTED=1
	fi
}

ensure_workflow() {
	code=$(curl -sS -o "$TMP_BODY" -w '%{http_code}' \
		"$MANTEION_URL/api/v1/workflows/$WORKFLOW_ID") || code=000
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
	code=$(printf '%s' "$body" | curl -sS -o "$TMP_BODY" -w '%{http_code}' \
		-H 'Content-Type: application/json' --data-binary @- \
		"$MANTEION_URL/api/v1/workflows") || code=000
	case $code in
	201 | 409)
		workflow_ready
		return 0
		;;
	esac
	log "workflow $WORKFLOW_ID: create answered $code: $(cat "$TMP_BODY" 2>/dev/null)"
	return 1
}

run_pass() {
	if ! curl -fsS -o /dev/null "$ZEUS_URL/api/v1/status"; then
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
	sleep "$INTERVAL_S"
done
