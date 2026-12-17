#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 luci-app-realsync aidawangzero
#
# Installer for iStoreOS / OpenWrt 25.12 (apk).
#   ./install_25.12.sh install
#   ./install_25.12.sh uninstall
#   DESTDIR=/some/dir ./install_25.12.sh install    copy files only, touch no service

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT="${DESTDIR:-}"

PAYLOAD="
usr/bin/realsync.sh
etc/init.d/realsync
usr/lib/lua/luci/controller/realsync.lua
usr/lib/lua/luci/model/cbi/realsync/config.lua
usr/lib/lua/luci/view/realsync/status.htm
usr/lib/lua/luci/view/realsync/ui_hint.htm
usr/share/rpcd/acl.d/luci-app-realsync.json
"
RUNNABLE="usr/bin/realsync.sh etc/init.d/realsync"
# shipped by older builds, no longer used
OBSOLETE="usr/lib/lua/luci/view/realsync/log.htm usr/lib/lua/luci/model/cbi/realsync/status.lua"

note() { printf '[realsync] %s\n' "$*"; }
warn() { printf '[realsync] WARNING: %s\n' "$*" >&2; }
die()  { printf '[realsync] ERROR: %s\n' "$*" >&2; exit 1; }

need_root() {
	[ -n "$ROOT" ] && return 0
	[ "$(id -u)" -eq 0 ] || die "please run as root"
}

ensure_rsync() {
	command -v rsync >/dev/null 2>&1 && { note "rsync found"; return 0; }
	warn "rsync is not installed (required)"
	printf '[realsync] install it now with apk? [y/N] '
	read -r answer
	case "$answer" in
		y|Y) ;;
		*) die "aborted: rsync missing" ;;
	esac
	apk update || die "apk update failed"
	apk add rsync || die "could not install rsync"
}

refresh_luci() {
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
	/etc/init.d/rpcd restart >/dev/null 2>&1
	[ -x /etc/init.d/uhttpd ] && /etc/init.d/uhttpd restart >/dev/null 2>&1
}

do_install() {
	local f
	need_root
	if [ -z "$ROOT" ]; then
		ensure_rsync
		command -v docker >/dev/null 2>&1 || note "docker not found - only needed for tasks that name a container"
	fi

	for f in $PAYLOAD; do
		[ -f "$HERE/$f" ] || die "package is incomplete, missing: $f"
		mkdir -p "$ROOT/$(dirname "$f")"
		cp "$HERE/$f" "$ROOT/$f" || die "cannot copy $f"
	done
	for f in $RUNNABLE; do chmod 755 "$ROOT/$f"; done
	for f in $OBSOLETE; do rm -f "$ROOT/$f"; done

	mkdir -p "$ROOT/etc/config" "$ROOT/etc/realsync"
	if [ -f "$ROOT/etc/config/realsync" ]; then
		note "keeping your existing /etc/config/realsync"
	else
		cp "$HERE/etc/config/realsync" "$ROOT/etc/config/realsync"
		note "installed default /etc/config/realsync"
	fi

	if [ -n "$ROOT" ]; then
		note "files staged under $ROOT (no service touched)"
		return 0
	fi
	refresh_luci
	/etc/init.d/realsync enable
	/etc/init.d/realsync restart
	note "done - open LuCI > Services > realsync"
}

do_uninstall() {
	local f
	need_root
	if [ -z "$ROOT" ] && [ -x /etc/init.d/realsync ]; then
		# stopping the service also starts any container it had paused
		/etc/init.d/realsync stop
		/etc/init.d/realsync disable
	fi
	for f in $PAYLOAD $OBSOLETE; do rm -f "$ROOT/$f"; done
	rmdir "$ROOT/usr/lib/lua/luci/model/cbi/realsync" "$ROOT/usr/lib/lua/luci/view/realsync" 2>/dev/null
	rm -rf "$ROOT/var/log/realsync"
	[ -z "$ROOT" ] && refresh_luci
	note "removed. Kept /etc/config/realsync and /etc/realsync (settings and timestamps) - delete by hand if unwanted"
}

case "$1" in
	install)   do_install ;;
	uninstall) do_uninstall ;;
	*) echo "usage: $0 install|uninstall"; exit 1 ;;
esac
