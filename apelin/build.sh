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
trap 'rm -rf -- "${stage:?}"' EXIT

case "${APELIN_BOOTSTRAP:?}" in
roothide) archs="arm64e" ;;
rootless) archs="arm64 arm64e" ;;
*) echo "unsupported bootstrap ${APELIN_BOOTSTRAP:?}" >&2; exit 1 ;;
esac

bundle="${stage:?}${APELIN_PREFIX}/Library/ControlCenter/Bundles/ShortcutDockCC.bundle"
mkdir -p "${bundle:?}" "${stage:?}/DEBIAN" "${stage:?}/obj"

built=""
for arch in ${archs:?}; do
	obj="${stage:?}/obj/ShortcutDockCC-${arch:?}.o"
	lib="${stage:?}/obj/ShortcutDockCC-${arch:?}.dylib"
	clang -arch "${arch}" -fobjc-arc -O2 -Wno-deprecated-declarations \
		-DAPELIN_BUILD_ID="\"${APELIN_BUILD_ID:?}\"" \
		-c ShortcutDockCC.m -o "${obj:?}"
	clang -arch "${arch}" -dynamiclib \
		-o "${lib:?}" "${obj:?}" \
		-framework Foundation -framework UIKit -lsqlite3 \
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
for file in ShortcutDockCC/Resources/*.png; do
	[ -f "${file:?}" ] || continue
	cp "${file:?}" "${bundle:?}/"
done
chmod 0644 "${bundle:?}/Info.plist" "${bundle:?}"/*.png

# The repository's control file, with the architecture the build targets.
sed "s/^Architecture:.*/Architecture: ${APELIN_ARCHITECTURE:?}/" control \
	> "${stage:?}/DEBIAN/control"
chmod 0644 "${stage:?}/DEBIAN/control"

dpkg-deb --root-owner-group -Zxz --build "${stage:?}" "${APELIN_PACKAGE_DIR:?}/"
ls -l "${APELIN_PACKAGE_DIR:?}"
