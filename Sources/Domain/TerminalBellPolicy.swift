import Foundation

public enum TerminalBellPolicy {
    /// Whether a tab that just rang the bell (or posted a desktop notification) should raise an
    /// activity badge, or `false` to leave the strip untouched. Only an *inactive* tab flags: the
    /// active tab's surface is already on screen, so a badge there would only be visible while the
    /// app is backgrounded and would have to vanish the moment it returns — zero benefit, and
    /// gating it on `!isActiveTab` here means the dock needs no window-key observer. `enabled`
    /// mirrors the user's "show activity badge on background tabs" setting. Pure — one rule shared
    /// by every surface's bell callback (#74).
    public static func shouldFlag(isActiveTab: Bool, enabled: Bool) -> Bool {
        enabled && !isActiveTab
    }

    /// What a bell does on the Mac itself, beside the badge (#157). `systemBell` is the user's "Play
    /// the macOS system bell sound" setting: the embedded terminal engine leaves `bell-features` to its
    /// host, so the host must honor it (off by default, so a bell is silent). A bell while the app is in
    /// the background bounces the Dock icon whatever the sound setting, as the engine's default
    /// `attention` feature does. The engine already drops a bell within 100 ms of the previous one on
    /// the same terminal, so a flood of BELs reaches this rule at most ten times a second.
    public static func effects(systemBell: Bool, appActive: Bool) -> TerminalBellEffects {
        TerminalBellEffects(beep: systemBell, requestAttention: !appActive)
    }
}

/// The Mac-side effects of one terminal bell (`TerminalBellPolicy.effects`).
public struct TerminalBellEffects: Equatable, Sendable {
    /// Play the system alert sound.
    public let beep: Bool
    /// Bounce the Dock icon once.
    public let requestAttention: Bool

    public init(beep: Bool, requestAttention: Bool) {
        self.beep = beep
        self.requestAttention = requestAttention
    }
}
