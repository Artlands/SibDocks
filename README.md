<p align="center">
  <img src="Assets/SibDocks.png" width="96" alt="SibDocks icon">
</p>
<h1 align="center">SibDocks</h1>
<p align="center">A window dock for every display on your Mac.</p>
<p align="center">
  <img src="https://img.shields.io/badge/macOS-26%2B-35383d?logo=apple&amp;logoColor=white" alt="macOS 26 or later">
  <img src="https://img.shields.io/badge/Swift-6.2%2B-e85535?logo=swift&amp;logoColor=white" alt="Swift 6.2 or later">
  <a href="https://github.com/Artlands/sibdocks/releases/latest"><img src="https://img.shields.io/github/v/release/Artlands/sibdocks?color=35383d&amp;logo=github&amp;logoColor=white" alt="Latest release"></a>
  <a href="https://github.com/Artlands/sibdocks/releases"><img src="https://img.shields.io/github/downloads/Artlands/sibdocks/total?label=asset%20downloads&amp;color=087C60" alt="Total GitHub release asset downloads" title="Downloads of all release files, including checksums"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-087C60" alt="MIT License"></a>
</p>
<p align="center">
  <a href="https://github.com/sponsors/Artlands"><img src="https://img.shields.io/badge/Sponsor-Artlands-bf3978?logo=githubsponsors&amp;logoColor=white" alt="Sponsor Artlands"></a>
  <a href="https://paypal.me/lijie0416"><img src="https://img.shields.io/badge/PayPal-paypal.me%2Flijie0416-00457C?logo=paypal&amp;logoColor=white" alt="Donate via PayPal"></a>
</p>

<p align="center">
  <img src="docs/displays.svg" width="820" alt="The left display keeps the macOS Dock. The right display has two notes windows and two matching SibDocks tiles.">
</p>

SibDocks adds a strip to each display that doesn’t have the macOS Dock.
Each strip shows only the windows on that display. Open two documents in
the same app and you get a separate tile for each one.

When the macOS Dock moves to another screen, SibDocks takes over the
display it left. A strip appears as soon as that display has a window.

## Get started

SibDocks runs on Apple silicon and Intel Macs with **macOS 26 or later**.
Connect a second display to see an extra strip.

1. [Download SibDocks v0.1.2](https://github.com/Artlands/sibdocks/releases/download/v0.1.2/SibDocks-0.1.2.zip)
   and unzip it. If you’re upgrading, quit the running copy first.
2. Move **SibDocks.app** to Applications and open it.
3. Enable **SibDocks** in **System Settings → Privacy & Security → Accessibility**.
   SibDocks uses this permission to find, raise, and restore windows.
4. Open a window on a display without the system Dock. Click its tile to
   bring that window forward.

The [release page](https://github.com/Artlands/sibdocks/releases/latest)
includes the SHA-256 checksum and release notes.

## Using SibDocks

<p align="center">
  <img src="docs/window-tiles.svg" width="820" alt="Two tiles from the same app. The minimized window is dimmed and hovering over the other tile reveals its title, Meeting notes.">
</p>

- **Hover** to read the window title. If magnification is on, nearby tiles grow.
- **Click a dimmed tile** to restore a minimized window or unhide its app.
- **Right-click** to show windows, reveal the app in Finder, hide it, or quit it.
- **Open the menu bar icon** to start SibDocks at login or quit. If the icon
  is hidden, reopen `SibDocks.app` in Finder to show the menu at the pointer.

### Updates

Starting with v0.1.2, SibDocks checks GitHub daily for a new stable release.
Choose **Update and Restart** to download, verify, and install it. You can
also read the release notes, ask for a reminder, or skip that version.

Use **Check for Updates…** in the menu bar to check at any time, including
for a version you skipped. Turn off **Automatically Check for Updates** to
check only when you choose.

If you’re using v0.1.1 or earlier, follow the [setup steps](#get-started) to
install v0.1.2 manually. Future updates will appear in the app.

### Appearance and window placement

Change **System Settings → Desktop & Dock** to adjust size, magnification,
position, auto-hide, indicators, and minimize animation. SibDocks follows
these settings on the bottom, left, and right edges.

A fixed strip can move or resize windows to keep its edge clear.
An auto-hidden strip overlays windows when you move the pointer to the edge.

### Known limits

- Minimized windows can appear in both the system Dock and SibDocks.
- Windows on other Spaces may appear in the strip. SibDocks stays out of
  other apps’ full-screen Spaces.
- If the system Dock is hidden, SibDocks remembers its last display and
  defaults to the main display until it sees the Dock.
- Tiles shrink to fit crowded displays. Magnification and animations
  approximate the system Dock.

## Support

[Get help](.github/SUPPORT.md) · [Report a bug or suggest a feature](https://github.com/Artlands/sibdocks/issues/new)

If SibDocks helps you work across displays, you can support development and
testing through [GitHub Sponsors](https://github.com/sponsors/Artlands) or
[PayPal](https://paypal.me/lijie0416).

Open the menu bar icon and choose **Support SibDocks** to find both options.

## Development

<details>
<summary>Build from source with Swift 6.2 or later</summary>

[Download and unzip the source](https://github.com/Artlands/sibdocks/archive/refs/heads/main.zip)
or clone this repository. In Terminal, open the project directory and run
these commands.

```sh
swift test
./build.sh
open SibDocks.app
```

> **Rebuilding locally?** The default ad-hoc build resets SibDocks’ Accessibility
> permission. Use `RESET_TCC=0 ./build.sh` to skip the reset. macOS may still
> ask you to approve the new build.

</details>

See the [developer guide](docs/DEVELOPMENT.md) for window tracking, layout,
self-tests, icon generation, and release packaging.

## License

[MIT License](LICENSE) · Copyright © 2026 Artlands
