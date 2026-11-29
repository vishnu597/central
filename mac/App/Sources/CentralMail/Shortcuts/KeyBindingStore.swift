import Foundation
import Observation

/// Holds the live `KeyBindingResolver`, saves overrides to user defaults, and
/// lets SwiftUI (menus, palette, hint bar, shortcuts sheet, settings) observe
/// changes. The key router reads the same resolver, so a rebinding takes
/// effect everywhere at once.
@MainActor
@Observable
public final class KeyBindingStore {
    public static let defaultsKey = "CentralKeyBindings"

    public private(set) var resolver: KeyBindingResolver
    /// True while the settings pane is recording a shortcut, so the window's
    /// key router stands aside.
    public var isRecording = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String

    public init(definitions: [KeyBindingDefinition] = DefaultKeyBindings.all,
                defaults: UserDefaults = .standard, key: String = KeyBindingStore.defaultsKey) {
        self.defaults = defaults
        self.key = key
        var resolver = KeyBindingResolver(definitions: definitions)
        if let data = defaults.data(forKey: key) { resolver.loadOverrides(from: data) }
        self.resolver = resolver
    }

    public func binding(_ id: String, _ slot: KeyBindingSlot) -> KeyBinding? { resolver.binding(id, slot) }
    public func displayBinding(_ id: String) -> KeyBinding? { resolver.displayBinding(id) }
    public func check(_ binding: KeyBinding?, for ref: KeyBindingRef) -> KeyBindingCheck { resolver.check(binding, for: ref) }
    public func canSwap(_ binding: KeyBinding, into ref: KeyBindingRef) -> Bool { resolver.canSwap(binding, into: ref) }

    public func assign(_ binding: KeyBinding?, to ref: KeyBindingRef,
                       resolving resolution: KeyBindingResolution? = nil) throws(KeyBindingAssignmentError) {
        var next = resolver
        try next.assign(binding, to: ref, resolving: resolution)
        commit(next)
    }

    public func reset(_ ref: KeyBindingRef) {
        var next = resolver
        next.reset(ref)
        commit(next)
    }

    public func reset(command id: String) {
        var next = resolver
        next.reset(command: id)
        commit(next)
    }

    public func resetAll() {
        var next = resolver
        next.resetAll()
        commit(next)
    }

    private func commit(_ next: KeyBindingResolver) {
        guard next != resolver else { return }
        resolver = next
        if !next.hasOverrides {
            defaults.removeObject(forKey: key)
        } else if let data = try? next.encodedOverrides() {
            defaults.set(data, forKey: key)
        }
    }
}
