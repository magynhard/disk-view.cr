#!/usr/bin/env bash
# Runtime hook sourced by linuxdeploy's AppRun. Leave theme and display backend
# selection to GTK/libadwaita, preserving Wayland and live light/dark changes.
export GTK_DATA_PREFIX="$APPDIR/usr"
export GTK_EXE_PREFIX="$APPDIR/usr"
export GTK_PATH="$APPDIR/usr/lib/gtk-4.0"
export GI_TYPELIB_PATH="$APPDIR/usr/lib/girepository-1.0"
export GDK_PIXBUF_MODULE_FILE="$APPDIR/usr/lib/gdk-pixbuf-2.0/2.10.0/loaders.cache"
export GDK_PIXBUF_MODULEDIR="$APPDIR/usr/lib/gdk-pixbuf-2.0/2.10.0/loaders"
export GIO_MODULE_DIR="$APPDIR/usr/lib/gio/modules"
# Keep host data dirs first so distro GSettings overrides (such as window
# button-layout) apply, with bundled schemas and icons as a fallback.
export XDG_DATA_DIRS="${XDG_DATA_DIRS:-/usr/local/share:/usr/share}:$APPDIR/usr/share"
