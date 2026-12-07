# ShortcutDockCC — how this workspace builds

A CCSupport Control Center module: one bundle at
`<bootstrap>/Library/ControlCenter/Bundles/ShortcutDockCC.bundle`, package id
`com.shortcutdock.cc`, depends on `com.opa334.ccsupport`.

## Build (on device, Apelin)
`apelin-project.json` declares the external build:

- script `apelin/build.sh`, interpreter `sh`, no arguments.

`apelin_project_build` runs it with the toolchain and SDK prepared
(`APELIN_BOOTSTRAP`, `APELIN_ARCHITECTURE`, `APELIN_PREFIX`,
`APELIN_BUILD_ID`, `APELIN_PACKAGE_DIR`, `APELIN_PROJECT_ROOT`). The script:

1. compiles `ShortcutDockCC.m` with `clang -fobjc-arc` for `arm64e`
   (roothide) or `arm64` + `arm64e` joined by `lipo` (rootless), passing
   `-DAPELIN_BUILD_ID="<build id>"`;
2. links with `-framework Foundation -framework UIKit -lsqlite3` and
   `-Wl,-undefined,dynamic_lookup` (Preferences and the ControlCenter classes
   are resolved at run time, never linked), signs with `ldid -S`;
3. stages the bundle from `ShortcutDockCC/Resources` and `DEBIAN/control`
   made from the repository's `control` with `Architecture` set from
   `APELIN_ARCHITECTURE`;
4. writes exactly one `.deb` into `$APELIN_PACKAGE_DIR` with
   `dpkg-deb --root-owner-group -Zxz`.

Then: `apelin_package_install` → `apelin_package_confirm_loaded` (target
`SpringBoard`, `respring: true`). The marker line is `ApelinLoaded <build id>`
under subsystem `com.shortcutdock.cc`.

The repository's `Makefile` and `.github/workflows/build.yml` are the
original Theos/CI path and are kept for the rootless GitHub Release; the
on-device build does not use them.

## Code notes
- `ShortcutDockCC` is the `NSPrincipalClass` (a `CCUIToggleModule`
  subclass) and opens the panel from `-setSelected:` and from a `UIButton`
  in its own tile content controller.
- `SDRootListController` is a real compiled `PSListController` subclass,
  named by `CCSPreferencesRootListController` in `Info.plist`. The
  `PSListController`/`PSSpecifier` declarations are weak-imported: the bundle
  must load in SpringBoard, where Preferences may be absent.
- Settings live in the `com.shortcutdock.cc` preferences domain
  (`ShowNames`, `Haptics`, `ExtraShortcuts`), read with
  `CFPreferencesCopyAppValue`; a change posts the Darwin notification
  `com.shortcutdock.cc/changed`.
- The panel is a `UIWindow` in the scene that holds the topmost window
  (Control Center's while it is open), at `that window's level + 100`, so it
  is not covered by Control Center.
- Shortcut names come from a read-only scan of
  `/var/mobile/Library/Shortcuts/Shortcuts.sqlite` (plus AppGroup copies)
  merged with the names typed into `ExtraShortcuts`; the sandboxed Settings
  process may not reach the database, which is why the manual list exists.
- Running a shortcut opens `shortcuts://run-shortcut?name=<name>` through
  the module context (`CCUIContentModuleContext -openURL:completionHandler:`),
  falling back to `UIApplication` and then `LSApplicationWorkspace`.
