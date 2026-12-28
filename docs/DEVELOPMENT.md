# Developing SibDocks

[Back to SibDocks](../README.md) · [Self-tests](#self-tests) · [Packaging](#packaging)

The [Swift package](../Package.swift) targets macOS 26 or later. The application
starts in [main.swift](../Sources/SibDocks/main.swift). The default bundle
identifier is `com.artlands.sibdocks`.

## Window tracking

1. SibDocks queries regular apps for `AXWindows`. It accepts standard windows
   and windows with a minimize button because some apps report their main
   window as a dialog. It identifies windows by process and Accessibility
   element, so two documents can share a title.
2. It converts the center of each window from Quartz coordinates to Cocoa
   coordinates and matches that point against `NSScreen.frame`. It caches the
   last visible display and frame while a window is minimized or hidden.
3. Core Graphics locates the system Dock. Each other display gets a
   nonactivating `NSPanel` that stays hidden until the display has windows.
   A separate click-through panel shows the hovered window title.
4. Clicking a tile unhides the app and moves the window if necessary.
   SibDocks sets the restore position before clearing `AXMinimized` to avoid
   racing the animation. It sets `AXMain`, performs `AXRaise`, and activates
   the app.

Accessibility exposes `AXMinimized` and `AXTitle` without requiring Screen
Recording. A Core Graphics window list alone cannot reliably distinguish
a minimized window from one on another Space.

Accessibility observers trigger updates. A one-second poll catches missed
changes and new apps. A separate check runs every quarter second to track
the system Dock between displays. Screen connections and disconnections
trigger `NSApplication.didChangeScreenParametersNotification`.

## Layout and appearance

The strips use `NSGlassEffectView`. At a tile size of 42 points, icon centers
are 44 points apart. The resting glass is 56 points deep with a 5-point
screen margin and 16-point corners. Magnification expands the row while
keeping the glass at its resting depth. Each side of the pointer compresses
independently to keep the hovered tile under the pointer.

For a fixed strip, SibDocks calculates usable space from `NSScreen.visibleFrame`
and the strip’s resting depth. It uses Accessibility to adjust visible windows
that would overlap the reserved area. It skips adjustment during a drag,
for windows that span displays, and when auto-hide is on.

SibDocks reads these preferences from `com.apple.dock` on each update.

| Setting | Preference keys |
| --- | --- |
| Size | `tilesize` |
| Magnification | `magnification`, `largesize` |
| Position | `orientation` |
| Auto-hide | `autohide`, `autohide-delay` |
| Indicators | `show-process-indicators` |
| Minimize animation | `mineffect` |

The menu bar option **Start SibDocks at Login** uses `SMAppService.mainApp`.
You can review it in System Settings under General → Login Items.
To stop the app from a terminal, run `pkill -x SibDocks`.

## Self-tests

Run `swift test` for offline updater tests. To also check the latest public
GitHub release, run `SIBDOCKS_TEST_RELEASE=1 swift test`. This downloads the
archive, verifies it, and tests an app replacement in a temporary directory.
It leaves your running copy alone and never launches the downloaded app.

Run the debug checks from the repository root with an active WindowServer session.

```sh
swift build
.build/debug/SibDocks --selftest
```

The assertions cover coordinate conversion, all three Dock edges, auto-hide,
magnification, crowded strips, and space reserved for fixed strips.
The test also prints the display and window mapping. Without Accessibility
permission, the geometry checks still run and the window list can be empty.

To check a bundle that already has permission, use the executable inside it.

```sh
./SibDocks.app/Contents/MacOS/SibDocks --selftest
```

Additional options follow `--selftest`.

- `--dump` prints window attributes, including titles. Remove personal
  information before sharing output.
- `--restore "App Name"` **moves and restores a real window** on a display
  without the system Dock. It prints the frame before and after the move.
- `--menu-icon` briefly installs the status item and captures its AppKit
  button as a PNG. Quit the running copy first. This check skips window
  enumeration and the Accessibility prompt.

```sh
./SibDocks.app/Contents/MacOS/SibDocks --selftest --menu-icon \
  > /tmp/sibdocks-button.png
```

## Icons

The [source artwork](../Assets/SibDocks.png) is square and at least 1024 pixels
wide. The [icon renderer](../Scripts/render_app_icon.swift) draws the 16 and
32 pixel versions separately to preserve the gaps between the bars and dots.
If you change the design, update `drawSmallIcon` in the renderer and
`menuIcon` in the app too.

Run `swift Scripts/render_app_icon.swift` to update the checked-in
[AppIcon.icns](../Assets/AppIcon.icns). Normal builds render directly into
the staged app bundle.

## Packaging

[build.sh](../build.sh) signs and verifies a staged bundle before replacing
the previous app. Ad-hoc builds reset Accessibility by default. Set
`RESET_TCC=0` to skip this step. Signing with an identity and packaging a
release skip the reset by default.

### Local archives

```sh
./Scripts/package-release.sh 0.1.0
```

This produces `dist/SibDocks-0.1.0.zip` and a SHA-256 sidecar. The default
ad-hoc signature is for local development. For public distribution, set
`SIGNING_IDENTITY` to a Developer ID Application identity and
`NOTARY_PROFILE` to an `xcrun notarytool` keychain profile.

### GitHub releases and Homebrew

[Updates.swift](../Sources/SibDocks/Updates.swift) checks GitHub’s latest
stable release. Publish a `vMAJOR.MINOR.PATCH` tag with the matching
`SibDocks-MAJOR.MINOR.PATCH.zip` asset and bundle version. The updater reads
the ZIP’s SHA-256 digest from GitHub. [UpdateInstaller.swift](../Sources/SibDocks/UpdateInstaller.swift)
also requires a notarized Developer ID build from team `R6DJVP8SHF` with
bundle identifier `com.artlands.sibdocks`. Include both Apple silicon and
Intel executables in the app for updates on both architectures.

Pushing a tag matching `vMAJOR.MINOR.PATCH` starts the
[release workflow](../.github/workflows/release.yml). Configure these
repository secrets before tagging.

- `DEVELOPER_ID_CERTIFICATE_P12_BASE64`
- `DEVELOPER_ID_CERTIFICATE_PASSWORD`
- `BUILD_KEYCHAIN_PASSWORD`
- `APPLE_NOTARY_KEY_BASE64`
- `APPLE_NOTARY_KEY_ID`
- `APPLE_NOTARY_ISSUER`

The workflow signs, notarizes, and archives the app, then publishes the ZIP
and checksum and updates the [Homebrew cask](../Casks/sibdocks.rb).
To regenerate the cask manually, use the exact archive published on GitHub.
For example, run `./Scripts/update-cask.sh 0.1.0` with that archive in `dist/`.
A locally rebuilt ZIP can have a different checksum.

For a personal tap, publish the cask in an `Artlands/homebrew-sibdocks`
repository after the matching release archive is available. Users of that
tap can then run `brew tap Artlands/sibdocks` and `brew install --cask sibdocks`.
