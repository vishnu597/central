import CentralDesign
import CentralMail
import Foundation

/// Launch-argument scenes for screenshots and manual QA, e.g.
/// `open Central.app --args -CentralScene composer`. Each puts the window in
/// a state that would otherwise take several keystrokes to reach.
extension AppModel {
    func runLaunchScene() {
        guard let scene = UserDefaults.standard.string(forKey: "CentralScene") else { return }
        // A snapshot shows the scene's end state, whether or not the window is on screen to animate.
        if UserDefaults.standard.string(forKey: "CentralSnapshot") != nil { MotionSettings.disabled = true }
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            switch scene {
            case "palette":
                paletteVisible = true
                paletteQuery = "ar"
            case "composer":
                perform(.reply)
                composer?.draft.body = "Thanks Alex — the October print run works for us. Can you send the final sheet once Northwind confirms?\n\nMaya"
            case "search":
                searchTokens = [SearchToken(key: .from, value: "alex"), SearchToken(key: .has, value: "attachment")]
                searchInput = "budget"
                searchInputChanged()
                searchFocused = true
            case "offline":
                await mock?.setOnline(false)
                moveCursor(1)
                perform(.toggleStar)
                try? await Task.sleep(for: .milliseconds(150))
                moveCursor(1)
                perform(.archive)
            case "focus":
                moveCursor(9)
                perform(.toggleFocusMode)
            case "newsletter":
                if let i = visibleConversations.firstIndex(where: { $0.subject.contains("The Overview") }) {
                    moveCursor(i - (cursorIndex ?? 0))
                }
            case "bulk":
                for _ in 0..<3 { perform(.toggleSelect); moveCursor(1) }
            case "undo":
                perform(.archive)
            case "failure":
                // Let the reader's automatic mark-as-read land first, so the
                // injected failure hits the archive.
                try? await Task.sleep(for: .milliseconds(1200))
                await mock?.failNextOperation()
                perform(.archive)
            case "shortcuts":
                shortcutsVisible = true
            case "onboarding":
                onboardingVisible = true
            case "outlook":
                go(to: .mailbox(AccountID("harbor"), "inbox"))
                focus(.sidebar)
                expandedAccounts = [AccountID("harbor")]
            case "nosidebar":
                perform(.toggleSidebar)
            case "sidebar":
                focus(.sidebar)
                expandedAccounts.insert(AccountID("work"))
                moreExpanded.insert(AccountID("work"))
            default:
                break
            }
        }
    }
}
