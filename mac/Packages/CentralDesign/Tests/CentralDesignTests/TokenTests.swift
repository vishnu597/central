import Foundation
import Testing
@testable import CentralDesign

@Suite struct TokenTests {
    @Test func keycapNormalisesModifierNames() {
        #expect(Keycap.display("cmd") == "⌘")
        #expect(Keycap.display("shift") == "⇧")
        #expect(Keycap.display("e") == "E")
        #expect(Keycap.display("esc") == "esc")
    }

    @Test func avatarInitialsAndStableHue() {
        #expect(Avatar.initials("Alex Rivera") == "AR")
        #expect(Avatar.initials("billing@acme.io") == "BA")
        #expect(Avatar.hueIndex(for: "Alex Rivera") == Avatar.hueIndex(for: "Alex Rivera"))
        #expect((0..<Tones.labelHues.count).contains(Avatar.hueIndex(for: "Zed")))
    }

    @Test func reduceMotionCollapsesToShortFade() {
        for motion in [Motion.snap, .quick, .settle, .present] {
            #expect(motion.duration <= 0.3, "motion must never gate an action")
            #expect(motion.animation(reduceMotion: true) != nil)
        }
    }

    /// Marigold ink must pass WCAG AA (4.5:1) on both reading surfaces.
    @Test func accentTextContrast() {
        #expect(contrast(Tones.marigoldInk.light, Tones.surface.light) >= 4.5)
        #expect(contrast(Tones.marigoldInk.dark, Tones.surface.dark) >= 4.5)
        #expect(contrast(Tones.inkSecondary.light, Tones.canvas.light) >= 4.5)
        #expect(contrast(Tones.inkSecondary.dark, Tones.canvas.dark) >= 4.5)
        #expect(contrast(Tones.onMarigold.light, Tones.marigold.light) >= 4.5)
    }

    private func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func lum(_ c: UInt32) -> Double {
            func ch(_ v: UInt32) -> Double {
                let s = Double(v) / 255
                return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * ch((c >> 16) & 0xFF) + 0.7152 * ch((c >> 8) & 0xFF) + 0.0722 * ch(c & 0xFF)
        }
        let (l1, l2) = (lum(a), lum(b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}
