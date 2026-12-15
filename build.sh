#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
if [[ -z "${DEVELOPER_DIR:-}" && -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

app="${STUDY_RELAY_BUILD_OUTPUT:-artifacts/cbox widget.app}"
identity="${STUDY_RELAY_SIGN_IDENTITY:-}"
group="${STUDY_RELAY_GROUP:-}"

select_development_identity() {
    awk '
        /^[[:space:]]*[0-9]+\)[[:space:]]+[[:xdigit:]]+[[:space:]]+"Apple Development: / && length($2) == 40 {
            label = $0
            sub(/^[[:space:]]*[0-9]+\)[[:space:]]+[[:xdigit:]]+[[:space:]]+/, "", label)
            if (!fingerprint) {
                fingerprint = $2
                first_label = label
            } else if (label != first_label) {
                multiple_accounts = 1
            }
        }
        END {
            if (multiple_accounts) exit 2
            if (!fingerprint) exit 1
            print fingerprint
        }'
}

if [[ "${1:-}" == --sign-local ]]; then
    identity="${identity:-Apple Development}"
    shift
fi
if [[ $# -ne 0 ]]; then
    printf '%s\n' 'Usage: bash build.sh [--sign-local]' >&2
    exit 2
fi

build_dir=$(mktemp -d "${TMPDIR:-/tmp}/study-relay-build.XXXXXX")
trap 'rm -rf "$build_dir"' EXIT
if [[ -n "$identity" || -n "$group" ]]; then
    identity="${identity:-Apple Development}"
    if [[ "$identity" == "Apple Development" ]]; then
        identities=$(/usr/bin/security find-identity -v -p codesigning)
        if fingerprint=$(select_development_identity <<< "$identities"); then
            identity="$fingerprint"
        elif [[ $? -eq 2 ]]; then
            printf '%s\n' 'Multiple Apple Development names found. Set STUDY_RELAY_SIGN_IDENTITY to the fingerprint of the certificate to use.' >&2
            exit 1
        else
            printf '%s\n' 'No valid Apple Development certificate is available in this terminal.' >&2
            exit 1
        fi
    fi
    xcrun clang -x c - -o "$build_dir/signing-probe" <<< 'int main(void) { return 0; }'
    if ! /usr/bin/codesign --force --timestamp=none --sign "$identity" "$build_dir/signing-probe"; then
        printf '%s\n' 'Signing failed. Run this in the Mac Terminal after creating an Apple Development certificate in Xcode.' >&2
        exit 1
    fi
    team=$(/usr/bin/codesign -dv "$build_dir/signing-probe" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2}')
    group="${group:-$team.study-relay}"
    if [[ ! "$team" =~ ^[A-Z0-9]{10}$ || ! "$group" =~ ^[A-Z0-9]{10}\.[A-Za-z0-9.-]+$ ||
          "${group%%.*}" != "$team" ]]; then
        printf '%s\n' 'The macOS App Group must use the Team ID from the signing certificate.' >&2
        exit 1
    fi
fi

xcodebuild -project StudyRelay.xcodeproj -scheme 'cbox widget' -configuration Release \
    -destination 'platform=macOS' -derivedDataPath "$build_dir" -quiet \
    CODE_SIGNING_ALLOWED=NO "STUDY_RELAY_GROUP=$group" build

built="$build_dir/Build/Products/Release/cbox widget.app"
widget="$built/Contents/PlugIns/StudyRelayWidget.appex"
if [[ -z "$identity" ]]; then
    /usr/bin/codesign --force --sign - --entitlements Config/LocalWidget.entitlements "$widget"
    /usr/bin/codesign --force --sign - "$built"
else
    # macOS Team ID-prefixed groups use the matching signature to authorize access.
    for target in App Widget; do
        cp "Config/$target.entitlements" "$build_dir/$target.entitlements"
        /usr/libexec/PlistBuddy -c "Set :com.apple.security.application-groups:0 $group" \
            "$build_dir/$target.entitlements"
    done
    /usr/bin/codesign --force --timestamp=none --sign "$identity" \
        --entitlements "$build_dir/Widget.entitlements" "$widget"
    /usr/bin/codesign --force --timestamp=none --sign "$identity" \
        --entitlements "$build_dir/App.entitlements" "$built"
    for product in "$built" "$widget"; do
        product_team=$(/usr/bin/codesign -dv "$product" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2}')
        product_group=$(/usr/libexec/PlistBuddy -c 'Print :StudyRelayGroup' "$product/Contents/Info.plist")
        if [[ "$product_team" != "$team" || "$product_group" != "$group" ]]; then
            printf '%s\n' 'The app and widget must have the same Team ID and App Group.' >&2
            exit 1
        fi
    done
fi
/usr/bin/codesign --verify --deep --strict "$built"
mkdir -p "$(dirname "$app")"
if [[ -e "$app" ]]; then mv "$app" "$build_dir/Previous.app"; fi
if ! mv "$built" "$app"; then
    if [[ -e "$build_dir/Previous.app" ]]; then mv "$build_dir/Previous.app" "$app"; fi
    exit 1
fi
printf '%s\n' "$app"
