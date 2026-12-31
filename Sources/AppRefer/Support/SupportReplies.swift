import Foundation

/// Unread team replies as last confirmed by the server, kept for the current Support session so
/// a badge survives an outage or a relaunch. Conversation ids and counts only, never any text.
/// Cleared whenever that session ends (reset, clearIdentity, account switch, a replaced session).
final class SupportUnreadStore: @unchecked Sendable {
    static let shared = SupportUnreadStore()
    static let key = "apprefer_support_unread"

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var counts: [String: Int]?
    /// Orders answers by when their request started, so a slow list can't undo a later read.
    private var clock = 0
    private var newestList = 0
    private var readAt: [String: Int] = [:]
    private var observer: (@Sendable () -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        counts = defaults.dictionary(forKey: Self.key) as? [String: Int]
    }

    /// nil until the server has answered once for this session.
    var total: Int? {
        lock.lock(); defer { lock.unlock() }
        return counts.map { $0.values.reduce(0, +) }
    }

    /// Called after every change (from any thread); read `total` for the value.
    func observe(_ change: @escaping @Sendable () -> Void) {
        lock.lock(); observer = change; lock.unlock()
    }

    /// Taken before a request goes out.
    func begin() -> Int {
        lock.lock(); defer { lock.unlock() }
        clock += 1
        return clock
    }

    func recordList(_ unread: [String: Int], ticket: Int) {
        update {
            guard ticket > newestList else { return }
            newestList = ticket
            var next = unread.filter { $0.value > 0 }
            // Read while this list was on its way: the read wins.
            for (id, at) in readAt where at > ticket { next[id] = counts?[id] }
            readAt = readAt.filter { $0.value > ticket }
            counts = next
        }
    }

    /// The customer opened this conversation; `unread` is what the server left.
    func recordRead(_ id: String, unread: Int) {
        update {
            clock += 1
            readAt[id] = clock
            // Before the first list the total stays unknown rather than guessed.
            guard counts != nil else { return }
            counts?[id] = unread > 0 ? unread : nil
        }
    }

    func clear() {
        update {
            clock += 1
            newestList = clock
            readAt = [:]
            counts = nil
        }
    }

    private func update(_ change: () -> Void) {
        lock.lock()
        let before = counts
        change()
        let changed = before != counts
        if changed {
            if let counts { defaults.set(counts, forKey: Self.key) } else { defaults.removeObject(forKey: Self.key) }
        }
        let notify = changed ? observer : nil
        lock.unlock()
        notify?()
    }
}

/// Whether unread replies can also be emailed, for this customer's Support session only.
/// The address itself is never returned.
public struct AppReferSupportReplyEmail: Hashable, Sendable, Decodable {
    /// AppRefer can send these emails for this session now.
    public let available: Bool
    /// The customer confirmed an address and hasn't turned it off.
    public let enabled: Bool
    /// A code was sent and not confirmed yet.
    public let pending: Bool

    public init(available: Bool, enabled: Bool, pending: Bool) {
        self.available = available; self.enabled = enabled; self.pending = pending
    }
    static let none = AppReferSupportReplyEmail(available: false, enabled: false, pending: false)

    private enum CodingKeys: String, CodingKey { case available, enabled, pending }
    /// Anything the server leaves out reads as off.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        pending = try c.decodeIfPresent(Bool.self, forKey: .pending) ?? false
    }
}

/// What the chat shows about emailed replies.
enum SupportEmailStep: Equatable {
    /// Nothing: the server doesn't offer it and there is nothing to turn off.
    case hidden
    case offer, code, on

    static func of(_ state: AppReferSupportReplyEmail?) -> SupportEmailStep {
        guard let state else { return .hidden }
        // Turning it off always stays possible, also while sending is switched off.
        if state.enabled { return .on }
        guard state.available else { return .hidden }
        return state.pending ? .code : .offer
    }
}

/// Light checks before a request; the server decides.
enum SupportEmailInput {
    static func address(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 254, trimmed.range(of: "^[^\\s@]+@[^\\s@]+\\.[^\\s@]+$", options: .regularExpression) != nil else { return nil }
        return trimmed
    }

    /// Six digits, also when pasted with spaces or typed with another script's digits.
    static func code(_ value: String) -> String? {
        let kept = value.filter { !$0.isWhitespace && $0 != "-" }
        let digits = kept.compactMap(\.wholeNumberValue).filter { (0...9).contains($0) }
        return kept.count == 6 && digits.count == 6 ? digits.map(String.init).joined() : nil
    }
}

/// Text for the reply choices. English fallbacks for the native reply table.
enum SupportReplyText {
    static let english: [String: String] = [
        "support.alerts.offer": "Tell me when you reply",
        "support.alerts.title": "When we reply",
        "support.alerts.always": "Replies always appear here in the chat.",
        "support.alerts.push": "Send a notification",
        "support.alerts.push.hint": "It says you have a reply, never what it says.",
        "support.alerts.push.blocked": "Notifications are turned off. Tap to open Settings.",
        "support.thread.gone": "This conversation isn't available here.",
        "support.thread.retry": "Try again",
        "support.email.offer": "Email me if I miss a reply",
        "support.email.on": "Email reminders are on",
        "support.email.turnOff": "Turn off",
        "support.email.enterCode": "Enter the code we emailed you",
        "support.email.address.body": "We'll email you a 6-digit code to check the address is yours.",
        "support.email.address.hint": "Your email address",
        "support.email.address.send": "Send code",
        "support.email.code.body": "Enter the 6-digit code we emailed you. It lasts 10 minutes.",
        "support.email.code.hint": "6-digit code",
        "support.email.code.confirm": "Confirm",
        "support.email.code.otherAddress": "Use a different address",
        "support.email.error.address": "Check the email address.",
        "support.email.error.refused": "We can't email that address.",
        "support.email.error.code": "That code didn't work. Check it and try again.",
        "support.email.error.expired": "That code no longer works. Ask for a new one.",
    ]

    enum EmailAction { case request, confirm, disable }

    /// What to show after a change failed with `error`, given what the server says now (`state`,
    /// nil when it couldn't be read). nil when the change took effect after all, e.g. the answer
    /// was lost on the way back.
    static func failure(_ action: EmailAction, _ error: Error, state: AppReferSupportReplyEmail?) -> String? {
        if let state {
            switch action {
            case .request where state.pending || state.enabled: return nil
            case .confirm where state.enabled: return nil
            case .disable where !state.enabled && !state.pending: return nil
            default: break
            }
        }
        let status = (error as? AppReferSupportError)?.status
        if action == .confirm, let state, !state.pending { return SupportStrings.text("support.email.error.expired") }
        if action == .confirm, status == 400 { return SupportStrings.text("support.email.error.code") }
        if action == .request, status == 403 { return SupportStrings.text("support.email.error.refused") }
        return SupportStrings.errorText(error)
    }
}

/// Reads a Support reply notification. Pure, so an app can recognise one before routing it.
enum SupportNotification {
    static func isReply(_ userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo["apprefer"] as? [String: Any])?["type"] as? String == "support_reply"
    }
    /// The conversation's id when it looks like one of ours; a tap proves nothing about ownership.
    static func conversationId(_ userInfo: [AnyHashable: Any]) -> String? {
        guard isReply(userInfo), let id = (userInfo["apprefer"] as? [String: Any])?["conversationId"] as? String,
              (1...200).contains(id.utf8.count),
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else { return nil }
        return id
    }
}

// MARK: - Requests

extension SupportAPI {
    /// The unread total from the server. Never starts a session: a customer who never opened
    /// Support has nothing unread. Throws when it can't be confirmed (the last total is kept).
    func refreshUnread() async throws -> Int {
        let epoch = actionGeneration
        guard try storedSession() != nil else {
            unread.recordList([:], ticket: unread.begin())
            return 0
        }
        let list = try await conversations()
        guard epoch == actionGeneration else { throw CancellationError() }
        return unread.total ?? list.reduce(0) { $0 + $1.unread }
    }

    /// Whether the current session owns this conversation, without marking it read.
    func ownsConversation(_ id: String, requiringUnread: Bool = false) async throws -> Bool {
        let epoch = actionGeneration
        guard try storedSession() != nil else { return false }
        let mine = try await conversations().contains { $0.id == id && (!requiringUnread || $0.unread > 0) }
        guard epoch == actionGeneration else { throw CancellationError() }
        return mine
    }

    // MARK: Email

    func replyEmail() async throws -> AppReferSupportReplyEmail {
        let epoch = actionGeneration
        guard try storedSession() != nil else { return AppReferSupportReplyEmail.none }
        do {
            let data = try await sessionCall("GET", "/api/support/v1/reply-email", generation: epoch)
            guard epoch == actionGeneration else { throw CancellationError() }
            return try JSONDecoder().decode(AppReferSupportReplyEmail.self, from: data)
        } catch let error as AppReferSupportError where error.status == 404 {
            return AppReferSupportReplyEmail.none
        }
    }

    func changeReplyEmail(_ body: [String: String], generation epoch: Int) async throws -> AppReferSupportReplyEmail {
        let data = try await sessionCall("POST", "/api/support/v1/reply-email", body: body, generation: epoch)
        guard epoch == actionGeneration else { throw CancellationError() }
        return try JSONDecoder().decode(AppReferSupportReplyEmail.self, from: data)
    }
}
