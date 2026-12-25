#!/bin/sh
set -eu
cd "$(dirname "$0")"
export HOMEBREW_PREFIX="$(brew --prefix)"
swift build -c release
bin=$(swift build -c release --show-bin-path)
stage=$(mktemp -d .build/package.XXXXXXXX)
bundle="$stage/SwiftTorrent.app"
app="$bundle/Contents"
mkdir -p "$app/MacOS" "$app/Resources" .build/SwiftTorrent.iconset
swift Icon.swift .build/SwiftTorrent.iconset
iconutil -c icns .build/SwiftTorrent.iconset -o "$app/Resources/SwiftTorrent.icns"
cp Info.plist "$app/Info.plist"
install -m 755 "$bin/SwiftTorrent" "$app/MacOS/SwiftTorrent"
identity=${SIGN_IDENTITY:--}
sign() {
    if [ "$identity" = - ]; then
        codesign --force --sign - "$1"
    else
        codesign --force --options runtime --timestamp --sign "$identity" "$1"
    fi
}

if [ "${BUNDLE_LIBS:-0}" = 1 ]; then
    frameworks="$app/Frameworks"
    notices="$app/Resources/Licenses"
    mkdir -p "$frameworks" "$notices"
    torrent="$HOMEBREW_PREFIX/opt/libtorrent-rasterbar"
    cp "$torrent/COPYING" "$torrent/LICENSE" "$notices/"

    # Rewrite each Homebrew reference, including dependencies of the dylibs.
    # Subshells keep the current file and dependency list local to each call.
    bundle_deps() (
        deps=$(otool -L "$1")
        for dep in $(printf '%s\n' "$deps" | awk 'NR > 1 {print $1}'); do
            case "$dep" in
                "$HOMEBREW_PREFIX"/*) ;;
                /usr/lib/*|/System/*|@*) continue ;;
                *) echo "Unexpected dependency: $dep" >&2; exit 1 ;;
            esac
            name=${dep##*/}
            target="$frameworks/$name"
            ref="@executable_path/../Frameworks/$name"
            if [ ! -f "$target" ]; then
                install -m 755 "$dep" "$target"
                install_name_tool -id "$ref" "$target"
                case "$name" in
                    libcrypto.*) cp "$(dirname "$dep")/../LICENSE.txt" "$notices/OpenSSL.txt" ;;
                esac
                bundle_deps "$target"
                sign "$target"
            fi
            install_name_tool -change "$dep" "$ref" "$1"
        done
    )
    bundle_deps "$app/MacOS/SwiftTorrent"
fi
sign "$bundle"
codesign --verify --deep --strict "$bundle"
# Exchange complete bundles on the same volume. Do not edit the executable
# or resources mapped by a running copy. Keep its old bundle under .build.
if [ -d SwiftTorrent.app ]; then
    test ! -L SwiftTorrent.app
    test "$(plutil -extract CFBundleIdentifier raw SwiftTorrent.app/Contents/Info.plist)" = app.swifttorrent.client
    swift -e 'import Darwin
        if renamex_np(CommandLine.arguments[1], "SwiftTorrent.app", UInt32(RENAME_SWAP)) != 0 {
            perror("Exchanging SwiftTorrent bundles"); exit(1)
        }' "$bundle"
    mv "$bundle" "$stage/previous"
else
    mv "$bundle" SwiftTorrent.app
    rmdir "$stage"
fi
printf 'Built %s/SwiftTorrent.app\n' "$PWD"
