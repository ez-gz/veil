import ApplicationServices
import Dispatch

final class AccessibilityObserver {
    private static let registrationQueue = DispatchQueue(label: "Veil.accessibility.notifications", qos: .userInitiated)
    private static let textEvents = [kAXValueChangedNotification, kAXSelectedTextChangedNotification,
                                     kAXLayoutChangedNotification, kAXUIElementDestroyedNotification]
    private static let windowEvents = [kAXWindowMovedNotification, kAXWindowResizedNotification,
                                       kAXLayoutChangedNotification, kAXUIElementDestroyedNotification]
    private static let appEvents = textEvents + windowEvents.prefix(2) +
        [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification]

    private let onChange: () -> Void
    private var observer: AXObserver?
    private var targets: [AXUIElement] = []
    let pid: pid_t

    init(pid: pid_t, onChange: @escaping () -> Void) {
        self.pid = pid
        self.onChange = onChange
    }

    func start() {
        let pid = self.pid
        Self.registrationQueue.async { [weak self] in
            var observer: AXObserver?
            guard AXObserverCreate(pid, { _, _, _, refcon in
                guard let refcon else { return }
                Unmanaged<AccessibilityObserver>.fromOpaque(refcon).takeUnretainedValue().onChange()
            }, &observer) == .success, let observer else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.observer = observer
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                self.register(Self.appEvents, for: AXUIElementCreateApplication(pid), on: observer)
                self.onChange()
            }
        }
    }

    func stop() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            self.observer = nil
        }
        targets.removeAll()
    }

    func updateTargets(window: AXUIElement?, focus: AXUIElement?) {
        guard let observer, let window else { return }
        var next = [window]
        if let focus, !CFEqual(window, focus) { next.append(focus) }
        guard next.count != targets.count || !zip(next, targets).allSatisfy({ CFEqual($0.0, $0.1) }) else { return }
        let old = targets
        targets = next
        Self.registrationQueue.async {
            for (index, element) in old.enumerated() {
                for event in index == 0 ? Self.windowEvents : Self.textEvents {
                    AXObserverRemoveNotification(observer, element, event as CFString)
                }
            }
        }
        register(Self.windowEvents, for: window, on: observer)
        if next.count > 1 { register(Self.textEvents, for: next[1], on: observer) }
    }

    private func register(_ events: [String], for element: AXUIElement, on observer: AXObserver) {
        Self.registrationQueue.async { [weak self] in
            guard let self else { return }
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            AXUIElementSetMessagingTimeout(element, 0.03)
            for event in events {
                AXObserverAddNotification(observer, element, event as CFString, refcon)
            }
        }
    }
}
