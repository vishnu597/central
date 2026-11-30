import CentralStore
import CentralSync
import Foundation

/// Brings snoozed conversations back when their time comes.
///
/// One timer, armed for the soonest pending snooze in the store. It re-arms whenever a snooze
/// is added or removed (`reschedule()`), and catches up on anything already due at launch
/// (`start()`) and on wake (`catchUp()`), so a snooze whose time passed while Central was
/// quit or the Mac was asleep returns as soon as the app is running again.
///
/// Returning is delegated to `onDue`, which moves the conversations back to the inbox through
/// the sync engine. The store row is what makes this durable; the timer is just a wake-up.
actor SnoozeScheduler {
    typealias DueHandler = @Sendable ([Snooze]) async -> Void

    private let store: CentralStore
    private let clock: any SyncClock
    private let onDue: DueHandler
    private var timer: Task<Void, Never>?
    private var armedFor: Date?
    private var started = false

    init(store: CentralStore, clock: any SyncClock, onDue: @escaping DueHandler) {
        self.store = store
        self.clock = clock
        self.onDue = onDue
    }

    /// Returns anything already due, then arms the timer. Safe to call more than once.
    func start() async {
        guard !started else { return }
        started = true
        await catchUp()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        armedFor = nil
        started = false
    }

    /// Returns every snooze that is due now, then re-arms for the next one.
    func catchUp() async {
        if let due = try? await store.dueSnoozes(at: clock.now), !due.isEmpty {
            await onDue(due)
        }
        await reschedule()
    }

    /// Re-arms the timer for the soonest pending snooze (call after snoozing or unsnoozing).
    func reschedule() async {
        guard started else { return }
        let next = try? await store.nextSnoozeDate()
        guard next != armedFor || timer == nil else { return }
        timer?.cancel()
        armedFor = next
        guard let next else { timer = nil; return }
        let clock = self.clock
        timer = Task { [weak self] in
            do { try await clock.sleep(until: next) } catch { return }
            await self?.fired()
        }
    }

    private func fired() async {
        timer = nil
        armedFor = nil
        await catchUp()
    }
}
