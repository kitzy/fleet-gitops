#!/usr/bin/env bash
# Pins the macOS and Windows fleetctl packages to the Fleet server's version.
#
# For each platform, updates the package URL + SHA-256 in software/fleetctl.package.yml and the
# version in policies/<platform>-fleetctl.policies.yml, together.
#
# Usage: bump-fleetctl.sh [VERSION]
#   With no VERSION, reads it from $FLEET_URL/api/v1/fleet/version using $FLEET_API_TOKEN.
# Prints the new version on the last line of stdout when it changed; prints nothing and exits 0
# when the files are already current.
set -euo pipefail

# platform:release asset suffix
TARGETS=(macos:mac.pkg windows:windows_amd64.msi)

version="${1:-}"
if [[ -z "$version" ]]; then
  : "${FLEET_URL:?FLEET_URL is required when no version is given}"
  : "${FLEET_API_TOKEN:?FLEET_API_TOKEN is required when no version is given}"
  version="$(curl --fail --silent --show-error "$FLEET_URL/api/v1/fleet/version" \
    --header "Authorization: Bearer $FLEET_API_TOKEN" | jq --raw-output '.version')"
fi

# Release builds only (4.95.0). Refuse anything else (e.g. a -rc or a dev build) rather than
# pin a package that doesn't exist.
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Refusing to pin fleetctl to non-release version '$version'" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Download everything first, so a missing asset leaves all files untouched.
changed=()
for target in "${TARGETS[@]}"; do
  platform="${target%%:*}"
  package="platforms/$platform/software/fleetctl.package.yml"
  current="$(sed -n 's#.*/fleet-v\([0-9.]*\)/fleetctl_v.*#\1#p' "$package")"
  if [[ "$current" != "$version" ]]; then
    url="https://github.com/fleetdm/fleet/releases/download/fleet-v${version}/fleetctl_v${version}_${target#*:}"
    curl --fail --location --silent --show-error --output "$work/$platform" "$url"
    changed+=("$platform|$url")
  fi
done
if [[ ${#changed[@]} -eq 0 ]]; then
  exit 0
fi

for entry in "${changed[@]}"; do
  platform="${entry%%|*}"
  url="${entry#*|}"
  package="platforms/$platform/software/fleetctl.package.yml"
  policy="platforms/$platform/policies/$platform-fleetctl.policies.yml"
  sha="$(shasum -a 256 "$work/$platform" | awk '{print $1}')"
  sed -i.bak -e "s#^- url: .*#- url: ${url}#" -e "s#^  hash_sha256: .*#  hash_sha256: ${sha}#" "$package"
  sed -i.bak -e "s#AND version \(!\{0,1\}=\) '[0-9.]*'#AND version \1 '${version}'#" "$policy"
  rm -f "$package.bak" "$policy.bak"
done

echo "$version"
