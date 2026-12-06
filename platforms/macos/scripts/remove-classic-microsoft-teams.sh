#!/bin/sh
# Removes classic Microsoft Teams (com.microsoft.teams), which Microsoft retired in 2025.
# New Teams (com.microsoft.teams2) also installs to "Microsoft Teams.app", so this checks each
# bundle's identifier and never removes anything else. Safe to run more than once.

CLASSIC_ID="com.microsoft.teams"
removed=0

for app in /Applications/*.app /Users/*/Applications/*.app; do
  [ -d "$app" ] || continue
  id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)
  [ "$id" = "$CLASSIC_ID" ] || continue

  exe=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist" 2>/dev/null)
  if [ -n "$exe" ]; then
    pkill -f "$app/Contents/MacOS/$exe" 2>/dev/null
  fi

  echo "Removing $app ($id)"
  rm -rf "$app" || exit 1
  removed=$((removed + 1))
done

pkgutil --pkgs | grep -x 'com.microsoft.teams' | while read -r pkg; do
  pkgutil --forget "$pkg" >/dev/null 2>&1
done

if [ "$removed" -eq 0 ]; then
  echo "Classic Microsoft Teams isn't installed, nothing to do."
fi
exit 0
