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
mkdir -p dist/macha.app/Contents/MacOS
mkdir -p dist/macha.app/Contents/Resources
cp .build/release/macha dist/macha.app/Contents/MacOS/macha
ditto .build/release/Macha_MachaCore.bundle dist/macha.app/Contents/Resources/macha_MachaCore.bundle
cp Support/AppIcon.icns dist/macha.app/Contents/Resources/AppIcon.icns
cp Support/Info.plist dist/macha.app/Contents/Info.plist
codesign --force --sign "$CODE_SIGN_IDENTITY" --entitlements Support/entitlements.plist dist/macha.app
codesign --verify --strict dist/macha.app
echo "Built dist/macha.app"
