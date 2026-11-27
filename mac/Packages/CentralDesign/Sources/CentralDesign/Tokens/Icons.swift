import SwiftUI

/// The icon vocabulary. One symbol per concept, used everywhere that concept
/// appears (menus, palette, toolbar, sidebar), always at the same weight.
public enum CentralIcon: String, Sendable, CaseIterable {
    case inbox = "tray"
    case unified = "tray.2"
    case starred = "star"
    case starFilled = "star.fill"
    case snoozed = "clock"
    case important = "chevron.forward.2"
    case sent = "paperplane"
    case drafts = "doc.text"
    case allMail = "archivebox"
    case archive = "archivebox.fill"
    case spam = "xmark.octagon"
    case trash = "trash"
    case label = "tag"
    case folder = "folder"
    case outbox = "tray.and.arrow.up"

    case compose = "square.and.pencil"
    case reply = "arrowshape.turn.up.left"
    case replyAll = "arrowshape.turn.up.left.2"
    case forward = "arrowshape.turn.up.right"
    case markUnread = "envelope.badge"
    case markRead = "envelope.open"
    case select = "checkmark.circle"
    case selected = "checkmark.circle.fill"
    case undo = "arrow.uturn.backward"
    case search = "magnifyingglass"
    case command = "command"
    case sidebar = "sidebar.left"
    case focus = "arrow.up.left.and.arrow.down.right"
    case unfocus = "arrow.down.right.and.arrow.up.left"
    case next = "chevron.down"
    case previous = "chevron.up"
    case more = "ellipsis"
    case close = "xmark"
    case move = "folder.badge.plus"

    case attachment = "paperclip"
    case download = "arrow.down.circle"
    case downloaded = "arrow.down.circle.fill"
    case reveal = "magnifyingglass.circle"
    case image = "photo"
    case imageBlocked = "eye.slash"
    case offline = "wifi.slash"
    case syncing = "arrow.triangle.2.circlepath"
    case warning = "exclamationmark.triangle.fill"
    case failed = "exclamationmark.circle.fill"
    case retry = "arrow.clockwise"
    case pending = "circle.dotted"
    case check = "checkmark"
    case person = "person.crop.circle"
    case chevronRight = "chevron.right"
    case chevronDown = "chevron.down.circle"
    case lock = "lock"
    case keyboard = "keyboard"

    public var systemName: String { rawValue }
}

/// A symbol rendered at Central's standard optical size and weight.
public struct Icon: View {
    let icon: CentralIcon
    let size: CGFloat
    let weight: Font.Weight

    public init(_ icon: CentralIcon, size: CGFloat = 13, weight: Font.Weight = .medium) {
        self.icon = icon
        self.size = size
        self.weight = weight
    }

    public var body: some View {
        Image(systemName: icon.systemName)
            .font(.system(size: size, weight: weight))
            .symbolRenderingMode(.monochrome)
            .frame(width: size + 5, height: size + 5)
            .accessibilityHidden(true)
    }
}
