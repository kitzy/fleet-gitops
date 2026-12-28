#!/usr/bin/env bash
# Records an Android enrollment for the test in fleets/android-testing.yml. Start it, then enroll the
# device. It waits for the next host to enroll in the fleet, then prints a line each time the host's
# MDM status, app install, label or a profile changes. Stop it with Ctrl-C.
#
# Run it on your computer, not in GitHub Actions: this repo's workflow logs are public, and profile
# errors can include device details.
#
# Usage: watch-android-host.sh
#   FLEET_URL, FLEET_API_TOKEN, FLEET_NAME, LABEL, APP_ID  Same as sync-android-app-label.sh.
#   INTERVAL                                               Seconds between checks. Default: 5.
set -euo pipefail

: "${FLEET_URL:?}" "${FLEET_API_TOKEN:?}" "${FLEET_NAME:?}" "${LABEL:?}" "${APP_ID:?}"
INTERVAL="${INTERVAL:-5}"

api() {
  curl --fail --silent --show-error --max-time 30 --header "Authorization: Bearer $FLEET_API_TOKEN" \
    "${FLEET_URL%/}/api/v1/fleet/$1"
}

started="$(jq --null-input --raw-output 'now | todate')"
fleet_id="$(api "fleets?per_page=1000" | jq --arg name "$FLEET_NAME" '.fleets[] | select(.name == $name) | .id')"
[[ -n "$fleet_id" ]] || { echo "Fleet '$FLEET_NAME' not found" >&2; exit 1; }

echo "Waiting for a host to enroll in $FLEET_NAME..."
host_id=""
while [[ -z "$host_id" ]]; do
  host_id="$(api "hosts?fleet_id=$fleet_id&per_page=100" | jq --raw-output --arg started "$started" \
    '[.hosts[]? | select(.platform == "android" and .last_enrolled_at > $started)] | max_by(.last_enrolled_at).id // empty')" || host_id=""
  [[ -n "$host_id" ]] || sleep "$INTERVAL"
done

previous=""
while :; do
  # Skip a check that fails, so a network error doesn't end the recording.
  if host="$(api "hosts/$host_id")" && software="$(api "hosts/$host_id/software?available_for_install=true&per_page=1000")"; then
    state="$(jq --raw-output --arg label "$LABEL" --arg app "$APP_ID" --argjson software "$software" '
      .host
      | "enrolled at: \(.last_enrolled_at)",
        "MDM: \(.mdm.enrollment_status)",
        "\($app): \(first($software.software[] | select(.app_store_app.app_store_id == $app) | .status) // "not requested")",
        "label \($label): \(if any(.labels[]; .name == $label) then "yes" else "no" end)",
        (.mdm.profiles // [] | sort_by(.name)[] | "profile \(.name): \(.operation_type) \(.status) \(.detail)")' <<<"$host")"
    enrolled="$(jq '.host.last_enrolled_at | sub("\\.[0-9]+"; "") | fromdate' <<<"$host")"
    while IFS= read -r line; do
      printf '%s  +%4ds  %s\n' "$(date +%H:%M:%S)" "$(($(date +%s) - enrolled))" "$line"
    done < <(comm -13 <(sort <<<"$previous") <(sort <<<"$state"))
    previous="$state"
  fi
  sleep "$INTERVAL"
done
