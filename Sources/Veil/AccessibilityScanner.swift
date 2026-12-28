import AppKit
import ApplicationServices
import VeilCore

struct ScanResult {
    var window: AXUIElement?
    var focusedElement: AXUIElement?
    var rectangles: [CGRect] = []
    var labels: Set<String> = []
    var inspected = 0
    var unsupported = 0
    var broadMasks = 0
    var limited = false
    var message: String?
}

enum AXRead {
    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }
    static func parameter(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(element, name as CFString, value, &result) == .success ? result : nil
    }
    static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }
    static func unpack<T>(_ value: CFTypeRef?, _ type: AXValueType, into result: inout T) -> Bool {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        let ax = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(ax) == type else { return false }
        return withUnsafeMutablePointer(to: &result) { AXValueGetValue(ax, type, $0) }
    }
    static func frame(_ element: AXUIElement) -> CGRect? {
        var point = CGPoint.zero; var size = CGSize.zero
        guard unpack(attribute(element, kAXPositionAttribute), .cgPoint, into: &point),
              unpack(attribute(element, kAXSizeAttribute), .cgSize, into: &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }
    static func bounds(_ element: AXUIElement, range: NSRange) -> CGRect? {
        var r = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &r) else { return nil }
        var rect = CGRect.zero
        guard unpack(parameter(element, kAXBoundsForRangeParameterizedAttribute, value), .cgRect, into: &rect),
              !rect.isNull, !rect.isInfinite, rect.width > 0, rect.height > 0 else { return nil }
        return rect
    }
}

enum AccessibilityScanner {
    private static let textRoles = [kAXTextAreaRole, kAXTextFieldRole, kAXStaticTextRole]

    static func scan(pid: pid_t, matcher: Matcher, onFocusedMasks: ([CGRect]) -> Void) -> ScanResult {
        var result = ScanResult()
        let deadline = Date().addingTimeInterval(0.12)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.03)
        guard let window = AXRead.element(AXRead.attribute(app, kAXFocusedWindowAttribute)),
              let windowFrame = AXRead.frame(window) else {
            result.message = "No accessible front window."
            return result
        }
        result.window = window
        var inspectedFocusRole: String?
        if Date() < deadline, let focused = AXRead.element(AXRead.attribute(app, kAXFocusedUIElementAttribute)) {
            result.focusedElement = focused
            if Date() < deadline, let role = AXRead.attribute(focused, kAXRoleAttribute) as? String,
               textRoles.contains(role), Date() < deadline, let frame = AXRead.frame(focused),
               frame.intersects(windowFrame) {
                inspectedFocusRole = role
                inspect(focused, role: role, region: frame.intersection(windowFrame), matcher: matcher, deadline: deadline, result: &result)
                if !result.rectangles.isEmpty { onFocusedMasks(result.rectangles) }
            }
        }
        var queue = [window]; var index = 0
        while index < queue.count && index < 800 && result.rectangles.count < 128 && Date() < deadline {
            let element = queue[index]; index += 1
            if let inspectedFocusRole, let focus = result.focusedElement, CFEqual(element, focus) {
                if inspectedFocusRole == kAXTextAreaRole { continue }
            } else if let role = AXRead.attribute(element, kAXRoleAttribute) as? String, textRoles.contains(role), Date() < deadline {
                if let frame = AXRead.frame(element) {
                    inspect(element, role: role, region: frame.intersection(windowFrame), matcher: matcher, deadline: deadline, result: &result)
                } else {
                    result.unsupported += 1
                }
                if role == kAXTextAreaRole { continue }
            }
            guard Date() < deadline, result.rectangles.count < 128 else {
                result.limited = true; break
            }
            if queue.count == 800 { result.limited = true; continue }
            var children: CFArray?
            if AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, 800 - queue.count, &children) == .success,
               let children = children as? [AXUIElement] { queue.append(contentsOf: children) }
        }
        result.limited = result.limited || index < queue.count
        return result
    }

    private static func inspect(_ element: AXUIElement, role: String, region: CGRect, matcher: Matcher, deadline: Date, result: inout ScanResult) {
        guard !region.isNull, region.width > 0, region.height > 0 else { return }
        guard Date() < deadline else { result.limited = true; return }
        var visible = CFRange(location: 0, length: 0)
        let hasVisible = AXRead.unpack(AXRead.attribute(element, kAXVisibleCharacterRangeAttribute), .cfRange, into: &visible)
        if hasVisible && visible.length == 0 { return }
        var text: String?
        var offset = 0
        if hasVisible, visible.location >= 0, visible.length > 0, visible.length <= 100_000 {
            offset = visible.location
            if Date() < deadline, let range = AXValueCreate(.cfRange, &visible) {
                text = AXRead.parameter(element, kAXStringForRangeParameterizedAttribute, range) as? String
            }
            if text == nil, Date() < deadline, let value = AXRead.attribute(element, kAXValueAttribute) as? String {
                let ns = value as NSString
                if visible.location <= ns.length && visible.length <= ns.length - visible.location {
                    text = ns.substring(with: NSRange(location: visible.location, length: visible.length))
                }
            }
        } else if role != kAXTextAreaRole, Date() < deadline {
            text = (AXRead.attribute(element, kAXValueAttribute) as? String) ?? (AXRead.attribute(element, kAXTitleAttribute) as? String)
        }
        guard let text, text.utf16.count <= 100_000 else { result.unsupported += 1; return }
        result.inspected += 1
        let matches = matcher.matches(in: text, offset: offset)
        let firstMask = result.rectangles.count
        for match in matches {
            result.labels.formUnion(match.labels)
        }
        for match in matches {
            guard let pieces = lineBounds(element, range: match.range, region: region, deadline: deadline) else {
                result.rectangles.removeSubrange(firstMask...)
                result.rectangles.append(region)
                result.broadMasks += 1
                return
            }
            let remaining = 128 - result.rectangles.count
            result.rectangles.append(contentsOf: pieces.prefix(remaining))
            if result.rectangles.count == 128 { result.limited = true; return }
        }
    }

    private static func lineBounds(_ element: AXUIElement, range: NSRange, region: CGRect, deadline: Date) -> [CGRect]? {
        func bounds(_ start: Int, _ length: Int = 1) -> CGRect? {
            guard Date() < deadline else { return nil }
            return AXRead.bounds(element, range: NSRange(location: start, length: length))
        }
        func clipped(_ rect: CGRect) -> CGRect? {
            let rect = rect.intersection(region)
            return !rect.isNull && !rect.isEmpty ? rect : nil
        }
        let end = NSMaxRange(range)
        guard let first = bounds(range.location) else { return nil }
        if range.length == 1 { return clipped(first).map { [$0] } ?? [] }
        guard let last = bounds(end - 1) else { return nil }
        if abs(first.minY - last.minY) < 2 && abs(first.height - last.height) < 2 {
            guard let rect = bounds(range.location, range.length) else { return nil }
            return clipped(rect).map { [$0] } ?? []
        }
        var pieces: [CGRect] = []
        var start = range.location
        var firstOnLine = first
        while start < end {
            let lineY = firstOnLine.minY
            var low = start + 1
            var high = abs(last.minY - lineY) < 2 ? end : end - 1
            if high < end {
                while low < high {
                    let middle = low + (high - low) / 2
                    guard let probe = bounds(middle) else { return nil }
                    if abs(probe.minY - lineY) < 2 { low = middle + 1 }
                    else { high = middle }
                }
            }
            guard let rect = high == start + 1 ? firstOnLine : bounds(start, high - start) else { return nil }
            if let rect = clipped(rect) { pieces.append(rect) }
            start = high
            if start < end {
                guard let rect = start == end - 1 ? last : bounds(start) else { return nil }
                firstOnLine = rect
            }
        }
        return pieces
    }
}
