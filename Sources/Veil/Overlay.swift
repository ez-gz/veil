import AppKit
import VeilCore

final class MaskPanel: NSPanel {
    private var appliedFrame: NSRect?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(at frame: NSRect) {
        if appliedFrame != frame {
            setFrame(frame, display: true)
            appliedFrame = frame
        }
        if !isVisible { orderFrontRegardless() }
    }

    func hide() {
        if isVisible { orderOut(nil) }
    }
}

final class MaskView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let radius = min(4, bounds.width / 2, bounds.height / 2)
        NSColor(calibratedWhite: 0.11, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        let inset: CGFloat = 0.375
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset),
                                  xRadius: max(0, radius - inset), yRadius: max(0, radius - inset))
        border.lineWidth = 0.75
        NSColor(white: 1, alpha: 0.14).setStroke()
        border.stroke()
        let font = NSFont.monospacedSystemFont(ofSize: min(17, bounds.height * 0.72), weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(white: 0.92, alpha: 0.92)]
        let unit = ("•" as NSString).size(withAttributes: attributes)
        guard unit.width <= bounds.width - 4 else { return }
        let count = min(80, Int((bounds.width - 4) / unit.width))
        let bullets = String(repeating: "•", count: count) as NSString
        let size = bullets.size(withAttributes: attributes)
        bullets.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
    }
}

final class Overlay {
    private var panels: [MaskPanel] = []
    private var visibleRectangles: [CGRect] = []

    func hide() {
        visibleRectangles.removeAll()
        panels.forEach { $0.hide() }
    }

    func showAdditional(_ rectangles: [CGRect]) {
        let additions = rectangles.filter { !visibleRectangles.contains($0) }
        guard !additions.isEmpty else { return }
        show(Array(visibleRectangles.prefix(128 - additions.count)) + additions)
    }

    func show(_ rectangles: [CGRect]) {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { hide(); return }
        visibleRectangles = Array(rectangles.prefix(128))
        for (index, rect) in visibleRectangles.enumerated() {
            if index == panels.count {
                let panel = MaskPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.backgroundColor = .clear
                panel.isOpaque = false
                panel.hasShadow = false
                panel.ignoresMouseEvents = true
                panel.hidesOnDeactivate = false
                panel.level = .floating
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
                let view = MaskView()
                view.setAccessibilityElement(false)
                panel.contentView = view
                panels.append(panel)
            }
            let frame = Geometry.appKitRect(rect.insetBy(dx: -4, dy: -2), primaryHeight: primaryHeight).integral
            panels[index].show(at: frame)
        }
        for panel in panels.dropFirst(visibleRectangles.count) { panel.hide() }
    }
}
