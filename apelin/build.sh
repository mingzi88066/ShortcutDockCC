#!/bin/sh
# Build the ShortcutDockCC Control Center bundle and one .deb for the
# bootstrap Apelin asked for. Run by apelin_project_build only: the
# variables below come from it, and a build script with them empty would
# write to / — so it stops first.
#
#   APELIN_BOOTSTRAP   roothide | rootless
#   APELIN_ARCHITECTURE iphoneos-arm64e (roothide) | iphoneos-arm64 (rootless)
#   APELIN_PREFIX      /var/jb for rootless, empty for roothide
#   APELIN_PACKAGE_DIR empty folder outside the project, takes the .deb
set -eu
: "${APELIN_PACKAGE_DIR:?run this through apelin_project_build}"
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_BOOTSTRAP:?}" "${APELIN_ARCHITECTURE:?}"
: "${APELIN_BUILD_ID:?}" "${TMPDIR:?}"
: "${APELIN_PREFIX?}" # set, and empty on roothide

cd "${APELIN_PROJECT_ROOT:?}"

stage="$(mktemp -d "${TMPDIR:?}stage.XXXXXX")"
work="$(mktemp -d "${TMPDIR:?}work.XXXXXX")"
trap 'rm -rf -- "${stage:?}" "${work:?}"' EXIT

case "${APELIN_BOOTSTRAP:?}" in
roothide) archs="arm64e" ;;
rootless) archs="arm64 arm64e" ;;
*) echo "unsupported bootstrap ${APELIN_BOOTSTRAP:?}" >&2; exit 1 ;;
esac

bundle="${stage:?}${APELIN_PREFIX}/Library/ControlCenter/Bundles/ShortcutDockCC.bundle"
mkdir -p "${bundle:?}" "${stage:?}/DEBIAN"

built=""
for arch in ${archs:?}; do
	obj="${work:?}/ShortcutDockCC-${arch:?}.o"
	lib="${work:?}/ShortcutDockCC-${arch:?}.dylib"
	clang -arch "${arch}" -fobjc-arc -O2 -Wno-deprecated-declarations \
		-DAPELIN_BUILD_ID="\"${APELIN_BUILD_ID:?}\"" \
		-c ShortcutDockCC.m -o "${obj:?}"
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
	lipo -create ${built:?} -output "${bundle:?}/ShortcutDockCC"
else
	cp ${built:?} "${bundle:?}/ShortcutDockCC"
fi
chmod 0755 "${bundle:?}/ShortcutDockCC"

cp ShortcutDockCC/Resources/Info.plist "${bundle:?}/Info.plist"
cp ShortcutDockCC/Resources/Root.plist "${bundle:?}/Root.plist"
for file in ShortcutDockCC/Resources/*.png; do
	[ -f "${file:?}" ] || continue
	cp "${file:?}" "${bundle:?}/"
done
chmod 0644 "${bundle:?}/Info.plist" "${bundle:?}"/*.png

# CCSupport module provider: seven tiles, one per slot. Create the file
# Probe/.no-provider to build the package without it (single-tile fallback).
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
	obj="${work:?}/shortcutdockd-${arch:?}.o"
	bin="${work:?}/shortcutdockd-${arch:?}"
	clang -arch "${arch}" -fobjc-arc -O2 -Wno-deprecated-declarations \
		-c Daemon/ShortcutDockDaemon.m -o "${obj:?}"
	clang -arch "${arch}" -o "${bin:?}" "${obj:?}" \
		-framework Foundation -lsqlite3 -Wl,-undefined,dynamic_lookup
	ldid -SDaemon/ShortcutDockDaemon.entitlements "${bin:?}"
	built="${built} ${bin:?}"
done
if [ "${APELIN_BOOTSTRAP:?}" = "rootless" ]; then
	lipo -create ${built:?} -output "${stage:?}${APELIN_PREFIX}/usr/bin/shortcutdockd"
else
	cp ${built:?} "${stage:?}${APELIN_PREFIX}/usr/bin/shortcutdockd"
fi
chmod 0755 "${stage:?}${APELIN_PREFIX}/usr/bin/shortcutdockd"
sed "s|@PREFIX@|${APELIN_PREFIX}|g" Daemon/com.shortcutdock.cc.daemon.plist \
	> "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons/com.shortcutdock.cc.daemon.plist"
chmod 0644 "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons/com.shortcutdock.cc.daemon.plist"
sed "s|@PREFIX@|${APELIN_PREFIX}|g" Daemon/postinst.sh > "${stage:?}/DEBIAN/postinst"
sed "s|@PREFIX@|${APELIN_PREFIX}|g" Daemon/prerm.sh > "${stage:?}/DEBIAN/prerm"
chmod 0755 "${stage:?}/DEBIAN/postinst" "${stage:?}/DEBIAN/prerm"

# The repository's control file, with the architecture the build targets.
sed "s/^Architecture:.*/Architecture: ${APELIN_ARCHITECTURE:?}/" control \
	> "${stage:?}/DEBIAN/control"
chmod 0644 "${stage:?}/DEBIAN/control"

dpkg-deb --root-owner-group -Zxz --build "${stage:?}" "${APELIN_PACKAGE_DIR:?}/"
ls -l "${APELIN_PACKAGE_DIR:?}"
