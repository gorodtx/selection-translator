import AppKit

@MainActor
enum TranslationWindowLevel {
    static func lookup(from source: SelectionCapture.Source, at point: CGPoint) -> NSWindow.Level {
        switch source {
        case let .local(window):
            guard window.screen?.frame.contains(point) == true else { return .floating }
            return min(max(.floating, window.level), NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1))
        case let .external(pid):
            guard let pid, pid != ProcessInfo.processInfo.processIdentifier else { return .floating }
            let point = quartzRect(CGRect(origin: point, size: CGSize(width: 1, height: 1)))
            return aboveSource([pid], intersecting: point, windows: visibleWindows())
        }
    }

    static func capture(on display: CGRect, at point: CGPoint, activePID: pid_t?) -> NSWindow.Level {
        let windows = visibleWindows()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var sources = Set([activePID].compactMap { $0 })
        // On a second monitor the application under the capture shortcut's pointer
        // can differ from the active one. Consider only that source and the active app.
        let pointer = quartzRect(CGRect(origin: point, size: CGSize(width: 1, height: 1)))
        for row in windows {
            guard let pid = row[kCGWindowOwnerPID as String] as? Int32, pid != ownPID,
                  overlaps(row, pointer) else { continue }
            if sources.contains(pid) { break }
            if NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular {
                sources.insert(pid)
                break
            }
        }
        sources.remove(ownPID)
        let level = aboveSource(sources, intersecting: quartzRect(display), windows: windows)
        // Keep translations that were already open beneath the new frame.
        return NSApp.windows.reduce(level) { result, window in
            guard (window is TranslationPanel || window is AnkiDialogWindow), window.isVisible,
                  window.isOnActiveSpace, window.frame.intersects(display) else { return result }
            return max(result, window.level)
        }
    }

    private static func visibleWindows() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    // Quartz's origin is the upper left of the primary display, including when
    // the rectangle itself is on a display above, below or left of that one.
    static func quartzRect(_ rect: CGRect, primaryTop: CGFloat? = nil) -> CGRect {
        let top = primaryTop ?? NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func overlaps(_ row: [String: Any], _ area: CGRect) -> Bool {
        guard (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
        return rect.intersects(area)
    }

    private static func aboveSource(
        _ pids: Set<pid_t>, intersecting area: CGRect, windows: [[String: Any]]
    ) -> NSWindow.Level {
        // Media viewers can use the popup-menu level. Never chase a system shielding level.
        var result = NSWindow.Level.floating
        for row in windows {
            guard let pid = row[kCGWindowOwnerPID as String] as? Int32, pids.contains(pid),
                  let level = row[kCGWindowLayer as String] as? Int,
                  (NSWindow.Level.floating.rawValue ... NSWindow.Level.popUpMenu.rawValue).contains(level),
                  overlaps(row, area) else { continue }
            result = max(result, NSWindow.Level(rawValue: level + 1))
        }
        return result
    }
}
