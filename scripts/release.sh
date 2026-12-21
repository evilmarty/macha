#!/bin/sh
set -eu

cd "$(dirname "$0")/.."

info_plist="Support/Info.plist"
if [ ! -f "$info_plist" ]; then
    echo "Error: $info_plist not found." >&2
    exit 1
fi

if ! command -v gh >/dev/null 2>&1; then
    echo "Error: GitHub CLI (gh) is required but not installed." >&2
    exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
    echo "Error: GitHub CLI is not authenticated. Run 'gh auth login' first." >&2
    exit 1
fi

if [ ! -x /usr/libexec/PlistBuddy ]; then
    echo "Error: /usr/libexec/PlistBuddy not found." >&2
    exit 1
fi

if ! command -v diskutil >/dev/null 2>&1; then
    echo "Error: diskutil is required but not installed." >&2
    exit 1
fi

version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$info_plist" 2>/dev/null || true)
case "$version" in
    ''|*[[:space:]]*)
        echo "Error: invalid or missing CFBundleShortVersionString in $info_plist." >&2
        exit 1
        ;;
esac

tag="v${version}"

if release_err=$(gh release view "$tag" 2>&1 >/dev/null); then
    echo "Error: GitHub release '$tag' already exists. Aborting." >&2
    exit 1
fi
case "$release_err" in
    *"release not found"*) ;;
    *)
        echo "Error: failed to check existing GitHub release '$tag':" >&2
        echo "$release_err" >&2
        exit 1
        ;;
esac

archive_path="dist/macHA-${version}.zip"
dmg_path="dist/macHA-${version}.dmg"
rm -rf dist/macHA.app "$archive_path" "$dmg_path"

CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}" sh scripts/build-app.sh

ditto -c -k --sequesterRsrc --keepParent dist/macHA.app "$archive_path"

dmg_staging=$(mktemp -d)
trap 'rm -rf "$dmg_staging"' EXIT
ditto dist/macHA.app "$dmg_staging/macHA.app"
ln -s /Applications "$dmg_staging/Applications"
diskutil image create from \
    --volumeName "macHA ${version}" \
    --format UDZO \
    "$dmg_staging" \
    "$dmg_path"

gh release create "$tag" "$archive_path" "$dmg_path" \
    --title "macHA ${version}" \
    --generate-notes \
    "$@"

echo "Published GitHub release $tag with $archive_path and $dmg_path"
