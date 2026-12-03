import Foundation

/// The slice of a mailbox the conversation list holds in memory.
///
/// The list never loads a whole mailbox. It starts with one keyset page, appends the next
/// page while the visible window approaches the end of what's loaded (prefetching, so
/// scrolling or `j` never hits an empty row), and on refresh re-reads only the rows up to
/// what the user has actually reached, instead of everything scrolled through so far.
///
/// Lookups by id are O(1), so cursor movement and row appearance stay cheap with tens of
/// thousands of rows loaded.
public struct ConversationWindow: Sendable {
    /// Rows fetched per page.
    public let pageSize: Int
    /// Start fetching the next page once a row this close to the end of the loaded rows is
    /// visible (or has the cursor).
    public let prefetchDistance: Int

    public private(set) var items: [ConversationSummary] = []
    /// Keyset position after the last loaded row; `nil` when the end of the mailbox is loaded.
    public private(set) var next: ListCursor?
    /// Furthest row index the user has reached (seen on screen or moved the cursor to).
    public private(set) var reached = 0
    private var index: [ConversationKey: Int] = [:]

    public init(pageSize: Int = 200, prefetchDistance: Int = 100) {
        precondition(pageSize > 0)
        self.pageSize = pageSize
        self.prefetchDistance = min(prefetchDistance, pageSize)
    }

    public var hasMore: Bool { next != nil }
    public var count: Int { items.count }
    public var isEmpty: Bool { items.isEmpty }

    public func position(of id: ConversationKey) -> Int? { index[id] }
    public func contains(_ id: ConversationKey) -> Bool { index[id] != nil }

    /// How many rows a refresh should read from the top: everything up to the furthest
    /// row the user reached plus a page of headroom, never less than a page. Rows loaded
    /// by prefetch but never reached are dropped and fetched again if needed.
    public var refreshLimit: Int {
        max(pageSize, min(items.count, reached + 1) + pageSize)
    }

    /// Replaces the window with a fresh first page (new scope or refresh).
    public mutating func reset(with page: ConversationPage) {
        items = page.items
        next = page.next
        rebuildIndex()
        reached = min(reached, max(items.count - 1, 0))
    }

    /// Starts over for a different mailbox.
    public mutating func clear() {
        items = []
        next = nil
        index = [:]
        reached = 0
    }

    /// Appends the page that followed `next`, skipping rows already loaded (a row can move
    /// between pages if mail arrives while paging).
    public mutating func append(_ page: ConversationPage) {
        for item in page.items where index[item.id] == nil {
            index[item.id] = items.count
            items.append(item)
        }
        next = page.next
    }

    /// Records that `id` is visible or under the cursor. Returns `true` when the next page
    /// should be fetched now.
    public mutating func reach(_ id: ConversationKey) -> Bool {
        guard let i = index[id] else { return false }
        reached = max(reached, i)
        return hasMore && i >= items.count - prefetchDistance
    }

    /// Removes rows (optimistic archive/trash/move). Returns the removed count.
    @discardableResult
    public mutating func remove(_ ids: Set<ConversationKey>) -> Int {
        let before = items.count
        items.removeAll { ids.contains($0.id) }
        guard items.count != before else { return 0 }
        rebuildIndex()
        return before - items.count
    }

    /// Edits rows in place (optimistic star/read).
    public mutating func update(_ ids: Set<ConversationKey>, _ change: (inout ConversationSummary) -> Void) {
        for id in ids {
            guard let i = index[id] else { continue }
            change(&items[i])
        }
    }

    private mutating func rebuildIndex() {
        index = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}
