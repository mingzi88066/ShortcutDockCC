#!/bin/sh
# Build one Shortcut Dock package for the bootstrap Apelin asked for. The
# script builds either the original bundle or the Plus one, chosen by a marker
# file so the two can coexist as separate packages. Each has its own source
# tree in the repository:
#
#   (none)                 com.shortcutdock.cc 1.3.26   ShortcutDockCC/
#   Probe/.target-plus     com.shortcutdock.plus 1.4.4  ShortcutDockPlus/
#
# Run by apelin_project_build only: the variables below come from it, and a
# build script with them empty would write to / — so it stops first.
set -eu
: "${APELIN_PACKAGE_DIR:?run this through apelin_project_build}"
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_BOOTSTRAP:?}" "${APELIN_ARCHITECTURE:?}"
: "${APELIN_BUILD_ID:?}" "${TMPDIR:?}"
: "${APELIN_PREFIX?}" # set, and empty on roothide

cd "${APELIN_PROJECT_ROOT:?}"

if [ -f Probe/.target-plus ]; then
	module_src="ShortcutDockPlus/ShortcutDockPlus.m"
	resources="ShortcutDockPlus"
	executable="ShortcutDockPlus"
	bundle_dir="ShortcutDockPlus.bundle"
	daemon_src="DaemonPlus/ShortcutDockPlusDaemon.m"
	daemon_entitlements="DaemonPlus/ShortcutDockPlusDaemon.entitlements"
	daemon_plist="DaemonPlus/com.shortcutdock.plus.daemon.plist"
	daemon_bin="shortcutdockplusd"
	postinst_src="DaemonPlus/postinst.sh"
	prerm_src="DaemonPlus/prerm.sh"
	control_src="control.plus"
	pkg_id="com.shortcutdock.plus"
else
	module_src="ShortcutDockCC.m"
	resources="ShortcutDockCC/Resources"
	executable="ShortcutDockCC"
	bundle_dir="ShortcutDockCC.bundle"
	daemon_src="Daemon/ShortcutDockDaemon.m"
	daemon_entitlements="Daemon/ShortcutDockDaemon.entitlements"
	daemon_plist="Daemon/com.shortcutdock.cc.daemon.plist"
	daemon_bin="shortcutdockd"
	postinst_src="Daemon/postinst.sh"
	prerm_src="Daemon/prerm.sh"
	control_src="control"
	pkg_id="com.shortcutdock.cc"
fi

stage="$(mktemp -d "${TMPDIR:?}stage.XXXXXX")"
work="$(mktemp -d "${TMPDIR:?}work.XXXXXX")"
trap 'rm -rf -- "${stage:?}" "${work:?}"' EXIT

case "${APELIN_BOOTSTRAP:?}" in
roothide) archs="arm64e" ;;
rootless) archs="arm64 arm64e" ;;
*) echo "unsupported bootstrap ${APELIN_BOOTSTRAP:?}" >&2; exit 1 ;;
esac

bundle="${stage:?}${APELIN_PREFIX}/Library/ControlCenter/Bundles/${bundle_dir:?}"
mkdir -p "${bundle:?}" "${stage:?}/DEBIAN"

built=""
for arch in ${archs:?}; do
	obj="${work:?}/module-${arch:?}.o"
	lib="${work:?}/module-${arch:?}.dylib"
	clang -arch "${arch}" -fobjc-arc -O2 -Wno-deprecated-declarations \
		-DAPELIN_BUILD_ID="\"${APELIN_BUILD_ID:?}\"" \
		-DSD_PACKAGE_ID="\"${pkg_id:?}\"" \
		-c "${module_src:?}" -o "${obj:?}"
	clang -arch "${arch}" -dynamiclib \
		-o "${lib:?}" "${obj:?}" \
		-F "${SDKROOT:?}/System/Library/PrivateFrameworks" \
		-framework Foundation -framework UIKit -framework ControlCenterUIKit \
		-framework Preferences -lsqlite3 \
		-Wl,-undefined,dynamic_lookup
	ldid -S "${lib:?}"
	built="${built} ${lib:?}"
done

if [ "${APELIN_BOOTSTRAP:?}" = "rootless" ]; then
	lipo -create ${built:?} -output "${bundle:?}/${executable:?}"
else
	cp ${built:?} "${bundle:?}/${executable:?}"
fi
chmod 0755 "${bundle:?}/${executable:?}"

cp "${resources:?}/Info.plist" "${bundle:?}/Info.plist"
cp "${resources:?}/Root.plist" "${bundle:?}/Root.plist" 2>/dev/null || true
cp "${resources:?}/Root.plist" "${bundle:?}/Root.plist" 2>/dev/null || true
for file in "${resources:?}"/*.png; do
	[ -f "${file:?}" ] || continue
	cp "${file:?}" "${bundle:?}/"
done
chmod 0644 "${bundle:?}/Info.plist" "${bundle:?}"/*.png 2>/dev/null || true

# CCSupport module provider (off for now: Probe/.no-provider).
if [ ! -f Probe/.no-provider ]; then
	provider="${stage:?}${APELIN_PREFIX}/Library/ControlCenter/CCSupport_Providers/ShortcutProvider.bundle"
	mkdir -p "${provider:?}"
	built=""
	for arch in ${archs:?}; do
		obj="${work:?}/ShortcutProvider-${arch:?}.o"
		lib="${work:?}/ShortcutProvider-${arch:?}.dylib"
		clang -arch "${arch}" -fobjc-arc -O2 -Wno-deprecated-declarations \
			-c Probe/ShortcutProvider.m -o "${obj:?}"
		clang -arch "${arch}" -dynamiclib -o "${lib:?}" "${obj:?}" \
			-framework Foundation -framework UIKit \
			-Wl,-undefined,dynamic_lookup
		ldid -S "${lib:?}"
		built="${built} ${lib:?}"
	done
	if [ "${APELIN_BOOTSTRAP:?}" = "rootless" ]; then
		lipo -create ${built:?} -output "${provider:?}/ShortcutProvider"
	else
		cp ${built:?} "${provider:?}/ShortcutProvider"
	fi
	chmod 0755 "${provider:?}/ShortcutProvider"
	cp Probe/Info.plist "${provider:?}/Info.plist"
	chmod 0644 "${provider:?}/Info.plist"
fi

# The LaunchDaemon that reads the Shortcuts database and caches the names.
mkdir -p "${stage:?}${APELIN_PREFIX}/usr/bin" "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons"
built=""
for arch in ${archs:?}; do
	obj="${work:?}/daemon-${arch:?}.o"
	bin="${work:?}/daemon-${arch:?}"
	clang -arch "${arch}" -fobjc-arc -O2 -Wno-deprecated-declarations \
		-DSD_PACKAGE_ID="\"${pkg_id:?}\"" \
		-c "${daemon_src:?}" -o "${obj:?}"
	clang -arch "${arch}" -o "${bin:?}" "${obj:?}" \
		-framework Foundation -lsqlite3 -Wl,-undefined,dynamic_lookup
	ldid -S"${daemon_entitlements:?}" "${bin:?}"
	built="${built} ${bin:?}"
done
if [ "${APELIN_BOOTSTRAP:?}" = "rootless" ]; then
	lipo -create ${built:?} -output "${stage:?}${APELIN_PREFIX}/usr/bin/${daemon_bin:?}"
else
	cp ${built:?} "${stage:?}${APELIN_PREFIX}/usr/bin/${daemon_bin:?}"
fi
chmod 0755 "${stage:?}${APELIN_PREFIX}/usr/bin/${daemon_bin:?}"

sed "s|@PREFIX@|${APELIN_PREFIX}|g" "${daemon_plist:?}" \
	> "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons/$(basename "${daemon_plist:?}")"
chmod 0644 "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons/$(basename "${daemon_plist:?}")"

sed "s|@PREFIX@|${APELIN_PREFIX}|g" "${postinst_src:?}" > "${stage:?}/DEBIAN/postinst"
sed "s|@PREFIX@|${APELIN_PREFIX}|g" "${prerm_src:?}" > "${stage:?}/DEBIAN/prerm"
chmod 0755 "${stage:?}/DEBIAN/postinst" "${stage:?}/DEBIAN/prerm"

sed "s/^Architecture:.*/Architecture: ${APELIN_ARCHITECTURE:?}/" "${control_src:?}" \
	> "${stage:?}/DEBIAN/control"
chmod 0644 "${stage:?}/DEBIAN/control"

dpkg-deb --root-owner-group -Zxz --build "${stage:?}" "${APELIN_PACKAGE_DIR:?}/"
ls -l "${APELIN_PACKAGE_DIR:?}"
