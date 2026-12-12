import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Foundation
import ScreenCaptureKit
import Security
import ServiceManagement

struct MenuWindow {
    let id: CGWindowID
    let pid: pid_t
    let owner: String
    let bounds: CGRect
    let isOnScreen: Bool
}

struct OnScreenWindow {
    let id: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    var layer: Int = 0
}

struct AccessibilityCandidate {
    let element: AXUIElement
    let pid: pid_t
    let appName: String
    let bundleIdentifier: String?
    let label: String
    let identifier: String?
    let role: String?
    let frame: CGRect
    let actions: Set<String>
    var hostedChild: AXUIElement?
    var isHosted: Bool { hostedChild != nil }
}

private struct MenuIcon: Codable {
    let itemId: String?
    let windowId: UInt32
    let owner: String
    let label: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let image: String
    let activationPid: Int32?
    let activationBundleId: String?
    let activationIdentifier: String?
    let activationX: Double?
    let activationY: Double?
    let activationWidth: Double?
    let activationHeight: Double?
    let activationAction: String?
}

private struct ActivationRequest: Codable {
    let itemId: String?
    let windowId: UInt32
    let owner: String
    let label: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let activationPid: Int32?
    let activationBundleId: String?
    let activationIdentifier: String?
    let activationX: Double?
    let activationY: Double?
    let activationWidth: Double?
    let activationHeight: Double?
    let activationAction: String?
}
struct MenuActionPathSegment: Codable, Equatable {
    let title: String
    let occurrence: Int
}

struct MenuActionDescriptor: Codable, Equatable {
    let id: String
    let title: String
    let path: [MenuActionPathSegment]
    let enabled: Bool
    let shortcut: String?
}

struct MenuActionSnapshot: Equatable {
    let title: String
    let enabled: Bool
    let actionable: Bool
    let shortcut: String?
    let children: [MenuActionSnapshot]
}

private struct MenuActionsRequest: Codable {
    let icon: ActivationRequest
}

private struct MenuActionsResponse: Codable {
    let actions: [MenuActionDescriptor]
    let error: String?
}

private struct MenuActionActivationRequest: Codable {
    let icon: ActivationRequest
    let action: MenuActionDescriptor
}

private struct LiveMenuAction {
    let descriptor: MenuActionDescriptor
    let element: AXUIElement
}

private struct ActivationSession {
    let menuWindow: MenuWindow?
    let id = UUID()
    let started = ProcessInfo.processInfo.systemUptime
    let popup: OnScreenWindow
    let requestKey: String?
    let itemId: String?
    let baselineWindowIDs: Set<CGWindowID>
    let accessibilityCandidate: AccessibilityCandidate?
    let accessibilityAction: String?
    let usesProcessTargetedClick: Bool
    let usesVisibleClick: Bool
}

private struct AccessibilityActivationResult {
    let action: String?
    let usedProcessTargetedClick: Bool
    let observedPopup: OnScreenWindow?
    var usedVisibleClick: Bool = false

    var routeDescription: String {
        if usedVisibleClick { return "verified visible click" }
        if usedProcessTargetedClick { return "process-targeted click" }
        return action ?? "Accessibility action"
    }
}

private struct CachedIconImage {
    let pid: pid_t
    let x: CGFloat
    let y: CGFloat
    let width: Int
    let height: Int
    let identity: String
    let dataURL: String
    let capturedAt: TimeInterval
}

private struct CachedActivationTarget {
    let candidate: AccessibilityCandidate
    let menuWindow: MenuWindow?
    let capturedAt: TimeInterval
}

private let activationSessionLock = NSLock()
private var lastActivationSession: ActivationSession?
private let iconImageCacheLock = NSLock()
private var iconImageCache: [CGWindowID: CachedIconImage] = [:]
private let applicationIconCacheLock = NSLock()
private var applicationIconCache: [String: String] = [:]
private let activationTargetCacheLock = NSLock()
private var activationTargetCache: [String: CachedActivationTarget] = [:]
private let iconImageCacheLifetime: TimeInterval = 30
private let iconImageCacheRetention: TimeInterval = 120
private let activationTargetCacheRetention: TimeInterval = 120
private let catalogAXMessagingTimeout: Float = 0.35
private let activationAXMessagingTimeout: Float = 0.9
private let menuActionAXMessagingTimeout: Float = 0.5
private let maximumAXNodesPerApplication = 256
private let maximumAXTraversalDepth = 8
private let maximumMenuActionNodes = 384
private let maximumMenuActionDepth = 10
private let accessibilityCatalogQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "com.qoest.macnu.accessibility-catalog"
    queue.qualityOfService = .userInitiated
    queue.maxConcurrentOperationCount = 6
    return queue
}()
private let diagnosticsEnabled = ProcessInfo.processInfo.environment[
    "MACNU_DIAGNOSTICS"
] == "1" || ProcessInfo.processInfo.arguments.contains("--diagnostics")

// License credentials and the installation identifier are generic-password
// items in the encrypted, file-based login Keychain. Its application ACL is
// tied to Macnu's signing requirement. Nothing here is bridged to WebKit; Rust
// exposes only a redacted status. We intentionally do not opt into the Data
// Protection Keychain, which requires provisioning-profile access groups that
// a directly distributed Developer ID app does not have.
private let licensingKeychainService = "com.qoest.macnu.licensing.v1"
private let installationIdentifierAccount = "installation-id"
private let licenseRecordAccount = "license-record"
private let maximumLicenseRecordBytes = 64 * 1024
private let installationIdentifierLock = NSLock()

private func keychainQuery(account: String) -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: licensingKeychainService,
        kSecAttrAccount as String: account
    ]
}

private func keychainData(account: String) -> Data? {
    var query = keychainQuery(account: account)
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    query[kSecReturnData as String] = true
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
        return nil
    }
    return item as? Data
}

private func keychainItemStatus(account: String) -> Int32 {
    var query = keychainQuery(account: account)
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    let status = SecItemCopyMatching(query as CFDictionary, nil)
    if status == errSecSuccess { return 0 }
    if status == errSecItemNotFound { return 1 }
    return 2
}

@discardableResult
private func saveKeychainData(_ data: Data, account: String) -> Bool {
    let query = keychainQuery(account: account)
    let attributes: [String: Any] = [
        kSecValueData as String: data
    ]
    let updateStatus = SecItemUpdate(
        query as CFDictionary,
        attributes as CFDictionary
    )
    if updateStatus == errSecSuccess {
        return true
    }
    guard updateStatus == errSecItemNotFound else { return false }

    var newItem = query
    for (key, value) in attributes {
        newItem[key] = value
    }
    return SecItemAdd(newItem as CFDictionary, nil) == errSecSuccess
}

@discardableResult
private func deleteKeychainData(account: String) -> Bool {
    let status = SecItemDelete(keychainQuery(account: account) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
}

func normalizedInstallationIdentifier(_ candidate: String?) -> String? {
    guard let candidate,
          let identifier = UUID(uuidString: candidate) else {
        return nil
    }
    return identifier.uuidString.lowercased()
}

private func installationIdentifier() -> String? {
    installationIdentifierLock.lock()
    defer { installationIdentifierLock.unlock() }

    if let data = keychainData(account: installationIdentifierAccount),
       let stored = String(data: data, encoding: .utf8),
       let identifier = normalizedInstallationIdentifier(stored) {
        return identifier
    }

    _ = deleteKeychainData(account: installationIdentifierAccount)
    let identifier = UUID().uuidString.lowercased()
    var newItem = keychainQuery(account: installationIdentifierAccount)
    newItem[kSecValueData as String] = Data(identifier.utf8)
    let status = SecItemAdd(newItem as CFDictionary, nil)
    guard status == errSecSuccess || status == errSecDuplicateItem else {
        return nil
    }
    // Re-read after insertion so concurrent callers converge on the same ID.
    guard let data = keychainData(account: installationIdentifierAccount),
          let stored = String(data: data, encoding: .utf8) else {
        return nil
    }
    return normalizedInstallationIdentifier(stored)
}

private struct CaptureResponse: Codable {
    let icons: [MenuIcon]
    let displayId: UInt32
    let displayKey: String
    let screenCaptureDenied: Bool
    let accessibilityDenied: Bool
    var geometryPending: Bool = false
    let error: String?
}

private final class CaptureBox: @unchecked Sendable {
    var response: CaptureResponse?
}

private extension CGEventField {
    static let windowID = CGEventField(rawValue: 0x33)!
}

private func activeDisplayBounds() -> [CGRect] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
        return []
    }

    var displayIds = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &displayIds, &count) == .success else {
        return []
    }
    return displayIds.prefix(Int(count)).map(CGDisplayBounds)
}

private func containingDisplay(
    for frame: CGRect,
    in displays: [CGRect]
) -> CGRect? {
    let midpoint = CGPoint(x: frame.midX, y: frame.midY)
    if let containing = displays.first(where: { $0.contains(midpoint) }) {
        return containing
    }
    return displays.max {
        $0.intersection(frame).width * $0.intersection(frame).height
            < $1.intersection(frame).width * $1.intersection(frame).height
    }
}

private func activeDisplayIdUnderPointer() -> CGDirectDisplayID {
    guard let location = CGEvent(source: nil)?.location else {
        return CGMainDisplayID()
    }

    var displayId = CGMainDisplayID()
    var count: UInt32 = 0
    guard CGGetDisplaysWithPoint(
        location,
        1,
        &displayId,
        &count
    ) == .success, count > 0 else {
        return CGMainDisplayID()
    }
    return displayId
}

private func hashedStableKeyComponent(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
}

private func versionedStableKey(
    namespace: String,
    components: [String]
) -> String {
    (["v1", namespace] + components.map(hashedStableKeyComponent))
        .joined(separator: ".")
}

private func stableDisplayMetric(_ value: CGFloat) -> String {
    guard value.isFinite else { return "unknown" }
    let normalized = value == 0 ? 0 : Double(value)
    return String(normalized)
}

func stableDisplayKey(
    uuidString: String?,
    bounds: CGRect
) -> String {
    let trimmedUUID = uuidString?.trimmingCharacters(
        in: .whitespacesAndNewlines
    )
    if let trimmedUUID,
       let uuid = UUID(uuidString: trimmedUUID) {
        return versionedStableKey(
            namespace: "display-uuid",
            components: [uuid.uuidString.lowercased()]
        )
    }

    return versionedStableKey(
        namespace: "display-bounds",
        components: [
            stableDisplayMetric(bounds.minX),
            stableDisplayMetric(bounds.minY),
            stableDisplayMetric(bounds.width),
            stableDisplayMetric(bounds.height)
        ]
    )
}

private func stableDisplayKey(for displayId: CGDirectDisplayID) -> String {
    let uuid = CGDisplayCreateUUIDFromDisplayID(displayId)?
        .takeRetainedValue()
    let uuidString = uuid.flatMap {
        CFUUIDCreateString(kCFAllocatorDefault, $0) as String?
    }
    return stableDisplayKey(
        uuidString: uuidString,
        bounds: CGDisplayBounds(displayId)
    )
}

private func menuWindows(
    in displays: [CGRect] = activeDisplayBounds(),
    collapseCopies: Bool = true
) -> [MenuWindow] {
    // Menu extras obscured by the notch are not considered on-screen by
    // CoreGraphics, so the complete window list is required here.
    let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    let statusWindowLevel = Int(CGWindowLevelForKey(.statusWindow))

    let windows = info.compactMap { window -> MenuWindow? in
        guard
            let boundsDictionary = window[kCGWindowBounds as String] as? [String: Any],
            let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary),
            let layer = window[kCGWindowLayer as String] as? Int,
            let number = window[kCGWindowNumber as String] as? Int,
            let pid = window[kCGWindowOwnerPID as String] as? Int,
            let owner = window[kCGWindowOwnerName as String] as? String,
            layer == statusWindowLevel,
            displays.isEmpty || displays.contains(where: { display in
                abs(bounds.minY - display.minY) <= 4
                    && bounds.maxX > display.minX
                    && bounds.minX < display.maxX
                    && bounds.width < display.width
            }),
            bounds.height >= 8,
            bounds.height <= 64,
            bounds.width >= 1
        else {
            return nil
        }

        return MenuWindow(
            id: CGWindowID(number),
            pid: pid_t(pid),
            owner: owner,
            bounds: bounds,
            isOnScreen: window[kCGWindowIsOnscreen as String] as? Bool ?? false
        )
    }

    // Activation hit-testing needs every WindowServer ID because an item
    // obscured by the notch can have no copy marked on-screen. Image capture
    // callers use the default collapsed list to avoid duplicate thumbnails.
    let preferred = windows.sorted { left, right in
        if left.isOnScreen != right.isOnScreen {
            return left.isOnScreen
        }
        if left.bounds.minX == right.bounds.minX {
            return left.id < right.id
        }
        return left.bounds.minX < right.bounds.minX
    }

    return collapseCopies ? preferredMenuWindows(preferred) : preferred
}

private func preferredMenuWindows(_ preferred: [MenuWindow]) -> [MenuWindow] {

    var seen: Set<String> = []
    return preferred.filter { window in
        let bounds = window.bounds
        let key = [
            String(window.pid),
            String(format: "%.1f", bounds.minX),
            String(format: "%.1f", bounds.minY),
            String(format: "%.1f", bounds.width),
            String(format: "%.1f", bounds.height)
        ].joined(separator: ":")
        return seen.insert(key).inserted
    }
    .sorted { left, right in
        if left.bounds.minX == right.bounds.minX {
            return left.id < right.id
        }
        return left.bounds.minX < right.bounds.minX
    }
}

// A Space change or a newly launched menu extra need not create a new
// status-level window on systems with a shared menu bar host.
private final class MenuEnvironment: @unchecked Sendable {
    static let shared = MenuEnvironment()
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didWakeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) {
                [weak self] _ in self?.invalidate()
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.invalidate() })
    }

    private func invalidate() {
        lock.lock()
        revision &+= 1
        lock.unlock()
    }

    var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return revision
    }
}

private func menuSignature(for displayID: CGDirectDisplayID) -> UInt64 {
    let displays = activeDisplayBounds()
    let targetDisplay = CGDisplayBounds(displayID)
    let windows = menuWindows(in: displays).filter { window in
        containingDisplay(for: window.bounds, in: displays) == targetDisplay
    }

    var hash: UInt64 = 14_695_981_039_346_656_037
    func mix(_ value: UInt64) {
        hash ^= value
        hash &*= 1_099_511_628_211
    }

    mix(UInt64(displayID))
    mix(MenuEnvironment.shared.generation)
    for window in windows {
        mix(UInt64(window.id))
        mix(window.isOnScreen ? 1 : 0)
        mix(UInt64(bitPattern: Int64(window.pid)))
        mix(Double(window.bounds.minX).bitPattern)
        mix(Double(window.bounds.minY).bitPattern)
        mix(Double(window.bounds.width).bitPattern)
        mix(Double(window.bounds.height).bitPattern)
        for byte in window.owner.utf8 {
            mix(UInt64(byte))
        }
    }
    return hash
}

private func attribute(
    _ name: String,
    from element: AXUIElement
) -> CFTypeRef? {
    // Messaging timeouts are scoped to one AX object, not inherited by its
    // descendants. Apply the catalog budget to every object before querying.
    AXUIElementSetMessagingTimeout(element, catalogAXMessagingTimeout)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(
        element,
        name as CFString,
        &value
    ) == .success else {
        return nil
    }
    return value
}

private func frame(of element: AXUIElement) -> CGRect? {
    guard
        let positionValue = attribute(kAXPositionAttribute, from: element),
        let sizeValue = attribute(kAXSizeAttribute, from: element),
        CFGetTypeID(positionValue) == AXValueGetTypeID(),
        CFGetTypeID(sizeValue) == AXValueGetTypeID()
    else {
        return nil
    }

    var position = CGPoint.zero
    var size = CGSize.zero
    guard
        AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
    else {
        return nil
    }
    return CGRect(origin: position, size: size)
}

private func actionNames(of element: AXUIElement) -> Set<String> {
    AXUIElementSetMessagingTimeout(element, catalogAXMessagingTimeout)
    var rawActions: CFArray?
    guard AXUIElementCopyActionNames(element, &rawActions) == .success,
          let actions = rawActions as? [String] else {
        return []
    }
    return Set(actions)
}

private func accessibilityText(
    from element: AXUIElement,
    fallback: String
) -> String {
    for name in [
        kAXDescriptionAttribute,
        kAXTitleAttribute,
        kAXHelpAttribute,
        kAXValueAttribute,
        kAXIdentifierAttribute
    ] {
        if let value = attribute(name, from: element) as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = trimmed.split(separator: " ")
            let isDisplayContainerName = parts.count == 2
                && parts[0].caseInsensitiveCompare("Mac") == .orderedSame
                && Int(parts[1]) != nil
            if !trimmed.isEmpty && !isDisplayContainerName {
                return trimmed
            }
        }
    }
    return fallback
}

private func descendants(of root: AXUIElement) -> [AXUIElement] {
    // Custom AppKit, SwiftUI, Catalyst, and Electron items may add wrappers.
    // Breadth-first traversal with hard node/depth budgets supports those
    // shapes without walking an unbounded menu or popover tree.
    var queue: [(element: AXUIElement, depth: Int)] = [(root, 0)]
    var cursor = 0
    var result: [AXUIElement] = []

    while cursor < queue.count,
          result.count < maximumAXNodesPerApplication {
        let current = queue[cursor]
        cursor += 1
        guard current.depth < maximumAXTraversalDepth,
              let rawChildren = attribute(
                  kAXChildrenAttribute,
                  from: current.element
              ),
              CFGetTypeID(rawChildren) == CFArrayGetTypeID() else {
            continue
        }

        let children = (rawChildren as! [AnyObject]).compactMap {
            value -> AXUIElement? in
            let rawValue = value as CFTypeRef
            guard CFGetTypeID(rawValue) == AXUIElementGetTypeID() else {
                return nil
            }
            return unsafeBitCast(rawValue, to: AXUIElement.self)
        }
        for child in children where
            !result.contains(where: { CFEqual($0, child) }) {
            AXUIElementSetMessagingTimeout(child, catalogAXMessagingTimeout)
            result.append(child)
            if result.count >= maximumAXNodesPerApplication { break }
            queue.append((child, current.depth + 1))
        }
    }
    return result
}
private func normalizedMenuActionTitle(_ title: String) -> String {
    title.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func menuActionIdentifier(
    for path: [MenuActionPathSegment]
) -> String {
    path.map { segment in
        "\(segment.title.utf8.count):\(segment.title)#\(segment.occurrence)"
    }.joined(separator: "|")
}

func menuActionDescriptors(
    from snapshots: [MenuActionSnapshot]
) -> [MenuActionDescriptor] {
    var descriptors: [MenuActionDescriptor] = []

    func append(
        _ siblings: [MenuActionSnapshot],
        parentPath: [MenuActionPathSegment]
    ) {
        var occurrences: [String: Int] = [:]
        for snapshot in siblings {
            let title = normalizedMenuActionTitle(snapshot.title)
            guard !title.isEmpty else { continue }
            let occurrence = occurrences[title, default: 0]
            occurrences[title] = occurrence + 1
            let path = parentPath + [
                MenuActionPathSegment(
                    title: title,
                    occurrence: occurrence
                )
            ]

            if !snapshot.children.isEmpty {
                append(snapshot.children, parentPath: path)
            } else if snapshot.actionable {
                descriptors.append(MenuActionDescriptor(
                    id: menuActionIdentifier(for: path),
                    title: title,
                    path: path,
                    enabled: snapshot.enabled,
                    shortcut: snapshot.shortcut
                ))
            }
        }
    }

    append(snapshots, parentPath: [])
    return descriptors
}

func unambiguousMenuActionDescriptors(
    _ descriptors: [MenuActionDescriptor]
) -> [MenuActionDescriptor] {
    let identityCounts = Dictionary(
        grouping: descriptors,
        by: \.id
    ).mapValues(\.count)
    return descriptors.filter { identityCounts[$0.id] == 1 }
}

private func actionAttribute(
    _ name: String,
    from element: AXUIElement
) -> CFTypeRef? {
    AXUIElementSetMessagingTimeout(element, menuActionAXMessagingTimeout)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(
        element,
        name as CFString,
        &value
    ) == .success else {
        return nil
    }
    return value
}

private func accessibilityElements(
    from value: CFTypeRef?
) -> [AXUIElement] {
    guard let value else { return [] }
    if CFGetTypeID(value) == AXUIElementGetTypeID() {
        return [unsafeBitCast(value, to: AXUIElement.self)]
    }
    guard CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
    return (value as! [AnyObject]).compactMap { item in
        let rawValue = item as CFTypeRef
        guard CFGetTypeID(rawValue) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(rawValue, to: AXUIElement.self)
    }
}

private func menuActionChildren(of element: AXUIElement) -> [AXUIElement] {
    var children: [AXUIElement] = []
    for attributeName in [
        kAXVisibleChildrenAttribute,
        kAXChildrenAttribute
    ] {
        for child in accessibilityElements(
            from: actionAttribute(attributeName, from: element)
        ) where !children.contains(where: { CFEqual($0, child) }) {
            children.append(child)
        }
    }
    return children
}

private func menuActionRole(of element: AXUIElement) -> String? {
    actionAttribute(kAXRoleAttribute, from: element) as? String
}

private func menuActionTitle(of element: AXUIElement) -> String {
    for attributeName in [
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXHelpAttribute
    ] {
        if let value = actionAttribute(attributeName, from: element) as? String {
            let title = normalizedMenuActionTitle(value)
            if !title.isEmpty { return title }
        }
    }
    return ""
}

private func menuActionEnabled(_ element: AXUIElement) -> Bool {
    if let enabled = actionAttribute(
        kAXEnabledAttribute,
        from: element
    ) as? Bool {
        return enabled
    }
    return true
}

private func menuActionShortcut(_ element: AXUIElement) -> String? {
    guard let rawCharacter = actionAttribute(
        kAXMenuItemCmdCharAttribute,
        from: element
    ) as? String else {
        return nil
    }
    let character = normalizedMenuActionTitle(rawCharacter)
    guard !character.isEmpty else { return nil }

    // AXMenuItemCmdModifiers uses Control, Option, Shift, and NoCommand bits
    // 2, 1, 0, and 3 respectively, as documented by ApplicationServices.
    let modifierMask = (
        actionAttribute(
            kAXMenuItemCmdModifiersAttribute,
            from: element
        ) as? NSNumber
    )?.intValue ?? 0
    var shortcut = ""
    if modifierMask & (1 << 2) != 0 { shortcut += "⌃" }
    if modifierMask & (1 << 1) != 0 { shortcut += "⌥" }
    if modifierMask & (1 << 0) != 0 { shortcut += "⇧" }
    if modifierMask & (1 << 3) == 0 { shortcut += "⌘" }
    return shortcut + character.uppercased()
}

private func semanticMenuItems(
    beneath roots: [AXUIElement],
    maximumDepth: Int = maximumMenuActionDepth
) -> [AXUIElement] {
    var queue = roots.map { (element: $0, depth: 0) }
    var cursor = 0
    var visited: [AXUIElement] = []
    var items: [AXUIElement] = []

    while cursor < queue.count,
          visited.count < maximumMenuActionNodes {
        let current = queue[cursor]
        cursor += 1
        guard !visited.contains(where: { CFEqual($0, current.element) }) else {
            continue
        }
        visited.append(current.element)

        if menuActionRole(of: current.element) == kAXMenuItemRole as String {
            items.append(current.element)
            continue
        }
        guard current.depth < maximumDepth else { continue }
        for child in menuActionChildren(of: current.element) {
            queue.append((element: child, depth: current.depth + 1))
        }
    }
    return items
}

private func liveMenuActions(
    beneath roots: [AXUIElement]
) -> [LiveMenuAction] {
    var actions: [LiveMenuAction] = []
    var visitedItems: [AXUIElement] = []

    func append(
        _ siblings: [AXUIElement],
        parentPath: [MenuActionPathSegment],
        depth: Int
    ) {
        guard depth <= maximumMenuActionDepth,
              actions.count < maximumMenuActionNodes else {
            return
        }

        var occurrences: [String: Int] = [:]
        for item in siblings {
            guard !visitedItems.contains(where: { CFEqual($0, item) }) else {
                continue
            }
            visitedItems.append(item)

            let title = menuActionTitle(of: item)
            guard !title.isEmpty else { continue }
            let occurrence = occurrences[title, default: 0]
            occurrences[title] = occurrence + 1
            let path = parentPath + [
                MenuActionPathSegment(
                    title: title,
                    occurrence: occurrence
                )
            ]
            let nestedItems = semanticMenuItems(
                beneath: menuActionChildren(of: item),
                maximumDepth: maximumMenuActionDepth - depth
            )

            if !nestedItems.isEmpty {
                append(nestedItems, parentPath: path, depth: depth + 1)
                continue
            }

            let itemActions = actionNames(of: item)
            let actionable = itemActions.contains(kAXPressAction as String)
                || itemActions.contains(kAXPickAction as String)
            guard actionable else { continue }
            actions.append(LiveMenuAction(
                descriptor: MenuActionDescriptor(
                    id: menuActionIdentifier(for: path),
                    title: title,
                    path: path,
                    enabled: menuActionEnabled(item),
                    shortcut: menuActionShortcut(item)
                ),
                element: item
            ))
        }
    }

    append(
        semanticMenuItems(beneath: roots),
        parentPath: [],
        depth: 0
    )
    return actions
}

private func samePhysicalStatusRegion(
    _ left: AccessibilityCandidate,
    _ right: AccessibilityCandidate
) -> Bool {
    guard left.pid == right.pid else { return false }
    let overlap = left.frame.intersection(right.frame)
    let smallerArea = min(
        left.frame.width * left.frame.height,
        right.frame.width * right.frame.height
    )
    guard smallerArea > 0 else { return false }
    let overlapRatio = (overlap.width * overlap.height) / smallerArea
    return overlapRatio >= 0.85
        && abs(left.frame.midX - right.frame.midX)
            <= max(2, min(left.frame.width, right.frame.width) * 0.35)
        && abs(left.frame.midY - right.frame.midY) <= 4
}

private func candidateActivationScore(
    _ candidate: AccessibilityCandidate
) -> Int {
    var score = 0
    if candidate.actions.contains(kAXShowMenuAction as String) { score += 400 }
    if candidate.actions.contains(kAXPressAction as String) { score += 300 }
    if candidate.actions.contains(kAXPickAction as String) { score += 200 }
    if candidate.role == kAXMenuBarItemRole as String { score += 80 }
    if candidate.role == kAXButtonRole as String { score += 60 }
    if candidate.identifier != nil { score += 20 }
    if candidate.label.caseInsensitiveCompare(candidate.appName) != .orderedSame {
        score += 10
    }
    return score
}

func consolidatedStatusCandidates(
    _ candidates: [AccessibilityCandidate]
) -> [AccessibilityCandidate] {
    var clusters: [[AccessibilityCandidate]] = []
    for candidate in candidates.sorted(by: {
        ($0.frame.width * $0.frame.height) > ($1.frame.width * $1.frame.height)
    }) {
        if let index = clusters.firstIndex(where: { cluster in
            cluster.contains(where: { samePhysicalStatusRegion($0, candidate) })
        }) {
            clusters[index].append(candidate)
        } else {
            clusters.append([candidate])
        }
    }

    return clusters.compactMap { cluster in
        guard let activation = cluster.max(by: {
            candidateActivationScore($0) < candidateActivationScore($1)
        }) else {
            return nil
        }
        let meaningfulLabels = cluster.filter {
            $0.label.caseInsensitiveCompare($0.appName) != .orderedSame
        }
        let labelSource = meaningfulLabels.min {
            ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height)
        }
        let identifiers = cluster.compactMap(\.identifier)
        let identifier = activation.identifier
            ?? (Set(identifiers).count == 1 ? identifiers.first : nil)
        return AccessibilityCandidate(
            element: activation.element,
            pid: activation.pid,
            appName: activation.appName,
            bundleIdentifier: activation.bundleIdentifier,
            label: labelSource?.label ?? activation.label,
            identifier: identifier,
            role: activation.role,
            frame: activation.frame,
            actions: activation.actions
        )
    }
}

private struct AccessibilityApplicationSnapshot: Sendable {
    let index: Int
    let pid: pid_t
    let appName: String
    let bundleIdentifier: String?
}

private final class AccessibilityScanResults: @unchecked Sendable {
    private let lock = NSLock()
    private var candidatesByApplication: [[AccessibilityCandidate]?]

    init(applicationCount: Int) {
        candidatesByApplication = Array(
            repeating: nil,
            count: applicationCount
        )
    }

    func store(_ candidates: [AccessibilityCandidate], at index: Int) {
        lock.lock()
        candidatesByApplication[index] = candidates
        lock.unlock()
    }

    func flattened() -> [AccessibilityCandidate] {
        lock.lock()
        defer { lock.unlock() }
        return candidatesByApplication.flatMap { $0 ?? [] }
    }
}

private func accessibilityCandidates(
    for snapshot: AccessibilityApplicationSnapshot,
    displays: [CGRect]
) -> [AccessibilityCandidate] {
    let application = AXUIElementCreateApplication(snapshot.pid)
    AXUIElementSetMessagingTimeout(application, catalogAXMessagingTimeout)
    var applicationCandidates: [AccessibilityCandidate] = []

    if let extrasValue = attribute(
        kAXExtrasMenuBarAttribute,
        from: application
    ), CFGetTypeID(extrasValue) == AXUIElementGetTypeID() {
        let extras = unsafeBitCast(extrasValue, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(extras, catalogAXMessagingTimeout)
        for element in [extras] + descendants(of: extras) {
            guard
                let elementFrame = frame(of: element),
                elementFrame.width > 0,
                elementFrame.height > 0,
                elementFrame.height <= 72,
                displays.contains(where: { display in
                    abs(elementFrame.minY - display.minY) <= 6
                        && elementFrame.maxX > display.minX
                        && elementFrame.minX < display.maxX
                        && elementFrame.width < display.width
                })
            else {
                continue
            }

            // Multi-display accessibility trees expose display-level menu-bar
            // containers named "Mac 1", "Mac 2", and so on. Keep the varied
            // roles used by real status items, but never match the container.
            let role = attribute(kAXRoleAttribute, from: element) as? String
            if role == kAXMenuBarRole as String
                || role == kAXMenuRole as String {
                continue
            }

            let actions = actionNames(of: element)
            let hasSemanticAction = actions.contains(kAXPressAction as String)
                || actions.contains(kAXShowMenuAction as String)
                || actions.contains(kAXPickAction as String)
            let explicitLabel = accessibilityText(from: element, fallback: "")
            let rawIdentifier = attribute(
                kAXIdentifierAttribute,
                from: element
            ) as? String
            let identifier = rawIdentifier?.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            applicationCandidates.append(AccessibilityCandidate(
                element: element,
                pid: snapshot.pid,
                appName: snapshot.appName,
                bundleIdentifier: snapshot.bundleIdentifier,
                label: explicitLabel.isEmpty
                    ? snapshot.appName
                    : explicitLabel,
                identifier: identifier?.isEmpty == false ? identifier : nil,
                role: role,
                frame: elementFrame,
                actions: hasSemanticAction ? actions : []
            ))
        }
    }
    return consolidatedStatusCandidates(applicationCandidates)
}

private func accessibilityCandidates() -> [AccessibilityCandidate] {
    guard AXIsProcessTrusted() else { return [] }

    // Snapshot AppKit metadata before leaving the caller thread. Only the AX
    // IPC work is parallelized; each process is scanned by exactly one worker.
    let applications = NSWorkspace.shared.runningApplications.enumerated().map {
        index, application in
        let bundleIdentifier = application.bundleIdentifier
        return AccessibilityApplicationSnapshot(
            index: index,
            pid: application.processIdentifier,
            appName: application.localizedName
                ?? bundleIdentifier
                ?? "Menu bar app",
            bundleIdentifier: bundleIdentifier
        )
    }
    guard !applications.isEmpty else { return [] }

    let displays = activeDisplayBounds()
    let results = AccessibilityScanResults(
        applicationCount: applications.count
    )

    let hostResults = AccessibilityScanResults(applicationCount: 1)
    var operations = applications.map { snapshot in
        BlockOperation {
            let candidates = autoreleasepool {
                accessibilityCandidates(for: snapshot, displays: displays)
            }
            results.store(candidates, at: snapshot.index)
        }
    }
    if applications.contains(where: { $0.bundleIdentifier == "com.apple.MenuBarAgent" }) {
        operations.insert(BlockOperation {
            hostResults.store(hostedCandidates(in: displays), at: 0)
        }, at: 0)
    }
    accessibilityCatalogQueue.addOperations(
        operations,
        waitUntilFinished: true
    )

    // Completion order is intentionally ignored. Preserve the original
    // NSWorkspace application order so concurrency cannot perturb the catalog.
    return mergingHostedCandidates(results.flattened(), hosted: hostResults.flattened())
}

private func projectedFrame(
    for candidate: AccessibilityCandidate,
    onto targetDisplay: CGRect,
    displays: [CGRect]
) -> CGRect {
    guard let sourceDisplay = containingDisplay(
        for: candidate.frame,
        in: displays
    ) else {
        return candidate.frame
    }
    return CGRect(
        x: targetDisplay.maxX - (sourceDisplay.maxX - candidate.frame.minX),
        y: targetDisplay.minY + (candidate.frame.minY - sourceDisplay.minY),
        width: candidate.frame.width,
        height: candidate.frame.height
    )
}

func catalogCandidates(
    _ candidates: [AccessibilityCandidate],
    targetDisplay: CGRect,
    displays: [CGRect]
) -> [AccessibilityCandidate] {
    // A process may own several items with identical or dynamic labels. Treat
    // geometry/AX element identity as the item boundary and use labels only as
    // presentation. This preserves duplicates instead of collapsing them by
    // bundle + label.
    var groupedByProcess: [String: [AccessibilityCandidate]] = [:]
    for candidate in candidates {
        let source = candidate.bundleIdentifier ?? ""
        groupedByProcess["\(candidate.pid)|\(source)", default: []]
            .append(candidate)
    }

    return groupedByProcess.values.flatMap { processCandidates in
        let onTargetDisplay = processCandidates.filter {
            containingDisplay(for: $0.frame, in: displays) == targetDisplay
        }
        if !onTargetDisplay.isEmpty {
            return onTargetDisplay
        }

        // Some AX implementations expose status-item copies on only one
        // display. Preserve every item from one complete source display; the
        // caller will retain a projected row only if it can bind to one exact
        // WindowServer target on the requested display.
        let displayGroups = displays.map { display in
            processCandidates.filter {
                containingDisplay(for: $0.frame, in: displays) == display
            }
        }.filter { !$0.isEmpty }
        return displayGroups.max { left, right in
            if left.count == right.count {
                let leftX = left.map(\.frame.minX).min() ?? .greatestFiniteMagnitude
                let rightX = right.map(\.frame.minX).min() ?? .greatestFiniteMagnitude
                return leftX > rightX
            }
            return left.count < right.count
        } ?? []
    }
    .sorted {
        projectedFrame(for: $0, onto: targetDisplay, displays: displays).minX
            < projectedFrame(for: $1, onto: targetDisplay, displays: displays).minX
    }
}

private struct StableMenuItemIdentitySource {
    let bundleIdentifier: String?
    let identifier: String?
    let label: String?
    let role: String?
}

private func normalizedStableIdentityComponent(
    _ value: String?
) -> String? {
    guard let value else { return nil }
    let normalized = value.precomposedStringWithCanonicalMapping
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return normalized.isEmpty ? nil : normalized
}

private func stableIdentityCounts(
    _ values: [String?]
) -> [String: Int] {
    Dictionary(
        grouping: values.compactMap { $0 },
        by: { $0 }
    ).mapValues(\.count)
}

func stableMenuItemIdentities(
    _ candidates: [AccessibilityCandidate]
) -> [String?] {
    let sources = candidates.map { candidate in
        StableMenuItemIdentitySource(
            bundleIdentifier: normalizedStableIdentityComponent(
                candidate.bundleIdentifier
            ),
            identifier: normalizedStableIdentityComponent(
                candidate.identifier
            ),
            label: normalizedStableIdentityComponent(candidate.label),
            role: normalizedStableIdentityComponent(candidate.role)
        )
    }
    let identifierKeys = sources.map { source -> String? in
        guard let bundleIdentifier = source.bundleIdentifier,
              let identifier = source.identifier else {
            return nil
        }
        return versionedStableKey(
            namespace: "item-identifier",
            components: [bundleIdentifier, identifier]
        )
    }
    let identifierCounts = stableIdentityCounts(identifierKeys)
    let labelRoleKeys = sources.map { source -> String? in
        guard let bundleIdentifier = source.bundleIdentifier,
              let label = source.label,
              let role = source.role else {
            return nil
        }
        return versionedStableKey(
            namespace: "item-label-role",
            components: [bundleIdentifier, label, role]
        )
    }
    let labelRoleCounts = stableIdentityCounts(labelRoleKeys)

    return sources.indices.map { index in
        guard sources[index].bundleIdentifier != nil else {
            return nil
        }

        if let identifierKey = identifierKeys[index] {
            // An identifier is authoritative only when it names exactly one
            // item from this bundle. A duplicate identifier must not silently
            // fall back to a label or geometry.
            return identifierCounts[identifierKey] == 1
                ? identifierKey
                : nil
        }

        guard let labelRoleKey = labelRoleKeys[index],
              labelRoleCounts[labelRoleKey] == 1 else {
            return nil
        }
        return labelRoleKey
    }
}

private func accessibilityLineage(
    from element: AXUIElement,
    maximumDepth: Int = 4
) -> [AXUIElement] {
    var lineage = [element]
    var current = element
    for _ in 0..<maximumDepth {
        guard let rawParent = attribute(kAXParentAttribute, from: current),
              CFGetTypeID(rawParent) == AXUIElementGetTypeID() else {
            break
        }
        let parent = unsafeBitCast(rawParent, to: AXUIElement.self)
        lineage.append(parent)
        current = parent
    }
    return lineage
}

private func hitTestedCandidateIndex(
    for window: MenuWindow,
    candidates: [AccessibilityCandidate]
) -> Int? {
    let systemWide = AXUIElementCreateSystemWide()
    var hitElement: AXUIElement?
    guard AXUIElementCopyElementAtPosition(
        systemWide,
        Float(window.bounds.midX),
        Float(window.bounds.midY),
        &hitElement
    ) == .success, let hitElement else {
        return nil
    }

    let lineage = accessibilityLineage(from: hitElement)
    if let exact = candidates.indices.first(where: { index in
        lineage.contains { CFEqual($0, candidates[index].element) }
    }) {
        return exact
    }

    var hitPID: pid_t = 0
    guard AXUIElementGetPid(hitElement, &hitPID) == .success else {
        return nil
    }
    let sameProcess = candidates.indices.filter {
        candidates[$0].pid == hitPID
    }
    if sameProcess.count == 1 {
        return sameProcess[0]
    }

    let hitIdentifiers = Set(lineage.compactMap {
        (attribute(kAXIdentifierAttribute, from: $0) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }.filter { !$0.isEmpty })
    let identifierMatches = sameProcess.filter { index in
        candidates[index].identifier.map(hitIdentifiers.contains) ?? false
    }
    if identifierMatches.count == 1 {
        return identifierMatches[0]
    }

    let hitLabels = Set(lineage.map {
        accessibilityText(from: $0, fallback: "").lowercased()
    }.filter { !$0.isEmpty })
    let labelMatches = sameProcess.filter {
        hitLabels.contains(candidates[$0].label.lowercased())
    }
    return labelMatches.count == 1 ? labelMatches[0] : nil
}

/// Converts direct target-display AX hit-test results into mutual one-to-one
/// candidate/window assignments. A target window is direct identity evidence:
/// its centre was hit-tested in the target display's real coordinate space.
/// Source-display AX geometry is deliberately not part of this decision,
/// because status-item copies may have different horizontal layouts on two
/// displays. Ambiguous duplicate claims are rejected instead of being paired by
/// label or order.
func uniqueDirectHitAssignments(
    _ candidateIndexByWindow: [Int?]
) -> [Int: Int] {
    var windowsByCandidate: [Int: [Int]] = [:]
    for (windowIndex, candidateIndex) in candidateIndexByWindow.enumerated() {
        guard let candidateIndex else { continue }
        windowsByCandidate[candidateIndex, default: []].append(windowIndex)
    }

    var assignments: [Int: Int] = [:]
    for (candidateIndex, windowIndices) in windowsByCandidate where
        windowIndices.count == 1 {
        assignments[candidateIndex] = windowIndices[0]
    }
    return assignments
}

private func framesStronglyAgree(
    window: MenuWindow,
    candidate: AccessibilityCandidate,
    targetDisplay: CGRect,
    displays: [CGRect]
) -> Bool {
    let candidateFrame = projectedFrame(
        for: candidate,
        onto: targetDisplay,
        displays: displays
    )
    let overlap = candidateFrame.intersection(window.bounds)
    let smallerArea = min(
        candidateFrame.width * candidateFrame.height,
        window.bounds.width * window.bounds.height
    )
    guard smallerArea > 0 else { return false }
    let overlapRatio = (overlap.width * overlap.height) / smallerArea
    let horizontalTolerance = max(
        2,
        min(candidateFrame.width, window.bounds.width) * 0.15
    )
    return overlapRatio >= 0.75
        && abs(candidateFrame.midX - window.bounds.midX) <= horizontalTolerance
        && abs(candidateFrame.midY - window.bounds.midY) <= 2
}

private func confidentWindowMatches(
    windows: [MenuWindow],
    candidates: [AccessibilityCandidate],
    targetDisplay: CGRect,
    displays: [CGRect]
) -> [Int: MenuWindow] {
    guard !windows.isEmpty, !candidates.isEmpty else { return [:] }

    // A captured image is attached only when public AX hit-testing resolves
    // the target-display WindowServer icon to one unique Accessibility item.
    // This direct target hit is stronger than projected source-display
    // geometry: menu-bar layouts legitimately differ across displays. Require
    // a mutual one-to-one claim so a process with several indistinguishable
    // items cannot be paired by iteration order.
    let hitCandidates = windows.map {
        hitTestedCandidateIndex(for: $0, candidates: candidates)
    }
    let assignments = uniqueDirectHitAssignments(hitCandidates)
    return Dictionary(uniqueKeysWithValues: assignments.map {
        ($0.key, windows[$0.value])
    })
}

private func appKitPoint(fromCoreGraphics point: CGPoint) -> NSPoint {
    // Quartz's global screen coordinates grow down from the main display's
    // top-left; AppKit's grow up from its bottom-left. X is shared, including
    // negative coordinates for displays arranged to the left of the main one.
    let mainDisplay = CGDisplayBounds(CGMainDisplayID())
    return NSPoint(x: point.x, y: mainDisplay.height - point.y)
}

private func displayHasTopSafeArea(_ targetDisplay: CGRect) -> Bool {
    let lookup = {
        NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber else {
                return false
            }
            let bounds = CGDisplayBounds(CGDirectDisplayID(number.uint32Value))
            return bounds == targetDisplay && screen.safeAreaInsets.top > 0
        }
    }
    if Thread.isMainThread { return lookup() }
    return DispatchQueue.main.sync(execute: lookup)
}

private func firstHitWindow(
    atCoreGraphicsPoint point: CGPoint,
    eligibleWindowIDs: Set<CGWindowID>
) -> CGWindowID? {
    let lookup: () -> CGWindowID? = {
        var seen: Set<CGWindowID> = []
        var belowWindowNumber = 0
        let appKitPoint = appKitPoint(fromCoreGraphics: point)

        // Peel the public AppKit hit-test stack. This can reach a status-item
        // window underneath the notch or another menu-bar overlay without
        // moving the pointer or guessing from neighbouring item positions.
        for _ in 0..<24 {
            let number = NSWindow.windowNumber(
                at: appKitPoint,
                belowWindowWithWindowNumber: belowWindowNumber
            )
            guard number > 0 else { break }
            let id = CGWindowID(number)
            guard seen.insert(id).inserted else { break }
            if eligibleWindowIDs.contains(id) {
                return id
            }
            belowWindowNumber = number
        }
        return nil
    }

    if Thread.isMainThread {
        return lookup()
    }
    return DispatchQueue.main.sync { lookup() }
}

private func unambiguousActivationWindows(
    _ proposed: [Int: MenuWindow]
) -> [Int: MenuWindow] {
    // Apply on every display and every return path, not only notch displays.
    let claims = Dictionary(grouping: proposed.keys) { proposed[$0]!.id }
    let ambiguousIDs = Set(claims.compactMap { id, indices in
        indices.count > 1 ? id : nil
    })
    return proposed.filter { !ambiguousIDs.contains($0.value.id) }
}

func activationWindowMatches(
    windows: [MenuWindow],
    candidates: [AccessibilityCandidate],
    targetDisplay: CGRect,
    displays: [CGRect],
    strictMatches: [Int: MenuWindow],
    hasTopSafeArea: (CGRect) -> Bool = displayHasTopSafeArea,
    hitWindow: (CGPoint, Set<CGWindowID>) -> CGWindowID? = {
        firstHitWindow(atCoreGraphicsPoint: $0, eligibleWindowIDs: $1)
    }
) -> [Int: MenuWindow] {
    guard !windows.isEmpty, !candidates.isEmpty else {
        return unambiguousActivationWindows(strictMatches)
    }
    let windowsByID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
    let eligibleWindowIDs = Set(windowsByID.keys)
    var proposed = strictMatches

    for index in candidates.indices where proposed[index] == nil && !candidates[index].isHosted {
        // Monitors can have different item orders. A hit at a projected source
        // position identifies a window, not the app that owns that window.
        guard containingDisplay(for: candidates[index].frame, in: displays) == targetDisplay else {
            continue
        }
        let frame = projectedFrame(
            for: candidates[index],
            onto: targetDisplay,
            displays: displays
        )
        let inset = min(max(frame.width * 0.22, 2), max(frame.width / 2, 2))
        let points = [
            CGPoint(x: frame.midX, y: frame.midY),
            CGPoint(x: frame.minX + inset, y: frame.midY),
            CGPoint(x: frame.maxX - inset, y: frame.midY)
        ]
        var resolvedIDs: Set<CGWindowID> = []

        for point in points {
            if let id = hitWindow(point, eligibleWindowIDs),
               let window = windowsByID[id],
               containingDisplay(for: window.bounds, in: displays) == targetDisplay,
               window.bounds.insetBy(dx: -1, dy: -1).contains(point) {
                resolvedIDs.insert(id)
            }
        }

        // Direct hit evidence must identify exactly one WindowServer window.
        // Conflicting sample points are ambiguity, not an invitation to guess.
        if resolvedIDs.count == 1,
           let id = resolvedIDs.first,
           let window = windowsByID[id] {
            proposed[index] = window
        }
    }

    // A physical notch makes the hidden WindowServer windows deliberately
    // non-hit-testable. Their geometry still remains available and, unlike an
    // order/count alignment, provides direct identity evidence: AX and the
    // status-level window share the same horizontal centre and overlap completely.
    // Accept this route only for a mutual one-to-one precise match.
    guard hasTopSafeArea(targetDisplay) else {
        return unambiguousActivationWindows(proposed)
    }
    let claimedWindowIDs = Set(proposed.values.map(\.id))
    var seenGeometry: Set<String> = []
    let geometryWindows = windows.filter { window in
        guard !window.isOnScreen,
              !claimedWindowIDs.contains(window.id) else {
            return false
        }
        let bounds = window.bounds
        let key = [
            String(window.pid),
            String(format: "%.1f", bounds.minX),
            String(format: "%.1f", bounds.minY),
            String(format: "%.1f", bounds.width),
            String(format: "%.1f", bounds.height)
        ].joined(separator: ":")
        return seenGeometry.insert(key).inserted
    }
    let unresolved = candidates.indices.filter {
        proposed[$0] == nil
            && containingDisplay(for: candidates[$0].frame, in: displays)
                == targetDisplay
    }

    func isPreciseGeometryMatch(
        _ window: MenuWindow,
        _ candidate: AccessibilityCandidate
    ) -> Bool {
        let candidateFrame = projectedFrame(
            for: candidate,
            onto: targetDisplay,
            displays: displays
        )
        return framesStronglyAgree(
            window: window,
            candidate: candidate,
            targetDisplay: targetDisplay,
            displays: displays
        )
            && abs(candidateFrame.midX - window.bounds.midX) <= 1.5
            && abs(candidateFrame.midY - window.bounds.midY) <= 2
    }

    for index in unresolved {
        let matchingWindows = geometryWindows.filter {
            isPreciseGeometryMatch($0, candidates[index])
        }
        guard matchingWindows.count == 1,
              let window = matchingWindows.first else {
            continue
        }
        let matchingCandidates = unresolved.filter {
            isPreciseGeometryMatch(window, candidates[$0])
        }
        if matchingCandidates.count == 1 {
            proposed[index] = window
        }
    }

    return unambiguousActivationWindows(proposed)
}

private func pngDataURL(from image: CGImage) -> String? {
    let bitmap = NSBitmapImageRep(cgImage: image)
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        return nil
    }
    return "data:image/png;base64,\(data.base64EncodedString())"
}

private func applicationIconDataURL(
    for candidate: AccessibilityCandidate
) -> String? {
    let key = candidate.bundleIdentifier ?? "pid:\(candidate.pid)"
    applicationIconCacheLock.lock()
    if let cached = applicationIconCache[key] {
        applicationIconCacheLock.unlock()
        return cached
    }
    applicationIconCacheLock.unlock()

    guard let icon = NSRunningApplication(
        processIdentifier: candidate.pid
    )?.icon else {
        return nil
    }
    var proposedRect = CGRect(x: 0, y: 0, width: 64, height: 64)
    guard let image = icon.cgImage(
        forProposedRect: &proposedRect,
        context: nil,
        hints: nil
    ), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
       let context = CGContext(
           data: nil,
           width: 64,
           height: 64,
           bitsPerComponent: 8,
           bytesPerRow: 0,
           space: colorSpace,
           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
       ) else {
        return nil
    }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
    guard let resizedImage = context.makeImage(),
          let dataURL = pngDataURL(from: resizedImage) else {
        return nil
    }

    applicationIconCacheLock.lock()
    applicationIconCache[key] = dataURL
    applicationIconCacheLock.unlock()
    return dataURL
}

private func currentAppearanceIdentity() -> String {
    let resolve = {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])?.rawValue
            ?? NSAppearance.Name.aqua.rawValue
    }
    if Thread.isMainThread { return resolve() }
    return DispatchQueue.main.sync(execute: resolve)
}

private func neutralIconDataURL(appearance: String) -> String {
    let isDark = appearance == NSAppearance.Name.darkAqua.rawValue
    let fill = isDark ? "#20232b" : "#eef0f5"
    let stroke = isDark ? "#7f8799" : "#697185"
    let dot = isDark ? "#c7ccd8" : "#4d5568"
    let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64" viewBox="0 0 64 64">
      <rect x="8" y="14" width="48" height="36" rx="12" fill="\(fill)" stroke="\(stroke)" stroke-width="3"/>
      <circle cx="22" cy="32" r="4" fill="\(dot)"/>
      <circle cx="32" cy="32" r="4" fill="\(dot)"/>
      <circle cx="42" cy="32" r="4" fill="\(dot)"/>
    </svg>
    """
    return "data:image/svg+xml;base64,\(Data(svg.utf8).base64EncodedString())"
}

private func reusableIconImages(
    for windows: [MenuWindow],
    matchedItems: [CGWindowID: AccessibilityCandidate],
    appearance: String,
    at timestamp: TimeInterval
) -> [CGWindowID: String] {
    iconImageCacheLock.lock()
    defer { iconImageCacheLock.unlock() }

    for windowID in Array(iconImageCache.keys) where
        timestamp - (iconImageCache[windowID]?.capturedAt ?? 0) > iconImageCacheRetention {
        iconImageCache.removeValue(forKey: windowID)
    }

    var reusable: [CGWindowID: String] = [:]
    for window in windows {
        let width = max(1, Int(window.bounds.width * 2))
        let height = max(1, Int(window.bounds.height * 2))
        let identity = iconCacheIdentity(
            for: window,
            candidate: matchedItems[window.id],
            appearance: appearance
        )
        guard let cached = iconImageCache[window.id],
              cached.pid == window.pid,
              cached.x == window.bounds.minX,
              cached.y == window.bounds.minY,
              cached.width == width,
              cached.height == height,
              cached.identity == identity,
              timestamp - cached.capturedAt < iconImageCacheLifetime else {
            continue
        }
        reusable[window.id] = cached.dataURL
    }
    return reusable
}

private func cacheIconImage(
    _ dataURL: String,
    for window: MenuWindow,
    identity: String,
    width: Int,
    height: Int,
    at timestamp: TimeInterval
) {
    iconImageCacheLock.lock()
    iconImageCache[window.id] = CachedIconImage(
        pid: window.pid,
        x: window.bounds.minX,
        y: window.bounds.minY,
        width: width,
        height: height,
        identity: identity,
        dataURL: dataURL,
        capturedAt: timestamp
    )
    iconImageCacheLock.unlock()
}

private func iconCacheIdentity(
    for window: MenuWindow,
    candidate: AccessibilityCandidate?,
    appearance: String
) -> String {
    guard let candidate else {
        return "\(appearance)|\(window.pid)|\(window.owner.lowercased())|unmatched"
    }
    return [
        appearance,
        String(candidate.pid),
        candidate.bundleIdentifier ?? "",
        candidate.identifier ?? "",
        String(activationCoordinate(candidate.frame.minX)),
        String(activationCoordinate(candidate.frame.width)),
        candidate.appName.lowercased(),
    ].joined(separator: "|")
}

private func onScreenWindows() -> [OnScreenWindow] {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    let statusWindowLevel = Int(CGWindowLevelForKey(.statusWindow))
    guard let info = CGWindowListCopyWindowInfo(
        options,
        kCGNullWindowID
    ) as? [[String: Any]] else {
        return []
    }

    return info.compactMap { window in
        guard
            let number = window[kCGWindowNumber as String] as? Int,
            let pid = window[kCGWindowOwnerPID as String] as? Int,
            let layer = window[kCGWindowLayer as String] as? Int,
            let boundsDictionary = window[kCGWindowBounds as String] as? [String: Any],
            let bounds = CGRect(
                dictionaryRepresentation: boundsDictionary as CFDictionary
            ),
            layer != statusWindowLevel,
            bounds.width >= 32,
            bounds.height >= 24
        else {
            return nil
        }
        return OnScreenWindow(
            id: CGWindowID(number),
            pid: pid_t(pid),
            bounds: bounds,
            layer: layer
        )
    }
}

private func waitForOpenedPopup(
    since baselineWindowIDs: Set<CGWindowID>,
    targetPID: pid_t,
    anchor: CGPoint
) -> OnScreenWindow? {
    for _ in 0..<8 {
        Thread.sleep(forTimeInterval: 0.02)
        if let popup = openedStatusPopup(windows: onScreenWindows(),
            baseline: baselineWindowIDs, itemPID: targetPID, anchor: anchor) {
            return popup
        }
    }
    return nil
}

private func rememberActivation(
    popup: OnScreenWindow?,
    request: ActivationRequest,
    menuWindow: MenuWindow?,
    candidate: AccessibilityCandidate?,
    action: String?,
    baselineWindowIDs: Set<CGWindowID>,
    usesProcessTargetedClick: Bool = false,
    usesVisibleClick: Bool = false
) {
    // A direct command may execute without opening a menu. Never replay it
    // on Escape or when the palette is next summoned.
    guard let popup else { return }
    let session = ActivationSession(
        menuWindow: menuWindow,
        popup: popup,
        requestKey: activationCacheKey(for: request),
        itemId: request.itemId,
        baselineWindowIDs: baselineWindowIDs,
        accessibilityCandidate: candidate,
        accessibilityAction: action,
        usesProcessTargetedClick: usesProcessTargetedClick,
        usesVisibleClick: usesVisibleClick
    )
    activationSessionLock.lock()
    lastActivationSession = session
    activationSessionLock.unlock()
    DispatchQueue.main.async { watchPopupEscape(session) }
}

// AppKit owns the monitor on the main thread. Only watch while a confirmed
// popup is visible. Never swallow Escape or post a synthetic keystroke.
private var popupEscapeMonitor: Any?
private var monitoredPopupID: UUID?
private let popupQueue = DispatchQueue(label: "com.qoest.macnu.popup", qos: .userInitiated)
private let menuActivationLock = NSLock()

private func stopWatchingPopup(_ id: UUID) {
    guard monitoredPopupID == id else { return }
    if let monitor = popupEscapeMonitor { NSEvent.removeMonitor(monitor) }
    popupEscapeMonitor = nil
    monitoredPopupID = nil
}

private func takeLastActivation(matching id: UUID? = nil) -> ActivationSession? {
    activationSessionLock.lock()
    defer { activationSessionLock.unlock() }
    guard let session = lastActivationSession, id == nil || session.id == id else { return nil }
    lastActivationSession = nil
    DispatchQueue.main.async { stopWatchingPopup(session.id) }
    return session
}

private func sessionIsCurrent(_ id: UUID) -> Bool {
    activationSessionLock.lock()
    defer { activationSessionLock.unlock() }
    return lastActivationSession?.id == id
}

private func checkPopupLifetime(_ session: ActivationSession) {
    popupQueue.asyncAfter(deadline: .now() + 0.5) {
        guard sessionIsCurrent(session.id) else { return }
        if ProcessInfo.processInfo.systemUptime - session.started < 600,
           trackedPopupIsVisible(session.popup, in: onScreenWindows()) {
            checkPopupLifetime(session)
        } else {
            _ = takeLastActivation(matching: session.id)
        }
    }
}

private func watchPopupEscape(_ session: ActivationSession) {
    guard sessionIsCurrent(session.id) else { return }
    if let old = monitoredPopupID { stopWatchingPopup(old) }
    monitoredPopupID = session.id
    let originalFocus = NSWorkspace.shared.frontmostApplication?.processIdentifier
    popupEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
        guard event.keyCode == 53, !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
        else { return }
        let focus = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard focus == originalFocus || focus == session.popup.pid
            || focus == session.accessibilityCandidate?.pid else { return }
        // Give the receiving app time to dismiss its menu normally.
        popupQueue.asyncAfter(deadline: .now() + 0.18) {
            menuActivationLock.lock()
            defer { menuActivationLock.unlock() }
            guard let current = takeLastActivation(matching: session.id) else { return }
            _ = dismissPopup(current)
        }
    }
    checkPopupLifetime(session)
}

private func dismissPopup(_ session: ActivationSession) -> Bool {
    guard trackedPopupIsVisible(session.popup, in: onScreenWindows()) else { return false }
    let displays = activeDisplayBounds()
    if let original = session.menuWindow {
        guard let live = menuWindows(in: displays, collapseCopies: false).first(where: {
            $0.id == original.id && $0.pid == original.pid
                && activationFramesShareDisplay(requested: original.bounds, target: $0.bounds, displays: displays)
        }), postMenuWindowClick(live) else { return false }
    } else {
        guard let cached = session.accessibilityCandidate,
              let currentFrame = frame(of: cached.hostedChild ?? cached.element),
              activationFramesShareDisplay(requested: cached.frame, target: currentFrame, displays: displays)
        else { return false }
        let candidate = AccessibilityCandidate(
            element: cached.element, pid: cached.pid, appName: cached.appName,
            bundleIdentifier: cached.bundleIdentifier, label: cached.label,
            identifier: cached.identifier, role: cached.role, frame: currentFrame,
            actions: cached.actions, hostedChild: cached.hostedChild
        )
        if session.usesVisibleClick {
            guard activateHostedStatusItem(candidate, displays: displays,
                baseline: session.baselineWindowIDs, dismissing: session.popup) != nil else { return false }
        } else if session.usesProcessTargetedClick {
            guard postProcessTargetedClick(candidate) else { return false }
        } else {
            // Prefer cancel on the actual open menu. AXShowMenu is not a
            // toggle and replaying it could open another menu.
            let menus = accessibilityElements(from: attribute(kAXChildrenAttribute, from: candidate.element))
                .filter { element in
                    attribute(kAXRoleAttribute, from: element) as? String == kAXMenuRole as String
                        && frame(of: element).map { $0.intersects(session.popup.bounds) } == true
                        && actionNames(of: element).contains(kAXCancelAction as String)
                }
            guard trackedPopupIsVisible(session.popup, in: onScreenWindows()) else { return false }
            if menus.count == 1 {
                guard AXUIElementPerformAction(menus[0], kAXCancelAction as CFString) == .success else { return false }
            } else {
                guard session.accessibilityAction == kAXPressAction as String,
                      AXUIElementPerformAction(candidate.element, kAXPressAction as CFString) == .success
                else { return false }
            }
        }
    }
    Thread.sleep(forTimeInterval: 0.045)
    return true
}

private func dismissLastActivatedPopup() {
    guard let session = takeLastActivation() else { NSApp.activate(); return }
    _ = dismissPopup(session)
    // Activation is deliberately last. Rust shows and focuses the palette
    // only after this synchronous dismissal sequence has fully completed.
    NSApp.activate()
    Thread.sleep(forTimeInterval: 0.015)
}

func resolvedAccessibilityCandidate(
    pid: pid_t,
    bundleIdentifier: String?,
    identifier: String?,
    label: String,
    frame: CGRect?,
    preferredAction: String?,
    in candidates: [AccessibilityCandidate],
    displays: [CGRect] = []
) -> AccessibilityCandidate? {
    let matchingProcess = candidates.filter { candidate in
        guard candidate.pid == pid else { return false }
        if let bundleIdentifier,
           candidate.bundleIdentifier != bundleIdentifier {
            return false
        }
        if let action = preferredAction {
            return candidate.actions.contains(action)
        }
        return true
    }
    guard !matchingProcess.isEmpty else { return nil }

    // macOS reports a status item's geometry on whichever display currently
    // owns the active menu bar, so the same item can move between monitors
    // after it was catalogued. When none of this process's items remain on
    // the catalogued display, compare positions relative to each display's
    // top-right corner instead of in global coordinates. Identity (process,
    // identifier or label, uniqueness) is still required below.
    let requestedDisplay = frame.flatMap {
        activationTargetDisplay(for: $0, in: displays)
    }
    let compareAcrossDisplays = requestedDisplay != nil
        && !matchingProcess.contains {
            activationTargetDisplay(for: $0.frame, in: displays) == requestedDisplay
        }

    func frameDistance(_ candidate: AccessibilityCandidate) -> CGFloat {
        guard let frame else { return .greatestFiniteMagnitude }
        var candidateFrame = candidate.frame
        var requestedFrame = frame
        if compareAcrossDisplays, let requestedDisplay,
           let candidateDisplay = activationTargetDisplay(
               for: candidate.frame, in: displays
           ) {
            candidateFrame = candidateFrame.offsetBy(
                dx: -candidateDisplay.maxX, dy: -candidateDisplay.minY
            )
            requestedFrame = requestedFrame.offsetBy(
                dx: -requestedDisplay.maxX, dy: -requestedDisplay.minY
            )
        }
        return max(
            abs(candidateFrame.midX - requestedFrame.midX),
            abs(candidateFrame.midY - requestedFrame.midY),
            abs(candidateFrame.width - requestedFrame.width),
            abs(candidateFrame.height - requestedFrame.height)
        )
    }

    if let identifier {
        let identifierMatches = matchingProcess.filter {
            $0.identifier == identifier
        }
        if frame != nil {
            let nearby = identifierMatches.filter { frameDistance($0) <= 6 }
            return nearby.count == 1 ? nearby[0] : nil
        }
        return identifierMatches.count == 1 ? identifierMatches[0] : nil
    }

    if frame != nil {
        // Coordinates alone cannot identify an item after a reorder/replacement.
        let namedNearby = matchingProcess.filter {
            frameDistance($0) <= 8
                && $0.label.caseInsensitiveCompare(label) == .orderedSame
        }
        return namedNearby.count == 1 ? namedNearby[0] : nil
    }

    let labelMatches = matchingProcess.filter {
        $0.label.caseInsensitiveCompare(label) == .orderedSame
    }
    return labelMatches.count == 1 ? labelMatches[0] : nil
}

private func activationCoordinate(_ value: CGFloat) -> Int64 {
    Int64((Double(value) * 100).rounded())
}

private func activationCacheKey(
    windowID: CGWindowID,
    displayFrame: CGRect,
    activationPID: pid_t,
    bundleIdentifier: String?,
    identifier: String?,
    label: String,
    activationFrame: CGRect,
    action: String?
) -> String {
    let text = [bundleIdentifier ?? "", identifier ?? "", label, action ?? ""].map {
        "\($0.utf8.count):\($0)"
    }
    let numbers: [Int64] = [
        Int64(windowID),
        Int64(activationPID),
        activationCoordinate(displayFrame.minX),
        activationCoordinate(displayFrame.minY),
        activationCoordinate(displayFrame.width),
        activationCoordinate(displayFrame.height),
        activationCoordinate(activationFrame.minX),
        activationCoordinate(activationFrame.minY),
        activationCoordinate(activationFrame.width),
        activationCoordinate(activationFrame.height),
    ]
    return numbers.map(String.init).joined(separator: ",")
        + "|" + text.joined(separator: "|")
}

private func activationCacheKey(for request: ActivationRequest) -> String? {
    guard
        let activationPID = request.activationPid,
        let activationX = request.activationX,
        let activationY = request.activationY,
        let activationWidth = request.activationWidth,
        let activationHeight = request.activationHeight
    else {
        return nil
    }
    return activationCacheKey(
        windowID: CGWindowID(request.windowId),
        displayFrame: CGRect(
            x: request.x,
            y: request.y,
            width: request.width,
            height: request.height
        ),
        activationPID: pid_t(activationPID),
        bundleIdentifier: request.activationBundleId,
        identifier: request.activationIdentifier,
        label: request.label,
        activationFrame: CGRect(
            x: activationX,
            y: activationY,
            width: activationWidth,
            height: activationHeight
        ),
        action: request.activationAction
    )
}

private func storeActivationTargets(
    _ targets: [String: CachedActivationTarget],
    excluding ambiguous: Set<String> = [],
    at timestamp: TimeInterval
) {
    activationTargetCacheLock.lock()
    for key in Array(activationTargetCache.keys) where
        timestamp - (activationTargetCache[key]?.capturedAt ?? 0)
            > activationTargetCacheRetention {
        activationTargetCache.removeValue(forKey: key)
    }
    activationTargetCache.merge(targets) { _, current in current }
    for key in ambiguous { activationTargetCache.removeValue(forKey: key) }
    activationTargetCacheLock.unlock()
}

private func cachedActivationTarget(
    for request: ActivationRequest
) -> CachedActivationTarget? {
    guard let key = activationCacheKey(for: request) else { return nil }
    activationTargetCacheLock.lock()
    defer { activationTargetCacheLock.unlock() }
    guard let target = activationTargetCache[key],
          ProcessInfo.processInfo.systemUptime - target.capturedAt
            <= activationTargetCacheRetention else {
        activationTargetCache.removeValue(forKey: key)
        return nil
    }
    return target
}

func uniqueLiveElementCandidate(
    _ cached: AccessibilityCandidate,
    preferredAction: String?,
    in candidates: [AccessibilityCandidate]
) -> AccessibilityCandidate? {
    let matches = candidates.filter {
        $0.pid == cached.pid
            && $0.bundleIdentifier == cached.bundleIdentifier
            && $0.role == cached.role
            && CFEqual($0.element, cached.element)
    }
    guard matches.count == 1, let live = matches.first else { return nil }
    if let identifier = cached.identifier, live.identifier != identifier {
        return nil
    }
    if let preferredAction, !live.actions.contains(preferredAction) {
        return nil
    }
    return live
}

private func liveCachedCandidate(
    _ cached: AccessibilityCandidate,
    for request: ActivationRequest
) -> AccessibilityCandidate? {
    guard let activationPID = request.activationPid,
          cached.pid == pid_t(activationPID) else { return nil }
    var elementPID: pid_t = 0
    guard AXUIElementGetPid(cached.element, &elementPID) == .success,
          elementPID == pid_t(activationPID),
          let currentFrame = frame(of: cached.hostedChild ?? cached.element) else {
        return nil
    }
    // A status label can change on every metrics update, and consolidation
    // can take its label/identifier from a child of the actionable element.
    // Refresh that same AX element from this process's consolidated catalog;
    // presentation text and old coordinates must not invalidate its identity.
    let displays = activeDisplayBounds()
    guard let target = activationTargetDisplay(for: currentFrame, in: displays) else { return nil }
    if cached.isHosted {
        // The retained host child may have no per-app extras tree. Activation
        // rechecks its live host link and hit target before delivering a click.
        return AccessibilityCandidate(element: cached.element, pid: cached.pid,
            appName: cached.appName, bundleIdentifier: cached.bundleIdentifier,
            label: cached.label, identifier: cached.identifier, role: cached.role,
            frame: currentFrame, actions: cached.actions, hostedChild: cached.hostedChild)
    }
    let processItems = accessibilityCandidates(
        for: AccessibilityApplicationSnapshot(
            index: 0, pid: cached.pid, appName: cached.appName,
            bundleIdentifier: cached.bundleIdentifier
        ),
        displays: displays
    )
    return uniqueLiveElementCandidate(
        cached,
        preferredAction: request.activationAction,
        in: catalogCandidates(processItems, targetDisplay: target, displays: displays)
    )
}

private func unchangedCachedMenuWindow(
    _ cachedWindow: MenuWindow?,
    cachedCandidate: AccessibilityCandidate,
    liveCandidate: AccessibilityCandidate,
    displays: [CGRect]
) -> MenuWindow? {
    guard let cachedWindow,
          abs(cachedCandidate.frame.minX - liveCandidate.frame.minX) <= 1,
          abs(cachedCandidate.frame.minY - liveCandidate.frame.minY) <= 1,
          abs(cachedCandidate.frame.width - liveCandidate.frame.width) <= 1,
          abs(cachedCandidate.frame.height - liveCandidate.frame.height) <= 1,
          let current = menuWindows(in: displays).first(where: {
              $0.id == cachedWindow.id && $0.pid == cachedWindow.pid
          }),
          abs(current.bounds.minX - cachedWindow.bounds.minX) <= 1,
          abs(current.bounds.minY - cachedWindow.bounds.minY) <= 1,
          abs(current.bounds.width - cachedWindow.bounds.width) <= 1,
          abs(current.bounds.height - cachedWindow.bounds.height) <= 1 else {
        return nil
    }
    return current
}

func configurePlainMenuClick(_ event: CGEvent) {
    // A direct shortcut may still have Command/Option/Shift/Control held.
    // Menu activation must be a plain click, not an alternate app command.
    event.flags = []
    event.setIntegerValueField(.mouseEventClickState, value: 1)
}

private func postProcessTargetedClick(
    _ candidate: AccessibilityCandidate
) -> Bool {
    let point = CGPoint(x: candidate.frame.midX, y: candidate.frame.midY)
    guard
        let source = CGEventSource(stateID: .hidSystemState),
        let mouseDown = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseDown,
            mouseCursorPosition: point,
            mouseButton: .left
        ),
        let mouseUp = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: point,
            mouseButton: .left
        )
    else {
        return false
    }

    for event in [mouseDown, mouseUp] {
        event.setIntegerValueField(
            .eventTargetUnixProcessID,
            value: Int64(candidate.pid)
        )
        configurePlainMenuClick(event)
    }
    mouseDown.postToPid(candidate.pid)
    Thread.sleep(forTimeInterval: 0.035)
    mouseUp.postToPid(candidate.pid)
    return true
}

func activationTargetDisplay(for frame: CGRect, in displays: [CGRect]) -> CGRect? {
    guard !frame.isNull, !frame.isInfinite, frame.width > 0, frame.height > 0,
          [frame.minX, frame.minY, frame.width, frame.height].allSatisfy({ $0.isFinite })
    else { return nil }
    let midpoint = CGPoint(x: frame.midX, y: frame.midY)
    let matches = displays.filter { $0.contains(midpoint) }
    // Do not project a disconnected display onto its nearest surviving monitor.
    return matches.count == 1 ? matches[0] : nil
}

func activationFramesShareDisplay(
    requested: CGRect, target: CGRect, displays: [CGRect]
) -> Bool {
    guard let requestedDisplay = activationTargetDisplay(for: requested, in: displays),
          let targetDisplay = activationTargetDisplay(for: target, in: displays)
    else { return false }
    return requestedDisplay == targetDisplay
}

/// Waits for macOS to report a status item on the display the user selected.
/// The active menu bar (and with it every status item's live geometry) follows
/// keyboard focus between monitors a moment after focus changes.
func settledStatusFrame(
    requested: CGRect,
    displays: [CGRect],
    timeout: TimeInterval = 0.4,
    interval: TimeInterval = 0.025,
    read: () -> CGRect?,
    sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
) -> CGRect? {
    var waited: TimeInterval = 0
    while true {
        if let current = read(), activationFramesShareDisplay(
            requested: requested, target: current, displays: displays
        ) {
            return current
        }
        guard waited < timeout else { return nil }
        sleep(interval)
        waited += interval
    }
}

/// When an item's live geometry stays on another display, its copy on the
/// requested display may still be clicked if the owning process has exactly
/// one status item and exactly one status-level window there. Anything less
/// certain is refused rather than paired by position.
func crossDisplayOwnedWindow(
    for candidate: AccessibilityCandidate,
    candidates: [AccessibilityCandidate],
    windows: [MenuWindow],
    targetDisplay: CGRect,
    displays: [CGRect]
) -> MenuWindow? {
    guard let sourceDisplay = activationTargetDisplay(
        for: candidate.frame, in: displays
    ), sourceDisplay != targetDisplay,
        candidates.filter({ $0.pid == candidate.pid }).count == 1
    else { return nil }
    let owned = windows.filter {
        $0.pid == candidate.pid
            && activationTargetDisplay(for: $0.bounds, in: displays) == targetDisplay
    }
    guard owned.count == 1, let window = owned.first,
          abs(window.bounds.width - candidate.frame.width)
              <= max(4, candidate.frame.width * 0.15)
    else { return nil }
    return window
}

/// Frame of the single hosted control that `pid` owns on `targetDisplay`.
/// The menu-bar host keeps one window per display, so this finds the copy on
/// the user's monitor even while the app's own geometry sits on another one.
// MenuBarAgent may expose controls even when their owners omit them from
// AXExtrasMenuBar. Read the same host hierarchy for discovery and activation.
private struct HostedItem {
    let target: HostedStatusTarget
    let pid: pid_t
    let bounds: CGRect
}

private func hostedItems(in displays: [CGRect], ownedBy owner: pid_t? = nil,
                         on display: CGRect? = nil) -> [HostedItem] {
    var items: [HostedItem] = []
    for host in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent") {
        let application = AXUIElementCreateApplication(host.processIdentifier)
        for window in accessibilityElements(from: attribute(kAXChildrenAttribute, from: application)) {
            guard attribute(kAXRoleAttribute, from: window) as? String == kAXWindowRole as String,
                  let bar = frame(of: window), bar.height <= 72,
                  let screen = activationTargetDisplay(for: bar, in: displays),
                  display == nil || screen == display else { continue }
            for wrapper in accessibilityElements(from: attribute(kAXChildrenAttribute, from: window)) {
                var wrapperPID: pid_t = 0
                guard AXUIElementGetPid(wrapper, &wrapperPID) == .success,
                      wrapperPID == host.processIdentifier else { continue }
                for child in accessibilityElements(from: attribute(kAXChildrenAttribute, from: wrapper)) {
                    var pid: pid_t = 0
                    guard AXUIElementGetPid(child, &pid) == .success, pid > 0,
                          pid != host.processIdentifier, owner == nil || owner == pid,
                          let bounds = frame(of: child), bounds.height <= 72,
                          bounds.width < screen.width, abs(bounds.minY - screen.minY) <= 36,
                          activationTargetDisplay(for: bounds, in: displays) == screen
                    else { continue }
                    let target = HostedStatusTarget(wrapper: wrapper, child: child,
                        window: window, hostPID: host.processIdentifier)
                    items.append(HostedItem(target: target, pid: pid, bounds: bounds))
                }
            }
        }
    }
    return items
}

private func hostedStatusFrame(
    ownedBy pid: pid_t, on targetDisplay: CGRect, displays: [CGRect]
) -> CGRect? {
    let items = hostedItems(in: displays, ownedBy: pid, on: targetDisplay)
    return items.count == 1 ? items[0].bounds : nil
}

func mergingHostedCandidates(_ legacy: [AccessibilityCandidate],
                             hosted: [AccessibilityCandidate]) -> [AccessibilityCandidate] {
    var result = legacy
    var consumed = Set<Int>()
    for item in hosted {
        // Match one-to-one. Different controls can share identical collapsed frames.
        let matches = legacy.indices.filter {
            !consumed.contains($0) && legacy[$0].pid == item.pid
                && statusFramesMatch(legacy[$0].frame, item.frame)
        }
        let sameRegion = hosted.filter {
            $0.pid == item.pid && statusFramesMatch($0.frame, item.frame)
        }
        let unambiguous = matches.count == 1 && sameRegion.count == 1
        if let index = matches.first(where: { CFEqual(legacy[$0].element, item.element) })
            ?? (unambiguous ? matches.first : nil) {
            consumed.insert(index)
            result[index].hostedChild = item.element
        } else if !result.contains(where: {
            $0.pid == item.pid && CFEqual($0.element, item.element)
                && statusFramesMatch($0.frame, item.frame)
        }) {
            var hostedItem = item
            hostedItem.hostedChild = item.element
            result.append(hostedItem)
        }
    }
    // A single legacy proxy can represent a stack of distinct hosted
    // controls. Keep the actual controls instead of an arbitrary proxy.
    return result.filter { proxy in
        proxy.isHosted || hosted.filter {
            $0.pid == proxy.pid && statusFramesMatch($0.frame, proxy.frame)
        }.count < 2
    }
}

private func hostedCandidates(in displays: [CGRect]) -> [AccessibilityCandidate] {
    hostedItems(in: displays).compactMap { item in
        guard let app = NSRunningApplication(processIdentifier: item.pid) else { return nil }
        let element = item.target.child
        let name = app.localizedName ?? app.bundleIdentifier ?? "Menu bar app"
        return AccessibilityCandidate(element: element, pid: item.pid, appName: name,
            bundleIdentifier: app.bundleIdentifier,
            label: accessibilityText(from: element, fallback: name),
            identifier: attribute(kAXIdentifierAttribute, from: element) as? String,
            role: attribute(kAXRoleAttribute, from: element) as? String,
            frame: item.bounds, actions: actionNames(of: element), hostedChild: element)
    }
}

private func postVisibleStatusClick(at point: CGPoint) -> Bool {
    guard let source = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
              mouseCursorPosition: point, mouseButton: .left),
          let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
              mouseCursorPosition: point, mouseButton: .left) else { return false }
    configurePlainMenuClick(down)
    configurePlainMenuClick(up)
    down.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.035)
    up.post(tap: .cghidEventTap)
    return true
}

// MARK: - Collapsing the menu bar again after Macnu expanded it

/// Everything needed to put the macOS 27 menu bar back the way Macnu found it
/// once the menu it opened has closed.
private struct OverflowCollapseContext {
    let window: AXUIElement
    let wrapper: AXUIElement
    let child: AXUIElement
    let itemElement: AXUIElement
    let itemPID: pid_t
    let hostPID: pid_t
    let baseline: Set<CGWindowID>
    var anchor: CGPoint
    var popup: OnScreenWindow?
    let display: CGRect
}

private let overflowCollapseQueue = DispatchQueue(
    label: "com.qoest.macnu.overflow-collapse"
)
private let overflowCollapseStateLock = NSLock()
/// Held only while the watcher posts its click, so a new activation never
/// starts in the middle of a collapse. Never held across a wait.
private let overflowActionLock = NSLock()
private var overflowCollapseGeneration: UInt64 = 0
private var overflowExpandedByMacnu = false
private var overflowCollapseStoredContext: OverflowCollapseContext?

/// Stops any running watcher and reports whether Macnu still owes a collapse.
private func suspendOverflowCollapse() -> (owed: Bool, context: OverflowCollapseContext?) {
    overflowCollapseStateLock.lock()
    defer { overflowCollapseStateLock.unlock() }
    overflowCollapseGeneration &+= 1
    defer {
        overflowExpandedByMacnu = false
        overflowCollapseStoredContext = nil
    }
    return (overflowExpandedByMacnu, overflowCollapseStoredContext)
}

private func overflowCollapseIsCurrent(_ generation: UInt64) -> Bool {
    overflowCollapseStateLock.lock()
    defer { overflowCollapseStateLock.unlock() }
    return overflowCollapseGeneration == generation
}

/// Ends the duty for `generation`; false when a newer activation took over.
private func finishOverflowCollapse(_ generation: UInt64) -> Bool {
    overflowCollapseStateLock.lock()
    defer { overflowCollapseStateLock.unlock() }
    guard overflowCollapseGeneration == generation else { return false }
    overflowCollapseGeneration &+= 1
    overflowExpandedByMacnu = false
    overflowCollapseStoredContext = nil
    return true
}

private func accessibilityElement(at point: CGPoint) -> AXUIElement? {
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(
        AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element
    ) == .success else { return nil }
    return element
}

/// The bar is expanded while the item Macnu revealed can still be hit where
/// the menu-bar host says it is. Collapsed items cannot be hit at all.
private func overflowItemIsExposed(_ context: OverflowCollapseContext) -> Bool {
    guard let bounds = frame(of: context.child) else { return false }
    let centre = CGPoint(x: bounds.midX, y: bounds.midY)
    guard context.display.contains(centre),
          let actual = accessibilityElement(at: centre) else { return false }
    var actualPID: pid_t = 0
    if AXUIElementGetPid(actual, &actualPID) == .success,
       actualPID == context.itemPID,
       let actualFrame = frame(of: actual),
       statusFramesMatch(actualFrame, bounds) {
        return true
    }
    return accessibilityLineage(from: actual).contains {
        CFEqual($0, context.child) || CFEqual($0, context.wrapper)
            || CFEqual($0, context.itemElement)
    }
}

private func overflowCollapseConditions(
    _ context: OverflowCollapseContext
) -> OverflowCollapseConditions {
    let pointer = CGEvent(source: nil)?.location
    let windows = onScreenWindows()
    return OverflowCollapseConditions(
        menuOpen: !confirmedPopupClosed(context.popup, windows: windows) || statusPopupIsOpen(
            windows: windows, baseline: context.baseline,
            itemPID: context.itemPID, anchor: context.anchor
        ),
        launcherActive: NSRunningApplication.current.isActive
            || windows.contains { $0.pid == ProcessInfo.processInfo.processIdentifier },
        mouseDown: CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right),
        pointerInMenuBar: pointer.map {
            pointIsInMenuBar($0, display: context.display)
        } ?? false
    )
}

/// Clicks the overflow control once, only if the bar is still expanded.
private func collapseOverflowIfExpanded(_ context: OverflowCollapseContext) -> String {
    guard !overflowCollapseShouldWait(overflowCollapseConditions(context)),
          overflowItemIsExposed(context) else { return "menu busy or already collapsed" }
    let controls = accessibilityElements(
        from: attribute(kAXChildrenAttribute, from: context.window)
    ).filter {
        attribute(kAXRoleAttribute, from: $0) as? String == kAXButtonRole as String
    }
    guard controls.count == 1, let bounds = frame(of: controls[0]) else {
        return "overflow control unavailable (\(controls.count))"
    }
    let centre = CGPoint(x: bounds.midX, y: bounds.midY)
    guard context.display.contains(centre),
          let actual = accessibilityElement(at: centre) else {
        return "overflow control not on display"
    }
    var actualPID: pid_t = 0
    let hitIsControl = accessibilityLineage(from: actual).contains(where: {
        CFEqual($0, controls[0])
    }) || (AXUIElementGetPid(actual, &actualPID) == .success
        && actualPID == context.hostPID
        && (frame(of: actual).map { statusFramesMatch($0, bounds) } ?? false))
    guard hitIsControl else { return "overflow control not hit" }
    let originalPointer = CGEvent(source: nil)?.location
    guard postVisibleStatusClick(at: centre) else { return "click failed" }
    Thread.sleep(forTimeInterval: 0.05)
    if let originalPointer, let current = CGEvent(source: nil)?.location,
       let restore = statusClickRestorationPoint(
           original: originalPointer, current: current, posted: centre
       ) {
        CGWarpMouseCursorPosition(restore)
    }
    return "collapsed"
}

/// Waits for the menu Macnu opened to close, then collapses the bar again.
/// A newer activation supersedes this watcher and inherits the duty.
private func armOverflowCollapse(_ context: OverflowCollapseContext) {
    overflowCollapseStateLock.lock()
    overflowCollapseGeneration &+= 1
    let generation = overflowCollapseGeneration
    overflowExpandedByMacnu = true
    overflowCollapseStoredContext = context
    overflowCollapseStateLock.unlock()

    overflowCollapseQueue.asyncAfter(deadline: .now() + 0.8) {
        func log(_ outcome: String) {
            guard diagnosticsEnabled else { return }
            try? "time=\(Date())\n\(outcome)".write(
                toFile: "/tmp/macnu-overflow-collapse.log",
                atomically: true, encoding: .utf8
            )
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 600
        while true {
            guard overflowCollapseIsCurrent(generation) else { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                if finishOverflowCollapse(generation) { log("gave up waiting") }
                return
            }
            if overflowCollapseShouldWait(overflowCollapseConditions(context)) {
                Thread.sleep(forTimeInterval: 0.25)
                continue
            }
            // Require the quiet state twice so a menu that is still opening,
            // or a pointer just passing through, cannot trigger the collapse.
            Thread.sleep(forTimeInterval: 0.5)
            if overflowCollapseShouldWait(overflowCollapseConditions(context)) {
                continue
            }
            break
        }
        overflowActionLock.lock()
        defer { overflowActionLock.unlock() }
        guard finishOverflowCollapse(generation) else { return }
        log(collapseOverflowIfExpanded(context))
        Thread.sleep(forTimeInterval: 0.3)
    }
}

private func activateHostedStatusItem(
    _ candidate: AccessibilityCandidate, displays: [CGRect], baseline: Set<CGWindowID>,
    dismissing popup: OnScreenWindow? = nil
) -> AccessibilityActivationResult? {
    var trace: [String] = []
    // Let a collapse that is already clicking finish, then take over its duty.
    overflowActionLock.lock()
    overflowActionLock.unlock()
    let inheritedCollapse = suspendOverflowCollapse()
    var revealedOverflow = false
    var collapseContext: OverflowCollapseContext?
    let originalPointer = CGEvent(source: nil)?.location
    var lastPostedPoint: CGPoint?
    defer {
        if let originalPointer, let lastPostedPoint,
           let current = CGEvent(source: nil)?.location,
           let restore = statusClickRestorationPoint(original: originalPointer,
               current: current, posted: lastPostedPoint) {
            CGWarpMouseCursorPosition(restore)
        }
        if revealedOverflow || inheritedCollapse.owed,
           let context = collapseContext ?? inheritedCollapse.context, context.popup != nil {
            trace.append("collapse armed")
            armOverflowCollapse(context)
        }
        if diagnosticsEnabled {
            try? trace.joined(separator: "\n").write(toFile: "/tmp/macnu-generic-activation.log", atomically: true, encoding: .utf8)
        }
    }
    // macOS 27 exposes a host wrapper and a distinct app-owned control. The
    // legacy AXMenuBarItem proxy can acknowledge AXPress without a real click.
    // Resolve the host link first, then hit-test the exposed control before
    // posting one ordinary event pair. No application names affect this route.
    guard let display = activationTargetDisplay(for: candidate.frame, in: displays) else { return nil }
    let items = hostedItems(in: displays, ownedBy: candidate.pid, on: display)
    let exact = items.filter { CFEqual($0.target.child, candidate.hostedChild ?? candidate.element) }
    let matches = (exact.isEmpty && !candidate.isHosted ? items.filter {
        statusFramesMatch($0.bounds, candidate.frame)
    } : exact).map(\.target)
    trace.append("matches=\(matches.count)")
    guard let target = uniqueHostedStatusTarget(matches) else { return nil }
    trace.append("unique target verified")
    let wrapper = target.wrapper
    let child = target.child
    let window = target.window
    if let display = activationTargetDisplay(for: candidate.frame, in: displays) {
        collapseContext = OverflowCollapseContext(
            window: window, wrapper: wrapper, child: child,
            itemElement: candidate.element, itemPID: candidate.pid,
            hostPID: target.hostPID, baseline: baseline,
            anchor: CGPoint(x: candidate.frame.midX, y: candidate.frame.midY),
            display: display
        )
    }
    func click(at point: CGPoint) -> Bool {
        guard postVisibleStatusClick(at: point) else { return false }
        lastPostedPoint = point
        return true
    }
    func hit(at point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success else { return nil }
        return element
    }
    func targetPoint() -> CGPoint? {
        guard let bounds = frame(of: child),
              activationFramesShareDisplay(requested: candidate.frame, target: bounds, displays: displays),
              let actual = hit(at: CGPoint(x: bounds.midX, y: bounds.midY)) else { return nil }
        let lineage = accessibilityLineage(from: actual)
        trace.append("targetHit=\(actual) frame=\(String(describing: frame(of: actual)))")
        var actualPID: pid_t = 0
        let exactOwnedFrame = AXUIElementGetPid(actual, &actualPID) == .success
            && frame(of: actual).flatMap {
                verifiedStatusClickPoint(hitPID: actualPID, hitFrame: $0,
                    targetPID: candidate.pid, targetFrame: bounds,
                    requestedFrame: candidate.frame, displays: displays)
            } != nil
        guard exactOwnedFrame || lineage.contains(where: {
            CFEqual($0, child) || CFEqual($0, wrapper) || CFEqual($0, candidate.element)
        }) else { return nil }
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }
    if targetPoint() == nil {
        guard popup == nil else { return nil }
        let controls = accessibilityElements(from: attribute(kAXChildrenAttribute, from: window)).filter {
            attribute(kAXRoleAttribute, from: $0) as? String == kAXButtonRole as String
        }
        trace.append("overflowControls=\(controls.count) host=\(target.hostPID)")
        // macOS 27 stacks collapsed items underneath the "Show Hidden Menu
        // Bar Items" control, so their frames overlap it instead of ending to
        // its left. Reveal only an item that starts on the hidden side.
        guard controls.count == 1, let bounds = frame(of: controls[0]),
              let itemBounds = frame(of: child),
              statusItemIsBehindOverflowControl(item: itemBounds, control: bounds),
              activationFramesShareDisplay(requested: candidate.frame, target: bounds, displays: displays),
              let actual = hit(at: CGPoint(x: bounds.midX, y: bounds.midY)) else {
            trace.append("overflow control rejected")
            return nil
        }
        var actualPID: pid_t = 0
        let hitIsControl = accessibilityLineage(from: actual).contains(where: {
            CFEqual($0, controls[0])
        }) || (AXUIElementGetPid(actual, &actualPID) == .success
            && actualPID == target.hostPID
            && (frame(of: actual).map { statusFramesMatch($0, bounds) } ?? false))
        guard hitIsControl else {
            trace.append("overflow control not hit")
            return nil
        }
        trace.append("revealing")
        guard click(at: CGPoint(x: bounds.midX, y: bounds.midY)) else { return nil }
        revealedOverflow = true
        // The bar animates open. Wait until the item reports the same
        // clickable point twice so the click cannot land mid-animation.
        var previous: CGPoint?
        var settled = false
        for _ in 0..<50 {
            Thread.sleep(forTimeInterval: 0.02)
            let current = targetPoint()
            if let current, current == previous { settled = true; break }
            previous = current
        }
        guard settled else { return nil }
    }
    guard let point = targetPoint() else { trace.append("target not exposed"); return nil }
    if let popup, !trackedPopupIsVisible(popup, in: onScreenWindows()) { return nil }
    collapseContext?.anchor = point
    trace.append("clicking \(point)")
    guard click(at: point) else { return nil }
    let observed = popup ?? waitForOpenedPopup(since: baseline, targetPID: candidate.pid, anchor: point)
    collapseContext?.popup = observed
    return AccessibilityActivationResult(action: nil, usedProcessTargetedClick: false,
        observedPopup: observed,
        usedVisibleClick: true)
}

private func performAccessibilityAction(
    on candidate: AccessibilityCandidate,
    preferredAction: String?,
    baselineWindowIDs: Set<CGWindowID>,
    requestedFrame: CGRect,
    displays: [CGRect],
    allowCrossDisplaySemanticAction: Bool = false
) -> AccessibilityActivationResult? {
    // Every click route must address the selected control on its display.
    // When the item's geometry stays on another monitor, only a semantic
    // Accessibility action on the exact element is allowed: it cannot hit a
    // neighbouring item, whichever display macOS opens the menu on.
    let sharesDisplay = activationFramesShareDisplay(
        requested: requestedFrame, target: candidate.frame, displays: displays
    )
    guard sharesDisplay || allowCrossDisplaySemanticAction else { return nil }
    if sharesDisplay, let activation = activateHostedStatusItem(candidate, displays: displays, baseline: baselineWindowIDs) {
        return activation
    }
    if candidate.isHosted { return nil }
    AXUIElementSetMessagingTimeout(
        candidate.element,
        activationAXMessagingTimeout
    )
    let preferred = preferredAction.map { [$0] } ?? []
    let actions = preferred + [
        kAXShowMenuAction as String,
        kAXPressAction as String,
        kAXPickAction as String
    ]
    var attempted = Set<String>()
    for action in actions where !attempted.contains(action) {
        attempted.insert(action)
        guard candidate.actions.contains(action) else { continue }
        let result = AXUIElementPerformAction(
            candidate.element,
            action as CFString
        )
        if result == .success || result == .cannotComplete {
            let observedPopup = waitForOpenedPopup(
                since: baselineWindowIDs,
                targetPID: candidate.pid,
                anchor: CGPoint(x: candidate.frame.midX, y: candidate.frame.midY)
            )
            // AXPress may intentionally execute a direct command and
            // AXCannotComplete can mean the target handled the request before
            // replying. Never follow a delivered semantic action with another
            // click that could toggle it closed or execute it twice.
            return AccessibilityActivationResult(
                action: action,
                usedProcessTargetedClick: false,
                observedPopup: observedPopup
            )
        }
    }
    if sharesDisplay, postProcessTargetedClick(candidate) {
        let observedPopup = waitForOpenedPopup(
            since: baselineWindowIDs,
            targetPID: candidate.pid,
            anchor: CGPoint(x: candidate.frame.midX, y: candidate.frame.midY)
        )
        return AccessibilityActivationResult(
            action: nil,
            usedProcessTargetedClick: true,
            observedPopup: observedPopup
        )
    }
    return nil
}
private func resolvedStatusItem(
    for request: ActivationRequest
) -> (candidate: AccessibilityCandidate, menuWindow: MenuWindow?)? {
    let displays = activeDisplayBounds()
    if let cachedTarget = cachedActivationTarget(for: request),
       let candidate = liveCachedCandidate(cachedTarget.candidate, for: request) {
        return (
            candidate,
            unchangedCachedMenuWindow(
                cachedTarget.menuWindow,
                cachedCandidate: cachedTarget.candidate,
                liveCandidate: candidate,
                displays: displays
            )
        )
    }

    let candidates = accessibilityCandidates()
    guard let candidate = cachedActivationCandidate(
        for: request,
        in: candidates,
        displays: displays
    ) else {
        return nil
    }
    return (
        candidate,
        confidentMenuWindow(
            for: request,
            candidate: candidate,
            allCandidates: candidates,
            displays: displays
        )
    )
}

private func directlyExposedMenuActions(
    for request: ActivationRequest
) -> [LiveMenuAction]? {
    guard let resolved = resolvedStatusItem(for: request) else {
        return nil
    }

    // Reading Accessibility attributes is deliberately the only operation
    // allowed here. Some apps expose their NSMenu tree while closed; apps that
    // build it lazily after a click return no actions and use the original-menu
    // fallback. Browsing Actions must never press or click a status item.
    return liveMenuActions(beneath: [resolved.candidate.element])
}

private func discoverMenuActions(
    for request: ActivationRequest
) -> MenuActionsResponse {
    guard AXIsProcessTrusted() else {
        return MenuActionsResponse(
            actions: [],
            error: "Accessibility permission is required to read menu actions."
        )
    }
    guard let liveActions = directlyExposedMenuActions(for: request) else {
        return MenuActionsResponse(
            actions: [],
            error: "That menu-bar item is no longer available."
        )
    }

    let descriptors = unambiguousMenuActionDescriptors(
        liveActions.map(\.descriptor)
    )
    return MenuActionsResponse(actions: descriptors, error: nil)
}

private func performDiscoveredMenuAction(
    _ request: MenuActionActivationRequest
) -> Int32 {
    guard AXIsProcessTrusted() else {
        _ = macnuRequestAccessibility()
        return 2
    }
    guard request.action.path.last?.title == request.action.title,
          request.action.id == menuActionIdentifier(for: request.action.path)
    else {
        return 4
    }
    guard let liveActions = directlyExposedMenuActions(for: request.icon) else {
        return 1
    }

    let matches = liveActions.filter { live in
        live.descriptor.path == request.action.path
            && live.descriptor.id == request.action.id
    }
    guard matches.count == 1 else { return 3 }

    let match = matches[0]
    guard match.descriptor.enabled else { return 5 }

    AXUIElementSetMessagingTimeout(
        match.element,
        activationAXMessagingTimeout
    )
    let itemActions = actionNames(of: match.element)
    for actionName in [
        kAXPressAction as String,
        kAXPickAction as String
    ] where itemActions.contains(actionName) {
        let result = AXUIElementPerformAction(
            match.element,
            actionName as CFString
        )
        if result == .success || result == .cannotComplete {
            return 0
        }
    }
    return 6
}

private func cachedActivationCandidate(
    for request: ActivationRequest,
    in candidates: [AccessibilityCandidate],
    displays: [CGRect] = []
) -> AccessibilityCandidate? {
    guard let activationPid = request.activationPid else { return nil }
    let cachedFrame: CGRect?
    if let x = request.activationX,
       let y = request.activationY,
       let width = request.activationWidth,
       let height = request.activationHeight {
        cachedFrame = CGRect(x: x, y: y, width: width, height: height)
    } else {
        cachedFrame = nil
    }
    return resolvedAccessibilityCandidate(
        pid: activationPid,
        bundleIdentifier: request.activationBundleId,
        identifier: request.activationIdentifier,
        label: request.label,
        frame: cachedFrame,
        preferredAction: request.activationAction,
        in: candidates,
        displays: displays
    )
}

private func confidentMenuWindow(
    for request: ActivationRequest,
    candidate: AccessibilityCandidate,
    allCandidates: [AccessibilityCandidate],
    displays: [CGRect]
) -> MenuWindow? {
    let requestedFrame = CGRect(
        x: request.x,
        y: request.y,
        width: request.width,
        height: request.height
    )
    guard let targetDisplay = activationTargetDisplay(
        for: requestedFrame,
        in: displays
    ) else {
        return nil
    }
    guard !candidate.isHosted else { return nil }
    let windows = menuWindows(in: displays, collapseCopies: false).filter {
        containingDisplay(for: $0.bounds, in: displays) == targetDisplay
    }
    let catalog = catalogCandidates(
        allCandidates,
        targetDisplay: targetDisplay,
        displays: displays
    )
    let matchingIndices = catalog.indices.filter { index in
        let item = catalog[index]
        guard item.pid == candidate.pid,
              item.bundleIdentifier == candidate.bundleIdentifier,
              item.role == candidate.role else { return false }
        if let identifier = candidate.identifier {
            return item.identifier == identifier
        }
        return item.label.caseInsensitiveCompare(candidate.label) == .orderedSame
    }
    guard matchingIndices.count == 1, let index = matchingIndices.first else {
        return nil
    }
    let strictMatches = confidentWindowMatches(
        windows: windows,
        candidates: catalog,
        targetDisplay: targetDisplay,
        displays: displays
    )
    return activationWindowMatches(
        windows: windows,
        candidates: catalog,
        targetDisplay: targetDisplay,
        displays: displays,
        strictMatches: strictMatches
    )[index]
}

private func postMenuWindowClick(_ menuWindow: MenuWindow) -> Bool {
    let point = CGPoint(x: menuWindow.bounds.midX, y: menuWindow.bounds.midY)
    guard
        let source = CGEventSource(stateID: .hidSystemState),
        let mouseDown = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseDown,
            mouseCursorPosition: point,
            mouseButton: .left
        ),
        let mouseUp = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: point,
            mouseButton: .left
        )
    else {
        return false
    }

    // macOS 26 reparents menu-bar windows under Control Center. Route every
    // item through the same WindowServer path using the current status-level
    // window ID and host PID. The icon's app name never affects activation.
    let hostPID = Int64(menuWindow.pid)
    let hostWindow = Int64(menuWindow.id)
    for event in [mouseDown, mouseUp] {
        let userData = Int64(
            truncatingIfNeeded: Int(bitPattern: ObjectIdentifier(event))
        )
        event.setIntegerValueField(.eventTargetUnixProcessID, value: hostPID)
        event.setIntegerValueField(.eventSourceUserData, value: userData)
        configurePlainMenuClick(event)
        event.setIntegerValueField(
            .mouseEventWindowUnderMousePointer,
            value: hostWindow
        )
        event.setIntegerValueField(
            .mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
            value: hostWindow
        )
        event.setIntegerValueField(.windowID, value: hostWindow)
    }

    if let sessionSource = CGEventSource(stateID: .combinedSessionState) {
        let permitted: CGEventFilterMask = [
            .permitLocalMouseEvents,
            .permitLocalKeyboardEvents,
            .permitSystemDefinedEvents
        ]
        sessionSource.setLocalEventsFilterDuringSuppressionState(
            permitted,
            state: .eventSuppressionStateRemoteMouseDrag
        )
        sessionSource.setLocalEventsFilterDuringSuppressionState(
            permitted,
            state: .eventSuppressionStateSuppressionInterval
        )
        sessionSource.localEventsSuppressionInterval = 0
    }

    mouseDown.post(tap: .cgSessionEventTap)
    Thread.sleep(forTimeInterval: 0.035)
    mouseUp.post(tap: .cgSessionEventTap)
    return true
}

private func captureMenuIcons() async -> CaptureResponse {
    let displays = activeDisplayBounds()
    let targetDisplayId = activeDisplayIdUnderPointer()
    let targetDisplay = CGDisplayBounds(targetDisplayId)
    let targetDisplayKey = stableDisplayKey(for: targetDisplayId)
    let allWindows = menuWindows(in: displays, collapseCopies: false).filter { window in
        return containingDisplay(for: window.bounds, in: displays) == targetDisplay
    }
    let windows = preferredMenuWindows(allWindows)
    let accessibilityDenied = !AXIsProcessTrusted()
    let screenCaptureDenied = !CGPreflightScreenCaptureAccess()

    do {
        let captureTimestamp = ProcessInfo.processInfo.systemUptime
        let appearance = currentAppearanceIdentity()
        let allAccessibilityCandidates = accessibilityCandidates()
        let catalog = catalogCandidates(
            allAccessibilityCandidates,
            targetDisplay: targetDisplay,
            displays: displays
        )
        let catalogItemIds = stableMenuItemIdentities(catalog)
        let confidentMatches = confidentWindowMatches(
            windows: windows,
            candidates: catalog,
            targetDisplay: targetDisplay,
            displays: displays
        )
        let activationMatches = activationWindowMatches(
            windows: allWindows,
            candidates: catalog,
            targetDisplay: targetDisplay,
            displays: displays,
            strictMatches: confidentMatches
        )
        let catalogIndices = catalog.indices.filter { index in
            let candidate = catalog[index]
            let isTargetLocal = containingDisplay(
                for: candidate.frame,
                in: displays
            ) == targetDisplay
            let hasSemanticAction = candidate.actions.contains(
                kAXShowMenuAction as String
            ) || candidate.actions.contains(
                kAXPressAction as String
            ) || candidate.actions.contains(
                kAXPickAction as String
            )
            // Keep identified apps visible while macOS switches AX geometry
            // to the newly focused monitor. These rows use application artwork;
            // activation still requires a live, target-local identity check.
            return candidate.isHosted || activationMatches[index] != nil
                || hasSemanticAction || !isTargetLocal
        }
        if diagnosticsEnabled {
            var diagnosticLines = [[
                "display=\(targetDisplayId)",
                "target=\(NSStringFromRect(targetDisplay))",
                "allAX=\(allAccessibilityCandidates.count)",
                "catalog=\(catalog.count)",
                "windows=\(windows.count)",
                "allWindows=\(allWindows.count)",
                "strict=\(confidentMatches.count)",
                "activation=\(activationMatches.count)",
                "kept=\(catalogIndices.count)",
                "discoveryMs=\(Int((ProcessInfo.processInfo.systemUptime - captureTimestamp) * 1000))"
            ].joined(separator: " ")]
            for (windowIndex, window) in allWindows.enumerated() {
                let hit = hitTestedCandidateIndex(
                    for: window,
                    candidates: catalog
                )
                diagnosticLines.append([
                    "WINDOW[\(windowIndex)]",
                    "id=\(window.id)",
                    "pid=\(window.pid)",
                    "owner=\(window.owner)",
                    "onscreen=\(window.isOnScreen)",
                    "frame=\(NSStringFromRect(window.bounds))",
                    "hit=\(hit.map(String.init) ?? "nil")"
                ].joined(separator: " | "))
            }
            for index in catalog.indices {
                let candidate = catalog[index]
                let local = containingDisplay(
                    for: candidate.frame,
                    in: displays
                ) == targetDisplay
                diagnosticLines.append([
                    "AX[\(index)]",
                    candidate.appName,
                    candidate.label,
                    "pid=\(candidate.pid)",
                    "bundle=\(candidate.bundleIdentifier ?? "nil")",
                    "identifier=\(candidate.identifier ?? "nil")",
                    "local=\(local)",
                    "frame=\(NSStringFromRect(candidate.frame))",
                    "actions=\(candidate.actions.sorted().joined(separator: ","))",
                    "strict=\(confidentMatches[index]?.id ?? 0)",
                    "activation=\(activationMatches[index]?.id ?? 0)",
                    "kept=\(catalogIndices.contains(index))"
                ].joined(separator: " | "))
            }
            try? diagnosticLines.joined(separator: "\n").write(
                toFile: "/tmp/macnu-catalog.log",
                atomically: true,
                encoding: .utf8
            )
            NSLog("[Macnu catalog] %@", [
                "display=\(targetDisplayId)",
                "allAX=\(allAccessibilityCandidates.count)",
                "catalog=\(catalog.count)",
                "windows=\(windows.count)",
                "strict=\(confidentMatches.count)",
                "activation=\(activationMatches.count)",
                "kept=\(catalogIndices.count)"
            ].joined(separator: " "))
            for index in catalog.indices {
                let candidate = catalog[index]
                let local = containingDisplay(
                    for: candidate.frame,
                    in: displays
                ) == targetDisplay
                NSLog("[Macnu catalog] %@", [
                    candidate.appName,
                    candidate.label,
                    "pid=\(candidate.pid)",
                    "local=\(local)",
                    "frame=\(NSStringFromRect(candidate.frame))",
                    "actions=\(candidate.actions.sorted().joined(separator: ","))",
                    "strict=\(confidentMatches[index]?.id ?? 0)",
                    "activation=\(activationMatches[index]?.id ?? 0)",
                    "kept=\(catalogIndices.contains(index))"
                ].joined(separator: " | "))
            }
        }
        var matchedItems: [CGWindowID: AccessibilityCandidate] = [:]
        for (index, window) in confidentMatches where
            catalogIndices.contains(index) {
            matchedItems[window.id] = catalog[index]
        }
        let matchedWindows = catalogIndices.compactMap { confidentMatches[$0] }
        let reusableImages = reusableIconImages(
            for: matchedWindows,
            matchedItems: matchedItems,
            appearance: appearance,
            at: captureTimestamp
        )
        let needsImageCapture = matchedWindows.contains {
            reusableImages[$0.id] == nil
        }
        let shareableById: [CGWindowID: SCWindow]
        // Artwork is optional. A failed ScreenCaptureKit query during a
        // desktop transition must not discard an otherwise usable AX catalog.
        if needsImageCapture && !screenCaptureDenied,
           let content = try? await SCShareableContent.excludingDesktopWindows(
               false, onScreenWindowsOnly: false
           ) {
            shareableById = Dictionary(
                uniqueKeysWithValues: content.windows.map { ($0.windowID, $0) }
            )
        } else {
            shareableById = [:]
        }
        var capturedImages = reusableImages
        for menuWindow in matchedWindows where capturedImages[menuWindow.id] == nil {
            let captureWidth = max(1, Int(menuWindow.bounds.width * 2))
            let captureHeight = max(1, Int(menuWindow.bounds.height * 2))
            do {
                guard let shareableWindow = shareableById[menuWindow.id] else {
                    continue
                }
                let filter = SCContentFilter(
                    desktopIndependentWindow: shareableWindow
                )
                let configuration = SCStreamConfiguration()
                configuration.width = captureWidth
                configuration.height = captureHeight
                configuration.showsCursor = false
                configuration.ignoreShadowsSingleWindow = true
                configuration.captureResolution = .best
                let image: CGImage = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: configuration
                )
                guard let dataURL = pngDataURL(from: image) else { continue }
                capturedImages[menuWindow.id] = dataURL
                cacheIconImage(
                    dataURL,
                    for: menuWindow,
                    identity: iconCacheIdentity(
                        for: menuWindow,
                        candidate: matchedItems[menuWindow.id],
                        appearance: appearance
                    ),
                    width: captureWidth,
                    height: captureHeight,
                    at: captureTimestamp
                )
            } catch {
                continue
            }
        }

        let fallbackImage = neutralIconDataURL(appearance: appearance)
        var activationTargets: [String: CachedActivationTarget] = [:]
        var ambiguousKeys = Set<String>()
        let icons = catalogIndices.map { index in
            let candidate = catalog[index]
            let menuWindow = confidentMatches[index]
            let activationWindow = candidate.isHosted ? nil : activationMatches[index]
            let displayFrame = menuWindow?.bounds ?? projectedFrame(
                for: candidate,
                onto: targetDisplay,
                displays: displays
            )
            let image = menuWindow.flatMap { capturedImages[$0.id] }
                ?? applicationIconDataURL(for: candidate)
                ?? fallbackImage
            let activationAction: String?
            if candidate.actions.contains(kAXShowMenuAction as String) {
                activationAction = kAXShowMenuAction as String
            } else if candidate.actions.contains(kAXPressAction as String) {
                activationAction = kAXPressAction as String
            } else if candidate.actions.contains(kAXPickAction as String) {
                activationAction = kAXPickAction as String
            } else {
                activationAction = nil
            }
            let activationKey = activationCacheKey(
                windowID: menuWindow?.id ?? 0,
                displayFrame: displayFrame,
                activationPID: candidate.pid,
                bundleIdentifier: candidate.bundleIdentifier,
                identifier: candidate.identifier,
                label: candidate.label,
                activationFrame: candidate.frame,
                action: activationAction
            )
            // Stacked controls can share every serialized field. Never
            // let the last row silently become the target for both.
            if activationTargets[activationKey] != nil { ambiguousKeys.insert(activationKey) }
            activationTargets[activationKey] = CachedActivationTarget(
                candidate: candidate,
                menuWindow: activationWindow,
                capturedAt: captureTimestamp
            )
            return MenuIcon(
                itemId: catalogItemIds[index],
                windowId: menuWindow?.id ?? 0,
                owner: candidate.appName,
                label: candidate.label,
                x: displayFrame.minX,
                y: displayFrame.minY,
                width: displayFrame.width,
                height: displayFrame.height,
                image: image,
                activationPid: candidate.pid,
                activationBundleId: candidate.bundleIdentifier,
                activationIdentifier: candidate.identifier,
                activationX: Double(candidate.frame.minX),
                activationY: Double(candidate.frame.minY),
                activationWidth: Double(candidate.frame.width),
                activationHeight: Double(candidate.frame.height),
                activationAction: activationAction
            )
        }
        storeActivationTargets(activationTargets, excluding: ambiguousKeys, at: captureTimestamp)

        return CaptureResponse(
            icons: icons,
            displayId: targetDisplayId,
            displayKey: targetDisplayKey,
            screenCaptureDenied: screenCaptureDenied,
            accessibilityDenied: accessibilityDenied,
            geometryPending: catalogIndices.isEmpty || catalog.indices.contains {
                containingDisplay(for: catalog[$0].frame, in: displays) != targetDisplay
                    && confidentMatches[$0] == nil
            },
            error: nil
        )
    }
}

private func encodedResponse(_ response: CaptureResponse) -> UnsafeMutablePointer<CChar>? {
    guard
        let data = try? JSONEncoder().encode(response),
        let json = String(data: data, encoding: .utf8)
    else {
        return nil
    }
    return strdup(json)
}

@_cdecl("macnu_copy_menu_icons_json")
public func macnuCopyMenuIconsJSON() -> UnsafeMutablePointer<CChar>? {
    let semaphore = DispatchSemaphore(value: 0)
    let box = CaptureBox()

    Task.detached {
        box.response = await captureMenuIcons()
        semaphore.signal()
    }
    semaphore.wait()

    let fallbackDisplayId = activeDisplayIdUnderPointer()
    return encodedResponse(
        box.response ?? CaptureResponse(
            icons: [],
            displayId: fallbackDisplayId,
            displayKey: stableDisplayKey(for: fallbackDisplayId),
            screenCaptureDenied: false,
            accessibilityDenied: !AXIsProcessTrusted(),
            error: "Menu capture did not return a result."
        )
    )
}
private func encodedJSON<T: Encodable>(
    _ value: T
) -> UnsafeMutablePointer<CChar>? {
    guard let data = try? JSONEncoder().encode(value),
          let json = String(data: data, encoding: .utf8) else {
        return nil
    }
    return strdup(json)
}

@_cdecl("macnu_copy_menu_actions_json")
public func macnuCopyMenuActionsJSON(
    _ requestJSON: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    guard let requestJSON,
          let data = String(cString: requestJSON).data(using: .utf8),
          let request = try? JSONDecoder().decode(
              MenuActionsRequest.self,
              from: data
          ) else {
        return encodedJSON(MenuActionsResponse(
            actions: [],
            error: "The menu action request was invalid."
        ))
    }
    return encodedJSON(discoverMenuActions(for: request.icon))
}

@_cdecl("macnu_activate_menu_action_json")
public func macnuActivateMenuActionJSON(
    _ requestJSON: UnsafePointer<CChar>?
) -> Int32 {
    guard let requestJSON,
          let data = String(cString: requestJSON).data(using: .utf8),
          let request = try? JSONDecoder().decode(
              MenuActionActivationRequest.self,
              from: data
          ) else {
        return 4
    }
    return performDiscoveredMenuAction(request)
}

@_cdecl("macnu_free_native_string")
public func macnuFreeNativeString(_ pointer: UnsafeMutablePointer<CChar>?) {
    free(pointer)
}

@_cdecl("macnu_copy_installation_id")
public func macnuCopyInstallationID() -> UnsafeMutablePointer<CChar>? {
    guard let identifier = installationIdentifier() else { return nil }
    return strdup(identifier)
}

@_cdecl("macnu_copy_license_record_json")
public func macnuCopyLicenseRecordJSON() -> UnsafeMutablePointer<CChar>? {
    guard let data = keychainData(account: licenseRecordAccount),
          data.count <= maximumLicenseRecordBytes,
          let record = String(data: data, encoding: .utf8) else {
        return nil
    }
    return strdup(record)
}

@_cdecl("macnu_license_record_status")
public func macnuLicenseRecordStatus() -> Int32 {
    keychainItemStatus(account: licenseRecordAccount)
}

@_cdecl("macnu_save_license_record_json")
public func macnuSaveLicenseRecordJSON(
    _ recordJSON: UnsafePointer<CChar>?
) -> Int32 {
    guard let recordJSON else { return 1 }
    let record = String(cString: recordJSON)
    let data = Data(record.utf8)
    guard !data.isEmpty, data.count <= maximumLicenseRecordBytes else {
        return 1
    }
    return saveKeychainData(data, account: licenseRecordAccount) ? 0 : 2
}

@_cdecl("macnu_delete_license_record")
public func macnuDeleteLicenseRecord() -> Int32 {
    deleteKeychainData(account: licenseRecordAccount) ? 0 : 2
}

@_cdecl("macnu_idle_for_update")
public func macnuIdleForUpdate() -> Bool {
    guard let anyEvent = CGEventType(rawValue: UInt32.max) else { return false }
    let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
    activationSessionLock.lock()
    defer { activationSessionLock.unlock() }
    return idle.isFinite && idle >= 120 && lastActivationSession == nil
        && !NSRunningApplication.current.isActive
}

@_cdecl("macnu_active_display_id")
public func macnuActiveDisplayId() -> UInt32 {
    activeDisplayIdUnderPointer()
}

@_cdecl("macnu_active_menu_signature")
public func macnuActiveMenuSignature(_ displayID: UInt32) -> UInt64 {
    menuSignature(for: displayID)
}

@_cdecl("macnu_request_screen_capture")
public func macnuRequestScreenCapture() -> Bool {
    if CGPreflightScreenCaptureAccess() {
        return true
    }
    return CGRequestScreenCaptureAccess()
}

@_cdecl("macnu_screen_capture_granted")
public func macnuScreenCaptureGranted() -> Bool {
    CGPreflightScreenCaptureAccess()
}

@_cdecl("macnu_request_accessibility")
public func macnuRequestAccessibility() -> Bool {
    let options = [
        kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
    ] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
}

@_cdecl("macnu_accessibility_granted")
public func macnuAccessibilityGranted() -> Bool {
    AXIsProcessTrusted()
}

private func runningApplicationBundleURL() -> URL? {
    let bundleURL = Bundle.main.bundleURL.standardizedFileURL
    if bundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
        return bundleURL
    }

    // Development builds are normally launched as a bare executable. Walk
    // its ancestors only as a defensive fallback; never reveal an unrelated
    // file and imply that it can be added to Accessibility.
    var candidate = URL(
        fileURLWithPath: CommandLine.arguments[0]
    ).standardizedFileURL
    while candidate.path != "/" {
        if candidate.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
            return candidate
        }
        candidate.deleteLastPathComponent()
    }
    return nil
}

@_cdecl("macnu_reveal_app_in_finder")
public func macnuRevealAppInFinder() -> Bool {
    guard let bundleURL = runningApplicationBundleURL() else {
        return false
    }
    NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
    return true
}

private func startAtLoginStatusCode() -> Int32 {
    switch SMAppService.mainApp.status {
    case .notRegistered:
        return 0
    case .enabled:
        return 1
    case .requiresApproval:
        return 2
    case .notFound:
        return 3
    @unknown default:
        return -1
    }
}

@_cdecl("macnu_start_at_login_status")
public func macnuStartAtLoginStatus() -> Int32 {
    startAtLoginStatusCode()
}

@_cdecl("macnu_set_start_at_login")
public func macnuSetStartAtLogin(_ enabled: Bool) -> Int32 {
    let service = SMAppService.mainApp
    do {
        if enabled {
            if service.status == .requiresApproval {
                return startAtLoginStatusCode()
            }
            if service.status != .enabled {
                try service.register()
            }
        } else if service.status != .notRegistered {
            try service.unregister()
        }
        return startAtLoginStatusCode()
    } catch {
        NSLog("[Macnu settings] start-at-login update failed: %@", error.localizedDescription)
        return -2
    }
}

@_cdecl("macnu_open_login_items_settings")
public func macnuOpenLoginItemsSettings() {
    SMAppService.openSystemSettingsLoginItems()
}

@_cdecl("macnu_activate_application")
public func macnuActivateApplication() {
    let activate = {
        dismissLastActivatedPopup()
    }
    if Thread.isMainThread {
        activate()
    } else {
        DispatchQueue.main.sync(execute: activate)
    }
}

private struct PinnedApplicationState: Codable {
    let name: String
    let bundleId: String
    let image: String
    let running: Bool
    let installed: Bool
}

func validReopenBundleIdentifier(_ identifier: String) -> Bool {
    !identifier.isEmpty && identifier.utf8.count <= 255
        && identifier.contains(".") && !identifier.hasPrefix("com.apple.")
        && identifier.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-").contains($0)
        }
}

private func pinnedApplicationURL(_ identifier: String) -> URL? {
    guard validReopenBundleIdentifier(identifier),
          identifier != Bundle.main.bundleIdentifier,
          let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
          url.isFileURL, url.pathExtension == "app",
          Bundle(url: url)?.bundleIdentifier == identifier else { return nil }
    return url
}

// Artwork is presentation-only. Installation and running state are always
// resolved live; cached pixels must never authorize launching or activation.
struct PinnedArtworkCache {
    private struct Entry {
        let path: String
        let modifiedAt: Date?
        let capturedAt: TimeInterval
        let image: String
    }
    private var entries: [String: Entry] = [:]
    let lifetime: TimeInterval
    let capacity: Int

    init(lifetime: TimeInterval = 60, capacity: Int = 256) {
        self.lifetime = lifetime
        self.capacity = capacity
    }

    mutating func image(identifier: String, path: String, modifiedAt: Date?,
                        now: TimeInterval, load: () -> String) -> String {
        if let entry = entries[identifier], entry.path == path,
           entry.modifiedAt == modifiedAt, now >= entry.capturedAt,
           now - entry.capturedAt < lifetime {
            return entry.image
        }
        entries.removeValue(forKey: identifier)
        let image = load()
        guard !image.isEmpty, capacity > 0 else { return image }
        if entries.count >= capacity,
           let oldest = entries.min(by: { $0.value.capturedAt < $1.value.capturedAt })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[identifier] = Entry(path: path, modifiedAt: modifiedAt,
                                    capturedAt: now, image: image)
        return image
    }
}

// Accessed only by the main-thread hydration closure below.
private var pinnedArtworkCache = PinnedArtworkCache()

@_cdecl("macnu_copy_pinned_apps_json")
public func macnuCopyPinnedAppsJSON(_ requestJSON: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let requestJSON,
          let data = String(cString: requestJSON).data(using: .utf8),
          let identifiers = try? JSONDecoder().decode([String].self, from: data) else { return nil }
    let read = {
        var states: [String: PinnedApplicationState] = [:]
        for identifier in Set(identifiers) {
            guard validReopenBundleIdentifier(identifier) else { continue }
            let url = pinnedApplicationURL(identifier)
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                .contains { !$0.isTerminated }
            var imageURL = ""
            if let url {
                let modifiedAt = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
                imageURL = pinnedArtworkCache.image(identifier: identifier, path: url.path,
                    modifiedAt: modifiedAt, now: ProcessInfo.processInfo.systemUptime) {
                    let icon = NSWorkspace.shared.icon(forFile: url.path)
                    var rect = CGRect(x: 0, y: 0, width: 64, height: 64)
                    guard let image = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil),
                          let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
                    context.interpolationQuality = .high
                    context.draw(image, in: rect)
                    guard let resized = context.makeImage() else { return "" }
                    return pngDataURL(from: resized) ?? ""
                }
            }
            states[identifier] = PinnedApplicationState(name: "", bundleId: identifier,
                image: imageURL, running: running, installed: url != nil)
        }
        guard let encoded = try? JSONEncoder().encode(states),
              let json = String(data: encoded, encoding: .utf8) else { return nil as UnsafeMutablePointer<CChar>? }
        return strdup(json)
    }
    return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
}

@_cdecl("macnu_reopen_pinned_app")
public func macnuReopenPinnedApp(_ bundleID: UnsafePointer<CChar>?) -> Int32 {
    // Rust invokes this on a blocking worker. Never wait on the AppKit main thread.
    guard !Thread.isMainThread, let bundleID else { return 2 }
    let identifier = String(cString: bundleID)
    guard validReopenBundleIdentifier(identifier) else { return 2 }
    let done = DispatchSemaphore(value: 0)
    let resultLock = NSLock()
    var result: Int32 = 2
    DispatchQueue.main.async {
        guard let url = pinnedApplicationURL(identifier) else {
            resultLock.lock(); result = 1; resultLock.unlock()
            done.signal()
            return
        }
        if NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: { !$0.isTerminated }) {
            resultLock.lock(); result = 0; resultLock.unlock()
            done.signal()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
            resultLock.lock(); result = app != nil && error == nil ? 0 : 2; resultLock.unlock()
            done.signal()
        }
    }
    guard done.wait(timeout: .now() + 15) == .success else { return 2 }
    resultLock.lock(); defer { resultLock.unlock() }
    return result
}

@_cdecl("macnu_activate_menu_icon_json")
public func macnuActivateMenuIconJSON(
    _ requestJSON: UnsafePointer<CChar>?
) -> Int32 {
    let activationStartedAt = ProcessInfo.processInfo.systemUptime
    guard let requestJSON,
          let requestData = String(cString: requestJSON).data(using: .utf8),
          let request = try? JSONDecoder().decode(
            ActivationRequest.self,
            from: requestData
          ) else {
        return 4
    }

    var cacheState = "not-checked"
    func logResult(_ message: String, observedPopup: Bool? = nil) {
        NSLog("%@", message)
        guard diagnosticsEnabled else { return }
        let details = [
            "time=\(Date())",
            message,
            "pid=\(request.activationPid ?? 0)",
            "bundle=\(request.activationBundleId ?? "nil")",
            "cache=\(cacheState)",
            "popupObserved=\(observedPopup.map(String.init) ?? "not-attempted")"
        ].joined(separator: "\n")
        // Keep only the latest result; diagnostics must not grow a log forever.
        try? details.write(toFile: "/tmp/macnu-activation.log",
            atomically: true, encoding: .utf8)
    }

    guard AXIsProcessTrusted() else {
        logResult("[Macnu activation] Accessibility permission unavailable")
        _ = macnuRequestAccessibility()
        return 2
    }

    let displays = activeDisplayBounds()
    let requestedFrame = CGRect(x: request.x, y: request.y,
                                width: request.width, height: request.height)
    guard activationTargetDisplay(for: requestedFrame, in: displays) != nil else {
        logResult("[Macnu activation] requested display unavailable")
        return 1
    }

    // Serialize direct shortcuts with delayed Escape fallback. Pressing
    // the same shortcut again acts as a toggle instead of reopening it.
    menuActivationLock.lock()
    defer { menuActivationLock.unlock() }
    if let previous = takeLastActivation(), dismissPopup(previous) {
        if let key = previous.requestKey, key == activationCacheKey(for: request) { return 0 }
        // The overflow animation moves the item, changing its geometry key.
        if let itemId = previous.itemId, itemId == request.itemId,
           let candidate = previous.accessibilityCandidate, candidate.pid == request.activationPid,
           activationFramesShareDisplay(requested: requestedFrame,
               target: previous.menuWindow?.bounds ?? candidate.frame, displays: displays) {
            return 0
        }
    }

    // The catalog refresh already performed the expensive all-item AX scan,
    // notch-safe matching, and ambiguity checks. Reuse that exact result on
    // Enter. Validate only the selected AX element and its previously matched
    // WindowServer window; never infer a neighbouring window here.
    let cachedTarget = cachedActivationTarget(for: request)
    // Closing the palette returns focus to the previous app, and macOS can
    // move every status item's geometry to that app's monitor. Give it a
    // moment to settle on the requested display before validating anything.
    var waitedForGeometry = false
    if let cachedTarget,
       let liveFrame = frame(of: cachedTarget.candidate.hostedChild ?? cachedTarget.candidate.element),
       !activationFramesShareDisplay(
           requested: requestedFrame, target: liveFrame, displays: displays
       ) {
        waitedForGeometry = true
        _ = settledStatusFrame(requested: requestedFrame, displays: displays, read: {
            frame(of: cachedTarget.candidate.hostedChild ?? cachedTarget.candidate.element)
        })
    }
    let cachedCandidate = cachedTarget.flatMap {
        liveCachedCandidate($0.candidate, for: request)
    }
    cacheState = cachedTarget == nil ? "missing"
        : (cachedCandidate == nil ? "live-element-rejected" : "validated")
    if let cachedTarget, let activationCandidate = cachedCandidate {
        let baselineWindowIDs = Set(onScreenWindows().map(\.id))
        if let menuWindow = unchangedCachedMenuWindow(
            cachedTarget.menuWindow,
            cachedCandidate: cachedTarget.candidate,
            liveCandidate: activationCandidate,
            displays: displays
        ), activationFramesShareDisplay(
            requested: requestedFrame, target: menuWindow.bounds, displays: displays
        ), postMenuWindowClick(menuWindow) {
            let observedPopup = waitForOpenedPopup(
                since: baselineWindowIDs,
                targetPID: activationCandidate.pid,
                anchor: CGPoint(
                    x: activationCandidate.frame.midX,
                    y: activationCandidate.frame.midY
                )
            )
            rememberActivation(
                popup: observedPopup, request: request,
                menuWindow: menuWindow,
                candidate: activationCandidate,
                action: request.activationAction,
                baselineWindowIDs: baselineWindowIDs
            )
            logResult(String(format:
                "[Macnu activation] cached WindowServer match in %.1f ms",
                (ProcessInfo.processInfo.systemUptime - activationStartedAt) * 1_000
            ), observedPopup: observedPopup != nil)
            return 0
        }

        if let activation = performAccessibilityAction(
            on: activationCandidate,
            preferredAction: request.activationAction,
            baselineWindowIDs: baselineWindowIDs,
            requestedFrame: requestedFrame,
            displays: displays
        ) {
            rememberActivation(
                popup: activation.observedPopup, request: request,
                menuWindow: nil,
                candidate: activationCandidate,
                action: activation.action,
                baselineWindowIDs: baselineWindowIDs,
                usesProcessTargetedClick: activation.usedProcessTargetedClick,
                usesVisibleClick: activation.usedVisibleClick
            )
            logResult(String(format:
                "[Macnu activation] cached %@ in %.1f ms",
                activation.routeDescription,
                (ProcessInfo.processInfo.systemUptime - activationStartedAt) * 1_000
            ), observedPopup: activation.observedPopup != nil)
            return 0
        }
        cacheState = "validated-no-activation-route"
    }

    // A cache miss means the selected element disappeared, moved, or is older
    // than the retained catalog. Only that exceptional case pays for a fresh
    // all-item scan and confidence match.
    var accessibilityItems = accessibilityCandidates()
    guard var activationCandidate = cachedActivationCandidate(
        for: request,
        in: accessibilityItems,
        displays: displays
    ) else {
        logResult("[Macnu activation] accessibility item is no longer available")
        return 1
    }
    if !waitedForGeometry, !activationFramesShareDisplay(
        requested: requestedFrame, target: activationCandidate.frame, displays: displays
    ) {
        let element = activationCandidate.hostedChild ?? activationCandidate.element
        if settledStatusFrame(requested: requestedFrame, displays: displays, read: {
            frame(of: element)
        }) != nil {
            let settledItems = accessibilityCandidates()
            if let settled = cachedActivationCandidate(
                for: request, in: settledItems, displays: displays
            ) {
                accessibilityItems = settledItems
                activationCandidate = settled
            }
        }
    }
    let livesOnAnotherDisplay = !activationFramesShareDisplay(
        requested: requestedFrame, target: activationCandidate.frame, displays: displays
    )
    if livesOnAnotherDisplay { cacheState += "+cross-display" }
    let baselineWindowIDs = Set(onScreenWindows().map(\.id))
    let menuWindow = confidentMenuWindow(
        for: request,
        candidate: activationCandidate,
        allCandidates: accessibilityItems,
        displays: displays
    )

    // WindowServer delivery is used only when the fresh Accessibility-first
    // catalog still produces the same unambiguous one-to-one match. A stale or
    // uncertain window ID is never clicked.
    if let menuWindow,
       activationFramesShareDisplay(
           requested: requestedFrame, target: menuWindow.bounds, displays: displays
       ), postMenuWindowClick(menuWindow) {
        let observedPopup = waitForOpenedPopup(
            since: baselineWindowIDs,
            targetPID: activationCandidate.pid,
            anchor: CGPoint(
                x: activationCandidate.frame.midX,
                y: activationCandidate.frame.midY
            )
        )
        rememberActivation(
            popup: observedPopup, request: request,
            menuWindow: menuWindow,
            candidate: activationCandidate,
            action: request.activationAction,
            baselineWindowIDs: baselineWindowIDs
        )
        if let key = activationCacheKey(for: request) {
            storeActivationTargets([
                key: CachedActivationTarget(
                    candidate: activationCandidate,
                    menuWindow: menuWindow,
                    capturedAt: ProcessInfo.processInfo.systemUptime
                )
            ], at: ProcessInfo.processInfo.systemUptime)
        }
        logResult(String(format:
            "[Macnu activation] refreshed WindowServer match in %.1f ms",
            (ProcessInfo.processInfo.systemUptime - activationStartedAt) * 1_000
        ), observedPopup: observedPopup != nil)
        return 0
    }

    // The item's live geometry stayed on another monitor. Prefer its copy on
    // the display the user is working on, and only when that copy is the one
    // unambiguous item this process owns there.
    if livesOnAnotherDisplay,
       accessibilityItems.filter({ $0.pid == activationCandidate.pid }).count == 1,
       let targetDisplay = activationTargetDisplay(for: requestedFrame, in: displays) {
        if let hostedFrame = hostedStatusFrame(
            ownedBy: activationCandidate.pid, on: targetDisplay, displays: displays
        ) {
            let local = AccessibilityCandidate(
                element: activationCandidate.element,
                pid: activationCandidate.pid,
                appName: activationCandidate.appName,
                bundleIdentifier: activationCandidate.bundleIdentifier,
                label: activationCandidate.label,
                identifier: activationCandidate.identifier,
                role: activationCandidate.role,
                frame: hostedFrame,
                actions: activationCandidate.actions
            )
            if let activation = activateHostedStatusItem(
                local, displays: displays, baseline: baselineWindowIDs
            ) {
                rememberActivation(
                    popup: activation.observedPopup, request: request,
                    menuWindow: nil,
                    candidate: local,
                    action: activation.action,
                    baselineWindowIDs: baselineWindowIDs,
                    usesProcessTargetedClick: activation.usedProcessTargetedClick,
                    usesVisibleClick: activation.usedVisibleClick
                )
                logResult(String(format:
                    "[Macnu activation] cross-display hosted click in %.1f ms",
                    (ProcessInfo.processInfo.systemUptime - activationStartedAt) * 1_000
                ), observedPopup: activation.observedPopup != nil)
                return 0
            }
        }
        if let ownedWindow = crossDisplayOwnedWindow(
            for: activationCandidate,
            candidates: accessibilityItems,
            windows: menuWindows(in: displays),
            targetDisplay: targetDisplay,
            displays: displays
        ), postMenuWindowClick(ownedWindow) {
            let observedPopup = waitForOpenedPopup(
                since: baselineWindowIDs,
                targetPID: activationCandidate.pid,
                anchor: CGPoint(x: ownedWindow.bounds.midX, y: ownedWindow.bounds.midY)
            )
            rememberActivation(
                popup: observedPopup, request: request,
                menuWindow: ownedWindow,
                candidate: activationCandidate,
                action: request.activationAction,
                baselineWindowIDs: baselineWindowIDs
            )
            logResult(String(format:
                "[Macnu activation] cross-display WindowServer click in %.1f ms",
                (ProcessInfo.processInfo.systemUptime - activationStartedAt) * 1_000
            ), observedPopup: observedPopup != nil)
            return 0
        }
    }

    if let activation = performAccessibilityAction(
        on: activationCandidate,
        preferredAction: request.activationAction,
        baselineWindowIDs: baselineWindowIDs,
        requestedFrame: requestedFrame,
        displays: displays,
        allowCrossDisplaySemanticAction: true
    ) {
        rememberActivation(
            popup: activation.observedPopup, request: request,
            menuWindow: nil,
            candidate: activationCandidate,
            action: activation.action,
            baselineWindowIDs: baselineWindowIDs,
            usesProcessTargetedClick: activation.usedProcessTargetedClick,
            usesVisibleClick: activation.usedVisibleClick
        )
        if !livesOnAnotherDisplay, let key = activationCacheKey(for: request) {
            let timestamp = ProcessInfo.processInfo.systemUptime
            storeActivationTargets([
                key: CachedActivationTarget(
                    candidate: activationCandidate,
                    menuWindow: nil,
                    capturedAt: timestamp
                )
            ], at: timestamp)
        }
        logResult(String(format:
            "[Macnu activation] refreshed %@ in %.1f ms",
            activation.routeDescription,
            (ProcessInfo.processInfo.systemUptime - activationStartedAt) * 1_000
        ), observedPopup: activation.observedPopup != nil)
        return 0
    }

    logResult("[Macnu activation] no activation path succeeded")
    return 3
}
