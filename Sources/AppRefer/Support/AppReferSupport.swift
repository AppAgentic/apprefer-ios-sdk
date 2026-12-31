#if os(iOS)
import SwiftUI
import UIKit

/// AppRefer Support: an in-app help chat your team answers from the AppRefer
/// inbox. One line to add:
///
/// ```swift
/// Button("Help") { AppRefer.support.open() }
/// ```
///
/// Optional: `AppRefer.support.identify(name:email:)` (the app user id set
/// with `AppRefer.setUserId` is sent automatically), and for reply
/// notifications `AppRefer.support.registerDeviceToken(_:)` plus
/// `AppRefer.support.handleNotification(_:)`.
/// How `AppRefer.support.headerStyle` draws the home screen's header.
public enum AppReferSupportHeaderStyle: String, Sendable, CaseIterable {
    /// The accent with soft coloured glows (the default).
    case accent
    /// A flat neutral grey surface with the page's text colour: no accent, glow or colour.
    case plain
}

@MainActor
public final class AppReferSupport {
    public static let shared = AppReferSupport()

    /// Bubble and button colour. Defaults to the app's accent colour.
    public var accentColor: Color?
    /// The home screen's header. `.accent` (the default) fills it with the accent and soft
    /// coloured glows; `.plain` is a flat neutral grey with the page's text colour, for apps
    /// whose design has no colour accents. Bubbles and buttons keep `accentColor` either way.
    public var headerStyle: AppReferSupportHeaderStyle = .accent
    /// Header title. Defaults to "<App name> support" in the chat's language.
    public var title: String?
    /// How fast the team usually answers, completing "We usually reply in …". Defaults to
    /// "under an hour" in the chat's language. A value you set is used as written in every
    /// language, so set it for the language your app is showing; in most languages the
    /// sentence around it leaves out "in" (e.g. German "innerhalb einer Stunde").
    public var replyTime: String {
        get { customReplyTime ?? SupportStrings.text("support.replyTime.default") }
        set { customReplyTime = newValue }
    }
    private var customReplyTime: String?
    /// Your own text for any of the chat's strings, by key (e.g.
    /// `["support.home.subtitle": "What's up?"]`). Used before the SDK's translations, in
    /// every language. Placeholders such as `{name}` are filled in; plural keys take
    /// `"key#one"`, `"key#few"`, … or just `"key"` for every count. Keys:
    /// `Localization/support-strings.json` in the SDK repo.
    public var strings: [String: String] {
        get { SupportStrings.overrides }
        set { SupportStrings.overrides = newValue }
    }
    /// Forces the chat's language (e.g. "de", "pt-BR", "zh-Hant"). By default it follows the
    /// language your app is running in, then the device's languages, then English.
    public var language: String? {
        get { SupportStrings.forcedLanguage }
        set { SupportStrings.forcedLanguage = newValue }
    }
    /// First names of the people who answer (e.g. `["Jay"]`), shown on the help home.
    public var teamNames: [String] = []
    /// The quick-help tiles on the home screen. Empty hides them.
    public var topics: [AppReferSupportTopic] = AppReferSupportTopic.defaults
    /// The icon on the home screen. Defaults to the app icon.
    public var appIcon: UIImage?
    /// Forces the APNs environment reply tokens are registered for. nil (the default) reads
    /// it from the app's signing: sandbox for development-signed builds (Debug or Release)
    /// and the Simulator, production for App Store, TestFlight, Ad Hoc and Enterprise builds.
    public var pushEnvironment: AppReferPushEnvironment? {
        get { PushEnvironmentSetting.shared.override }
        set { PushEnvironmentSetting.shared.override = newValue }
    }
    /// The environment `registerDeviceToken` and `status().pushReady` use.
    public var effectivePushEnvironment: AppReferPushEnvironment { PushEnvironmentSetting.shared.effective }

    /// Opens your app's own paywall when the customer taps an offer card your team (or AI
    /// assistant) sent in the chat. Set it once at launch:
    ///
    /// ```swift
    /// AppRefer.support.onOffer = { offer in
    ///     paywall.present(offeringId: offer.offeringId, packageId: offer.packageId)
    /// }
    /// ```
    ///
    /// The card shows your offering's packages with the store's own prices; the SDK never shows
    /// a paywall or starts a purchase itself. Without `onOffer`, cards say they can't be opened
    /// in this version of the app. With `closesChatOnOffer` (the default), the chat opened with
    /// `open()`/`compose()` closes first and `onOffer` runs once it has gone.
    public var onOffer: (@MainActor (AppReferSupportOffer) -> Void)? {
        didSet { SupportOfferHandlerFlag.shared.set(onOffer != nil) }
    }
    /// Close the chat before `onOffer` runs (default true). Set false if your paywall can
    /// present over the chat sheet, or when you embed `AppReferSupportView` yourself.
    public var closesChatOnOffer = true

    private weak var presented: UIViewController?

    private var activationObserver: NSObjectProtocol?
    private init() {
        activationObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
            Task { await SupportAPI.shared.retryRevocations() }
            // Offer-card receipts made offline go out when the app is back.
            Task { await SupportAPI.shared.flushOfferReceipts() }
        }
        SupportUnreadStore.shared.observe {
            // The value is read once back on the main actor, so the newest one always wins.
            Task { @MainActor in AppReferSupport.shared.unreadChanged() }
        }
    }

    /// Start Support without attribution, device signals or product analytics.
    public func configure(apiKey: String) async {
        await SupportAPI.shared.configure(apiKey: apiKey)
    }

    func dismissForReset() {
        SupportAccountState.shared.reset()
        SupportPersonaStore.shared.clear()
        // Receipts belong to the session being retired; they're never sent for another account.
        SupportOfferReceipts.shared.clear()
        // A capture screen belongs to the account being retired: close it (its calls are cancelled too).
        AppReferTestimonials.shared.reset()
        SupportReplyOptions.shared.reset()
        visibleConversationId = nil
        presented?.dismiss(animated: false)
        presented = nil
    }

    /// Photo/video testimonials: show a request your backend (or its coach tool) made with
    /// `present(requestId:)`, list open ones with `pending()`, and refresh credits in
    /// `onRewardUpdate` once your backend confirms the reward.
    public var testimonials: AppReferTestimonials { .shared }

    /// Removes the account from Support without a full reset, e.g. when the user withdraws
    /// consent: forgets the name, email and app user id, revokes the current Support session
    /// and starts a new anonymous one. Conversations from the old session stay in your team
    /// inbox but are no longer shown in the app. The app user id is not sent to Support again
    /// until it changes (another account signs in) or `AppRefer.reset()` runs. Attribution,
    /// Billing and the stored user id are untouched.
    public func clearIdentity() async {
        dismissForReset()
        await SupportAPI.shared.clearIdentity()
        Task { await SupportAPI.shared.retryRevocations() }
    }

    /// Who the customer is, so the team can greet them and reply by email.
    public func identify(name: String? = nil, email: String? = nil) {
        let epoch = SupportAPI.shared.actionGeneration
        Task { await SupportAPI.shared.setIdentity(name: name, email: email, generation: epoch) }
    }

    /// Confirms who the customer is, so your team and the AI assistant may use the account's
    /// private details (plan, orders, credits). Your backend, after signing the user in, asks
    /// AppRefer for a short-lived single-use token (`POST /api/v1/apps/{appId}/support/identity-tokens`
    /// with your private key; never ship that key in the app) and passes it here. It verifies
    /// the current Support session, so conversations already started on it count too. Call it
    /// after `AppRefer.setUserId` with the same user; `AppRefer.reset()`, `clearIdentity()` or
    /// another account ends it. Network failures are retried with the same token and then
    /// thrown (retrying the same token later is safe); a refusal returns `verified == false`
    /// with a reason. `identify(name:email:)` is unchanged.
    public func verifyIdentity(_ identityToken: String) async throws -> AppReferSupportIdentityVerification {
        try await SupportAPI.shared.verifyIdentity(identityToken)
    }

    /// Opens the help chat straight on a new message, optionally pre-filled
    /// (e.g. a "Report a problem" button). `context` is your app's own data for the team
    /// (e.g. `["course_id": "c_123"]`): never shown to the customer, sent only with the first
    /// conversation started from this chat. Keys `a-z 0-9 _` (up to 40 characters), at most
    /// 20 keys, values up to 500 characters; anything else is left out.
    public func compose(_ text: String = "", context: [String: String] = [:]) {
        present(AppReferSupportView(composing: text, context: context))
    }

    /// Starts a new conversation without opening the chat, for your own "Report a problem"
    /// form, and returns its id. `context` is your app's own data for the team, never shown to
    /// the customer (same rules as `compose`). The conversation then shows in the chat like
    /// any other. Throws an `AppReferSupportError` (code `EMPTY_TEXT`) when `text` is empty.
    /// Network and server failures are retried twice with the same message id (a retry never
    /// makes a second conversation), then thrown. `AppRefer.reset()`, `clearIdentity()` or
    /// another account while it runs throws `CancellationError`.
    public func send(_ text: String, subject: String? = nil, context: [String: String] = [:]) async throws -> String {
        try await SupportAPI.shared.startConversation(text: text, subject: subject, appContext: context)
    }

    /// Opens the help chat over the current screen, optionally on one conversation.
    public func open(conversationId: String? = nil) {
        // Already reading it: keep what they're typing.
        if let conversationId, conversationId == visibleConversationId { return }
        present(AppReferSupportView(conversationId: conversationId))
    }

    /// Opens the help chat on one help article (e.g. from a "How does this work?" link).
    /// Back leads to the help home; "Message us" starts a conversation about the article.
    public func open(article slug: String) {
        present(AppReferSupportView(opening: .article(slug)))
    }

    /// Opens the help chat on the help centre: every article, with search.
    public func openHelpCentre() {
        present(AppReferSupportView(opening: .helpCentre))
    }

    // MARK: Help centre and status

    /// The app's published help articles in the chat's language (`language`, else the app's
    /// language), best first; with `query`, search results (titles, summaries and bodies, up
    /// to 20). Test SDK keys (`pk_test_`) also get drafts (`isDraft`). Lists are kept in
    /// memory for five minutes; if a request fails, the last list for the same query is
    /// returned, and only without one is the error thrown.
    public func articles(query: String? = nil) async throws -> [AppReferHelpArticle] {
        try await SupportAPI.shared.helpArticleList(query: query, language: SupportStrings.language)
    }

    /// One help article with its markdown body, in the chat's language. Throws an
    /// `AppReferSupportError` whose `isNotFound` is true (HTTP 404) when the article doesn't
    /// exist or isn't published.
    public func article(slug: String) async throws -> AppReferHelpArticleDetail {
        try await SupportAPI.shared.helpArticle(slug: slug, language: SupportStrings.language)
    }

    /// What Support can do for this app: whether reply notifications work on iOS
    /// (`pushReady`), whether customers can answer by email (`emailReplies`) and how many
    /// help articles are published. Register for push only when `pushReady` is true.
    /// Cached as long as the server allows (5 minutes once everything is verified, else 30 s).
    public func status() async throws -> AppReferSupportStatus {
        try await SupportAPI.shared.supportStatus()
    }

    private func present(_ view: AppReferSupportView) {
        if let presented, presented.presentingViewController != nil {
            presented.dismiss(animated: false)
        }
        guard let top = Self.topViewController() else { return }
        let host = UIHostingController(rootView: view)
        host.modalPresentationStyle = .pageSheet
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        presented = host
        top.present(host, animated: true)
    }

    /// Hands a tapped offer card to `onOffer`, closing the chat first when it was opened by the
    /// SDK and `closesChatOnOffer` is on. Returns false when the app set no `onOffer`.
    @discardableResult
    func deliver(_ offer: AppReferSupportOffer) -> Bool {
        guard let handler = onOffer else { return false }
        if closesChatOnOffer, let presented, presented.presentingViewController != nil {
            presented.dismiss(animated: true) { handler(offer) }
            self.presented = nil
        } else {
            handler(offer)
        }
        return true
    }

    /// Pass the APNs device token from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    /// The token is registered for `effectivePushEnvironment`.
    public func registerDeviceToken(_ deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        let sandbox = effectivePushEnvironment == .sandbox
        let epoch = SupportAPI.shared.actionGeneration
        Task { try? await SupportAPI.shared.enablePush(hex, sandbox: sandbox, generation: epoch) }
    }

    // MARK: Reply notifications the customer turns on

    /// The notification choice in the chat ("When we reply"). Tell the SDK what is true for this
    /// customer now; it shows the choice only while `onReplyAlertsChange` is set and a
    /// notification could be sent to them (`status().pushReady`). Cleared by `AppRefer.reset()`
    /// and `clearIdentity()`.
    public var replyAlerts: AppReferSupportReplyAlerts {
        get { SupportReplyOptions.shared.alerts }
        set {
            guard newValue != SupportReplyOptions.shared.alerts else { return }
            SupportReplyOptions.shared.alerts = newValue
        }
    }
    /// The customer switched reply notifications on or off in the chat. Ask for permission and
    /// call `enableReplyNotifications(deviceToken:)`, or `disableReplyNotifications()`, then set
    /// `replyAlerts` to the outcome before returning.
    public var onReplyAlertsChange: (@MainActor (Bool) async -> Void)?

    /// Registers this device for reply notifications and reports whether AppRefer took it: false
    /// when they aren't offered to this customer. Throws when it couldn't be confirmed (try
    /// again later). The last on or off choice always wins, whatever order the answers come in.
    public func enableReplyNotifications(deviceToken: Data) async throws -> Bool {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        do {
            try await SupportAPI.shared.enablePush(hex, sandbox: effectivePushEnvironment == .sandbox, generation: SupportAPI.shared.actionGeneration)
            return true
        } catch let error as AppReferSupportError where error.status == 403 {
            return false
        }
    }

    /// Stops reply notifications on this device. Takes effect here at once; if the server can't
    /// be reached it is told on a later launch.
    public func disableReplyNotifications() async {
        await SupportAPI.shared.disablePush()
    }

    // MARK: Opening a reply

    /// The conversation a support reply notification is about, or nil for any other notification.
    /// It doesn't show the customer owns it: check with `owns(conversationId:)`, or call
    /// `handleNotification(_:)`, which opens it only if they do.
    nonisolated public static func conversationId(in userInfo: [AnyHashable: Any]) -> String? {
        SupportNotification.conversationId(userInfo)
    }

    /// Whether the current customer's session owns this conversation. Doesn't mark it read and
    /// never starts a session. Throws when it can't be confirmed (offline, locked device).
    public func owns(conversationId: String, requiringUnread: Bool = false) async throws -> Bool {
        try await SupportAPI.shared.ownsConversation(conversationId, requiringUnread: requiringUnread)
    }

    /// The conversation on screen now, if any.
    public internal(set) var visibleConversationId: String?

    /// True (and opens the conversation) when a notification is a support reply. A conversation
    /// that isn't the current customer's shows as not available.
    @discardableResult
    public func handleNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard SupportNotification.isReply(userInfo) else { return false }
        open(conversationId: SupportNotification.conversationId(userInfo))
        return true
    }

    // MARK: Unread

    /// Unread team replies across the customer's conversations (for a badge). When the server
    /// can't be reached this is the last count it confirmed. Never starts a session.
    public func unreadCount() async -> Int {
        (try? await SupportAPI.shared.refreshUnread()) ?? lastUnreadCount ?? 0
    }

    /// The same, but throws when the count can't be confirmed.
    public func refreshUnread() async throws -> Int { try await SupportAPI.shared.refreshUnread() }

    /// The last count the server confirmed for this customer, kept across launches; nil when
    /// none is known. Cleared by `AppRefer.reset()` and `clearIdentity()`.
    public var lastUnreadCount: Int? { SupportUnreadStore.shared.total }

    /// Runs when the count changes: a new reply seen by the chat or a refresh, a conversation
    /// read, or 0 when the account is removed.
    public var onUnreadChange: (@MainActor (Int) -> Void)?

    func unreadChanged() { onUnreadChange?(lastUnreadCount ?? 0) }

    var appName: String {
        Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String
            ?? Bundle.main.infoDictionary?["CFBundleName"] as? String ?? "Help"
    }

    var resolvedTitle: String { title ?? SupportStrings.text("support.home.title", ["app": appName]) }

    var resolvedIcon: UIImage? {
        if let appIcon { return appIcon }
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let name = (primary["CFBundleIconFiles"] as? [String])?.last else { return nil }
        return UIImage(named: name)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

/// A quick-help tile on the home screen. Tapping it starts a message on that
/// topic, or runs `action` instead (e.g. your own restore-purchases flow).
public struct AppReferSupportTopic: Identifiable {
    public let id: String
    /// The tile's title; also the new conversation's subject.
    public var title: String {
        get { customTitle ?? SupportStrings.text("support.topic.\(builtIn ?? "").title") }
        set { customTitle = newValue }
    }
    public var subtitle: String {
        get { customSubtitle ?? SupportStrings.text("support.topic.\(builtIn ?? "").subtitle") }
        set { customSubtitle = newValue }
    }
    /// An SF Symbol name.
    public var systemImage: String
    public var tint: Color
    /// The hint in the message field once the tile is picked.
    public var prompt: String {
        get { customPrompt ?? SupportStrings.text("support.topic.\(builtIn ?? "").prompt") }
        set { customPrompt = newValue }
    }
    public var action: (@MainActor () -> Void)?

    /// The built-in tiles read their text in the chat's language when shown.
    private var builtIn: String?
    private var customTitle: String?
    private var customSubtitle: String?
    private var customPrompt: String?

    public init(title: String, subtitle: String, systemImage: String, tint: Color, prompt: String, action: (@MainActor () -> Void)? = nil) {
        self.id = title
        self.customTitle = title
        self.customSubtitle = subtitle
        self.systemImage = systemImage
        self.tint = tint
        self.customPrompt = prompt
        self.action = action
    }

    private init(builtIn: String, systemImage: String, tint: Color) {
        self.id = builtIn
        self.builtIn = builtIn
        self.systemImage = systemImage
        self.tint = tint
    }

    public static let billing = AppReferSupportTopic(builtIn: "billing", systemImage: "creditcard.fill", tint: Color(red: 0.43, green: 0.29, blue: 1))
    public static let restore = AppReferSupportTopic(builtIn: "restore", systemImage: "arrow.clockwise", tint: Color(red: 0.18, green: 0.56, blue: 0.98))
    public static let bug = AppReferSupportTopic(builtIn: "bug", systemImage: "ladybug.fill", tint: Color(red: 0.94, green: 0.27, blue: 0.33))
    public static let idea = AppReferSupportTopic(builtIn: "idea", systemImage: "lightbulb.fill", tint: Color(red: 0.12, green: 0.72, blue: 0.4))
    public static var defaults: [AppReferSupportTopic] { [.billing, .restore, .bug, .idea] }
}

extension AppRefer {
    /// The in-app help chat. `AppRefer.support.open()`.
    @MainActor public static var support: AppReferSupport { .shared }
}
#endif
