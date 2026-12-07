#!/bin/sh
# Build one Shortcut Dock package for the bootstrap Apelin asked for. The
# script builds either the original bundle or the "Plus" one, chosen by a
# marker file so the two can coexist as separate packages:
#
#   (none)                 com.shortcutdock.cc 1.3.25   ShortcutDockCC.bundle
#   Probe/.target-plus     com.shortcutdock.plus 1.4.0  ShortcutDockPlus.bundle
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
	pkg_id="com.shortcutdock.plus"
	pkg_name="Shortcut Dock CC Plus"
	pkg_version="1.4.3"
	bundle_dir="ShortcutDockPlus.bundle"
	executable="ShortcutDockPlus"
	daemon_bin="shortcutdockplusd"
	daemon_label="com.shortcutdock.plus.daemon"
	root_list_controller="SDPRootListController"
else
	pkg_id=""
	pkg_name=""
	pkg_version=""
	bundle_dir="ShortcutDockCC.bundle"
	executable="ShortcutDockCC"
	daemon_bin="shortcutdockd"
	daemon_label="com.shortcutdock.cc.daemon"
	root_list_controller="SDRootListController"
	pkg_id="com.shortcutdock.cc"
	pkg_name="Shortcut Dock CC"
	pkg_version="1.3.26"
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

# Two bundles in one process must not declare the same Objective-C classes.
# The Plus target is the same source with every class renamed.
source="ShortcutDockCC.m"
if [ "${pkg_id:?}" = "com.shortcutdock.plus" ]; then
	source="${work:?}/ShortcutDockPlus.m"
	sed -e 's/\bShortcutDockCC\b/ShortcutDockPlus/g' \
		-e 's/\bSDTileCell\b/SDPTileCell/g' \
		-e 's/\bSDPanelController\b/SDPPanelController/g' \
		-e 's/\bSDShortcutPickerController\b/SDPShortcutPickerController/g' \
		-e 's/\bSDRootListController\b/SDPRootListController/g' \
		-e 's/\bSDTileButtonController\b/SDPTileButtonController/g' \
		ShortcutDockCC.m > "${source:?}"
fi

built=""
for arch in ${archs:?}; do
	obj="${work:?}/module-${arch:?}.o"
	lib="${work:?}/module-${arch:?}.dylib"
	clang -arch "${arch}" -fobjc-arc -O2 -Wno-deprecated-declarations \
		-DAPELIN_BUILD_ID="\"${APELIN_BUILD_ID:?}\"" \
		-DSD_PACKAGE_ID="\"${pkg_id:?}\"" \
		-c "${source:?}" -o "${obj:?}"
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

sed -e "s|<string>com.shortcutdock.cc</string>|<string>${pkg_id:?}</string>|" \
	-e "s|<string>ShortcutDockCC</string>|<string>${executable:?}</string>|g" \
	-e "s|<string>快捷指令面板</string>|<string>快捷指令面板 Plus</string>|" \
	-e "s|<string>1.1.0</string>|<string>${pkg_version:?}</string>|g" \
	-e "s|<string>SDRootListController</string>|<string>${root_list_controller:?}</string>|" \
	ShortcutDockCC/Resources/Info.plist > "${bundle:?}/Info.plist"
cp ShortcutDockCC/Resources/Root.plist "${bundle:?}/Root.plist"
for file in ShortcutDockCC/Resources/*.png; do
	[ -f "${file:?}" ] || continue
	cp "${file:?}" "${bundle:?}/"
done
chmod 0644 "${bundle:?}/Info.plist" "${bundle:?}"/*.png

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
		-c Daemon/ShortcutDockDaemon.m -o "${obj:?}"
	clang -arch "${arch}" -o "${bin:?}" "${obj:?}" \
		-framework Foundation -lsqlite3 -Wl,-undefined,dynamic_lookup
	ldid -SDaemon/ShortcutDockDaemon.entitlements "${bin:?}"
	built="${built} ${bin:?}"
done
if [ "${APELIN_BOOTSTRAP:?}" = "rootless" ]; then
	lipo -create ${built:?} -output "${stage:?}${APELIN_PREFIX}/usr/bin/${daemon_bin:?}"
else
	cp ${built:?} "${stage:?}${APELIN_PREFIX}/usr/bin/${daemon_bin:?}"
fi
chmod 0755 "${stage:?}${APELIN_PREFIX}/usr/bin/${daemon_bin:?}"

sed -e "s|@PREFIX@|${APELIN_PREFIX}|g" \
	-e "s|com.shortcutdock.cc.daemon|${daemon_label:?}|g" \
	-e "s|shortcutdockd|${daemon_bin:?}|g" \
	Daemon/com.shortcutdock.cc.daemon.plist \
	> "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons/${daemon_label:?}.plist"
chmod 0644 "${stage:?}${APELIN_PREFIX}/Library/LaunchDaemons/${daemon_label:?}.plist"

sed -e "s|@PREFIX@|${APELIN_PREFIX}|g" -e "s|@LABEL@|${daemon_label:?}|g" \
	Daemon/postinst.sh > "${stage:?}/DEBIAN/postinst"
sed -e "s|@PREFIX@|${APELIN_PREFIX}|g" -e "s|@LABEL@|${daemon_label:?}|g" \
	Daemon/prerm.sh > "${stage:?}/DEBIAN/prerm"
chmod 0755 "${stage:?}/DEBIAN/postinst" "${stage:?}/DEBIAN/prerm"

# The repository's control file, retargeted at this package.
sed -e "s/^Package:.*/Package: ${pkg_id:?}/" \
	-e "s/^Name:.*/Name: ${pkg_name:?}/" \
	-e "s/^Version:.*/Version: ${pkg_version:?}/" \
	-e "s/^Architecture:.*/Architecture: ${APELIN_ARCHITECTURE:?}/" \
	-e "s|^Description:.*|Description: Control Center module that runs the Shortcut you pick, one tap. roothide / rootless, CCSupport.${EXTRA_DESCRIPTION:-}|" \
	control > "${stage:?}/DEBIAN/control"
chmod 0644 "${stage:?}/DEBIAN/control"

dpkg-deb --root-owner-group -Zxz --build "${stage:?}" "${APELIN_PACKAGE_DIR:?}/"
ls -l "${APELIN_PACKAGE_DIR:?}"
