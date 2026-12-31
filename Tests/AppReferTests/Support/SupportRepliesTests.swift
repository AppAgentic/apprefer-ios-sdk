import XCTest
@testable import AppRefer

/// Serves canned Support responses and records every request. Fixtures only.
private final class RepliesStub: URLProtocol, @unchecked Sendable {
    enum Reply { case json(Int, String); case fail(URLError.Code) }
    struct Call { let method: String; let path: String; let session: String?; let body: [String: Any] }
    private static let lock = NSLock()
    private nonisolated(unsafe) static var _calls: [Call] = []
    private nonisolated(unsafe) static var _handler: ((Call) -> Reply)?
    static var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    static func calls(_ method: String, _ suffix: String) -> [Call] { calls.filter { $0.method == method && $0.path.hasSuffix(suffix) } }
    static func serve(_ handler: @escaping (Call) -> Reply) { lock.lock(); _calls = []; _handler = handler; lock.unlock() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(contentsOf: buffer[0..<n]) }
        }
        let call = Call(method: request.httpMethod ?? "GET", path: request.url!.path,
                        session: request.value(forHTTPHeaderField: "X-AppRefer-Support-Session"),
                        body: (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:])
        Self.lock.lock()
        Self._calls.append(call)
        let handler = Self._handler
        Self.lock.unlock()
        // Off the loader's thread, so a slow answer doesn't hold up the others.
        DispatchQueue.global().async { [self] in
            switch handler?(call) ?? .fail(.notConnectedToInternet) {
            case .fail(let code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case .json(let status, let json):
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Cache-Control": "private, no-store"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(json.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
    override func stopLoading() {}
}

final class SupportRepliesTests: XCTestCase {
    private var keychain: FakeDeviceIdKeychain!
    private var defaults: UserDefaults!
    private var unread: SupportUnreadStore!
    private let pushKeys = ["apprefer_support_push_token", "apprefer_support_push_tried", "apprefer_support_push_remove", "apprefer_support_profile"]

    override func setUp() {
        super.setUp()
        pushKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        defaults = UserDefaults(suiteName: UUID().uuidString)!
        unread = SupportUnreadStore(defaults: defaults)
        keychain = FakeDeviceIdKeychain()
    }
    override func tearDown() {
        pushKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        super.tearDown()
    }

    private func api(session: String? = "ars_one") async -> SupportAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RepliesStub.self]
        if let session { _ = keychain.save(key: "apprefer_support_session", value: session) }
        let storage = AppReferStorage(defaults: UserDefaults(suiteName: UUID().uuidString)!, keychain: FakeDeviceIdKeychain())
        storage.setUserId("user_42")
        let api = SupportAPI(baseURL: "https://support.test", session: URLSession(configuration: config), deviceId: { nil },
                             userStorage: storage, tokenKeychain: keychain, unread: unread)
        await api.configure(apiKey: "pk_live_key")
        return api
    }

    private func conversation(_ id: String, _ unread: Int) -> String {
        #"{"id":"\#(id)","subject":"s","status":"open","preview":"p","lastMessageAt":"2026-12-31T10:00:00Z","lastFrom":"team","unread":\#(unread)}"#
    }
    private func list(_ items: String...) -> String { #"{"conversations":[\#(items.joined(separator: ","))]}"# }
    private func isSession(_ c: RepliesStub.Call) -> Bool { c.path.hasSuffix("/session") && c.method == "POST" }
    private let session = #"{"session":"ars_one"}"#

    // MARK: Unread

    func testUnreadIsKeptOfflineAndAcrossARelaunch() async throws {
        RepliesStub.serve { self.isSession($0) ? .json(200, self.session) : .json(200, self.list(self.conversation("cv_a", 2), self.conversation("cv_b", 1))) }
        let api = await api()
        let count = try await api.refreshUnread()
        XCTAssertEqual(count, 3)
        RepliesStub.serve { _ in .fail(.notConnectedToInternet) }
        do { _ = try await api.refreshUnread(); XCTFail("expected a throw") } catch {}
        XCTAssertEqual(unread.total, 3, "an outage never reads as zero")
        XCTAssertEqual(SupportUnreadStore(defaults: defaults).total, 3)
    }

    func testRefreshingNeverStartsASession() async throws {
        RepliesStub.serve { _ in .json(200, self.session) }
        let api = await api(session: nil)
        let count = try await api.refreshUnread()
        let owns = try await api.ownsConversation("cv_a")
        let email = try await api.replyEmail()
        XCTAssertEqual(count, 0)
        XCTAssertFalse(owns)
        XCTAssertEqual(email, AppReferSupportReplyEmail.none)
        XCTAssertTrue(RepliesStub.calls.isEmpty)
    }

    func testLockedResetRetiresTheOldTokenAfterRelaunch() async throws {
        let first = await api()
        keychain.locked = true
        await first.reset()
        keychain.locked = false
        let next = await api(session: nil)
        let old = try await next.storedSession()
        XCTAssertNil(old)
        XCTAssertNil(keychain.load(key: "apprefer_support_session").value)
    }

    func testForegroundAlertRequiresUnreadInThatSpecificThread() async throws {
        RepliesStub.serve { self.isSession($0) ? .json(200, self.session) : .json(200, self.list(self.conversation("cv_a", 0), self.conversation("cv_b", 1))) }
        let api = await api()
        let read = try await api.ownsConversation("cv_a", requiringUnread: true)
        let unread = try await api.ownsConversation("cv_b", requiringUnread: true)
        XCTAssertFalse(read)
        XCTAssertTrue(unread)
    }

    func testALockedKeychainKeepsTheLastCount() async throws {
        unread.recordList(["cv_a": 1], ticket: unread.begin())
        let api = await api()
        keychain.locked = true
        do { _ = try await api.refreshUnread(); XCTFail("expected a throw") } catch let e as AppReferSupportError { XCTAssertEqual(e.reason, .locked) }
        XCTAssertEqual(unread.total, 1)
    }

    func testResetClearsUnreadAndIgnoresAListAlreadyOnItsWay() async throws {
        unread.recordList(["cv_a": 4], ticket: unread.begin())
        let answer = DispatchSemaphore(value: 0), asked = expectation(description: "asked")
        RepliesStub.serve { c in
            if self.isSession(c) { return .json(200, self.session) }
            guard c.path.hasSuffix("/conversations") else { return .json(200, "{}") }
            asked.fulfill()
            answer.wait()
            return .json(200, self.list(self.conversation("cv_a", 4)))
        }
        let api = await api()
        let refresh = Task { try await api.refreshUnread() }
        await fulfillment(of: [asked], timeout: 5)
        await api.reset()
        XCTAssertNil(unread.total)
        answer.signal()
        _ = await refresh.result
        XCTAssertNil(unread.total, "the earlier account's count never comes back")
        XCTAssertNil(SupportUnreadStore(defaults: defaults).total)
    }

    func testASlowListNeverBringsBackAReadConversation() {
        unread.recordList(["cv_a": 2, "cv_b": 1], ticket: unread.begin())
        let slow = unread.begin()
        unread.recordRead("cv_a", unread: 0)
        unread.recordList(["cv_a": 2, "cv_b": 3], ticket: slow)
        XCTAssertEqual(unread.total, 3, "cv_a stays read, cv_b updates")
        unread.recordList(["cv_a": 1], ticket: unread.begin())
        XCTAssertEqual(unread.total, 1, "a reply after that counts")
        let older = unread.begin(), newer = unread.begin()
        unread.recordList([:], ticket: newer)
        unread.recordList(["cv_a": 9], ticket: older)
        XCTAssertEqual(unread.total, 0)
    }

    func testObserversHearOnlyRealChanges() {
        let changes = NSCountedSet()
        unread.observe { changes.add("x") }
        unread.recordRead("cv_a", unread: 0)
        XCTAssertNil(unread.total, "unknown until the first list")
        unread.recordList(["cv_a": 1], ticket: unread.begin())
        unread.recordList(["cv_a": 1], ticket: unread.begin())
        unread.recordRead("cv_a", unread: 0)
        unread.clear()
        unread.clear()
        XCTAssertEqual(changes.count(for: "x"), 3)
    }

    func testReadingAConversationUpdatesTheCount() async throws {
        RepliesStub.serve { c in
            if self.isSession(c) { return .json(200, self.session) }
            if c.path.hasSuffix("/conversations") { return .json(200, self.list(self.conversation("cv_a", 2), self.conversation("cv_b", 1))) }
            return .json(200, #"{"conversation":\#(self.conversation("cv_a", 0)),"messages":[]}"#)
        }
        let api = await api()
        _ = try await api.refreshUnread()
        _ = try await api.thread("cv_a", after: nil)
        XCTAssertEqual(unread.total, 1)
    }

    // MARK: Opening a reply

    func testOwnershipComesFromTheListAndNeverReadsTheConversation() async throws {
        RepliesStub.serve { self.isSession($0) ? .json(200, self.session) : .json(200, self.list(self.conversation("cv_mine", 1))) }
        let api = await api()
        let mine = try await api.ownsConversation("cv_mine"), theirs = try await api.ownsConversation("cv_other")
        XCTAssertTrue(mine)
        XCTAssertFalse(theirs)
        XCTAssertTrue(RepliesStub.calls.allSatisfy { !$0.path.contains("cv_") }, "asking must not mark it read")
        XCTAssertEqual(unread.total, 1)
    }

    func testOnlyAWellFormedSupportReplyHasAConversation() {
        func id(_ payload: Any?) -> String? {
            var info: [AnyHashable: Any] = ["aps": ["alert": "New reply"]]
            info["apprefer"] = payload
            return SupportNotification.conversationId(info)
        }
        XCTAssertEqual(id(["type": "support_reply", "conversationId": "cv_AZ09-x"]), "cv_AZ09-x")
        XCTAssertNil(id(nil))
        XCTAssertNil(id(["type": "engagement", "conversationId": "cv_a"]))
        XCTAssertNil(id(["type": "support_reply"]))
        XCTAssertNil(id(["type": "support_reply", "conversationId": ""]))
        XCTAssertNil(id(["type": "support_reply", "conversationId": "../messages?x=1"]))
        XCTAssertNil(id(["type": "support_reply", "conversationId": String(repeating: "a", count: 201)]))
        XCTAssertNil(id(["type": "support_reply", "conversationId": 7]))
    }

    // MARK: Status

    func testStatusCarriesTheSessionWithoutStartingOne() async throws {
        let status = #"{"push":{"ios":{"configured":true,"verified":true}}}"#
        RepliesStub.serve { _ in .json(200, status) }
        let with = await api()
        _ = try await with.supportStatus()
        XCTAssertEqual(RepliesStub.calls("GET", "/status").map(\.session), ["ars_one"])
        await with.reset()
        RepliesStub.serve { _ in .json(200, status) }
        _ = try await with.supportStatus()
        XCTAssertEqual(RepliesStub.calls("GET", "/status").count, 1, "asked again for the next customer")
        XCTAssertNil(RepliesStub.calls("GET", "/status")[0].session)
        XCTAssertTrue(RepliesStub.calls("POST", "/session").isEmpty)
    }

    // MARK: Notifications

    func testARefusedRegistrationPromisesNothing() async throws {
        RepliesStub.serve { c in
            if self.isSession(c) { return .json(200, self.session) }
            return c.path.hasSuffix("/push-token") ? .json(403, #"{"error":"Reply alerts unavailable"}"#) : .json(200, "{}")
        }
        let api = await api()
        do {
            try await api.enablePush("abcd", sandbox: true, generation: api.actionGeneration)
            XCTFail("expected a throw")
        } catch let e as AppReferSupportError { XCTAssertEqual(e.status, 403) }
        let confirmed = await api.pushConfirmed
        XCTAssertFalse(confirmed)
        XCTAssertFalse(api.hasPushToken)
    }

    func testTurningOffWinsOverARegistrationStillOnItsWay() async throws {
        let answer = DispatchSemaphore(value: 0), asked = expectation(description: "asked")
        RepliesStub.serve { c in
            if self.isSession(c) { return .json(200, self.session) }
            if c.method == "POST", c.path.hasSuffix("/push-token") { asked.fulfill(); answer.wait() }
            return .json(200, #"{"ok":true}"#)
        }
        let api = await api()
        let on = Task { try await api.enablePush("abcd", sandbox: true, generation: api.actionGeneration) }
        await fulfillment(of: [asked], timeout: 5)
        let off = Task { await api.disablePush() }
        try await Task.sleep(nanoseconds: 100_000_000)
        answer.signal()
        _ = await on.result
        await off.value
        XCTAssertFalse(api.hasPushToken)
        let push = RepliesStub.calls.filter { $0.path.hasSuffix("/push-token") }
        XCTAssertEqual(push.map(\.method), ["POST", "DELETE"])
        XCTAssertEqual(push.last?.body["token"] as? String, "abcd")
    }

    func testTurningOffOfflineIsHonestAtOnceAndFinishedLater() async throws {
        RepliesStub.serve { self.isSession($0) ? .json(200, self.session) : .json(200, #"{"ok":true}"#) }
        let api = await api()
        try await api.enablePush("abcd", sandbox: true, generation: api.actionGeneration)
        XCTAssertTrue(api.hasPushToken)
        RepliesStub.serve { _ in .fail(.notConnectedToInternet) }
        await api.disablePush()
        XCTAssertFalse(api.hasPushToken)
        RepliesStub.serve { _ in .json(200, #"{"ok":true}"#) }
        await api.retryPushRemoval()
        XCTAssertEqual(RepliesStub.calls("DELETE", "/push-token").first?.body["token"] as? String, "abcd")
        RepliesStub.serve { _ in .json(200, #"{"ok":true}"#) }
        await api.retryPushRemoval()
        XCTAssertTrue(RepliesStub.calls.isEmpty, "removed once")
    }

    func testResetForgetsTheRegistration() async throws {
        RepliesStub.serve { self.isSession($0) ? .json(200, self.session) : .json(200, #"{"ok":true}"#) }
        let api = await api()
        let before = api.actionGeneration
        try await api.enablePush("abcd", sandbox: true, generation: before)
        await api.reset()
        XCTAssertFalse(api.hasPushToken)
        do { try await api.enablePush("abcd", sandbox: true, generation: before); XCTFail("expected a throw") } catch is CancellationError {}
        XCTAssertFalse(api.hasPushToken, "a late answer never registers the next customer")
    }

    // MARK: Email

    func testEmailRequestsAndDefaults() async throws {
        RepliesStub.serve { c in
            if self.isSession(c) { return .json(200, self.session) }
            switch c.body["action"] as? String {
            case "request": return .json(200, #"{"available":true,"enabled":false,"pending":true}"#)
            case "confirm": return .json(200, #"{"available":true,"enabled":true,"pending":false}"#)
            case "disable": return .json(200, #"{"available":false}"#)
            default: return .json(200, #"{"available":true}"#)
            }
        }
        let api = await api()
        let epoch = api.actionGeneration
        let start = try await api.replyEmail()
        let pending = try await api.changeReplyEmail(["action": "request", "email": "fixture@example.com"], generation: epoch)
        let on = try await api.changeReplyEmail(["action": "confirm", "code": "123456"], generation: epoch)
        let off = try await api.changeReplyEmail(["action": "disable"], generation: epoch)
        XCTAssertEqual([start, pending, on, off].map { SupportEmailStep.of($0) }, [.offer, .code, .on, .hidden])
        XCTAssertEqual(RepliesStub.calls("POST", "/reply-email").first?.body["email"] as? String, "fixture@example.com")
        await api.reset()
        do { _ = try await api.changeReplyEmail(["action": "confirm", "code": "123456"], generation: epoch); XCTFail("expected a throw") } catch is CancellationError {}
    }

    func testAnOlderServerWithoutTheRouteOffersNothing() async throws {
        RepliesStub.serve { self.isSession($0) ? .json(200, self.session) : .json(404, #"{"error":"Not found"}"#) }
        let state = try await api().replyEmail()
        XCTAssertEqual(SupportEmailStep.of(state), .hidden)
    }

    func testTurningEmailOffStaysPossibleWhileSendingIsOff() {
        XCTAssertEqual(SupportEmailStep.of(.init(available: false, enabled: true, pending: false)), .on)
        XCTAssertEqual(SupportEmailStep.of(.init(available: false, enabled: false, pending: true)), .hidden)
        XCTAssertEqual(SupportEmailStep.of(nil), .hidden)
    }

    func testEmailInput() {
        XCTAssertEqual(SupportEmailInput.address("  a@example.com\n"), "a@example.com")
        for bad in ["", "a", "a@b", "a b@example.com", "a@@example.com"] { XCTAssertNil(SupportEmailInput.address(bad), bad) }
        XCTAssertEqual(SupportEmailInput.code("123 456"), "123456")
        XCTAssertEqual(SupportEmailInput.code("١٢٣٤٥٦"), "123456")
        for bad in ["12345", "1234567", "12345a", ""] { XCTAssertNil(SupportEmailInput.code(bad), bad) }
    }

    func testFailuresFollowWhatTheServerSaysNow() {
        SupportStrings.forcedLanguage = "en"
        defer { SupportStrings.forcedLanguage = nil }
        func error(_ status: Int) -> AppReferSupportError { AppReferSupportError(status: status, message: "x") }
        let pending = AppReferSupportReplyEmail(available: true, enabled: false, pending: true)
        let on = AppReferSupportReplyEmail(available: true, enabled: true, pending: false)
        let offer = AppReferSupportReplyEmail(available: true, enabled: false, pending: false)
        XCTAssertNil(SupportReplyText.failure(.request, URLError(.timedOut), state: pending), "the code did go out")
        XCTAssertNil(SupportReplyText.failure(.confirm, URLError(.timedOut), state: on))
        XCTAssertEqual(SupportReplyText.failure(.confirm, error(400), state: pending), SupportReplyText.english["support.email.error.code"])
        XCTAssertEqual(SupportReplyText.failure(.confirm, error(400), state: offer), SupportReplyText.english["support.email.error.expired"])
        XCTAssertEqual(SupportReplyText.failure(.request, error(403), state: offer), SupportReplyText.english["support.email.error.refused"])
        XCTAssertEqual(SupportReplyText.failure(.request, URLError(.notConnectedToInternet), state: nil), SupportStrings.text("support.error.offline"))
    }

    func testNewTextIsReadableAndCanBeTranslatedByTheApp() {
        for (key, text) in SupportReplyText.english {
            XCTAssertEqual(SupportStrings.text(key), text)
            XCTAssertFalse(text.contains("—"))
        }
        SupportStrings.overrides = ["support.alerts.title": "Wenn wir antworten"]
        defer { SupportStrings.overrides = [:] }
        XCTAssertEqual(SupportStrings.text("support.alerts.title"), "Wenn wir antworten")
    }
}
