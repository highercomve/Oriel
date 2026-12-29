#!/bin/sh
set -eu

archive_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
app_name='Oriel System Monitor.app'
bundle="$archive_dir/libexec/$app_name"
if [ ! -x "$archive_dir/osm" ] || [ ! -x "$archive_dir/libexec/osm-tui" ] ||
    [ ! -x "$bundle/Contents/MacOS/oriel-system-monitor" ]; then
    printf '%s\n' 'Extract the full macOS System Monitor archive before installing.' >&2
    exit 1
fi

bin_dir=${HOME:?HOME must be set}/.local/bin
app_dir=$HOME/.local/lib/oriel-system-monitor
applications=$HOME/Applications
desktop="$applications/$app_name"
lock=$app_dir/.install-lock
mkdir -p "$bin_dir" "$app_dir/libexec" "$applications"
if [ -d "$bin_dir/osm" ] && [ ! -L "$bin_dir/osm" ]; then
    printf 'Cannot install over the directory %s/osm.\n' "$bin_dir" >&2
    exit 1
fi
if ! mkdir "$lock"; then
    printf 'Another System Monitor installation may be using %s.\n' "$lock" >&2
    exit 1
fi

stage=''
pending=''
link_dir=''
cleanup() {
    [ -z "$pending" ] || rm -f "$pending"
    [ -z "$link_dir" ] || rm -rf "$link_dir"
    if [ -n "$stage" ]; then
        saved="$stage/previous.app"
        if { [ -e "$saved" ] || [ -L "$saved" ]; } &&
            [ ! -e "$desktop" ] && [ ! -L "$desktop" ]; then
            if ! mv -h "$saved" "$desktop"; then
                printf 'The previous app is saved at %s.\n' "$saved" >&2
                rmdir "$lock"
                return
            fi
        fi
        rm -rf "$stage"
    fi
    rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

stage=$(mktemp -d "$applications/.osm.XXXXXX")
ditto "$bundle" "$stage/$app_name"
for file in libexec/osm-tui osm; do
    destination=$app_dir/$file
    pending=$(mktemp "$destination.XXXXXX")
    install -m 755 "$archive_dir/$file" "$pending"
    mv -fh "$pending" "$destination"
    pending=''
done

link_dir=$(mktemp -d "$bin_dir/.osm.XXXXXX")
ln -s "$app_dir/osm" "$link_dir/osm"
if [ -e "$desktop" ] || [ -L "$desktop" ]; then
    mv -h "$desktop" "$stage/previous.app"
fi
mv -h "$stage/$app_name" "$desktop"
mv -fh "$link_dir/osm" "$bin_dir/osm"

printf 'Installed %s and %s\n' "$bin_dir/osm" "$desktop"
case ":$PATH:" in
    *":$bin_dir:"*) printf '%s\n' 'Run osm for the terminal or osm --gui for the desktop.' ;;
    *) printf 'Run "%s/osm" for the terminal or add --gui for the desktop.\n' "$bin_dir" ;;
esac
