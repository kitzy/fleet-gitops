#!/usr/bin/env bash
# Keeps a manual label on the Android hosts where an app is ready, so a profile that references the
# app can be scoped to that label and only reaches a host after the app does.
#
# Workaround for https://github.com/fleetdm/fleet/issues/56931. The app must be installed during
# setup experience: Fleet never reports a self-service-only app as installed.
#
#   Adds:    enrolled hosts where Fleet shows the app as installed in the current enrollment.
#   Removes: hosts with MDM off, and hosts that enrolled in the last day and don't have the app yet.
#            Fleet keeps manual labels when a host re-enrolls, so without this a re-enrolled host
#            could get the profile before the app, which is the bug this works around. Fleet 4.93 and
#            earlier keep the first enrollment date, so there this only catches unenrolled hosts.
#
# Hosts that enrolled more than a day ago keep the label even if the app goes back to pending,
# which happens when its managed configuration changes.
#
# Usage: sync-android-app-label.sh
#   FLEET_URL, FLEET_API_TOKEN  Required. The token's user needs the Technician role or higher on
#                               the fleet. The GitOps role can't list hosts.
#   FLEET_NAME                  Required. The fleet to sync.
#   LABEL                       Required. An existing manual label.
#   APP_ID                      Required. The app's package name, such as com.android.chrome.
#   DRY_RUN                     Set to 1 to print changes without making them.
# Prints host IDs only, because this repo's workflow logs are public.
set -euo pipefail

: "${FLEET_URL:?}" "${FLEET_API_TOKEN:?}" "${FLEET_NAME:?}" "${LABEL:?}" "${APP_ID:?}"
PER_PAGE=100

# api METHOD PATH [curl args...]
api() {
  local method="$1" path="$2"
  shift 2
  curl --fail --silent --show-error --max-time 60 --request "$method" \
    --header "Authorization: Bearer $FLEET_API_TOKEN" "$@" "${FLEET_URL%/}/api/v1/fleet/$path"
}

# find_id DESCRIPTION JQ_FILTER JSON: prints the ID, or exits if there isn't one.
find_id() {
  local id
  id="$(jq --raw-output --arg name "$FLEET_NAME" --arg label "$LABEL" --arg app "$APP_ID" "first($2) // empty" <<<"$3")"
  [[ -n "$id" ]] || { echo "$1 not found" >&2; return 1; }
  echo "$id"
}

# list_hosts PATH_WITH_QUERY: prints one compact JSON object per host, from every page. Fails if a
# request fails, so an error is never mistaken for an empty list.
list_hosts() {
  local page=0 hosts
  while :; do
    hosts="$(api GET "$1&per_page=$PER_PAGE&page=$page" | jq --compact-output \
      '.hosts[]? | {id, enrolled_at: .last_enrolled_at, mdm: .mdm.enrollment_status}')" || return 1
    [[ -n "$hosts" ]] || return 0
    printf '%s\n' "$hosts"
    (($(wc -l <<<"$hosts") == PER_PAGE)) || return 0
    page=$((page + 1))
  done
}

fleets="$(api GET "fleets?per_page=1000")"
fleet_id="$(find_id "Fleet '$FLEET_NAME'" '.fleets[] | select(.name == $name) | .id' "$fleets")"
labels="$(api GET "labels/summary")"
label_id="$(find_id "Label '$LABEL'" '.labels[] | select(.name == $label) | .id' "$labels")"
titles="$(api GET "software/titles?fleet_id=$fleet_id&platform=android&available_for_install=true&per_page=1000")"
title_id="$(find_id "App '$APP_ID'" '.software_titles[] | select(.application_id == $app) | .id' "$titles")"

installed="$(list_hosts "hosts?fleet_id=$fleet_id&software_title_id=$title_id&software_status=installed&mdm_enrollment_status=enrolled")"
labeled="$(list_hosts "labels/$label_id/hosts?fleet_id=$fleet_id")"

day_ago="$(jq --null-input --raw-output 'now - 86400 | todate')"

# After a re-enrollment, Fleet can still report the previous enrollment's install. Compare the times
# for hosts that enrolled in the last day.
ready=""
while IFS=$'\t' read -r id enrolled_at; do
  [[ -n "$id" ]] || continue
  if [[ "$enrolled_at" > "$day_ago" ]]; then
    installed_at="$(api GET "hosts/$id/software?available_for_install=true&per_page=1000" | jq --raw-output \
      --argjson title "$title_id" 'first(.software[] | select(.id == $title) | .app_store_app.last_install.installed_at) // "" | sub("\\.[0-9]+"; "")')"
    [[ ! "$installed_at" < "$enrolled_at" ]] || continue
  fi
  ready+="$id"$'\n'
done < <(jq --raw-output '[.id, (.enrolled_at | sub("\\.[0-9]+"; ""))] | @tsv' <<<"$installed")

ready="$(jq --compact-output --slurp . <<<"$ready")"
plan="$(jq --null-input --raw-output --argjson ready "$ready" --arg day_ago "$day_ago" \
  --slurpfile labeled <(printf '%s' "$labeled") '
  ($ready - ($labeled | map(.id)) | .[] | "POST \(.)"),
  ($labeled[] | select(.id as $id | $ready | index($id) | not)
    | select(.mdm == "Off" or .mdm == null or .enrolled_at > $day_ago) | "DELETE \(.id)")')"

body="$(jq --null-input --arg label "$LABEL" '{labels: [$label]}')"
while read -r method id; do
  [[ -n "$id" ]] || continue
  [[ "$method" == POST ]] && change="add to" || change="remove from"
  echo "Host $id: $change '$LABEL'${DRY_RUN:+ (dry run)}"
  [[ -n "${DRY_RUN:-}" ]] || api "$method" "hosts/$id/labels" --json "$body" >/dev/null
done <<<"$plan"
echo "Checked $(jq length <<<"$ready") ready and $(grep -c . <<<"$labeled" || true) labeled hosts"
