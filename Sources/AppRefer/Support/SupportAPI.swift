import Foundation
/// Customer side of AppRefer Support over the SDK key. The support session
/// token is minted on first use and kept in the Keychain; only its hash is
/// stored on the server.
private final class SupportGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func read() -> Int { lock.lock(); defer { lock.unlock() }; return value }
    func advance() { lock.lock(); defer { lock.unlock() }; value += 1 }
}

actor SupportAPI {
    static let shared: SupportAPI = {
        let api = SupportAPI()
        Task { await api.retryRevocations() }
        return api
    }()

    private static let tokenKey = "apprefer_support_session"
    private static let profileKey = "apprefer_support_profile"
    /// Set when the stored session was minted (or adopted) while the identity was cleared.
    /// Such a session is never handed to an account stored later; it is retired instead.
    /// Kept in the Keychain next to the session token, so it survives a reinstall with it
    /// (0.9.2 kept it in UserDefaults; that copy is moved on first read).
    static let clearedSessionKey = "apprefer_support_session_cleared"
    private static let pushKey = "apprefer_support_push_token"
    /// A token sent for registration whose answer may have been lost.
    private static let pushTriedKey = "apprefer_support_push_tried"
    /// Tokens the customer turned off and the server hasn't confirmed yet (retried).
    private static let pushRemoveKey = "apprefer_support_push_remove"
    private let session: URLSession
    private let baseURL: String
    private var token: String?
    private var name: String?
    private var email: String?
    private var supportApiKey: String?
    private nonisolated let accountGeneration = SupportGeneration()
    nonisolated var actionGeneration: Int { accountGeneration.read() }
    private var generation: Int { actionGeneration }
    private struct Revocation: Codable, Equatable {
        let token: String; let push: String?; let key: String?
        var createdAt: Double? = nil
        var attempts: Int? = nil
        /// Register `push` on the current session once this one is revoked (clearIdentity,
        /// or the app registering the same token again), so the two sessions never hold the
        /// same token at once.
        var move: Bool? = nil
        /// The push environment the app last registered `push` with (nil: the build's).
        var sandbox: Bool? = nil
    }
    private let revocationKey = "apprefer_support_revocations"

    /// Functional Support startup: deliberately never constructs an attribution SDK.
    func configure(apiKey: String) {
        supportApiKey = apiKey
        UserDefaults.standard.set(apiKey, forKey: "apprefer_support_last_key")
        Task { await revokePending(using: apiKey); await retryPushRemoval() }
    }

    func resumeRevocations(apiKey: String) {
        let key = supportApiKey ?? apiKey
        Task { await revokePending(using: key) }
    }

    /// The running revocation pass, if any. A request that arrives while it runs is not
    /// dropped: the pass runs again once it finishes (until no new request came in).
    private var revocationRun: Task<Void, Never>?
    private var revokeAgain = false
    private var revokeKey: String?
    private var deferredRevocations: [Revocation] = []
    private func savedRevocations() -> [Revocation] {
        let stored = tokenKeychain.load(key: revocationKey).value?.data(using: .utf8).flatMap { try? JSONDecoder().decode([Revocation].self, from: $0) } ?? []
        return deferredRevocations.reduce(into: stored) { result, item in
            if !result.contains(where: { $0.token == item.token && $0.key == item.key }) { result.append(item) }
        }
    }
    private func saveRevocations(_ items: [Revocation]) {
        deferredRevocations = items
        switch tokenKeychain.load(key: revocationKey) {
        case .found(let raw):
            if let data = raw.data(using: .utf8), let saved = try? JSONDecoder().decode([Revocation].self, from: data), saved == items { return }
        case .notFound: if items.isEmpty { return }
        case .unavailable, .failed: return // Never overwrite unreadable saved work.
        }
        if let data = try? JSONEncoder().encode(items) {
            _ = tokenKeychain.save(key: revocationKey, value: String(decoding: data, as: UTF8.self))
        }
    }
    /// Runs a revocation pass. Called while one is running, it asks for one more pass after
    /// it and waits for both, so a revocation queued meanwhile (clearIdentity, a retired
    /// cleared session) is processed in this app session, not at the next foreground.
    func revokePending(using key: String) async {
        try? finishRetirement()
        revokeKey = key
        if let running = revocationRun {
            revokeAgain = true
            await running.value
            return
        }
        let run = Task { await self.runRevocationPasses() }
        revocationRun = run
        await run.value
    }

    private func runRevocationPasses() async {
        repeat {
            revokeAgain = false
            await revocationPass(using: revokeKey ?? "")
        } while revokeAgain
        revocationRun = nil
    }

    private func revocationPass(using key: String) async {
        let pending = savedRevocations()
        for original in pending {
            var item = original
            item.createdAt = item.createdAt ?? Date().timeIntervalSince1970
            item.attempts = item.attempts ?? 0
            let expired = Date().timeIntervalSince1970 - item.createdAt! > 400 * 86_400
            var remove = expired || item.attempts! >= 20
            var revoked = false
            if !remove {
                revoked = await revoke(item, using: item.key ?? key)
                remove = revoked
                if !remove { item.attempts! += 1; remove = item.attempts! >= 20 }
            }
            var current = savedRevocations()
            if let index = current.firstIndex(where: { $0.token == item.token && $0.key == item.key }) {
                // The saved entry may have been marked to move meanwhile (registerPushToken).
                let latest = current[index]
                item.move = latest.move
                item.sandbox = latest.sandbox
                if remove { current.remove(at: index) } else { current[index] = item }
                saveRevocations(current)
            }
            // The old session is gone: move its push token to the current session, unless a
            // reset has removed the token since (it never moves to the next account unless
            // the app registers it again).
            if revoked, item.move == true, let push = item.push,
               UserDefaults.standard.string(forKey: Self.pushKey) == push {
                let sandbox = item.sandbox ?? Self.pushSandbox
                try? await afterPushWork(pushWish, generation) { try await self.registerPushToken(push, sandbox: sandbox) }
            }
        }
    }
    private func revoke(_ item: Revocation, using key: String) async -> Bool {
        guard let url = URL(string: baseURL + "/api/support/v1/session") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "DELETE"
        request.setValue(key, forHTTPHeaderField: "X-AppRefer-Key")
        request.setValue(item.token, forHTTPHeaderField: "X-AppRefer-Support-Session")
        do {
            let (_, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(status) || [401, 403, 404].contains(status)
        } catch { return false }
    }

    func reset() async {
        retireSession(keepPushToken: false)
        // Local cleanup completes before any network work starts.
    }

    /// When a session waiting for its revocation still holds `push` (whether or not it was
    /// marked to move, e.g. after reset() or from an older version), marks it to move with
    /// the environment now known and returns true: the revocation pass registers the token
    /// on the current session once the old one is revoked, never before.
    private func deferPushToPendingRevocation(_ push: String, sandbox: Bool) -> Bool {
        var pending = savedRevocations()
        var held = false
        for index in pending.indices where pending[index].push == push {
            pending[index].move = true
            pending[index].sandbox = sandbox
            held = true
        }
        if held { saveRevocations(pending) }
        return held
    }

    /// Removes the account from Support without a full reset (consent withdrawn): forgets
    /// the name, email and app user id, revokes the current session through the durable
    /// revocation list and starts a new anonymous one with no link to the old id. The old
    /// session's conversations stay in the team inbox but are no longer shown in the app.
    /// The app user id stays off Support until it changes or reset() runs.
    func clearIdentity() async {
        userStorage.supportIdentityCleared = true
        // The push token stays stored and moves to the new session once the old one is
        // revoked (revokePending), never before.
        retireSession(keepPushToken: true)
        guard supportApiKey ?? AppRefer.currentApiKey() != nil else { return }
        // Mint the anonymous replacement now.
        _ = try? await sessionToken()
    }

    /// Forgets the session locally and queues its revocation. With `keepPushToken` the
    /// token stays stored and is moved to the next session after the revocation succeeds.
    private func retireSession(keepPushToken: Bool) {
        accountGeneration.advance()
        minting?.cancel()
        minting = nil
        name = nil
        email = nil
        persona = nil
        retireToken(keepPushToken: keepPushToken)
    }

    /// Drops the stored session (token, cleared marker, profile fingerprint) and queues its
    /// durable revocation, without touching the account generation or the profile.
    private static let pendingRetirement = "apprefer_support_retire_after_unlock"

    /// A reset can run before the Keychain becomes readable. Keep only a
    /// retirement marker in preferences, never a credential or address.
    private func finishRetirement() throws {
        guard UserDefaults.standard.bool(forKey: Self.pendingRetirement) else { return }
        retireToken(keepPushToken: false)
        if UserDefaults.standard.bool(forKey: Self.pendingRetirement) { throw Self.storeUnavailable() }
    }

    private func retireToken(keepPushToken: Bool) {
        UserDefaults.standard.set(true, forKey: Self.pendingRetirement)
        defer {
            switch tokenKeychain.load(key: Self.tokenKey) {
            case .notFound: UserDefaults.standard.removeObject(forKey: Self.pendingRetirement)
            case .failed(let status) where status == errSecMissingEntitlement:
                UserDefaults.standard.removeObject(forKey: Self.pendingRetirement)
            default: break
            }
        }
        // The session in memory and, if it differs, the one stored in the Keychain: both
        // belong to the account being retired. A Keychain that can't be read is left alone.
        var retired: [String] = []
        if let token { retired.append(token) }
        if case .found(let stored) = tokenKeychain.load(key: Self.tokenKey), !retired.contains(stored) { retired.append(stored) }
        let key = supportApiKey ?? AppRefer.currentApiKey() ?? UserDefaults.standard.string(forKey: "apprefer_support_last_key")
        let pushToken = UserDefaults.standard.string(forKey: Self.pushKey)
        if !keepPushToken { UserDefaults.standard.removeObject(forKey: Self.pushKey) }
        // Revoking the session removes every token it held.
        UserDefaults.standard.removeObject(forKey: Self.pushTriedKey)
        UserDefaults.standard.removeObject(forKey: Self.pushRemoveKey)
        dropToken(retired: retired)
        guard !retired.isEmpty else { return }
        var pending = savedRevocations()
        for oldToken in retired where !pending.contains(where: { $0.token == oldToken && $0.key == key }) {
            pending.append(Revocation(token: oldToken, push: pushToken, key: key, createdAt: Date().timeIntervalSince1970, attempts: 0,
                                      move: keepPushToken && pushToken != nil ? true : nil))
        }
        saveRevocations(pending)
    }

    /// Forgets the session in memory. The stored token (and its cleared marker) is deleted
    /// only when it is one of `retired`, or there is none; one that couldn't be read
    /// (locked Keychain) is never deleted.
    private func dropToken(retired: [String]) {
        token = nil
        memoryClearedMarker = false
        UserDefaults.standard.removeObject(forKey: Self.profileKey)
        // Unread counts and session-specific readiness end with the session.
        unread.clear()
        statusCache = [:]
        switch tokenKeychain.load(key: Self.tokenKey) {
        case .found(let stored):
            guard retired.contains(stored) else { return }
            tokenKeychain.delete(key: Self.tokenKey)
            Self.setSessionMintedWhileCleared(false, keychain: tokenKeychain)
        case .notFound:
            Self.setSessionMintedWhileCleared(false, keychain: tokenKeychain)
        case .unavailable, .failed:
            break
        }
    }

    /// Whether the stored session was minted while the identity was cleared. Read from the
    /// Keychain; a 0.9.2 UserDefaults copy is moved there (and kept if the move fails).
    static func sessionClearedMarkerState(_ read: KeychainReadResult? = nil, keychain: DeviceIdKeychain = LiveDeviceIdKeychain()) -> AppReferStorage.ClearedState {
        switch read ?? keychain.load(key: clearedSessionKey) {
        case .found: return .cleared
        case .failed(let status) where status == errSecMissingEntitlement:
            return UserDefaults.standard.bool(forKey: clearedSessionKey) ? .cleared : .notCleared
        case .unavailable, .failed: return .unknown
        case .notFound: break
        }
        guard UserDefaults.standard.bool(forKey: clearedSessionKey) else { return .notCleared }
        if keychain.save(key: clearedSessionKey, value: "1") {
            UserDefaults.standard.removeObject(forKey: clearedSessionKey)
        }
        return .cleared
    }

    /// Fail closed: a Keychain that is locked or failing reads as cleared.
    static func sessionMintedWhileCleared(_ read: KeychainReadResult? = nil, keychain: DeviceIdKeychain = LiveDeviceIdKeychain()) -> Bool {
        sessionClearedMarkerState(read, keychain: keychain) != .notCleared
    }

    /// Kept next to the session token in the Keychain; UserDefaults only if that fails.
    static func setSessionMintedWhileCleared(_ cleared: Bool, keychain: DeviceIdKeychain = LiveDeviceIdKeychain()) {
        if cleared {
            if keychain.save(key: clearedSessionKey, value: "1") { UserDefaults.standard.removeObject(forKey: clearedSessionKey) }
            else { UserDefaults.standard.set(true, forKey: clearedSessionKey) }
        } else {
            keychain.delete(key: clearedSessionKey)
            UserDefaults.standard.removeObject(forKey: clearedSessionKey)
        }
    }

    /// The session in memory was minted (or adopted) while the identity was cleared, whether
    /// or not its token and marker could be saved.
    private var memoryClearedMarker = false

    static func storeUnavailable() -> AppReferSupportError {
        AppReferSupportError(status: 0, message: "Support isn't available until the device is unlocked. Try again.", reason: .locked)
    }

    /// A session minted while the identity was cleared is never handed to an account stored
    /// later (a different user id turns the clear off without a reset): it is revoked, its
    /// push token moves once that succeeds, and the caller mints a fresh session.
    /// In-flight calls are not cancelled. Throws (retryable) while the marker can't be read.
    private func retireClearedSessionIfNeeded() throws -> Bool {
        guard userStorage.supportIdentityClearedState == .notCleared else { return false }
        if !memoryClearedMarker {
            switch Self.sessionClearedMarkerState(keychain: tokenKeychain) {
            case .notCleared: return false
            case .unknown: throw Self.storeUnavailable()
            case .cleared: break
            }
        }
        minting = nil
        retireToken(keepPushToken: true)
        Task { await self.retryRevocations() }
        return true
    }

    /// The APNs environment from the app's signing (or its explicit choice), never from DEBUG.
    static var pushSandbox: Bool { PushEnvironmentSetting.shared.effective == .sandbox }

    func retryRevocations() {
        guard let key = supportApiKey ?? AppRefer.currentApiKey() ?? UserDefaults.standard.string(forKey: "apprefer_support_last_key") else { return }
        Task { await revokePending(using: key); await retryPushRemoval() }
    }

    /// The install device id to link, or nil (Support-only, after reset, collection off).
    private let deviceId: @Sendable () -> String?
    /// Where the app user id (and the identity-cleared flag) are kept.
    private let userStorage: AppReferStorage

    /// Where the session token and its cleared marker are kept (the Keychain).
    private let tokenKeychain: DeviceIdKeychain
    /// Unread replies as last confirmed (SupportReplies.swift).
    nonisolated let unread: SupportUnreadStore

    init(baseURL: String = AppReferConfig.backendURL, session: URLSession = URLSession(configuration: .default),
         deviceId: @escaping @Sendable () -> String? = { AppRefer.supportDeviceId() },
         userStorage: AppReferStorage = AppReferStorage(),
         tokenKeychain: DeviceIdKeychain = LiveDeviceIdKeychain(),
         unread: SupportUnreadStore = .shared,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.baseURL = baseURL
        self.session = session
        self.deviceId = deviceId
        self.userStorage = userStorage
        self.tokenKeychain = tokenKeychain
        self.unread = unread
        self.now = now
    }

    // MARK: - Help centre and status (SDK key only, no support session; SupportHelp.swift)

    /// The clock for the help and status caches (injectable in tests).
    let now: @Sendable () -> Date
    /// Article lists by key + locale + query.
    var helpLists: [String: SupportCached<[AppReferHelpArticle]>] = [:]
    /// Articles by key + locale + slug.
    var helpArticles: [String: SupportCached<AppReferHelpArticleDetail>] = [:]
    /// The last status per SDK key, kept for as long as the server's Cache-Control allows.
    var statusCache: [String: SupportCached<AppReferSupportStatus>] = [:]

    /// The SDK key in use (Support-only configure first), or nil before configure.
    var currentApiKey: String? { supportApiKey ?? AppRefer.currentApiKey() }

    /// A GET with the SDK key, plus `session` for an answer that depends on it. `query` values
    /// are percent-encoded here ("+" included).
    func publicGet(_ path: String, query: [(String, String)] = [], language: String? = nil, session bearer: String? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let apiKey = currentApiKey else {
            throw AppReferSupportError(status: 0, message: "AppRefer isn't configured", reason: .unavailable)
        }
        let encoded = query.compactMap { name, value in
            value.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed).map { "\(name)=\($0)" }
        }
        guard let url = URL(string: baseURL + path + (encoded.isEmpty ? "" : "?" + encoded.joined(separator: "&"))) else {
            throw AppReferSupportError(status: 0, message: "Bad address", reason: .unavailable)
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue(apiKey, forHTTPHeaderField: "X-AppRefer-Key")
        if let bearer { req.setValue(bearer, forHTTPHeaderField: "X-AppRefer-Support-Session") }
        if let language { req.setValue(language, forHTTPHeaderField: "Accept-Language") }
        let (data, response) = try await session.data(for: req)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard let http, (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw AppReferSupportError(status: status, message: message ?? "Something went wrong (\(status))")
        }
        return (data, http)
    }

    /// The customer's email from identify(), for the "we'll email you" line.
    var customerEmail: String? { email }

    /// Whether this install has registered for reply notifications.
    nonisolated var hasPushToken: Bool { UserDefaults.standard.string(forKey: Self.pushKey) != nil }

    /// Registered on the current session, not waiting for an earlier one to be revoked.
    var pushConfirmed: Bool {
        guard let push = UserDefaults.standard.string(forKey: Self.pushKey) else { return false }
        return !savedRevocations().contains { $0.push == push }
    }

    func setIdentity(name: String?, email: String?, generation expected: Int? = nil) {
        guard expected == nil || expected == generation else { return }
        self.name = name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.email = email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    var displayName: String? { name }

    /// The app's AI assistant, from the latest list or conversation read (nil when the app has none).
    private(set) var persona: AppReferSupportPersona?

    // MARK: - Session

    private var profile: [String: Any] {
        var body: [String: Any] = [:]
        // After clearIdentity(): neither the app user id nor the install id (which would
        // link the anonymous session straight back to the account).
        if !userStorage.supportIdentityCleared {
            if let id = userStorage.getUserId() { body["appUserId"] = id }
            if let device = deviceId() { body["deviceId"] = device }
        }
        if let name { body["name"] = name }
        if let email { body["email"] = email }
        return body
    }

    private var minting: Task<String, Error>?

    /// The session token, minted on first use. Concurrent first calls share one
    /// mint, so the app never ends up with two sessions. The profile (app user
    /// id, name, email) is re-sent only when it changes, and recorded as synced
    /// only once the server has it.
    private func sessionToken() async throws -> String {
        try finishRetirement()
        // Whether the identity is cleared must be known before any session is used or minted:
        // a session started on a guess would later be retired (or handed over) wrongly.
        guard userStorage.supportIdentityClearedState != .unknown else { throw Self.storeUnavailable() }
        _ = try retireClearedSessionIfNeeded()
        let epoch = generation
        if token == nil {
            switch tokenKeychain.load(key: Self.tokenKey) {
            case .found(let stored):
                // Retired earlier while it couldn't be deleted (Keychain locked): never reuse it.
                if savedRevocations().contains(where: { $0.token == stored }) { dropToken(retired: [stored]) }
                else { token = stored }
            case .notFound: break
            // No Keychain at all (macOS without the entitlement): nothing can be stored.
            case .failed(let status) where status == errSecMissingEntitlement: break
            case .unavailable, .failed: throw Self.storeUnavailable()
            }
        }
        let cleared = userStorage.supportIdentityClearedState == .cleared
        let current = profile
        let profileJSON = (try? JSONSerialization.data(withJSONObject: current, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        if let token {
            if UserDefaults.standard.string(forKey: Self.profileKey) != profileJSON {
                let data = try await raw("POST", "/api/support/v1/session", body: current, session: token, expectedGeneration: epoch)
                let refreshed = try JSONDecoder().decode(SupportSession.self, from: data)
                // The server may hand back a replacement session.
                if refreshed.session != token { adopt(refreshed.session, cleared: cleared) }
                UserDefaults.standard.set(profileJSON, forKey: Self.profileKey)
            }
            return self.token ?? token
        }
        if let minting, mintingCleared == cleared { return try await minting.value }
        let task = Task { () throws -> String in
            let data = try await self.raw("POST", "/api/support/v1/session", body: current, session: nil, expectedGeneration: epoch)
            return try JSONDecoder().decode(SupportSession.self, from: data).session
        }
        minting = task
        mintingCleared = cleared
        defer { if epoch == generation, minting == task { minting = nil } }
        let minted = try await task.value
        guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        adopt(minted, cleared: cleared)
        UserDefaults.standard.set(profileJSON, forKey: Self.profileKey)
        // Minted for a cleared identity that was turned off meanwhile: never use it.
        if try retireClearedSessionIfNeeded() { return try await sessionToken() }
        return minted
    }

    private var mintingCleared = false

    /// The session already on this device, without starting one: nil when there is none.
    /// Throws (retryable) while the Keychain is locked.
    func storedSession() throws -> String? {
        try finishRetirement()
        guard userStorage.supportIdentityClearedState != .unknown else { throw Self.storeUnavailable() }
        if try retireClearedSessionIfNeeded() { return nil }
        if let token { return token }
        switch tokenKeychain.load(key: Self.tokenKey) {
        case .found(let stored): return savedRevocations().contains { $0.token == stored } ? nil : stored
        case .notFound: return nil
        case .failed(let status) where status == errSecMissingEntitlement: return nil
        case .unavailable, .failed: throw Self.storeUnavailable()
        }
    }

    private func adopt(_ session: String, cleared: Bool) {
        if token != session {
            unread.clear()
            statusCache = [:]
            // The server replaced the session: this device isn't registered on the new one yet.
            if token != nil { registerAgain() }
        }
        let saved = tokenKeychain.save(key: Self.tokenKey, value: session)
        token = session
        memoryClearedMarker = cleared
        // The persisted marker describes the stored token: never record it for one that
        // couldn't be saved.
        if saved { Self.setSessionMintedWhileCleared(cleared, keychain: tokenKeychain) }
    }

    // MARK: - HTTP

    private func raw(_ method: String, _ path: String, body: [String: Any]?, session sessionToken: String?, expectedGeneration: Int? = nil) async throws -> Data {
        let epoch = expectedGeneration ?? generation
        guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        guard let apiKey = supportApiKey ?? AppRefer.currentApiKey(), let url = URL(string: baseURL + path) else {
            throw AppReferSupportError(status: 0, message: "AppRefer isn't configured", reason: .unavailable)
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        req.setValue(apiKey, forHTTPHeaderField: "X-AppRefer-Key")
        if let sessionToken { req.setValue(sessionToken, forHTTPHeaderField: "X-AppRefer-Support-Session") }
        // This chat draws offer cards; with `onOffer` set the app also opens its paywall from them.
        req.setValue(SupportOfferHandlerFlag.shared.header, forHTTPHeaderField: "X-AppRefer-Support-Features")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: req)
        guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = json?["error"] as? String
            throw AppReferSupportError(status: status, message: message ?? "Something went wrong (\(status))", code: json?["code"] as? String)
        }
        return data
    }

    /// PUTs a file to a presigned storage URL (testimonial uploads); returns the HTTP status.
    func putFile(_ file: URL, to url: URL, headers: [String: String], size: Int, generation expected: Int, progress: @escaping @Sendable (Double) -> Void) async throws -> Int {
        guard expected == generation, !Task.isCancelled else { throw CancellationError() }
        #if os(iOS)
        let status = try await TestimonialUploader(progress: progress).put(file, to: url, headers: headers, size: size)
        #else
        var req = URLRequest(url: url, timeoutInterval: 300)
        req.httpMethod = "PUT"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (_, response) = try await session.upload(for: req, fromFile: file)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        #endif
        guard expected == generation, !Task.isCancelled else { throw CancellationError() }
        return status
    }

    /// A request with the session; a session the server no longer knows is replaced once.
    private func call(_ method: String, _ path: String, body: [String: Any]? = nil, expectedGeneration: Int? = nil) async throws -> Data {
        let epoch = expectedGeneration ?? generation
        guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        var bearer: String?
        do {
            bearer = try await sessionToken()
            guard epoch == generation else { throw CancellationError() }
            return try await raw(method, path, body: body, session: bearer, expectedGeneration: epoch)
        } catch let error as AppReferSupportError where error.status == 401 && error.message.contains("support session") {
            guard epoch == generation else { throw CancellationError() }
            dropToken(retired: bearer.map { [$0] } ?? [])
            registerAgain()
            return try await raw(method, path, body: body, session: try await sessionToken(), expectedGeneration: epoch)
        }
    }

    /// A session request for the other Support files (offer cards).
    func sessionCall(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        try await call(method, path, body: body)
    }

    /// The same, pinned to an account generation (a reset or account switch cancels it).
    func sessionCall(_ method: String, _ path: String, body: [String: Any]? = nil, generation epoch: Int) async throws -> Data {
        try await call(method, path, body: body, expectedGeneration: epoch)
    }

    // MARK: - Endpoints

    func conversations() async throws -> [AppReferSupportConversation] {
        let epoch = generation
        let ticket = unread.begin()
        let list = try JSONDecoder().decode(SupportConversationList.self, from: try await call("GET", "/api/support/v1/conversations"))
        guard epoch == generation else { throw CancellationError() }
        unread.recordList(Dictionary(list.conversations.map { ($0.id, $0.unread) }, uniquingKeysWith: { $1 }), ticket: ticket)
        persona = list.persona
        return list.conversations
    }

    /// `appContext` goes out as `context.app` (cleaned first; omitted when nothing is left).
    func start(text: String, subject: String? = nil, attachmentIds: [String], clientMessageId: String, appContext: [String: String] = [:], generation epoch: Int? = nil) async throws -> SupportThread {
        var context = Self.context()
        let app = Self.cleanAppContext(appContext)
        if !app.isEmpty { context["app"] = app }
        var body: [String: Any] = ["text": text, "context": context, "clientMessageId": clientMessageId]
        if let subject { body["subject"] = subject }
        if !attachmentIds.isEmpty { body["attachmentIds"] = attachmentIds }
        return try JSONDecoder().decode(SupportThread.self, from: try await call("POST", "/api/support/v1/conversations", body: body, expectedGeneration: epoch))
    }

    func thread(_ id: String, after: String?) async throws -> SupportThread {
        // The platform picks which store's products an offer card lists.
        var path = "/api/support/v1/conversations/\(id.urlPathEscaped)?platform=ios"
        if let after, let q = after.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) { path += "&after=\(q)" }
        let epoch = generation
        let thread = try JSONDecoder().decode(SupportThread.self, from: try await call("GET", path))
        guard epoch == generation else { throw CancellationError() }
        // Reading a conversation marks it read; a reply that lands later is in the next list.
        unread.recordRead(id, unread: thread.conversation.unread)
        persona = thread.persona
        return thread
    }

    /// `clientMessageId` stays the same on retries, so a retry never duplicates.
    func send(_ id: String, text: String, attachmentIds: [String], clientMessageId: String, generation epoch: Int? = nil) async throws -> AppReferSupportMessage {
        var body: [String: Any] = ["text": text, "clientMessageId": clientMessageId]
        if !attachmentIds.isEmpty { body["attachmentIds"] = attachmentIds }
        let data = try await call("POST", "/api/support/v1/conversations/\(id.urlPathEscaped)/messages", body: body, expectedGeneration: epoch)
        return try JSONDecoder().decode(SupportSent.self, from: data).message
    }

    /// Uploads one compressed image straight to storage and returns its attachment id.
    func upload(_ jpeg: Data, name: String = "screenshot.jpg", generation expected: Int? = nil) async throws -> String {
        let epoch = expected ?? generation
        guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        let slotData = try await call("POST", "/api/support/v1/attachments", body: ["contentType": "image/jpeg", "size": jpeg.count, "name": name], expectedGeneration: epoch)
        let slot = try JSONDecoder().decode(SupportUploadSlot.self, from: slotData)
        guard let url = URL(string: slot.uploadUrl) else { throw AppReferSupportError(status: 0, message: "Bad upload address", reason: .upload) }
        var put = URLRequest(url: url, timeoutInterval: 60)
        put.httpMethod = "PUT"
        for (k, v) in slot.headers { put.setValue(v, forHTTPHeaderField: k) }
        guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        let (_, response) = try await session.upload(for: put, from: jpeg)
        guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw AppReferSupportError(status: status, message: "The screenshot didn't upload (\(status))", reason: .upload) }
        return slot.attachmentId
    }

    func registerPushToken(_ hex: String, sandbox: Bool, generation expected: Int? = nil) async throws {
        let epoch = expected ?? generation
        guard epoch == generation else { throw CancellationError() }
        // Still on a session whose revocation hasn't been confirmed: it moves once that
        // succeeds, so the two sessions never hold it at the same time.
        if deferPushToPendingRevocation(hex, sandbox: sandbox) {
            UserDefaults.standard.set(hex, forKey: Self.pushKey)
            retryRevocations()
            return
        }
        let defaults = UserDefaults.standard
        defaults.set(hex, forKey: Self.pushTriedKey)
        do {
            _ = try await call("POST", "/api/support/v1/push-token", body: ["platform": "ios", "token": hex, "environment": sandbox ? "sandbox" : "production"], expectedGeneration: epoch)
        } catch let error as AppReferSupportError where error.status == 403 && epoch == generation {
            // Not offered to this customer: never promise a notification.
            defaults.removeObject(forKey: Self.pushKey)
            defaults.removeObject(forKey: Self.pushTriedKey)
            throw error
        }
        guard epoch == generation else { throw CancellationError() }
        // Turned off while this was on its way: disablePush() removes it next.
        guard !turnedOff.contains(hex) else { return }
        defaults.set(hex, forKey: Self.pushKey)
        defaults.removeObject(forKey: Self.pushTriedKey)
    }

    // MARK: Turning reply notifications on and off

    /// Each on/off wish waits for the one before it and is skipped once a newer one came in,
    /// so the server ends up with the last thing the customer chose.
    private var pushWish = 0
    private var pushWork: Task<Void, Error>?

    private var turnedOff: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.pushRemoveKey) ?? [] }
        set {
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: Self.pushRemoveKey) }
            else { UserDefaults.standard.set(newValue, forKey: Self.pushRemoveKey) }
        }
    }

    func enablePush(_ hex: String, sandbox: Bool, generation expected: Int) async throws {
        guard expected == generation else { throw CancellationError() }
        pushWish += 1
        turnedOff.removeAll { $0 == hex }
        try await afterPushWork(pushWish, expected) { try await self.registerPushToken(hex, sandbox: sandbox, generation: expected) }
    }

    /// Off at once on this device; the server's copy is removed now or on a later launch.
    func disablePush() async {
        pushWish += 1
        let defaults = UserDefaults.standard
        for hex in [defaults.string(forKey: Self.pushKey), defaults.string(forKey: Self.pushTriedKey)].compactMap({ $0 }) where !turnedOff.contains(hex) {
            turnedOff.append(hex)
        }
        defaults.removeObject(forKey: Self.pushKey)
        await retryPushRemoval()
    }

    func retryPushRemoval() async {
        guard !turnedOff.isEmpty else { return }
        let epoch = generation
        try? await afterPushWork(pushWish, epoch) { await self.removeTurnedOff(epoch) }
    }

    private func afterPushWork(_ wish: Int, _ epoch: Int, _ work: @escaping @Sendable () async throws -> Void) async throws {
        let before = pushWork
        let task = Task { () async throws -> Void in
            _ = await before?.result
            guard wish == self.pushWish, epoch == self.generation else { throw CancellationError() }
            try await work()
        }
        pushWork = task
        try await task.value
    }

    private func removeTurnedOff(_ epoch: Int) async {
        for hex in turnedOff {
            do {
                // Without a session nothing is registered; a locked Keychain is retried later.
                if try storedSession() != nil {
                    _ = try await call("DELETE", "/api/support/v1/push-token", body: ["token": hex], expectedGeneration: epoch)
                }
            } catch { return }
            guard epoch == generation else { return }
            turnedOff.removeAll { $0 == hex }
            if UserDefaults.standard.string(forKey: Self.pushTriedKey) == hex { UserDefaults.standard.removeObject(forKey: Self.pushTriedKey) }
        }
    }

    /// The session was replaced under a registered device: register it on the new one, and
    /// promise nothing until that succeeds.
    private func registerAgain() {
        guard let hex = UserDefaults.standard.string(forKey: Self.pushKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.pushKey)
        let epoch = generation, wish = pushWish
        Task {
            try? await self.afterPushWork(wish, epoch) { try await self.registerPushToken(hex, sandbox: Self.pushSandbox, generation: epoch) }
        }
    }

    func removePushToken(_ hex: String) async throws {
        _ = try await call("DELETE", "/api/support/v1/push-token", body: ["token": hex])
        UserDefaults.standard.removeObject(forKey: Self.pushKey)
    }

    // MARK: - Identity verification

    /// Waits between verification attempts after a network or server failure (tests shorten it).
    private(set) var verifyRetryDelays: [UInt64] = [500_000_000, 1_500_000_000]
    func setVerifyRetryDelays(_ delays: [UInt64]) { verifyRetryDelays = delays }

    /// Verifies the current session for the app user id the app's backend vouched for with
    /// `identityToken` (single use). The token is only sent, never stored or logged. Network and
    /// server failures are retried with the same token (the server acknowledges a retry from the
    /// same session), then thrown. A reset(), clearIdentity() or another stored user id while it
    /// runs answers `account_changed`, never a verification for the new account.
    func verifyIdentity(_ identityToken: String) async throws -> AppReferSupportIdentityVerification {
        let token = identityToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.count <= 2048 else { return .refused("malformed") }
        guard userStorage.supportIdentityClearedState == .notCleared else {
            if userStorage.supportIdentityClearedState == .unknown { throw Self.storeUnavailable() }
            return .refused("identity_cleared")
        }
        let epoch = generation
        let user = userStorage.getUserId()
        var attempt = 0
        while true {
            let data: Data
            do {
                data = try await call("POST", "/api/support/v1/session/identity", body: ["identityToken": token], expectedGeneration: epoch)
            } catch {
                if epoch != generation { return .refused("account_changed") }
                if error is CancellationError { throw error }
                let status = (error as? AppReferSupportError)?.status ?? 0
                let transient = error is URLError || status == 0 || status == 408 || status == 429 || status >= 500
                guard transient, attempt < verifyRetryDelays.count else { throw error }
                try await Task.sleep(nanoseconds: verifyRetryDelays[attempt])
                attempt += 1
                continue
            }
            guard epoch == generation, userStorage.supportIdentityClearedState == .notCleared, userStorage.getUserId() == user else {
                return .refused("account_changed")
            }
            let answer = try JSONDecoder().decode(SupportIdentityAnswer.self, from: data).identity
            return AppReferSupportIdentityVerification(verified: answer.verified, reason: answer.verified ? nil : (answer.reason ?? "unknown"), appUserId: answer.appUserId)
        }
    }

    // MARK: - Start without the chat

    /// Waits between attempts of a direct start after a network or server failure (tests shorten it).
    private(set) var startRetryDelays: [UInt64] = [500_000_000, 1_500_000_000]
    func setStartRetryDelays(_ delays: [UInt64]) { startRetryDelays = delays }

    /// Starts a new conversation without the chat and returns its id. One clientMessageId for
    /// every attempt, so a retry after a lost answer returns the stored conversation. Network,
    /// 408, 429 and 5xx failures are retried twice, then thrown. A reset or account switch while
    /// it runs throws CancellationError.
    func startConversation(text: String, subject: String?, appContext: [String: String]) async throws -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            throw AppReferSupportError(status: 0, message: "The message is empty", reason: .unavailable, code: "EMPTY_TEXT")
        }
        let subject = subject?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let epoch = generation
        let clientMessageId = UUID().uuidString
        var attempt = 0
        while true {
            do {
                let thread = try await start(text: body, subject: subject, attachmentIds: [], clientMessageId: clientMessageId,
                                             appContext: appContext, generation: epoch)
                guard epoch == generation else { throw CancellationError() }
                return thread.conversation.id
            } catch {
                if error is CancellationError || epoch != generation { throw CancellationError() }
                // Not retried: a refusal (4xx), a locked Keychain, a missing key or a bad answer.
                let transient = error is URLError || ((error as? AppReferSupportError).map {
                    $0.reason == .server && ($0.status == 0 || $0.status == 408 || $0.status == 429 || $0.status >= 500)
                } ?? false)
                guard transient, attempt < startRetryDelays.count else { throw error }
                try await Task.sleep(nanoseconds: startRetryDelays[attempt])
                attempt += 1
            }
        }
    }

    // MARK: - Context

    /// The app's own data for `context.app`: keys `^[a-z0-9_]{1,40}$` only, control characters
    /// as spaces, values trimmed and cut to 500 characters, empty values dropped, then the
    /// first 20 keys in sorted order. The server applies the same rules.
    static func cleanAppContext(_ context: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for key in context.keys.sorted() {
            guard result.count < 20, isAppContextKey(key), let raw = context[key] else { continue }
            let spaced = String(String.UnicodeScalarView(raw.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
            let value = String(spaced.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result[key] = value }
        }
        return result
    }

    private static func isAppContextKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard (1...40).contains(bytes.count) else { return false }
        return bytes.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F }
    }


    /// App version, device and OS, shown to the team with a new conversation.
    static func context() -> [String: Any] {
        var c: [String: Any] = ["platform": "ios", "locale": Locale.current.identifier]
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String { c["appVersion"] = v }
        // The simulator reports its CPU ("arm64"); it names the simulated model separately.
        c["device"] = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
            ?? AppReferDeviceInfo.collect()["model"] as? String ?? "unknown"
        let v = ProcessInfo.processInfo.operatingSystemVersion
        c["os"] = "iOS \(v.majorVersion).\(v.minorVersion)\(v.patchVersion > 0 ? ".\(v.patchVersion)" : "")"
        return c
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
    var urlPathEscaped: String { addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? self }
}

extension CharacterSet {
    static let urlQueryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&+=?")
        return set
    }()
}
