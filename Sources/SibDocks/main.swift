import AppKit
import ApplicationServices
import ServiceManagement

// MARK: - Window enumeration

/// One real window. Backed by its AXUIElement, which stays valid while the
/// window lives, so clicks act on the window directly with no matching step.
/// Accessibility is also the only API that distinguishes a minimized window
/// from one sitting on another Space -- CGWindowList reports both as offscreen.
struct WinInfo: Equatable {
    /// AXUIElement identity is stable for the lifetime of a window.  A title
    /// is not: documents can be renamed, and several windows can share one.
    let id: WindowID
    var element: AXUIElement { id.element }
    var pid: pid_t { id.pid }
    let title: String
    let frame: CGRect  // CoreGraphics global coords: origin top-left of primary screen, y down
    /// The last display on which the window was actually visible. A minimized
    /// window's AX frame is not consistently reported by every application.
    let displayID: CGDirectDisplayID?
    /// Minimized, or its app is hidden. Not visible on any screen right now.
    let stowed: Bool
    let hasLiveFrame: Bool

    // Live clicks query AX for the current frame. Only a stowed tile uses
    // the cached geometry to restore its window.
    func matchesTile(_ other: WinInfo) -> Bool {
        id == other.id && title == other.title && stowed == other.stowed
            && (!stowed || (frame == other.frame && displayID == other.displayID))
    }
}

struct WindowID: Hashable {
    let pid: pid_t
    let element: AXUIElement

    static func == (a: WindowID, b: WindowID) -> Bool {
        a.pid == b.pid && CFEqual(a.element, b.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(pid)
        hasher.combine(CFHash(element))
    }
}

struct WindowLocation {
    var frame: CGRect
    var displayID: CGDirectDisplayID?
    var order: Int
    var lastSeen: Date
}

func axValue(_ el: AXUIElement, _ key: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, key as CFString, &v) == .success ? v : nil
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    guard let pv = axValue(el, kAXPositionAttribute), CFGetTypeID(pv) == AXValueGetTypeID(),
          let sv = axValue(el, kAXSizeAttribute), CFGetTypeID(sv) == AXValueGetTypeID()
    else { return nil }
    var p = CGPoint.zero, s = CGSize.zero
    guard AXValueGetValue(pv as! AXValue, .cgPoint, &p),
          AXValueGetValue(sv as! AXValue, .cgSize, &s),
          p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite,
          s.width > 0, s.height > 0 else { return nil }
    return CGRect(origin: p, size: s)
}

// MARK: - Moving windows

@discardableResult
func setAXPosition(_ el: AXUIElement, _ p: CGPoint) -> Bool {
    var p = p
    guard let v = AXValueCreate(.cgPoint, &p) else { return false }
    return AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v) == .success
}

@discardableResult
func setAXSize(_ el: AXUIElement, _ size: CGSize) -> Bool {
    var size = size
    guard let v = AXValueCreate(.cgSize, &size) else { return false }
    return AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v) == .success
}

func primaryScreen() -> NSScreen? {
    let mainDisplay = CGMainDisplayID()
    return NSScreen.screens.first(where: { $0.displayID == mainDisplay })
        ?? NSScreen.screens.first
}

/// Convert an NSScreen frame from Cocoa coordinates to the Quartz coordinates
/// used by Accessibility, so it can be compared with AX window frames.
func cgFrame(of screen: NSScreen) -> CGRect {
    let primaryTop = primaryScreen()?.frame.maxY ?? 0
    let f = screen.frame
    return CGRect(x: f.minX, y: primaryTop - f.maxY, width: f.width, height: f.height)
}

/// Puts a window on `screen`, keeping its offset within whatever screen it was
/// on and nudging it back inside if it would hang off the edge. No-op when the
/// window is already there.
@MainActor func move(_ element: AXUIElement, frame knownFrame: CGRect? = nil,
                     from sourceScreen: NSScreen? = nil, onto screen: NSScreen) {
    guard let frame = knownFrame ?? axFrame(element) else { return }
    let fromScreen = sourceScreen ?? screenContaining(frame)
    guard fromScreen?.displayID != screen.displayID else { return }
    let to = cgFrame(of: screen)
    let from = fromScreen.map(cgFrame(of:)) ?? to
    let x = to.minX + (frame.minX - from.minX)
    let y = to.minY + (frame.minY - from.minY)
    setAXPosition(element, CGPoint(
        x: min(max(x, to.minX), max(to.minX, to.maxX - frame.width)),
        y: min(max(y, to.minY), max(to.minY, to.maxY - frame.height))))
}

@MainActor func listWindows(using locations: inout [WindowID: WindowLocation]) -> [WinInfo] {
    var out: [WinInfo] = []
    let now = Date()
    var nextOrder = locations.values.map(\.order).max().map { $0 + 1 } ?? 0
    for app in NSWorkspace.shared.runningApplications
    where app.activationPolicy == .regular {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        // A wedged app must not stall the tick.
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        guard let windows = axValue(axApp, kAXWindowsAttribute) as? [AXUIElement] else { continue }

        for w in windows {
            AXUIElementSetMessagingTimeout(w, 0.25)
            // Outlook and Calendar report their main window as AXDialog, so
            // filtering on AXStandardWindow alone drops real windows. Having a
            // minimize button is the honest test of "a window this dock should
            // manage", and it also excludes Finder's desktop window, which has
            // no subrole at all.
            guard axValue(w, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
                    || axValue(w, kAXMinimizeButtonAttribute) != nil
            else { continue }
            let minimized = axValue(w, kAXMinimizedAttribute) as? Bool ?? false
            let hidden = app.isHidden
            let id = WindowID(pid: app.processIdentifier, element: w)
            let old = locations[id]
            let reportedFrame = axFrame(w)
            // Some apps expose the minimized frame at the Dock's location and
            // others expose the old frame. Never let that transient value move
            // a stowed tile to the wrong display.
            let stowed = minimized || hidden
            let useCache = stowed || reportedFrame == nil
            guard let frame = (useCache ? old?.frame : nil) ?? reportedFrame else { continue }
            let displayID = (useCache ? old?.displayID : nil) ?? screenContaining(frame)?.displayID
            locations[id] = WindowLocation(frame: frame, displayID: displayID,
                                           order: old?.order ?? nextOrder, lastSeen: now)
            if old == nil { nextOrder += 1 }
            out.append(WinInfo(
                id: id,
                title: axValue(w, kAXTitleAttribute) as? String ?? app.localizedName ?? "",
                frame: frame,
                displayID: displayID,
                stowed: stowed,
                hasLiveFrame: reportedFrame != nil))
        }
    }
    // A few applications report the same AX window more than once.
    var seen = Set<WindowID>()
    return out.filter { seen.insert($0.id).inserted }
        .sorted { (locations[$0.id]?.order ?? .max) < (locations[$1.id]?.order ?? .max) }
}

@MainActor func listWindows() -> [WinInfo] {
    var locations: [WindowID: WindowLocation] = [:]
    return listWindows(using: &locations)
}

/// CG global point (y down, from primary top) -> Cocoa global point (y up, from primary bottom).
func cocoaPoint(_ p: CGPoint) -> CGPoint {
    let primaryTop = primaryScreen()?.frame.maxY ?? 0
    return CGPoint(x: p.x, y: primaryTop - p.y)
}

func screenContaining(_ cgRect: CGRect) -> NSScreen? {
    let c = cocoaPoint(CGPoint(x: cgRect.midX, y: cgRect.midY))
    return NSScreen.screens.first { $0.frame.contains(c) }
}

func screenOf(_ w: WinInfo) -> NSScreen? {
    if let id = w.displayID, let screen = NSScreen.screens.first(where: { $0.displayID == id }) {
        return screen
    }
    return screenContaining(w.frame)
}

/// Display currently hosting the real macOS Dock, which draws one window at
/// the dock level spanning exactly that display. Follows the Dock as it moves.
/// Returns nil while the Dock is auto-hidden -- that window goes off-screen.
func realDockScreen() -> CGDirectDisplayID? {
    let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
    guard let raw = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly], kCGNullWindowID
    ) as? [[String: Any]] else { return nil }

    for d in raw where d[kCGWindowLayer as String] as? Int == dockLevel {
        guard d[kCGWindowOwnerName as String] as? String == "Dock",
              let bd = d[kCGWindowBounds as String],
              let bounds = bd as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds),
              let id = NSScreen.screens.first(where: { screen in
                  guard let displayID = screen.displayID else { return false }
                  // Window bounds and CGDisplayBounds share Quartz's global
                  // top-left coordinate system. Avoid the Cocoa/Quartz flip
                  // used for AX window mapping, which can misidentify the
                  // Dock during a display handoff.
                  return CGDisplayBounds(displayID).contains(
                      CGPoint(x: rect.midX, y: rect.midY))
              })?.displayID
        else { continue }
        return id
    }
    return nil
}

// MARK: - Raising

/// Brings a window back on the screen whose strip was clicked, which is the
/// point of a per-screen dock: the tile you click decides where the window
/// lands. The move happens before un-minimizing, because AX position on a
/// minimized window sets the frame it will restore to -- setting it afterwards
/// would race the restore animation.
@MainActor func raise(_ w: WinInfo, onto screen: NSScreen) {
    let app = NSRunningApplication(processIdentifier: w.pid)
    app?.unhide()
    move(w.element, frame: w.stowed ? w.frame : nil, from: w.stowed ? screenOf(w) : nil, onto: screen)
    AXUIElementSetAttributeValue(w.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    AXUIElementSetAttributeValue(w.element, kAXMainAttribute as CFString, kCFBooleanTrue)
    AXUIElementPerformAction(w.element, kAXRaiseAction as CFString)
    app?.activate()
}

// MARK: - System Dock appearance

enum DockEdge: String { case bottom, left, right }

/// Mirrors whatever the user has set in System Settings -> Desktop & Dock.
/// Read fresh each tick, so changes land within a second without any
/// notification plumbing.
struct DockStyle: Equatable {
    var tile: CGFloat = 48
    var large: CGFloat = 128
    var magnify = false
    var edge: DockEdge = .bottom
    var autoHide = false
    var autoHideDelay: TimeInterval = 0.15
    var animationDuration: TimeInterval = 0.18
    var showIndicators = true
    var minimizeEffect = "genie"

    // Dock item bounds include two points between icon canvases. Indicators
    // sit inside a fixed inset, even when turned off or during magnification.
    let gap: CGFloat = 2
    let pad: CGFloat = 4
    let margin: CGFloat = 5
    static let iconInset: CGFloat = 7
    var thickness: CGFloat { tile + 2 * Self.iconInset }
    var radius: CGFloat { round(thickness * 0.28) }
    var isVertical: Bool { edge != .bottom }

    /// Compute in screen coordinates so expanding the panel never shifts the
    /// resting icon centres used to calculate the next magnification sample.
    func layout(in screen: NSRect, count: Int, pointer: NSPoint? = nil,
                magnification: CGFloat = 1) -> DockLayout {
        guard count > 0 else { return DockLayout(frame: .zero, glass: .zero, tiles: []) }
        let axis = isVertical ? screen.height : screen.width
        let n = CGFloat(count)
        let usable = max(1, axis - 2 * pad)
        let base = n * tile + (n - 1) * gap
        let scale = min(1, usable / base)
        let size = tile * scale
        let spacing = gap * scale
        let pitch = size + spacing
        let start = (axis - base * scale) / 2
        let cursor = pointer.map { isVertical ? screen.maxY - $0.y : $0.x - screen.minX }
        var sizes = [CGFloat](repeating: size, count: count)
        var leadingGrowth: CGFloat = 0
        if magnify, large > tile, let cursor {
            // A short display can run out of depth before it runs out of
            // space along the strip, even with a single tile.
            let maxSide = (isVertical ? screen.width : screen.height) - margin - 2 * Self.iconInset
            let maxGrowth = max(0, min((large - tile) * scale, maxSide - size))
            var trailingGrowth: CGFloat = 0
            // Measured from the Dock's resting centres, the falloff reaches
            // about three neighbours on either side of the hovered icon.
            for index in sizes.indices {
                let centre = start + CGFloat(index) * pitch + size / 2
                let distance = abs(cursor - centre) / (3.1 * pitch)
                guard distance < 1 else { continue }
                let growth = maxGrowth * magnification * cos(distance * .pi / 2)
                sizes[index] += growth
                let fraction = min(1, max(0, (cursor - centre) / size + 0.5))
                leadingGrowth += growth * fraction
                trailingGrowth += growth * (1 - fraction)
            }

            // Fit each side of the pointer independently. Compressing the whole
            // strip shifts the hovered window when one end hits the screen edge.
            let room = max(0, start - pad)
            if max(leadingGrowth, trailingGrowth) > room {
                // Fractional tile count before the cursor, excluding the gaps.
                let position = min(n, max(0, (cursor - start) / pitch))
                let whole = floor(position)
                let before = whole + min(1, (position - whole) * pitch / size)
                func fit(_ count: CGFloat, _ growth: CGFloat) -> CGFloat {
                    guard growth > room else { return 1 }
                    return (count * size + room) / (count * size + growth)
                }
                let leadingScale = fit(before, leadingGrowth)
                let trailingScale = fit(n - before, trailingGrowth)
                for index in sizes.indices {
                    let fraction = min(1, max(0, before - CGFloat(index)))
                    sizes[index] *= fraction * leadingScale + (1 - fraction) * trailingScale
                }
                leadingGrowth = min(leadingGrowth, room)
            }
        }

        let gaps = (n - 1) * spacing
        let requested = sizes.reduce(0, +)
        let length = min(axis, ceil(requested + gaps + 2 * pad))
        let origin = min(axis - length, max(0, round(start - leadingGrowth - pad)))
        let depth = ceil(max(tile, sizes.max() ?? tile) + 2 * Self.iconInset)
        let frame: NSRect
        let glass: NSRect
        switch edge {
        case .bottom:
            frame = NSRect(x: screen.minX + origin, y: screen.minY + margin,
                           width: length, height: depth)
            glass = NSRect(x: 0, y: 0, width: length, height: thickness)
        case .left, .right:
            let x = edge == .left ? screen.minX + margin : screen.maxX - margin - depth
            frame = NSRect(x: x, y: screen.maxY - origin - length, width: depth, height: length)
            glass = NSRect(x: edge == .left ? 0 : depth - thickness, y: 0,
                           width: thickness, height: length)
        }

        var offset = (length - requested - gaps) / 2
        let tiles = sizes.map { side -> NSRect in
            let extent = max(tile, side) + 2 * Self.iconInset
            defer { offset += side + spacing }
            if isVertical {
                return NSRect(x: edge == .left ? 0 : depth - extent, y: length - offset - side,
                              width: extent, height: side)
            }
            return NSRect(x: offset, y: 0, width: side, height: extent)
        }
        return DockLayout(frame: frame, glass: glass, tiles: tiles)
    }

    func shouldReveal(at point: NSPoint, in screen: NSRect, visiblePanel: NSRect?) -> Bool {
        guard screen.contains(point) else { return false }
        // Once revealed, keep the whole path from the edge to the tiles active.
        let distance: CGFloat
        switch edge {
        case .bottom: distance = point.y - screen.minY
        case .left: distance = point.x - screen.minX
        case .right: distance = screen.maxX - point.x
        }
        if distance <= 5 { return true }
        guard let panel = visiblePanel else { return false }
        if isVertical {
            return distance <= margin + panel.width && point.y >= panel.minY && point.y < panel.maxY
        }
        return distance <= margin + panel.height && point.x >= panel.minX && point.x < panel.maxX
    }

    static func current() -> DockStyle {
        let d = UserDefaults(suiteName: "com.apple.dock")
        func num(_ key: String, _ fallback: CGFloat) -> CGFloat {
            if let value = d?.object(forKey: key) as? NSNumber {
                return CGFloat(truncating: value)
            }
            return fallback
        }
        func flag(_ key: String, _ fallback: Bool) -> Bool {
            (d?.object(forKey: key) as? NSNumber)?.boolValue ?? fallback
        }
        let tile = min(max(num("tilesize", 48), 16), 256)
        let large = min(max(num("largesize", 128), tile), 512)
        let delay = min(max(num("autohide-delay", 0.15), 0), 2)
        return DockStyle(
            tile: tile,
            large: large,
            magnify: flag("magnification", false),
            edge: DockEdge(rawValue: d?.string(forKey: "orientation") ?? "") ?? .bottom,
            autoHide: flag("autohide", false),
            autoHideDelay: TimeInterval(delay),
            animationDuration: 0.18,
            showIndicators: flag("show-process-indicators", true),
            minimizeEffect: d?.string(forKey: "mineffect") ?? "genie"
        )
    }
}

// MARK: - Dock UI

struct DockLayout {
    let frame: NSRect  // screen coordinates
    let glass: NSRect  // panel coordinates
    let tiles: [NSRect]
}

final class WinButton: NSButton {
    var win: WinInfo!
    var icon: NSImage?
    var indicatorEdge: DockEdge = .bottom
    var showsIndicator = true

    override var isFlipped: Bool { true }

    // A workspace icon can choose a low-resolution representation at the
    // resting size. Resolve it once with enough pixels for Retina hover.
    static func artwork(_ image: NSImage?, maximumSize: CGFloat) -> NSImage? {
        let pixels = max(128, ceil(maximumSize * 2))
        var source = NSRect(x: 0, y: 0, width: pixels, height: pixels)
        guard let bitmap = image?.cgImage(forProposedRect: &source, context: nil, hints: nil)
        else { return image }
        return NSImage(cgImage: bitmap, size: source.size)
    }

    var iconRect: NSRect {
        let side = min(bounds.width, bounds.height)
        return NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2,
                      width: side, height: side)
    }

    var indicatorRect: NSRect {
        let d = min(4, min(bounds.width, bounds.height))
        let centre = switch indicatorEdge {
        case .bottom: NSPoint(x: bounds.midX, y: bounds.maxY - 6)
        case .left: NSPoint(x: bounds.minX + 6, y: bounds.midY)
        case .right: NSPoint(x: bounds.maxX - 6, y: bounds.midY)
        }
        return NSRect(x: centre.x - d / 2, y: centre.y - d / 2, width: d, height: d)
    }

    override func draw(_ dirtyRect: NSRect) {
        icon?.draw(in: iconRect, from: .zero, operation: .sourceOver,
                   fraction: isHighlighted ? 0.65 : 1, respectFlipped: true,
                   hints: [.interpolation: NSImageInterpolation.high.rawValue])
        guard showsIndicator, win != nil else { return }
        NSColor.labelColor.withAlphaComponent(0.55).setFill()
        NSBezierPath(ovalIn: indicatorRect).fill()
    }
}

final class DockContentView: NSView {
    let glass = NSGlassEffectView()
    var style = DockStyle()
    var strip: DockLayout? { didSet { needsLayout = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        glass.style = .regular
        glass.wantsLayer = true
        addSubview(glass)
    }
    required init?(coder: NSCoder) { fatalError() }

    var tiles: [WinButton] { subviews.compactMap { $0 as? WinButton } }

    override func layout() {
        super.layout()
        guard let strip else { return }
        glass.cornerRadius = style.radius
        glass.frame = strip.glass
        glass.layer?.cornerRadius = style.radius
        glass.layer?.borderWidth = 1
        glass.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        for (button, frame) in zip(tiles, strip.tiles) {
            button.frame = frame
        }
    }
}

/// Convert between the Quartz coordinates used by Accessibility and the
/// Cocoa coordinates used by NSScreen.visibleFrame.
func cocoaRect(fromCG rect: CGRect) -> NSRect {
    let top = primaryScreen()?.frame.maxY ?? 0
    return NSRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
}

func cgRect(fromCocoa rect: NSRect) -> CGRect {
    let top = primaryScreen()?.frame.maxY ?? 0
    return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
}

/// The portion of a display available to ordinary windows when SibDocks is
/// acting as a fixed Dock. visibleFrame already excludes the menu bar and the
/// real Dock; this adds SibDocks' own edge reservation on displays where it
/// is present.
func sibDocksUsableFrame(on screen: NSScreen, style: DockStyle) -> NSRect {
    var usable = screen.visibleFrame
    let screenFrame = screen.frame
    // Magnified icons are an interactive spill area. The permanent
    // reservation follows the dock's resting glass footprint; the expanded
    // hover state may temporarily overlay that extra headroom just like the
    // system Dock does.
    let reserved = style.margin + style.thickness

    switch style.edge {
    case .bottom:
        let minY = min(max(usable.minY, screenFrame.minY + reserved), usable.maxY)
        usable = NSRect(x: usable.minX, y: minY, width: usable.width,
                        height: max(0, usable.maxY - minY))
    case .left:
        let minX = min(max(usable.minX, screenFrame.minX + reserved), usable.maxX)
        usable = NSRect(x: minX, y: usable.minY,
                        width: max(0, usable.maxX - minX), height: usable.height)
    case .right:
        let maxX = min(max(usable.minX, screenFrame.maxX - reserved), usable.maxX)
        usable = NSRect(x: usable.minX, y: usable.minY,
                        width: max(0, maxX - usable.minX), height: usable.height)
    }
    return usable
}

/// Keeps a visible application window out of the SibDocks footprint. The
/// window is moved when it fits and resized first when it is larger than the
/// remaining usable area, matching the practical effect of a fixed system
/// Dock on zoomed windows.
@MainActor
@discardableResult
func keepWindowOutOfSibDocks(_ window: WinInfo, on screen: NSScreen,
                             style: DockStyle) -> CGRect? {
    guard !window.stowed, window.hasLiveFrame else { return nil }
    let usable = sibDocksUsableFrame(on: screen, style: style)
    let current = cocoaRect(fromCG: window.frame)
    // A window has to cross the display boundary before its centre is
    // reported on the destination display. During that transition its frame
    // is outside the source display (and may be in the gap between displays).
    // Do not clamp or resize it back to the source display, or dragging
    // between displays becomes impossible. This also leaves intentionally
    // spanning windows alone.
    guard screen.frame.contains(current) else { return nil }
    guard !usable.isEmpty, !usable.contains(current),
          axValue(window.element, "AXFullScreen") as? Bool != true else { return nil }

    let width = min(current.width, usable.width)
    let height = min(current.height, usable.height)
    let target = NSRect(
        x: min(max(current.minX, usable.minX), max(usable.minX, usable.maxX - width)),
        y: min(max(current.minY, usable.minY), max(usable.minY, usable.maxY - height)),
        width: width,
        height: height)
    let targetCG = cgRect(fromCocoa: target)

    let needsSizeChange = abs(target.width - current.width) > 0.5
        || abs(target.height - current.height) > 0.5
    // AX size changes preserve the top-left corner, unlike Cocoa's bottom-left.
    let needsPositionChange = abs(targetCG.minX - window.frame.minX) > 0.5
        || abs(targetCG.minY - window.frame.minY) > 0.5
    let sizeChanged = !needsSizeChange || setAXSize(window.element, target.size)
    let positionChanged = !needsPositionChange || setAXPosition(window.element, targetCG.origin)
    // Do not replace the cached restore frame when the app rejects either AX
    // write; the existing frame is safer than a target that was never applied.
    guard sizeChanged && positionChanged else { return nil }
    return targetCG
}

/// A separate click-through panel lets titles extend beyond either end of
/// the strip without enlarging its mouse-catching area.
final class DockTitlePanel: NSPanel {
    private let label = NSTextField(labelWithString: "")
    private let backdrop = NSVisualEffectView()
    private var tailX: CGFloat?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        level = .popUpMenu
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        contentView = backdrop
        label.font = .systemFont(ofSize: 14, weight: .light)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        backdrop.addSubview(label)
    }

    func show(_ title: String, at tile: NSRect, edge: DockEdge, in screen: NSRect) {
        if label.stringValue != title { label.stringValue = title }
        let width = min(ceil(label.intrinsicContentSize.width) + 28, min(420, screen.width - 24))
        let bubble = NSSize(width: width, height: 26)
        let tail: CGFloat = 6
        var box = NSRect(origin: .zero, size: bubble)
        var target = box
        if edge == .bottom {
            box.origin.y = tail
            target.size.height += tail
            target.origin = NSPoint(x: tile.midX - width / 2, y: tile.maxY - 4)
        } else {
            if edge == .left { box.origin.x = tail }
            target.size.width += tail
            target.origin.x = edge == .left ? tile.maxX - 4 : tile.minX - target.width + 4
            target.origin.y = tile.midY - bubble.height / 2
        }
        target.origin.x = round(max(screen.minX + 4, min(target.minX, screen.maxX - target.width - 4)))
        target.origin.y = round(max(screen.minY + 4, min(target.minY, screen.maxY - target.height - 4)))
        let x = edge == .bottom ? min(box.maxX - 14, max(box.minX + 14, round(tile.midX - target.minX)))
                               : (edge == .left ? 0 : target.width)
        let rebuildMask = frame.size != target.size || tailX != x
        if frame != target { setFrame(target, display: false) }
        if rebuildMask {
            tailX = x
            label.frame = box.insetBy(dx: 10, dy: 4)
            let path = NSBezierPath(roundedRect: box, xRadius: 13, yRadius: 13)
            let tip = NSBezierPath()
            if edge == .bottom {
                tip.move(to: NSPoint(x: x - 10, y: tail + 1))
                tip.curve(to: NSPoint(x: x, y: 0), controlPoint1: NSPoint(x: x - 4, y: tail),
                          controlPoint2: NSPoint(x: x - 2, y: 0))
                tip.curve(to: NSPoint(x: x + 10, y: tail + 1), controlPoint1: NSPoint(x: x + 2, y: 0),
                          controlPoint2: NSPoint(x: x + 4, y: tail))
            } else {
                let base = edge == .left ? box.minX + 1 : box.maxX - 1
                tip.move(to: NSPoint(x: base, y: box.midY - 7))
                tip.line(to: NSPoint(x: x, y: box.midY))
                tip.line(to: NSPoint(x: base, y: box.midY + 7))
            }
            tip.close()
            backdrop.maskImage = NSImage(size: target.size, flipped: false) { _ in
                NSColor.black.setFill()
                path.fill()
                tip.fill()
                return true
            }
            invalidateShadow()
        }
        if !isVisible { orderFront(nil) }
    }
}

final class DockPanel: NSPanel {
    private var titlePanel: DockTitlePanel?

    private var shown: [WinInfo] = []
    private var shownStyle: DockStyle?
    private var shownScreenID: CGDirectDisplayID?
    private var shownScreenFrame: NSRect = .zero
    /// The display this strip belongs to; clicking a tile sends the window here.
    private var homeScreen: NSScreen?
    private var hideWorkItem: DispatchWorkItem?
    private var hoverPoint: NSPoint?
    private var zoom: CGFloat = 0
    private var zoomTask: Task<Void, Never>?
    private var body: DockContentView { contentView as! DockContentView }
    var stateDidChange: (() -> Void)?

    init() {
        super.init(contentRect: .zero,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        // Match the system Dock's window-server level. The typed `.dock`
        // constant is deprecated even though the underlying level remains
        // the correct one, so use the current CoreGraphics value directly.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false  // the glass carries its own
        // The system Dock does not cover another app's true full-screen Space.
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        contentView = DockContentView()
    }

    override func orderOut(_ sender: Any?) {
        zoomTask?.cancel()
        titlePanel?.orderOut(nil)
        super.orderOut(sender)
    }

    func update(_ wins: [WinInfo], style: DockStyle, on screen: NSScreen) {
        let layoutChanged = style != shownStyle || screen.displayID != shownScreenID
            || screen.frame != shownScreenFrame
        // Keep button tracking and open context menus intact during AX moves.
        guard layoutChanged || !wins.elementsEqual(shown, by: { $0.matchesTile($1) }) else { return }
        let point = NSEvent.mouseLocation
        // A title or frame update must not hide a magnified tile under the pointer.
        let keepExpanded = !layoutChanged && wins.count == shown.count
            && isVisible && hoverPoint != nil && frame.contains(point)
        shown = wins
        shownStyle = style
        shownScreenID = screen.displayID
        shownScreenFrame = screen.frame
        homeScreen = screen
        body.style = style
        hoverPoint = nil
        cancelHide()
        body.tiles.forEach { $0.removeFromSuperview() }
        guard !wins.isEmpty else {
            orderOut(nil)
            return
        }

        var artwork: [pid_t: NSImage] = [:]
        for w in wins {
            let b = WinButton()
            b.win = w
            b.isBordered = false
            b.bezelStyle = .regularSquare
            b.imagePosition = .imageOnly
            b.imageScaling = .scaleProportionallyUpOrDown
            if artwork[w.pid] == nil {
                let image = NSRunningApplication(processIdentifier: w.pid)?.icon
                artwork[w.pid] = WinButton.artwork(image, maximumSize: style.magnify ? style.large : style.tile)
            }
            b.icon = artwork[w.pid]
            b.image = nil
            b.setAccessibilityLabel(w.title)
            b.alphaValue = w.stowed ? 0.45 : 1
            b.indicatorEdge = style.edge
            b.showsIndicator = style.showIndicators
            b.target = self
            b.action = #selector(click(_:))
            b.menu = nativeContextMenu(for: w)
            body.addSubview(b)
        }

        positionStrip(at: keepExpanded ? point : nil)
        if style.autoHide && !shouldReveal(at: point) {
            orderOut(nil)
        } else {
            reveal(animated: false)
            hover(point)
        }
    }

    private func shouldReveal(at point: NSPoint) -> Bool {
        guard let homeScreen else { return false }
        return body.style.shouldReveal(at: point, in: homeScreen.frame,
                                       visiblePanel: isVisible ? frame : nil)
    }

    func hover(_ screenPoint: NSPoint) {
        guard !shown.isEmpty else { return }
        if body.style.autoHide && !shouldReveal(at: screenPoint) {
            titlePanel?.orderOut(nil)
            scheduleHide()
            return
        }
        reveal(animated: true)
        let style = body.style
        let hitArea = frame.insetBy(dx: style.isVertical ? -style.margin : 0,
                                    dy: style.isVertical ? 0 : -style.margin)
        let point = hitArea.contains(screenPoint) && homeScreen?.frame.contains(screenPoint) == true
            ? screenPoint : nil
        guard point != hoverPoint else { return }
        positionStrip(at: point, animated: true)
    }

    private func positionStrip(at point: NSPoint?, animated: Bool = false) {
        let previous = hoverPoint
        hoverPoint = point
        if point == nil { titlePanel?.orderOut(nil) }
        // Track motion directly across the row. Ease only on entry and exit,
        // so the glass and icons stay in sync even if the pointer reverses.
        if animated, previous != nil, point != nil {
            renderStrip(at: point)
            return
        }
        zoomTask?.cancel()
        let target: CGFloat = point == nil ? 0 : 1
        guard animated, body.style.magnify, zoom != target,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            zoom = target
            renderStrip(at: point)
            return
        }
        let initial = zoom
        let start = CACurrentMediaTime()
        let duration = body.style.animationDuration
        zoomTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let t = min(1, (CACurrentMediaTime() - start) / duration)
                self.zoom = initial + (target - initial) * (1 - (1 - t) * (1 - t))
                self.renderStrip(at: self.hoverPoint ?? previous)
                if t >= 1 { break }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func renderStrip(at point: NSPoint?) {
        guard let screen = homeScreen, !shown.isEmpty else { return }
        let strip = body.style.layout(in: screen.frame, count: shown.count, pointer: point,
                                      magnification: zoom)
        if frame != strip.frame { setFrame(strip.frame, display: false) }
        body.strip = strip
        body.layoutSubtreeIfNeeded()
        guard let point = hoverPoint else { return }
        let local = NSPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        guard let index = strip.tiles.firstIndex(where: { $0.contains(local) }),
              !shown[index].title.isEmpty else {
            titlePanel?.orderOut(nil)
            return
        }
        if titlePanel == nil { titlePanel = DockTitlePanel() }
        titlePanel?.appearance = appearance
        let tile = strip.tiles[index].offsetBy(dx: frame.minX, dy: frame.minY)
        titlePanel?.show(shown[index].title, at: tile, edge: body.style.edge, in: screen.frame)
    }

    private func cancelHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }

    private func reveal(animated: Bool) {
        cancelHide()
        guard !isVisible else { return }
        alphaValue = 0
        orderFront(nil)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = body.style.animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().alphaValue = 1
            }
        } else {
            alphaValue = 1
        }
    }

    private func scheduleHide() {
        guard isVisible, hideWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideWorkItem = nil
            guard self.isVisible, !self.shouldReveal(at: NSEvent.mouseLocation) else { return }
            self.orderOut(nil)
            if self.hoverPoint != nil { self.positionStrip(at: nil) }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + body.style.autoHideDelay, execute: work)
    }

    /// Use AppKit's native contextual-menu presentation for both tracking and
    /// rendering. The menu inherits the user's current system appearance, so
    /// it stays consistent with macOS instead of maintaining a second custom
    /// menu surface in SibDocks.
    private func nativeContextMenu(for window: WinInfo) -> NSMenu {
        let app = NSRunningApplication(processIdentifier: window.pid)
        let menu = NSMenu()
        menu.autoenablesItems = false

        let showTitle = window.stowed ? "Open" : "Show"
        menu.addItem(nativeMenuItem(showTitle, #selector(menuShow(_:)), window))
        menu.addItem(nativeMenuItem("Show All Windows", #selector(menuShowAll(_:)), window,
                                   enabled: app != nil))
        menu.addItem(.separator())

        let options = NSMenu(title: "Options")
        options.addItem(nativeMenuItem("Show in Finder", #selector(menuShowInFinder(_:)), window,
                                       enabled: app?.bundleURL != nil))
        let optionsItem = NSMenuItem(title: "Options", action: nil, keyEquivalent: "")
        optionsItem.submenu = options
        menu.addItem(optionsItem)
        menu.addItem(.separator())

        menu.addItem(nativeMenuItem("Hide", #selector(menuHide(_:)), window,
                                   enabled: app != nil && !(app?.isHidden ?? true)))
        menu.addItem(nativeMenuItem("Quit", #selector(menuQuit(_:)), window, enabled: app != nil))
        return menu
    }

    private func nativeMenuItem(_ title: String, _ action: Selector, _ window: WinInfo,
                                enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        // The button owns its menu, so items must not retain the button.
        item.representedObject = window
        item.isEnabled = enabled
        return item
    }

    @objc private func menuShow(_ item: NSMenuItem) {
        guard let window = item.representedObject as? WinInfo, let homeScreen else { return }
        raise(window, onto: homeScreen)
    }

    @objc private func menuShowAll(_ item: NSMenuItem) {
        guard let selected = item.representedObject as? WinInfo else { return }
        let app = NSRunningApplication(processIdentifier: selected.pid)
        app?.unhide()
        for window in shown where window.pid == selected.pid {
            AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString,
                                         kCFBooleanFalse)
            AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        }
        app?.activate()
    }

    @objc private func menuShowInFinder(_ item: NSMenuItem) {
        guard let window = item.representedObject as? WinInfo,
              let url = NSRunningApplication(processIdentifier: window.pid)?.bundleURL
        else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func menuHide(_ item: NSMenuItem) {
        guard let window = item.representedObject as? WinInfo else { return }
        NSRunningApplication(processIdentifier: window.pid)?.hide()
        stateDidChange?()
    }

    @objc private func menuQuit(_ item: NSMenuItem) {
        guard let window = item.representedObject as? WinInfo else { return }
        NSRunningApplication(processIdentifier: window.pid)?.terminate()
        stateDidChange?()
    }

    @objc private func click(_ sender: WinButton) {
        titlePanel?.orderOut(nil)
        guard let homeScreen else { return }
        let wasStowed = sender.win.stowed
        raise(sender.win, onto: homeScreen)
        guard wasStowed, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        // Let the restored window use the same short Dock-style departure
        // animation as the system Dock. The exact Genie shader is private, so
        // this is a geometry equivalent that collapses toward the configured
        // edge; Scale collapses toward the icon's center.
        let original = sender.frame
        let collapsed: NSRect
        if body.style.minimizeEffect == "scale" {
            collapsed = NSRect(x: original.midX, y: original.midY,
                               width: 1, height: 1)
        } else {
            switch body.style.edge {
            case .bottom:
                collapsed = NSRect(x: original.minX, y: 0, width: original.width, height: 1)
            case .left:
                collapsed = NSRect(x: body.bounds.minX, y: original.minY, width: 1, height: original.height)
            case .right:
                collapsed = NSRect(x: body.bounds.maxX, y: original.minY, width: 1, height: original.height)
            }
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = body.style.animationDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sender.animator().frame = collapsed
            sender.animator().alphaValue = 0
        } completionHandler: { [weak sender] in
            // A rejected or delayed AX restore leaves the model unchanged.
            // Keep the original tile clickable until a refresh replaces it.
            Task { @MainActor [weak sender] in
                guard let sender, let view = sender.superview as? DockContentView else { return }
                sender.alphaValue = 0.45
                view.needsLayout = true
            }
        }
    }
}

// MARK: - App

private func accessibilityCallback(observer: AXObserver, element: AXUIElement,
                                   notification: CFString,
                                   refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let controller = Unmanaged<Controller>.fromOpaque(refcon).takeUnretainedValue()
    MainActor.assumeIsolated {
        controller.scheduleTick()
    }
}

@MainActor final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var docks: [CGDirectDisplayID: DockPanel] = [:]
    private var timer: Timer?
    private var dockOwnershipTimer: Timer?
    /// The last display known to host the real Dock. The Dock window can be
    /// absent while auto-hidden, so retain the last known host for that gap.
    private var lastDockHostScreen: CGDirectDisplayID?
    private var statusItem: NSStatusItem?  // also the only way to quit an LSUIElement app
    private var accessibilityItem: NSMenuItem?
    private var launchAtLoginItem: NSMenuItem?
    private let updates = UpdateController()
    private var hoverMonitor: Any?
    private var localHoverMonitor: Any?
    private var observers: [pid_t: AXObserver] = [:]
    private var observedWindows: Set<WindowID> = []
    private var locations: [WindowID: WindowLocation] = [:]
    private var tickPending = false

    func applicationDidFinishLaunching(_: Notification) {
        NSApp.applicationIconImage = runtimeIcon()
        installStatusItem()
        if CommandLine.arguments.contains("--selftest") {
            // Let AppKit lay out the real status button before capturing it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let button = self.statusItem?.button,
                      let bitmap = button.bitmapImageRepForCachingDisplay(in: button.bounds)
                else { exit(1) }
                button.cacheDisplay(in: button.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
                FileHandle.standardOutput.write(png)
                exit(0)
            }
            return
        }
        if !AXIsProcessTrustedWithOptions(
            ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        ) {
            NSLog("SibDocks: waiting for Accessibility approval...")
        }
        start()
        updates.start()
    }

    private func installStatusItem() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.image = menuIcon()
            button.toolTip = "SibDocks"
            button.setAccessibilityLabel("SibDocks")
        }
        let menu = NSMenu()
        menu.delegate = self
        // The permission item has a valid target even when access is granted.
        // AppKit's automatic validation would re-enable it in that state.
        menu.autoenablesItems = false
        let accessibility = NSMenuItem(
            title: "Accessibility Access Required…",
            action: #selector(openAccessibilitySettings(_:)),
            keyEquivalent: ""
        )
        accessibility.target = self
        menu.addItem(accessibility)
        accessibilityItem = accessibility

        let launchAtLogin = NSMenuItem(
            title: "Start SibDocks at Login",
            action: #selector(toggleLaunchAtLogin(_:)),
            keyEquivalent: ""
        )
        launchAtLogin.target = self
        menu.addItem(launchAtLogin)
        launchAtLoginItem = launchAtLogin
        updateLaunchAtLoginMenuItem()
        menu.addItem(.separator())

        updates.addItems(to: menu)
        menu.addItem(.separator())

        let support = NSMenu(title: "Support SibDocks")
        for (title, link) in [
            ("Sponsor on GitHub", "https://github.com/sponsors/Artlands"),
            ("Donate via PayPal", "https://paypal.me/lijie0416")
        ] {
            let option = support.addItem(withTitle: title, action: #selector(openSupportLink(_:)),
                                         keyEquivalent: "")
            option.target = self
            option.representedObject = URL(string: link)
        }
        let supportItem = menu.addItem(withTitle: support.title, action: nil, keyEquivalent: "")
        supportItem.submenu = support
        menu.addItem(.separator())

        let quit = menu.addItem(withTitle: "Quit SibDocks",
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        item.menu = menu
        statusItem = item
    }

    // Reopening an LSUIElement app normally has no visible effect. Provide
    // the same controls even if the menu bar is full or its icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let menu = statusItem?.menu else { return false }
        sender.activate()
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        return false
    }

    private func start() {
        guard timer == nil else { return }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }

        // Global monitors skip events delivered to our own panels.
        hoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateHover() }
        }
        localHoverMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            MainActor.assumeIsolated { self?.updateHover() }
            return event
        }

        // Keep a low-frequency reconciliation pass for apps that do not emit
        // the AX notifications needed to describe minimization reliably.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Moving the real Dock between displays does not reliably emit a
        // screen-parameter notification. Check only its ownership frequently;
        // run the expensive Accessibility reconciliation when that ownership
        // actually changes.
        dockOwnershipTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let current = realDockScreen() ?? self.lastDockHostScreen
                guard current != self.lastDockHostScreen else { return }
                self.tick()
            }
        }
        tick()
    }

    private func updateHover() {
        let point = NSEvent.mouseLocation
        for dock in docks.values { dock.hover(point) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        let trusted = AXIsProcessTrusted()
        accessibilityItem?.title = trusted
            ? "Accessibility Access Granted"
            : "Accessibility Access Required…"
        accessibilityItem?.isEnabled = !trusted
        updateLaunchAtLoginMenuItem()
    }

    @objc private func openSupportLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openAccessibilitySettings(_ sender: NSMenuItem) {
        let urls = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ]
        for rawURL in urls {
            guard let url = URL(string: rawURL), NSWorkspace.shared.open(url) else { continue }
            return
        }
    }

    private func updateLaunchAtLoginMenuItem() {
        launchAtLoginItem?.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            updateLaunchAtLoginMenuItem()
        } catch {
            updateLaunchAtLoginMenuItem()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn’t update Start at Login"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private func menuIcon() -> NSImage {
        // Give the menu bar concrete template bitmaps at both display scales.
        let size = NSSize(width: 20, height: 12)
        let image = NSImage(size: size)
        for scale in [1, 2] {
            guard let context = CGContext(data: nil, width: 20 * scale, height: 12 * scale,
                                          bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { continue }
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.setFillColor(gray: 0, alpha: 1)
            let bar = CGRect(x: 0, y: 7, width: 13, height: 5)
            let dot = CGRect(x: 15, y: 7, width: 5, height: 5)
            for _ in 0..<2 {
                context.addPath(CGPath(roundedRect: bar, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                context.fillPath()
                context.fillEllipse(in: dot)
                context.translateBy(x: size.width, y: size.height)
                context.scaleBy(x: -1, y: -1)
            }
            guard let bitmap = context.makeImage() else { continue }
            let rep = NSBitmapImageRep(cgImage: bitmap)
            rep.size = size
            image.addRepresentation(rep)
        }
        image.accessibilityDescription = "SibDocks"
        image.isTemplate = true
        return image
    }

    private func runtimeIcon() -> NSImage {
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
              let image = NSImage(contentsOf: url)
        else { return menuIcon() }
        return image
    }

    func scheduleTick() {
        guard !tickPending else { return }
        tickPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.tickPending = false
            self.tick()
        }
    }

    func applicationWillTerminate(_: Notification) {
        updates.stop()
        if let hoverMonitor {
            NSEvent.removeMonitor(hoverMonitor)
        }
        if let localHoverMonitor {
            NSEvent.removeMonitor(localHoverMonitor)
        }
        timer?.invalidate()
        dockOwnershipTimer?.invalidate()
        for observer in observers.values {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observers.removeAll()
        docks.values.forEach { $0.orderOut(nil) }
    }

    private func updateAccessibilityObservers(for windows: [WinInfo]) {
        let pids = Set(windows.map(\.pid))
        for pid in Array(observers.keys) where !pids.contains(pid) {
            if let observer = observers.removeValue(forKey: pid) {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            }
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for pid in pids where observers[pid] == nil {
            var observer: AXObserver?
            guard AXObserverCreate(pid, accessibilityCallback, &observer) == .success,
                  let observer else { continue }
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, 0.25)
            for notification in [
                kAXWindowCreatedNotification,
                kAXUIElementDestroyedNotification,
                kAXApplicationHiddenNotification,
                kAXApplicationShownNotification
            ] {
                AXObserverAddNotification(observer, appElement, notification as CFString, refcon)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            observers[pid] = observer
        }

        // Avoid repeating every AX registration on every move notification.
        observedWindows.formIntersection(windows.map(\.id))
        for window in windows where !observedWindows.contains(window.id) {
            guard let observer = observers[window.pid] else { continue }
            let notifications: [String] = [
                kAXUIElementDestroyedNotification,
                kAXWindowMiniaturizedNotification,
                kAXWindowDeminiaturizedNotification,
                kAXMovedNotification,
                kAXResizedNotification,
                kAXTitleChangedNotification,
                kAXValueChangedNotification
            ]
            var retry = false
            for notification in notifications {
                let result = AXObserverAddNotification(observer, window.element, notification as CFString, refcon)
                if result == .cannotComplete { retry = true; break }
            }
            if !retry { observedWindows.insert(window.id) }
        }
    }

    private func tick() {
        // AX queries can wait for the per-application messaging timeout when
        // macOS has not granted Accessibility to this binary. Do not block
        // the main thread on every running app while waiting for approval:
        // the regular one-second poll resumes enumeration after approval.
        let wins = AXIsProcessTrusted()
            ? listWindows(using: &locations)
            : []
        updateAccessibilityObservers(for: wins)
        let liveIDs = Set(wins.map(\.id))
        let now = Date()
        // Keep a briefly missing app's last display so an AX timeout during a
        // minimize transition cannot strand its tile. Closed windows are
        // discarded after the grace period.
        locations = locations.filter {
            liveIDs.contains($0.key) || now.timeIntervalSince($0.value.lastSeen) < 30
        }

        var byScreen: [CGDirectDisplayID: [WinInfo]] = [:]
        for w in wins {
            guard let s = screenOf(w), let id = s.displayID else { continue }
            byScreen[id, default: []].append(w)
        }
        let style = DockStyle.current()
        // The display currently hosting the system Dock is left to it. Every
        // other display gets a SibDocks strip, including the primary display
        // after the system Dock moves to an extended display.
        let primaryID = primaryScreen()?.displayID
        let screenIDs = Set(NSScreen.screens.compactMap(\.displayID))
        let detectedDockHost = realDockScreen()
        let dockHost = detectedDockHost
            ?? (lastDockHostScreen.flatMap { screenIDs.contains($0) ? $0 : nil })
            ?? primaryID
        lastDockHostScreen = dockHost
        // Remove panels when a display disconnects or takes over the real Dock.
        let live = screenIDs.subtracting([dockHost].compactMap { $0 })
        for (id, dock) in Array(docks) where !live.contains(id) {
            dock.orderOut(nil); docks[id] = nil
        }

        // A third-party window cannot change NSScreen.visibleFrame the way
        // the private system Dock does. Enforce the same usable-area rule for
        // visible windows through the Accessibility permission SibDocks
        // already requires. Auto-hidden docks intentionally overlay content
        // only while revealed, like the system Dock, so they do not reserve a
        // permanent strip.
        // AX moved notifications arrive while the user is dragging a window.
        // Defer reservation writes until the drag ends; otherwise a transient
        // position at the edge can fight the user's drag gesture.
        if !style.autoHide && NSEvent.pressedMouseButtons == 0 {
            for screen in NSScreen.screens {
                guard let id = screen.displayID, live.contains(id),
                      let screenWindows = byScreen[id], !screenWindows.isEmpty
                else { continue }
                for window in screenWindows {
                    if let adjusted = keepWindowOutOfSibDocks(window, on: screen, style: style) {
                        locations[window.id]?.frame = adjusted
                    }
                }
            }
        }

        for screen in NSScreen.screens {
            guard let id = screen.displayID, live.contains(id) else { continue }
            let dock = docks[id] ?? {
                let d = DockPanel(); docks[id] = d; return d
            }()
            if dock.stateDidChange == nil {
                dock.stateDidChange = { [weak self] in self?.scheduleTick() }
            }
            dock.update(byScreen[id] ?? [], style: style, on: screen)
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}

let app = NSApplication.shared

if CommandLine.arguments.contains("--selftest") && !CommandLine.arguments.contains("--menu-icon") {
    guard let mainScreen = primaryScreen() else {
        print("selftest requires an active WindowServer session")
        exit(2)
    }
    let primaryTop = mainScreen.frame.maxY
    for y in [0.0, 100.0, primaryTop] {  // CG<->Cocoa flip is its own inverse
        let p = CGPoint(x: 5, y: y)
        assert(cocoaPoint(cocoaPoint(p)) == p)
    }
    // Check the same layout used to position live panels on all three edges.
    let testScreen = NSRect(x: -900, y: -250, width: 800, height: 600)
    for edge in [DockEdge.bottom, .left, .right] {
        let native = DockStyle(tile: 42, large: 72, magnify: true, edge: edge)
        let rest = native.layout(in: testScreen, count: 6)
        var noDots = native
        noDots.showIndicators = false
        assert(noDots.layout(in: testScreen, count: 6).frame == rest.frame)
        let along: (NSRect) -> CGFloat = { native.isVertical ? $0.midY : $0.midX }
        let extent: (NSRect) -> CGFloat = { native.isVertical ? $0.height : $0.width }
        let depth: (NSRect) -> CGFloat = { native.isVertical ? $0.width : $0.height }
        assert(depth(rest.glass) == 56 && extent(rest.glass) == 270)
        assert(rest.tiles.allSatisfy { extent($0) == 42 })
        assert(abs(along(rest.tiles[1]) - along(rest.tiles[0])) == 44)
        let button = WinButton(frame: rest.tiles[0])
        button.indicatorEdge = edge
        let icon = button.iconRect
        assert(icon.width == 42 && icon.height == 42)
        button.showsIndicator = false
        assert(button.iconRect == icon)
        switch edge {
        case .bottom: assert(button.indicatorRect.midY == button.bounds.maxY - 6)
        case .left: assert(button.indicatorRect.midX == 6)
        case .right: assert(button.indicatorRect.midX == button.bounds.maxX - 6)
        }
        for index in rest.tiles.indices {
            let target = rest.tiles[index].offsetBy(dx: rest.frame.minX, dy: rest.frame.minY)
            let point = NSPoint(x: target.midX, y: target.midY)
            let zoom = native.layout(in: testScreen, count: 6, pointer: point)
            let entering = native.layout(in: testScreen, count: 6, pointer: point, magnification: 0.5)
            assert(abs(extent(entering.tiles[index]) - 57) < 0.01)
            let hovered = zoom.tiles[index].offsetBy(dx: zoom.frame.minX, dy: zoom.frame.minY)
            assert(abs(extent(hovered) - 72) < 0.01 && abs(along(hovered) - along(target)) <= 1)
            assert(zoom.tiles.allSatisfy { extent($0) <= 72 })
            assert(depth(zoom.glass) == 56 && extent(zoom.glass) == extent(zoom.frame))
            for (a, b) in zip(zoom.tiles, zoom.tiles.dropFirst()) { assert(!a.intersects(b)) }
        }

        let screen = testScreen
        let style = DockStyle(tile: 128, large: 192, magnify: true, edge: edge, autoHide: true)
        let panel = style.layout(in: screen, count: 2).frame
        let tilePoint = NSPoint(x: panel.midX, y: panel.midY)
        assert(!style.shouldReveal(at: tilePoint, in: screen, visiblePanel: nil))
        assert(style.shouldReveal(at: tilePoint, in: screen, visiblePanel: panel))
        func pointFromEdge(_ distance: CGFloat) -> NSPoint {
            switch edge {
            case .bottom: NSPoint(x: panel.midX, y: screen.minY + distance)
            case .left: NSPoint(x: screen.minX + distance, y: panel.midY)
            case .right: NSPoint(x: screen.maxX - distance, y: panel.midY)
            }
        }
        assert(style.shouldReveal(at: pointFromEdge(1), in: screen, visiblePanel: nil))
        let gap = pointFromEdge(style.margin / 2)
        assert(style.shouldReveal(at: gap, in: screen, visiblePanel: panel))
        assert(!style.shouldReveal(at: NSPoint(x: screen.midX, y: screen.midY),
                                   in: screen, visiblePanel: panel))

        for point in [nil, tilePoint] {
            let crowded = style.layout(in: screen, count: 64, pointer: point)
            assert(screen.contains(crowded.frame), "panel escaped display on \(edge)")
            let bounds = NSRect(origin: .zero, size: crowded.frame.size)
            let frames = crowded.tiles
            assert(frames.allSatisfy { !$0.isEmpty && bounds.contains($0) })
            for (a, b) in zip(frames, frames.dropFirst()) {
                assert(!a.intersects(b), "compressed tiles overlap on \(edge)")
            }
        }

        let small = NSRect(x: 0, y: 0, width: 480, height: 480)
        let oversized = DockStyle(tile: 128, large: 512, magnify: true, edge: edge)
        let single = oversized.layout(in: small, count: 1, pointer: NSPoint(x: 240, y: 240))
        assert(small.contains(single.frame), "magnification exceeded the display depth")

        // Exercise both near-full and compressed strips away from the midpoint.
        for count in [18, 64] {
            let resting = native.layout(in: screen, count: count)
            for (index, tile) in resting.tiles.enumerated() {
                let point = NSPoint(x: resting.frame.minX + tile.midX,
                                    y: resting.frame.minY + tile.midY)
                let zoom = native.layout(in: screen, count: count, pointer: point)
                assert(screen.contains(zoom.frame))
                assert(zoom.tiles[index].offsetBy(dx: zoom.frame.minX, dy: zoom.frame.minY)
                    .contains(point), "magnification changed the target on \(edge) at \(index)")
            }
        }
    }
    print("layout and auto-hide ok (bottom/left/right, magnified + resting + crowded)")

    // Reservation geometry: every fixed edge must leave the resting panel
    // footprint outside the area available to application windows.
    for edge in [DockEdge.bottom, .left, .right] {
        let style = DockStyle(tile: 42, large: 72, magnify: true, edge: edge)
        let usable = sibDocksUsableFrame(on: mainScreen, style: style)
        let f = mainScreen.frame
        let reserved = style.margin + style.thickness
        switch edge {
        case .bottom:
            assert(usable.minY >= f.minY + reserved - 0.01,
                   "bottom Dock footprint is not reserved")
        case .left:
            assert(usable.minX >= f.minX + reserved - 0.01,
                   "left Dock footprint is not reserved")
        case .right:
            assert(usable.maxX <= f.maxX - reserved + 0.01,
                   "right Dock footprint is not reserved")
        }
    }
    print("reservation geometry ok (bottom/left/right)")

    if CommandLine.arguments.contains("--dump") {
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.25)
            var v: CFTypeRef?
            let t0 = Date()
            let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &v)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let ws = v as? [AXUIElement]
            print("\(app.localizedName ?? "?") hidden=\(app.isHidden) err=\(err.rawValue) "
                + "windows=\(ws?.count ?? -1) in \(ms)ms")
            for w in ws ?? [] {
                print("    sub=\(axValue(w, kAXSubroleAttribute) as? String ?? "nil")"
                    + " min=\(axValue(w, kAXMinimizedAttribute) as? Bool ?? false)"
                    + " frame=\(axFrame(w).map(String.init(describing:)) ?? "nil")"
                    + " minBtn=\(axValue(w, kAXMinimizeButtonAttribute) != nil)"
                    + " title=\((axValue(w, kAXTitleAttribute) as? String ?? "-").prefix(36))")
            }
        }
        exit(0)
    }

    // Exercises exactly what clicking a tile does, since a synthetic click
    // would need Accessibility for this process too.
    if let i = CommandLine.arguments.firstIndex(of: "--restore"),
       let name = CommandLine.arguments.dropFirst(i + 1).first {
        let onDockScreen = realDockScreen()
        guard let target = NSScreen.screens.first(where: { $0.displayID != onDockScreen })
        else { print("every screen has the real Dock"); exit(1) }
        guard let w = listWindows().first(where: {
            NSRunningApplication(processIdentifier: $0.pid)?.localizedName == name
        }) else { print("no window for \(name)"); exit(1) }
        print("before: frame=\(w.frame) stowed=\(w.stowed) screen=\(screenOf(w)?.localizedName ?? "none")")
        raise(w, onto: target)
        usleep(800_000)
        let now = listWindows().first { CFEqual($0.element, w.element) }
        print("after:  frame=\(now?.frame.debugDescription ?? "gone") "
            + "stowed=\(now?.stowed ?? false) screen=\(now.flatMap(screenOf)?.localizedName ?? "none")")
        print("target was \(target.localizedName)")
        exit(0)
    }

    // Window enumeration is Accessibility-only now, so an untrusted binary sees
    // nothing. Run this from SibDocks.app, not from .build.
    print("accessibility trusted: \(AXIsProcessTrusted())")

    let wins = listWindows()
    var unmatched = 0
    for w in wins {
        if let s = screenOf(w) {
            print("[\(s.localizedName)]\(w.stowed ? " (stowed)" : "") \(w.title)")
        }
        else { unmatched += 1; print("[unmatched] \(w.title) \(w.frame)") }
    }
    assert(wins.isEmpty || unmatched < wins.count, "no window mapped to a screen -- coord flip is wrong")
    let taken = realDockScreen()
    let style = DockStyle.current()
    print("style: \(style)")
    print("real Dock on: " + (NSScreen.screens.first { $0.displayID == taken }?.localizedName ?? "none (auto-hidden?)"))
    print("\(wins.count) windows, \(unmatched) unmatched, \(NSScreen.screens.count) screen(s)")
    exit(0)
}

let controller = Controller()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.run()
