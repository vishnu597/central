import Foundation

/// Deterministic pseudo-random numbers so every launch shows the same mailbox.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &self) < p }
    mutating func pick<T>(_ items: [T]) -> T { items[Int.random(in: 0..<items.count, using: &self)] }
}

/// The fictional mailbox used by the mock data source.
enum MockCorpus {
    static let user = Person(name: "Maya Chen", email: "maya@fieldnote.studio")

    static let accounts: [Account] = [
        Account(id: AccountID("work"), provider: .gmail, emailAddress: "maya@fieldnote.studio", displayName: "Fieldnote", createdAt: Date(timeIntervalSince1970: 0), sortOrder: 0),
        Account(id: AccountID("home"), provider: .gmail, emailAddress: "maya.chen.notes@example.com", displayName: "Personal", createdAt: Date(timeIntervalSince1970: 0), sortOrder: 2),
        Account(id: AccountID("harbor"), provider: .outlook, emailAddress: "m.chen@harborpartners.co", displayName: "Harbor Partners", createdAt: Date(timeIntervalSince1970: 0), sortOrder: 1),
    ]

    static func userAddress(_ account: AccountID) -> Person {
        let a = accounts.first { $0.id == account }!
        return Person(name: user.name, email: a.emailAddress)
    }

    static func mailboxes() -> [Mailbox] {
        var result: [Mailbox] = []
        func gmailSystem(_ a: AccountID) {
            result += [
                Mailbox(id: "INBOX", accountID: a, name: "Inbox", role: .inbox),
                Mailbox(id: "STARRED", accountID: a, name: "Starred", role: .starred),
                Mailbox(id: "SNOOZED", accountID: a, name: "Snoozed", role: .snoozed),
                Mailbox(id: "IMPORTANT", accountID: a, name: "Important", role: .important),
                Mailbox(id: "SENT", accountID: a, name: "Sent", role: .sent),
                Mailbox(id: "DRAFT", accountID: a, name: "Drafts", role: .drafts),
                Mailbox(id: "ALL", accountID: a, name: "All Mail", role: .archive),
                Mailbox(id: "SPAM", accountID: a, name: "Spam", role: .spam),
                Mailbox(id: "TRASH", accountID: a, name: "Trash", role: .trash),
            ]
        }
        let work = AccountID("work"), home = AccountID("home"), harbor = AccountID("harbor")
        gmailSystem(work)
        result += [
            Mailbox(id: "Label_clients", accountID: work, name: "Clients", role: .label, hue: 0),
            Mailbox(id: "Label_northwind", accountID: work, name: "Northwind", role: .label, hue: 0, depth: 1),
            Mailbox(id: "Label_crit", accountID: work, name: "Design reviews", role: .label, hue: 3),
            Mailbox(id: "Label_hiring", accountID: work, name: "Hiring", role: .label, hue: 1),
            Mailbox(id: "Label_receipts", accountID: work, name: "Receipts", role: .label, hue: 7),
        ]
        gmailSystem(home)
        result += [
            Mailbox(id: "Label_travel", accountID: home, name: "Travel", role: .label, hue: 6),
            Mailbox(id: "Label_family", accountID: home, name: "Family", role: .label, hue: 2),
            Mailbox(id: "Label_reading", accountID: home, name: "Reading", role: .label, hue: 4),
        ]
        result += [
            Mailbox(id: "inbox", accountID: harbor, name: "Inbox", role: .inbox),
            Mailbox(id: "SNOOZED", accountID: harbor, name: "Snoozed", role: .snoozed),
            Mailbox(id: "drafts", accountID: harbor, name: "Drafts", role: .drafts),
            Mailbox(id: "sentitems", accountID: harbor, name: "Sent Items", role: .sent),
            Mailbox(id: "archive", accountID: harbor, name: "Archive", role: .archive),
            Mailbox(id: "deleteditems", accountID: harbor, name: "Deleted Items", role: .trash),
            Mailbox(id: "junkemail", accountID: harbor, name: "Junk Email", role: .spam),
            Mailbox(id: "f_projects", accountID: harbor, name: "Projects", role: .folder),
            Mailbox(id: "f_pier9", accountID: harbor, name: "Pier 9", role: .folder, depth: 1),
            Mailbox(id: "f_finance", accountID: harbor, name: "Finance", role: .folder),
            Mailbox(id: "f_vendors", accountID: harbor, name: "Vendors", role: .folder),
        ]
        return result
    }

    // MARK: People

    static let colleagues: [Person] = [
        Person(name: "Alex Rivera", email: "alex@fieldnote.studio"),
        Person(name: "Priya Natarajan", email: "priya@fieldnote.studio"),
        Person(name: "Jonas Weber", email: "jonas@fieldnote.studio"),
        Person(name: "Sana Okafor", email: "sana@fieldnote.studio"),
        Person(name: "Theo Lindqvist", email: "theo@fieldnote.studio"),
        Person(name: "Inès Moreau", email: "ines@northwind.io"),
        Person(name: "Daniel Park", email: "dpark@northwind.io"),
        Person(name: "Rosa Delgado", email: "rosa@kiln.works"),
        Person(name: "Mateo Silva", email: "mateo.silva@arcadia.dev"),
        Person(name: "Hannah Brooks", email: "hannah@lumenlabs.co"),
    ]
    static let harborPeople: [Person] = [
        Person(name: "Graham Whitfield", email: "g.whitfield@harborpartners.co"),
        Person(name: "Lena Fischer", email: "l.fischer@harborpartners.co"),
        Person(name: "Omar Haddad", email: "o.haddad@harborpartners.co"),
        Person(name: "Claire Dubois", email: "claire@pier9dev.com"),
        Person(name: "Kenji Watanabe", email: "kenji@tidewater.build"),
    ]
    static let family: [Person] = [
        Person(name: "Lily Chen", email: "lily.chen@example.net"),
        Person(name: "Dad", email: "wchen1958@example.net"),
        Person(name: "Noor Rahman", email: "noor.r@example.org"),
        Person(name: "Ben Avery", email: "ben.avery@example.org"),
    ]
    static let services: [Person] = [
        Person(name: "Lumen Coffee", email: "receipts@lumencoffee.com"),
        Person(name: "Tidal Air", email: "itinerary@tidalair.com"),
        Person(name: "The Overview", email: "issue@theoverview.news"),
        Person(name: "Field Studies Weekly", email: "hello@fieldstudies.email"),
        Person(name: "Northwind Billing", email: "billing@northwind.io"),
        Person(name: "Linework", email: "notifications@linework.app"),
        Person(name: "Calendar", email: "calendar-notification@fieldnote.studio"),
        Person(name: "Parcel Post", email: "tracking@parcelpost.co"),
    ]

    // MARK: Curated head of the inbox

    enum Kind: Sendable { case personal, newsletter, receipt, invite, notification }

    struct Seed {
        let account: String
        let from: Person
        let subject: String
        let snippet: String
        let minutesAgo: Double
        var unread = false
        var starred = false
        var attachments: [String] = []
        var kind: Kind = .personal
        var labels: [String] = []
        var messages = 1
        var replied = false
    }

    static let curated: [Seed] = [
        Seed(account: "work", from: colleagues[0], subject: "Q3 budget — final numbers before Friday",
             snippet: "I folded in the Northwind change order. We're 4% under plan if the print run moves to October.",
             minutesAgo: 3, unread: true, starred: true, attachments: ["Q3-budget-v4.xlsx"], labels: ["Label_clients"], messages: 4, replied: true),
        Seed(account: "harbor", from: harborPeople[3], subject: "Pier 9 site visit — revised schedule",
             snippet: "Tide tables pushed us to 7:30am on the 4th. Hard hats and boots required past the gate.",
             minutesAgo: 11, unread: true, attachments: ["Pier9_site_plan.pdf", "access-map.png"], labels: ["f_pier9"], messages: 2),
        Seed(account: "work", from: colleagues[1], subject: "Notes from Thursday's design crit",
             snippet: "Three themes kept coming up: the empty states feel apologetic, onboarding asks for too much, and the type ramp is one step too tight.",
             minutesAgo: 26, unread: true, labels: ["Label_crit"], messages: 3, replied: true),
        Seed(account: "home", from: family[0], subject: "Mom's birthday dinner — Saturday?",
             snippet: "Booked the place on Alder St for 7. Can you bring the photo book? Dad doesn't know yet.",
             minutesAgo: 48, unread: true, labels: ["Label_family"], messages: 5, replied: true),
        Seed(account: "work", from: services[5], subject: "Daniel commented on “Onboarding v3”",
             snippet: "“Can we drop the role picker from step two? Feels like we can infer it later.”",
             minutesAgo: 63, kind: .notification),
        Seed(account: "work", from: colleagues[5], subject: "Northwind brand refresh: SOW redlines",
             snippet: "Legal came back with two small changes to section 4. Everything else is approved on our side.",
             minutesAgo: 95, starred: true, attachments: ["SOW_Northwind_redline.docx"], labels: ["Label_northwind"], messages: 2),
        Seed(account: "harbor", from: harborPeople[0], subject: "Board deck — slides 12 to 18 need your eyes",
             snippet: "The occupancy chart reads backwards to me. Could you take a pass before the 3pm review?",
             minutesAgo: 140, unread: true, messages: 1),
        Seed(account: "home", from: services[1], subject: "Your trip to Lisbon is confirmed",
             snippet: "TA 2214 · Sat 14 Dec · SFO 6:05pm → LIS 2:40pm (+1). Seat 23A. Manage your booking anytime.",
             minutesAgo: 190, attachments: ["boarding-pass-TA2214.pdf"], kind: .receipt, labels: ["Label_travel"]),
        Seed(account: "work", from: colleagues[3], subject: "Portfolio review: Jordan Ellis (senior product designer)",
             snippet: "Strong systems thinking, a bit light on research. I'd advance to the onsite. Scorecard attached.",
             minutesAgo: 260, attachments: ["scorecard-jordan-ellis.pdf"], labels: ["Label_hiring"], messages: 2),
        Seed(account: "home", from: services[2], subject: "The Overview — Issue 214: The quiet return of the reading room",
             snippet: "Libraries are rebuilding the long table. Plus: a field guide to slow software, and why paper maps still win.",
             minutesAgo: 320, kind: .newsletter, labels: ["Label_reading"]),
        Seed(account: "work", from: services[6], subject: "Invitation: Design sync @ Tue Dec 2, 10:00 – 10:45",
             snippet: "Alex Rivera has invited you. Agenda: crit follow-ups, Northwind timeline, holiday coverage.",
             minutesAgo: 400, kind: .invite),
        Seed(account: "harbor", from: harborPeople[4], subject: "Re: Pile driving permits",
             snippet: "City signed off this morning. We can mobilise the barge Monday if the weather holds.",
             minutesAgo: 520, messages: 6, replied: true),
        Seed(account: "work", from: services[0], subject: "Your receipt from Lumen Coffee",
             snippet: "Oat flat white, almond croissant — $11.40. Thanks for stopping by the Mission St café.",
             minutesAgo: 640, kind: .receipt, labels: ["Label_receipts"]),
        Seed(account: "work", from: colleagues[2], subject: "Type ramp proposal (one step looser)",
             snippet: "Body to 13/20, captions to 11/16. Before/after in the attached PDF — the list breathes a lot more.",
             minutesAgo: 900, attachments: ["type-ramp-before-after.pdf"], labels: ["Label_crit"], messages: 2),
        Seed(account: "home", from: family[3], subject: "Climbing Sunday?",
             snippet: "Mission Cliffs at 10? I'll bring the extra harness if Noor's coming.",
             minutesAgo: 1100, unread: false, messages: 3, replied: true),
        Seed(account: "harbor", from: services[4], subject: "Invoice INV-2041 from Northwind",
             snippet: "Amount due: $18,400.00 · Due Dec 15. View and pay securely online.",
             minutesAgo: 1300, attachments: ["INV-2041.pdf"], kind: .receipt, labels: ["f_finance"]),
        Seed(account: "work", from: services[3], subject: "Field Studies Weekly: Interfaces that wait for you",
             snippet: "This week: latency budgets, the case for optimistic UI, and a short history of undo.",
             minutesAgo: 1500, kind: .newsletter),
        Seed(account: "home", from: services[7], subject: "Your parcel is out for delivery",
             snippet: "Arriving today by 8pm. Tracking 1Z 84F 902 77 3341 2208.",
             minutesAgo: 1700, kind: .notification),
        Seed(account: "harbor", from: harborPeople[1], subject: "Q4 capex — vendor shortlist",
             snippet: "Narrowed to three. Tidewater is cheapest but their lead time worries me.",
             minutesAgo: 2100, starred: true, attachments: ["vendor-shortlist.xlsx"], labels: ["f_vendors"], messages: 2),
        Seed(account: "work", from: colleagues[8], subject: "Intro: Mateo ↔ Maya (motion systems)",
             snippet: "You two should talk — Mateo built the motion tokens at Arcadia that I keep bringing up.",
             minutesAgo: 2600, messages: 2),
    ]

    // MARK: Generated tail

    static let workSubjects = [
        "Re: Timeline for the {client} launch", "Feedback on the {client} moodboard", "Can we move our 1:1?",
        "Holiday coverage plan", "Studio offsite — venue options", "{client} kickoff recap", "Font licensing for {client}",
        "Weekly status: {client}", "Printer proofs are in", "Accessibility audit results", "Contractor invoice — November",
        "Re: Icon set v2", "Prototype link for Thursday", "Research synthesis readout", "Quick question about the grid",
    ]
    static let harborSubjects = [
        "Re: {site} drawings", "Weekly construction report — {site}", "Lease abstract for review", "Insurance renewal",
        "Re: Change order #{n}", "Site photos from this morning", "Tenant improvement budget", "Draft LOI — {site}",
    ]
    static let homeSubjects = [
        "Photos from the weekend", "Re: Thanksgiving plans", "Book club — next pick?", "Your statement is ready",
        "Re: Apartment lease renewal", "Recipe you asked for", "Concert tickets", "Re: Camping in March",
    ]
    static let clients = ["Northwind", "Kiln", "Arcadia", "Lumen", "Halcyon", "Brightwater"]
    static let sites = ["Pier 9", "Mission Bay", "Dogpatch Yard", "Ferry Annex"]
    static let snippetPool = [
        "Following up on yesterday — I think we're aligned on scope, just need a date.",
        "Attached the latest. Shout if anything looks off before I send it on.",
        "Short version: yes, but let's keep the second phase optional.",
        "Can you take a look when you get a minute? No rush before Monday.",
        "Thanks for turning this around so quickly. A couple of small notes inline.",
        "Looping in Theo, who owns the production side of this.",
        "We're good to go. I'll book the room and send an invite.",
        "Here's where we landed after the call. Happy to revisit if needed.",
        "I pulled the numbers from last quarter for comparison.",
        "Heads up: the vendor pushed delivery by a week.",
    ]
    static let paragraphs = [
        "I went back through the notes from last week and I think the open question is really about sequencing rather than scope. If we lock the first milestone, everything after it gets easier to estimate.",
        "Nothing here is urgent, but I'd love to settle it before the end of the week so the team isn't waiting on us. A quick reply with a yes or a counter is plenty.",
        "For context, the last time we tried this we underestimated review time by about a third. I've padded the schedule accordingly.",
        "I've left comments directly in the doc where they're easier to follow. The bigger ones are flagged at the top.",
        "If it helps, I can walk through it live — I have time Tuesday afternoon or Wednesday morning.",
        "Let me know if you'd rather I take this one off your plate. Happy either way.",
    ]

    static let attachmentCatalog: [(String, Int, String)] = [
        ("proposal-draft.pdf", 1_240_000, "application/pdf"),
        ("notes.docx", 88_000, "application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
        ("site-photo.heic", 3_400_000, "image/heic"),
        ("estimate.xlsx", 210_000, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"),
        ("deck-v3.key", 18_400_000, "application/x-iwork-keynote-sffkey"),
    ]

    static func attachmentInfo(_ name: String) -> (Int, String) {
        if let match = attachmentCatalog.first(where: { $0.0 == name }) { return (match.1, match.2) }
        let ext = (name as NSString).pathExtension.lowercased()
        let size = (name.unicodeScalars.reduce(0) { $0 &* 31 &+ Int($1.value) } & 0x3FFFFF) + 60_000
        let mime: String
        switch ext {
        case "pdf": mime = "application/pdf"
        case "png": mime = "image/png"
        case "xlsx": mime = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "docx": mime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        default: mime = "application/octet-stream"
        }
        return (size, mime)
    }

    /// Minutes before `now` for the n-th generated conversation: dense today,
    /// thinning out over roughly a year.
    static func minutesAgo(index i: Int) -> Double { 2400 + 4 * pow(Double(i), 1.35) }
}

extension ConversationKey {
    /// Mock conversations are numbered `c<n>` inside their account.
    static func mock(_ number: Int, _ account: AccountID) -> ConversationKey {
        ConversationKey(account: account, conversation: ConversationID("c\(number)"))
    }

    /// The mock number, used to seed deterministic content.
    var mockNumber: Int { Int(conversation.rawValue.dropFirst()) ?? 0 }
}
