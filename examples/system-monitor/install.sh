#!/bin/sh
set -eu

archive_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
for file in osm libexec/osm-tui libexec/osm-gui.AppImage; do
    if [ ! -f "$archive_dir/$file" ]; then
        printf 'Extract the full System Monitor archive (missing %s).\n' "$file" >&2
        exit 1
    fi
done

bin_dir=${HOME:?HOME must be set}/.local/bin
app_dir=$HOME/.local/lib/oriel-system-monitor
mkdir -p -- "$bin_dir" "$app_dir/libexec"
pending=''
link_dir=''
trap '[ -z "$pending" ] || rm -f -- "$pending"; [ -z "$link_dir" ] || rm -rf -- "$link_dir"' EXIT
trap 'exit 1' HUP INT TERM

for file in libexec/osm-tui libexec/osm-gui.AppImage osm; do
    destination=$app_dir/$file
    pending=$(mktemp -- "$destination.XXXXXX")
    install -m 755 -- "$archive_dir/$file" "$pending"
    mv -fT -- "$pending" "$destination"
    pending=''
done

link_dir=$(mktemp -d -- "$bin_dir/.osm.XXXXXX")
ln -s -- "$app_dir/osm" "$link_dir/osm"
mv -fT -- "$link_dir/osm" "$bin_dir/osm"

printf 'Installed %s\n' "$bin_dir/osm"
case ":$PATH:" in
    *":$bin_dir:"*) printf '%s\n' 'Run osm for the terminal or osm --gui for the desktop.' ;;
    *) printf 'Run "%s/osm" for the terminal or add --gui for the desktop.\n' "$bin_dir" ;;
esac
