#if os(iOS)
import SwiftUI
import UIKit
import UserNotifications

/// What your app knows about reply notifications for this customer (`AppRefer.support.replyAlerts`).
public enum AppReferSupportReplyAlerts: Sendable, Equatable {
    /// Your app doesn't offer them here; the chat shows no notification choice.
    case unavailable
    case off
    case on
    /// The customer turned notifications off for the app in Settings.
    case blocked
}

/// How a reply reaches this customer, and the choices the chat offers. One for the chat, cleared
/// with the account.
@MainActor
final class SupportReplyOptions: ObservableObject {
    static let shared = SupportReplyOptions()

    @Published private(set) var status: AppReferSupportStatus?
    @Published private(set) var email: AppReferSupportReplyEmail?
    @Published private(set) var notice: SupportReplyNotice = .inApp
    /// Set by the host app through `AppRefer.support.replyAlerts`.
    @Published var alerts: AppReferSupportReplyAlerts = .unavailable
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    /// Answers older than the newest change or refresh are dropped.
    private var version = 0

    func reset() {
        version += 1
        status = nil
        email = nil
        notice = .inApp
        alerts = .unavailable
        busy = false
        error = nil
    }

    func clearError() { error = nil }

    /// The notification choice shows only when a notification could be sent to this session;
    /// turning it off always stays possible.
    var offersAlerts: Bool {
        guard AppReferSupport.shared.onReplyAlertsChange != nil else { return false }
        if alerts == .on { return true }
        return alerts != .unavailable && status?.pushReady == true
    }

    var emailStep: SupportEmailStep { .of(email) }
    var offersAnything: Bool { offersAlerts || emailStep != .hidden }
    var anythingOn: Bool { alerts == .on || email?.enabled == true }

    /// Reads delivery and the customer's choices again. Unknown means nothing is promised.
    func refresh() async {
        notice = .inApp
        let api = SupportAPI.shared
        let epoch = api.actionGeneration
        version += 1
        let mine = version
        let newStatus = try? await api.supportStatus()
        let newEmail = try? await api.replyEmail()
        let registered = await api.pushConfirmed
        let allowed = registered ? await Self.notificationsAllowed() : false
        guard mine == version, epoch == api.actionGeneration, !Task.isCancelled else { return }
        status = newStatus
        if let newEmail { email = newEmail }
        notice = .choose(status: newStatus, canAlert: registered && allowed, replyEmail: newEmail)
    }

    private static func notificationsAllowed() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
    }

    // MARK: Changes

    func setAlerts(_ on: Bool) async {
        guard !busy, let change = AppReferSupport.shared.onReplyAlertsChange else { return }
        let epoch = SupportAPI.shared.actionGeneration
        busy = true
        error = nil
        await change(on)
        guard epoch == SupportAPI.shared.actionGeneration else { return }
        busy = false
        // Asked for and not on (and not because of Settings, which has its own line): say so.
        if on, alerts != .on, alerts != .blocked { error = SupportStrings.text("support.error.generic") }
        await refresh()
    }

    func request(_ address: String, generation epoch: Int) async {
        guard let address = SupportEmailInput.address(address) else {
            error = SupportStrings.text("support.email.error.address")
            return
        }
        await change(.request, epoch) { try await SupportAPI.shared.changeReplyEmail(["action": "request", "email": address], generation: epoch) }
    }

    func confirm(_ code: String, generation epoch: Int) async {
        guard let code = SupportEmailInput.code(code) else {
            error = SupportStrings.text("support.email.error.code")
            return
        }
        await change(.confirm, epoch) { try await SupportAPI.shared.changeReplyEmail(["action": "confirm", "code": code], generation: epoch) }
    }

    /// Turns emails off, or drops an unconfirmed code so another address can be used.
    func turnOffEmail(generation epoch: Int) async {
        await change(.disable, epoch) { try await SupportAPI.shared.changeReplyEmail(["action": "disable"], generation: epoch) }
    }

    private func change(_ action: SupportReplyText.EmailAction, _ epoch: Int, _ work: () async throws -> AppReferSupportReplyEmail) async {
        guard !busy, epoch == SupportAPI.shared.actionGeneration else { return }
        busy = true
        error = nil
        version += 1
        var failure: String?
        do {
            let state = try await work()
            guard epoch == SupportAPI.shared.actionGeneration else { return }
            email = state
        } catch let problem {
            // The server may have done it even though the answer was lost, or dropped the code.
            let now = try? await SupportAPI.shared.replyEmail()
            guard epoch == SupportAPI.shared.actionGeneration else { return }
            if let now { email = now }
            failure = problem is CancellationError ? nil : SupportReplyText.failure(action, problem, state: now)
        }
        busy = false
        error = failure
        await refresh()
    }
}

// MARK: - Views

/// "When we reply": the customer's choices, opened from the conversation.
struct SupportReplyOptionsSheet: View {
    @ObservedObject private var options = SupportReplyOptions.shared
    let palette: SupportPalette
    let close: () -> Void
    @State private var address = ""
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(SupportStrings.text("support.alerts.title")).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                            .frame(width: 44, height: 44).background(Color.primary.opacity(0.06), in: Circle())
                    }
                    .accessibilityLabel(SupportStrings.text("support.a11y.close"))
                }
                Text(SupportStrings.text("support.alerts.always")).font(.body).foregroundStyle(SupportColors.muted)
                if options.offersAlerts { alerts }
                if options.emailStep != .hidden { email }
                if let error = options.error {
                    Text(error).font(.subheadline).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
        }
        .background(SupportColors.background.ignoresSafeArea())
        .environment(\.layoutDirection, SupportStrings.isRightToLeft ? .rightToLeft : .leftToRight)
        .onAppear { options.clearError() }
        .onChange(of: options.email) { _ in code = "" }
        // Back from Settings, the permission may have changed.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await options.refresh() }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(SupportColors.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var alerts: some View {
        card {
            if options.alerts == .blocked {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                } label: {
                    Text(SupportStrings.text("support.alerts.push.blocked")).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            } else {
                Toggle(SupportStrings.text("support.alerts.push"), isOn: Binding(
                    get: { options.alerts == .on },
                    set: { on in Task { await options.setAlerts(on) } }
                ))
                .disabled(options.busy)
                Text(SupportStrings.text("support.alerts.push.hint")).font(.subheadline).foregroundStyle(SupportColors.muted)
            }
        }
    }

    @ViewBuilder
    private var email: some View {
        card {
            switch options.emailStep {
            case .hidden:
                EmptyView()
            case .offer:
                Text(SupportStrings.text("support.email.offer")).font(.headline)
                Text(SupportStrings.text("support.email.address.body")).font(.subheadline).foregroundStyle(SupportColors.muted)
                // Never filled in for them: the customer chooses the address.
                TextField(SupportStrings.text("support.email.address.hint"), text: $address)
                    .keyboardType(.emailAddress).textContentType(.emailAddress)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                    .focused($focused).submitLabel(.send).onSubmit(send)
                    .modifier(SupportFieldBox())
                primary("support.email.address.send", action: send)
            case .code:
                Text(SupportStrings.text("support.email.enterCode")).font(.headline)
                Text(SupportStrings.text("support.email.code.body")).font(.subheadline).foregroundStyle(SupportColors.muted)
                TextField(SupportStrings.text("support.email.code.hint"), text: $code)
                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    .focused($focused)
                    .modifier(SupportFieldBox())
                primary("support.email.code.confirm", action: confirm)
                quiet("support.email.code.otherAddress")
            case .on:
                Text(SupportStrings.text("support.email.on")).font(.headline)
                quiet("support.email.turnOff")
            }
        }
    }

    private func send() {
        focused = false
        let typed = address
        SupportAccountState.shared.run { await options.request(typed, generation: $0) }
    }

    private func confirm() {
        focused = false
        let typed = code
        SupportAccountState.shared.run { await options.confirm(typed, generation: $0) }
    }

    private func primary(_ key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if options.busy { ProgressView().tint(palette.onAccent) } else { Text(SupportStrings.text(key)).font(.headline) }
            }
            .foregroundStyle(palette.onAccent)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(palette.accent, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(SupportPressStyle())
        .disabled(options.busy)
        .accessibilityLabel(SupportStrings.text(key))
    }

    private func quiet(_ key: String) -> some View {
        Button {
            SupportAccountState.shared.run { await options.turnOffEmail(generation: $0) }
        } label: {
            Text(SupportStrings.text(key)).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .disabled(options.busy)
    }
}

private struct SupportFieldBox: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.body).padding(.horizontal, 14).frame(minHeight: 50)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
#endif
