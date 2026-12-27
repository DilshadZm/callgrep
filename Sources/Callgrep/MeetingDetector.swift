import AppKit
import CoreAudio
import EventKit
import Foundation

/// An app that is currently using a microphone.
struct MicUser: Equatable {
    let key: String          // app family, e.g. "com.google.Chrome" (helpers folded in)
    let appName: String
    let isBrowser: Bool
    let meetingTitle: String? // from the app's window title, when one looks like a meeting
}

/// Notices when a call app starts or stops using the microphone.
///
/// How: every 2 seconds it asks Core Audio which processes are capturing audio
/// input (macOS 14+ "process objects"), folds helper processes into their app,
/// and keeps only known call apps and browsers. For browsers it reads window
/// titles (allowed because the app already has Screen Recording permission) to
/// spot a Meet / Teams / Zoom tab. It cannot see which *tab* holds the mic, so a
/// browser using the mic for something else also triggers the question.
final class MeetingDetector {
    var onStarted: ((MicUser) -> Void)?
    var onEnded: ((MicUser) -> Void)?

    private var timer: Timer?
    private var active: [String: MicUser] = [:]
    private var missingPolls: [String: Int] = [:]
    private let ownBundleID = Bundle.main.bundleIdentifier ?? "com.raynoxis.callrecorder"

    /// Known call apps and browsers, by bundle-ID prefix.
    private static let families: [(prefix: String, key: String, name: String, browser: Bool)] = [
        ("com.microsoft.teams", "com.microsoft.teams", "Microsoft Teams", false),
        ("us.zoom.", "us.zoom.xos", "Zoom", false),
        ("com.tinyspeck.slackmacgap", "com.tinyspeck.slackmacgap", "Slack", false),
        ("com.hnc.Discord", "com.hnc.Discord", "Discord", false),
        ("com.apple.FaceTime", "com.apple.FaceTime", "FaceTime", false),
        ("net.whatsapp.WhatsApp", "net.whatsapp.WhatsApp", "WhatsApp", false),
        ("com.cisco.webexmeetingsapp", "com.cisco.webex", "Webex", false),
        ("Cisco-Systems.Spark", "com.cisco.webex", "Webex", false),
        ("com.google.Chrome", "com.google.Chrome", "Chrome", true),
        ("com.microsoft.edgemac", "com.microsoft.edgemac", "Edge", true),
        ("com.brave.Browser", "com.brave.Browser", "Brave", true),
        ("company.thebrowser.Browser", "company.thebrowser.Browser", "Arc", true),
        ("org.mozilla.firefox", "org.mozilla.firefox", "Firefox", true),
        ("com.apple.Safari", "com.apple.Safari", "Safari", true),
        ("com.apple.WebKit", "com.apple.Safari", "Safari", true), // Safari captures in a WebKit helper
    ]

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        active.removeAll()
        missingPolls.removeAll()
    }

    /// The current meeting window title of an app family, if any.
    func meetingTitle(for key: String?) -> String? {
        if let key, let title = active[key]?.meetingTitle { return title }
        return active.values.compactMap(\.meetingTitle).first
    }

    // MARK: - Polling

    private func poll() {
        let users = currentMicUsers()
        for (key, user) in users {
            missingPolls[key] = 0
            if active[key] == nil {
                active[key] = user
                onStarted?(user)
            } else if active[key]?.meetingTitle == nil, user.meetingTitle != nil {
                active[key] = user // learned the title later
            }
        }
        // An app has to be gone for 3 polls (~6 s) before we call it ended,
        // so a quick mute/unmute or device switch doesn't count.
        for (key, user) in active where users[key] == nil {
            let count = (missingPolls[key] ?? 0) + 1
            missingPolls[key] = count
            if count >= 3 {
                active[key] = nil
                missingPolls[key] = nil
                onEnded?(user)
            }
        }
    }

    private func currentMicUsers() -> [String: MicUser] {
        var result: [String: MicUser] = [:]
        for object in Self.processObjects() where Self.isRunningInput(object) {
            guard let bundleID = Self.bundleID(object), !bundleID.isEmpty,
                  !bundleID.hasPrefix(ownBundleID),
                  let family = Self.families.first(where: { bundleID.hasPrefix($0.prefix) })
            else { continue }
            if result[family.key] != nil { continue }
            let title = windowMeetingTitle(familyPrefix: family.key, isBrowser: family.browser)
            result[family.key] = MicUser(key: family.key, appName: family.name,
                                         isBrowser: family.browser, meetingTitle: title)
        }
        return result
    }

    // MARK: - Window titles

    private func windowMeetingTitle(familyPrefix: String, isBrowser: Bool) -> String? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                  bundle.hasPrefix(familyPrefix) || (familyPrefix == "com.apple.Safari" && bundle == "com.apple.Safari"),
                  let title = window[kCGWindowName as String] as? String, !title.isEmpty
            else { continue }
            if let cleaned = Self.meetingName(from: title, isBrowser: isBrowser) { return cleaned }
        }
        return nil
    }

    /// "Meet - Weekly sync" -> "Weekly sync"; "Acme standup | Microsoft Teams" -> "Acme standup".
    static func meetingName(from title: String, isBrowser: Bool) -> String? {
        var text = title
        let lower = title.lowercased()
        let looksLikeMeeting = lower.contains("meet") || lower.contains("teams") || lower.contains("zoom")
            || lower.contains("webex") || lower.contains("call")
        if isBrowser && !looksLikeMeeting { return nil }
        for junk in [" - Google Chrome", " — Google Chrome", " - Microsoft Edge", " - Brave", " — Mozilla Firefox",
                     " | Microsoft Teams", " - Microsoft Teams", "Microsoft Teams", "Zoom Meeting", "Zoom Workplace",
                     " - Audio playing", " - Camera or microphone recording"] {
            text = text.replacingOccurrences(of: junk, with: "")
        }
        for prefix in ["Meet - ", "Meet – ", "Meet — "] where text.hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "|-–—")))
        return text.isEmpty ? (looksLikeMeeting ? title : nil) : text
    }

    // MARK: - Core Audio process objects (macOS 14+)

    private static func processObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects
    }

    private static func isRunningInput(_ object: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr && value != 0
    }

    private static func bundleID(_ object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue()
        else { return nil }
        return string as String
    }
}

/// Looks up the calendar event happening now, to name the meeting and guess the client.
final class CalendarLookup {
    private let store = EKEventStore()

    func currentEventTitle() async -> String? {
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
            _ = try? await store.requestFullAccessToEvents()
        }
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let now = Date()
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-20 * 60),
                                                 end: now.addingTimeInterval(20 * 60), calendars: nil)
        let events = store.events(matching: predicate).filter { !$0.isAllDay && $0.endDate > now.addingTimeInterval(-5 * 60) }
        let best = events.min { abs($0.startDate.timeIntervalSince(now)) < abs($1.startDate.timeIntervalSince(now)) }
        return best?.title
    }
}
