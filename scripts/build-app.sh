#!/bin/sh
set -eu

if [ -z "${CODE_SIGN_IDENTITY:-}" ]; then
    if ! identities=$(security find-identity -v -p codesigning); then
        echo "Could not look up signing identities. Set CODE_SIGN_IDENTITY explicitly." >&2
        exit 1
    fi
    identities=$(printf '%s\n' "$identities" | awk '
        /^[[:space:]]*[0-9]+\)/ && $0 ~ /"Apple Development:/ &&
            length($2) == 40 && $2 ~ /^[[:xdigit:]]+$/ { print $2 }
    ')
    case "$identities" in
        '')
            echo "No valid Apple Development signing identity found. Set CODE_SIGN_IDENTITY explicitly." >&2
            exit 1
            ;;
        *'
'*)
            echo "Multiple Apple Development signing identities found. Set CODE_SIGN_IDENTITY explicitly." >&2
            exit 1
            ;;
        *) CODE_SIGN_IDENTITY=$identities ;;
    esac
fi

cd "$(dirname "$0")/.."
swift build -c release -j 4
mkdir -p dist/macHA.app/Contents/MacOS
mkdir -p dist/macHA.app/Contents/Resources
cp .build/release/macha dist/macHA.app/Contents/MacOS/macha
rm -rf dist/macHA.app/Contents/Resources/macha_MachaCore.bundle
partial_plist=$(mktemp)
trap 'rm -f "$partial_plist"' EXIT
xcrun actool Support/AppIcon.icon \
    --compile dist/macHA.app/Contents/Resources \
    --output-format human-readable-text \
    --notices --warnings --errors \
    --output-partial-info-plist "$partial_plist" \
    --app-icon AppIcon \
    --include-all-app-icons \
    --enable-on-demand-resources NO \
    --development-region en \
    --target-device mac \
    --minimum-deployment-target 26.0 \
    --platform macosx
cp Support/Info.plist dist/macHA.app/Contents/Info.plist
codesign --force --sign "$CODE_SIGN_IDENTITY" --entitlements Support/entitlements.plist dist/macHA.app
codesign --verify --strict dist/macHA.app
echo "Built dist/macHA.app"
