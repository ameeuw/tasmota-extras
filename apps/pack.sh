#!/bin/sh
#
# Pack the app folders in apps/ into apps/dist/<app>.tapp
#
#   ./pack.sh              pack every app folder
#   ./pack.sh ferraris     pack only the named app(s)
#
# Tasmota reads a .tapp with its read-only ZIP file system (lib/libesp32/Zip-readonly-FS):
#   - entries must be STORED (no compression) and have general purpose flags 0
#     (no data descriptor, no UTF-8 flag), entry names at most 64 characters;
#   - names are flat: the app's own files are opened as "/<app>.tapp#<file>", so only the
#     top level of each folder is packed (sub folders such as tools/ stay out), and
#     autoexec.be must be at the root of the archive;
#   - README/Markdown files, dot files and editor backups are not packed.
#
# The archive is rebuilt from scratch (zip would otherwise update an existing archive and
# keep stale entries) with the entries in sorted order, without extra fields (-X), and with
# every file's timestamp set to the last commit that touched one of the packed files, so the same
# sources give a byte-identical .tapp.

set -eu

cd "$(dirname "$0")"
mkdir -p dist

if [ $# -gt 0 ]; then
    apps="$*"
else
    apps=$(for d in */; do d=${d%/}; [ "$d" != "dist" ] && echo "$d"; done)
fi

for app in $apps; do
    app=${app%/}
    if [ ! -f "$app/autoexec.be" ]; then
        echo "skip $app: no autoexec.be" >&2
        continue
    fi

    # files to pack: regular files at the top level of the folder
    files=$(cd "$app" && find . -maxdepth 1 -type f \
        ! -name '.*' ! -name '*.md' ! -name '*~' ! -name '*.bak' \
        | sed 's|^\./||' | LC_ALL=C sort)
    for f in $files; do
        if [ ${#f} -gt 64 ]; then
            echo "error: $app/$f: name longer than 64 characters" >&2
            exit 1
        fi
    done

    # reproducible timestamp: last commit touching one of the packed files (fallback: fixed date)
    stamp=$(TZ=UTC git log -1 --format=%cd --date=format-local:%Y%m%d%H%M.%S -- \
        $(for f in $files; do echo "$app/$f"; done) 2>/dev/null || true)
    [ -n "$stamp" ] || stamp=202001010000.00

    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    for f in $files; do
        cp "$app/$f" "$tmp/$f"
        TZ=UTC touch -t "$stamp" "$tmp/$f"
    done

    out="$PWD/dist/$app.tapp"
    rm -f "$out"
    echo "Packing $app -> dist/$app.tapp"
    # -0 store only, -X no extra fields, -D no directory entries, -q quiet
    (cd "$tmp" && TZ=UTC zip -q -0 -X -D "$out" $files)
    rm -rf "$tmp"
    trap - EXIT
done
