import PamNative
import XCTest
// Generated plugin target: PamPlugin<index>PushinbrPamNativeBackgroundTransfer (index = plugin order).
@testable import PamPlugin0PushinbrPamNativeBackgroundTransfer

/// XCTest mirror of the Android JVM + instrumented suites. Uncompiled — needs
/// Mac validation (run inside the generated host app: background sessions
/// need an application bundle).
final class BackgroundTransferTests: XCTestCase {
    private let pipeline = #"""
    {"version":1,"kind":2,"tag":"posts","retry":{"times":2,"backoff":2,"delaySeconds":10},"steps":[
     {"name":"sign","method":2,"url":"https://api.example.com/sign","body":{"type":"json","value":{"n":1}}},
     {"method":3,"url":"{{steps.sign.url}}","headersFrom":"steps.sign.headers","retry":false,
      "body":{"type":"file","path":"media/v.mp4","mimeType":"video/mp4"}},
     {"method":2,"url":"https://api.example.com/posts","body":{"type":"multipart","parts":[
       {"type":"field","name":"caption","value":"{{steps.sign.id}}"},
       {"type":"field","name":"raw","value":"{{x}}","literal":true},
       {"type":"file","name":"f","path":"media/a.jpg","mimeType":"image/jpeg","filename":"a.jpg"}]}}]}
    """#

    func testSpecParsesStepsBodiesAndPolicies() throws {
        let spec = try TransferSpec.parse(pipeline)
        XCTAssertEqual(spec.steps.count, 3)
        XCTAssertEqual(spec.files, ["media/v.mp4", "media/a.jpg"])
        XCTAssertEqual(spec.videoFiles, ["media/v.mp4"])
        XCTAssertFalse(spec.steps[1].retryable)
        XCTAssertEqual(spec.retry.delay(forRetry: 3), 40)
        XCTAssertThrowsError(try TransferSpec.parse(#"{"kind":1,"steps":[{"method":1,"url":"http://evil.com"}]}"#))
        XCTAssertNoThrow(try TransferSpec.parse(#"{"kind":1,"steps":[{"method":1,"url":"http://127.0.0.1:8080/x"}]}"#))
        XCTAssertThrowsError(try TransferSpec.parse(#"{"kind":1,"steps":[{"method":1,"url":"https://a.b","body":{"type":"json","value":1}}]}"#))
        XCTAssertThrowsError(try TransferSpec.parse(#"{"kind":1,"steps":[{"name":"a","method":1,"url":"https://a.b"},{"name":"a","method":1,"url":"https://a.b"}]}"#))
    }

    func testTemplatesResolveResponsesStepsAndTransfer() throws {
        let progress = TransferProgress(
            next: 1,
            last: #"{"url":"https://up.example.com/x","list":[{"a":"b"}]}"#,
            named: ["sign": #"{"url":"https://up.example.com/x","id":7}"#]
        )
        let templates = progress.templates(id: "abc", tag: "posts")
        XCTAssertEqual(try templates.string("{{response.url}}/{{steps.sign.id}}?t={{transfer.tag}}"), "https://up.example.com/x/7?t=posts")
        XCTAssertEqual(try templates.string("{{response.list.0.a}}"), "b")
        XCTAssertEqual((try templates.json(["n": "{{steps.sign.id}}"]) as? [String: Any])?["n"] as? Int, 7)
        XCTAssertThrowsError(try templates.string("{{steps.other.id}}"))
        XCTAssertThrowsError(try templates.string("{{response.nope}}"))
    }

    func testMultipartBodyKeepsLiteralFieldsAndStreamsFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("a.jpg")
        try Data(repeating: 1, count: 1_000).write(to: source)
        let spec = try TransferSpec.parse(pipeline)
        let templates = TransferProgress(named: ["sign": #"{"id":7}"#]).templates(id: "abc", tag: nil)
        let built = try TransferRequestBuilder.build(
            spec.steps[2], templates: templates, file: { _ in (source, false) }, workDirectory: directory, network: 1
        )
        let body = String(decoding: try Data(contentsOf: XCTUnwrap(built.bodyFile)), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"caption\"\r\n\r\n7\r\n"))
        XCTAssertTrue(body.contains("name=\"raw\"\r\n\r\n{{x}}\r\n"))
        XCTAssertTrue(built.request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=pam-") == true)
        TransferRequestBuilder.cleanTemporaryBodies(in: directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["a.jpg"])
    }

    func testSecretsComeFromTheKeychainVault() throws {
        try SecretVault.put("api", "tok")
        defer { try? SecretVault.forget("api") }
        let spec = try TransferSpec.parse(#"{"kind":3,"steps":[{"method":2,"url":"https://a.example/x","headers":[{"name":"Authorization","prefix":"Bearer ","secret":{"vault":"api"}}]}]}"#)
        let directory = FileManager.default.temporaryDirectory
        let built = try TransferRequestBuilder.build(
            spec.steps[0], templates: TransferProgress().templates(id: "abc", tag: nil),
            file: { _ in throw TransferError("unused") }, workDirectory: directory, network: 1
        )
        XCTAssertEqual(built.request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        try SecretVault.forget("api")
        XCTAssertThrowsError(try TransferRequestBuilder.build(
            spec.steps[0], templates: TransferProgress().templates(id: "abc", tag: nil),
            file: { _ in throw TransferError("unused") }, workDirectory: directory, network: 1
        ))
        XCTAssertThrowsError(try SecretVault.put("bad name!", "x"))
    }

    func testSealedPayloadsRoundTripAndAreNotPlaintext() throws {
        let sealed = try TransferCrypto.seal("secret-spec")
        XCTAssertFalse(String(decoding: sealed, as: UTF8.self).contains("secret-spec"))
        XCTAssertEqual(try TransferCrypto.open(sealed), "secret-spec")
    }

    func testStoreAndWatchChannelConflateSnapshots() {
        let store = TransferStore.shared
        let record = TransferRecord(id: "watch-\(UUID().uuidString.prefix(8))", kind: 2)
        store.put(record)
        defer { store.remove(record.id) }
        let channel = WatchChannel()
        channel.unsubscribe = store.observe(record.id) { channel.offer($0) }
        store.update(record.id) { $0.state = TransferStates.running }
        store.update(record.id) { $0.state = TransferStates.succeeded }
        let next = expectation(description: "watch")
        channel.next { status, payload in
            XCTAssertEqual(status, .success)
            XCTAssertEqual((try? WireMap.decode(payload))?["state"], .integer(Int64(TransferStates.succeeded)))
            next.fulfill()
        }
        wait(for: [next], timeout: 2)
        channel.close()
        let closed = expectation(description: "closed")
        channel.next { status, _ in
            XCTAssertEqual(status, .failure)
            closed.fulfill()
        }
        wait(for: [closed], timeout: 2)
    }

    func testTaskTagRoundTrip() {
        XCTAssertEqual(TaskTag.parse(TaskTag(id: "abc-123", step: 2, attempt: 3).description), TaskTag(id: "abc-123", step: 2, attempt: 3))
        XCTAssertNil(TaskTag.parse("garbage"))
    }

    func testStalledBackgroundTaskFallsBackOnlyWhenItShouldBeMoving() {
        XCTAssertTrue(TransferEngine.isStalled(running: true, bytes: 0, hasResponse: false, sawCallback: false, online: true, appActive: true))
        // Progress of any kind means the daemon took the task.
        XCTAssertFalse(TransferEngine.isStalled(running: true, bytes: 1, hasResponse: false, sawCallback: false, online: true, appActive: true))
        XCTAssertFalse(TransferEngine.isStalled(running: true, bytes: 0, hasResponse: true, sawCallback: false, online: true, appActive: true))
        XCTAssertFalse(TransferEngine.isStalled(running: true, bytes: 0, hasResponse: false, sawCallback: true, online: true, appActive: true))
        // Offline or suspended apps legitimately wait on the background session.
        XCTAssertFalse(TransferEngine.isStalled(running: true, bytes: 0, hasResponse: false, sawCallback: false, online: false, appActive: true))
        XCTAssertFalse(TransferEngine.isStalled(running: true, bytes: 0, hasResponse: false, sawCallback: false, online: true, appActive: false))
        XCTAssertFalse(TransferEngine.isStalled(running: false, bytes: 0, hasResponse: false, sawCallback: false, online: true, appActive: true))
    }

    func testBackgroundServiceFailuresAreToldApartFromRequestFailures() {
        XCTAssertTrue(TransferEngine.isBackgroundServiceFailure(URLError(.backgroundSessionWasDisconnected), cancelledByApp: false))
        XCTAssertTrue(TransferEngine.isBackgroundServiceFailure(URLError(.backgroundSessionInUseByAnotherProcess), cancelledByApp: false))
        XCTAssertTrue(TransferEngine.isBackgroundServiceFailure(URLError(.backgroundSessionRequiresSharedContainer), cancelledByApp: false))
        // An invalidated session cancels its tasks; only an app cancel is a real cancel.
        XCTAssertTrue(TransferEngine.isBackgroundServiceFailure(URLError(.cancelled), cancelledByApp: false))
        XCTAssertFalse(TransferEngine.isBackgroundServiceFailure(URLError(.cancelled), cancelledByApp: true))
        XCTAssertFalse(TransferEngine.isBackgroundServiceFailure(URLError(.timedOut), cancelledByApp: false))
        XCTAssertFalse(TransferEngine.isBackgroundServiceFailure(URLError(.notConnectedToInternet), cancelledByApp: false))
        XCTAssertFalse(TransferEngine.isBackgroundServiceFailure(nil, cancelledByApp: false))
    }

    func testTaskKeysDoNotCollideAcrossSessions() {
        let background = TransferEngine.shared.session
        let foreground = TransferEngine.shared.foregroundSession
        XCTAssertFalse(background === foreground)
        // Background sessions only take upload/download tasks.
        let a = background.downloadTask(with: URL(string: "https://a.example/x")!)
        let b = foreground.downloadTask(with: URL(string: "https://a.example/x")!)
        defer { a.cancel(); b.cancel() }
        XCTAssertNotEqual(TaskKey(background, a), TaskKey(foreground, b))
        XCTAssertEqual(TaskKey(foreground, b), TaskKey(foreground, b))
        // A rerouted task loses its tag, so its cancellation never reaches finishStep.
        b.taskDescription = nil
        XCTAssertNil(TaskTag.parse(b.taskDescription))
    }

    func testFallbackIsReportedOnTheWatchedRecord() {
        let store = TransferStore.shared
        let record = TransferRecord(id: "fallback-\(UUID().uuidString.prefix(8))", kind: 2)
        store.put(record)
        defer { store.remove(record.id) }
        let channel = WatchChannel()
        channel.unsubscribe = store.observe(record.id) { channel.offer($0) }
        store.update(record.id) {
            $0.state = TransferStates.retrying
            $0.message = TransferEngine.fallbackMessage
        }
        let next = expectation(description: "fallback event")
        channel.next { status, payload in
            XCTAssertEqual(status, .success)
            let map = try? WireMap.decode(payload)
            XCTAssertEqual(map?["state"], .integer(Int64(TransferStates.retrying)))
            XCTAssertEqual(map?["message"], .text(TransferEngine.fallbackMessage))
            next.fulfill()
        }
        wait(for: [next], timeout: 2)
        channel.close()
    }

    func testModuleRejectsLegacyAndUnknownRequests() {
        let module = BackgroundTransferModule()
        let legacy = expectation(description: "legacy")
        module.invoke(method: "enqueue", payload: (try? WireMap.encode(["kind": .integer(1)])) ?? Data()) { status, _ in
            XCTAssertEqual(status, .failure)
            legacy.fulfill()
        }
        let missing = expectation(description: "missing file")
        let spec = #"{"kind":2,"steps":[{"method":3,"url":"https://a.example/u","body":{"type":"file","path":"nope/missing.bin","mimeType":"application/octet-stream"}}]}"#
        module.invoke(method: "enqueue", payload: (try? WireMap.encode(["spec": .text(spec)])) ?? Data()) { status, payload in
            XCTAssertEqual(status, .failure)
            XCTAssertTrue(String(decoding: payload, as: UTF8.self).contains("does not exist"))
            missing.fulfill()
        }
        wait(for: [legacy, missing], timeout: 5)
    }

    func testExpiredSignedUrlRewindsOnceToTheStepThatSignedIt() throws {
        let spec = try TransferSpec.parse(#"""
        {"version":1,"kind":2,"steps":[
         {"name":"sign0","method":2,"url":"https://api.example.com/sign","body":{"type":"json","value":{"n":0}}},
         {"method":3,"url":"{{steps.sign0.data.upload_url}}","headersFrom":"steps.sign0.data.headers",
          "body":{"type":"file","path":"media/a.jpg","mimeType":"image/jpeg"}},
         {"name":"sign1","method":2,"url":"https://api.example.com/sign","body":{"type":"json","value":{"n":1}}},
         {"method":3,"url":"{{steps.sign1.data.upload_url}}","body":{"type":"file","path":"media/b.jpg","mimeType":"image/jpeg"}},
         {"method":2,"url":"https://api.example.com/posts","body":{"type":"json","value":{"key":"{{steps.sign1.data.key}}"}}},
         {"method":2,"url":"https://api.example.com/after","body":{"type":"json","value":{"id":"{{response.id}}"}}},
         {"method":3,"url":"{{response.next}}"}]}
        """#)
        let steps = spec.steps
        XCTAssertEqual(TransferRefresh.rewindTo(steps: steps, failed: 1, statusCode: 403, refreshed: []), 0)
        XCTAssertEqual(TransferRefresh.rewindTo(steps: steps, failed: 3, statusCode: 401, refreshed: []), 2)
        XCTAssertNil(TransferRefresh.rewindTo(steps: steps, failed: 3, statusCode: 403, refreshed: [2]))
        XCTAssertEqual(TransferRefresh.rewindTo(steps: steps, failed: 3, statusCode: 400, refreshed: []), 2)
        XCTAssertNil(TransferRefresh.rewindTo(steps: steps, failed: 3, statusCode: 404, refreshed: []))
        XCTAssertNil(TransferRefresh.rewindTo(steps: steps, failed: 4, statusCode: 403, refreshed: []))
        XCTAssertNil(TransferRefresh.rewindTo(steps: steps, failed: 6, statusCode: 403, refreshed: []))
    }

    func testFailureNotificationShowsOnlyTheAppTexts() {
        let spec = NotificationSpec(title: "Zé Chat", text: nil, progress: false, completed: "Enviado", failed: "Não foi possível enviar", failedText: "Toque para tentar de novo")
        XCTAssertEqual(TransferEngine.notificationBody(spec, success: false), "Não foi possível enviar\nToque para tentar de novo")
        XCTAssertEqual(TransferEngine.notificationBody(spec, success: true), "Enviado")
        let bare = NotificationSpec(title: "Zé Chat", text: nil, progress: false, completed: nil, failed: "Falhou")
        XCTAssertEqual(TransferEngine.notificationBody(bare, success: false), "Falhou")
        XCTAssertNil(TransferEngine.notificationBody(bare, success: true))
    }

    func testLiteralJsonPathsAreSentVerbatim() throws {
        let templates = TransferProgress(next: 1, last: #"{"id":7}"#, named: [:]).templates(id: "abc", tag: nil)
        let value: [String: Any] = ["caption": "{{response.id}} oi", "key": "{{response.id}}", "items": [["alt": "{{x}}", "key": "{{response.id}}"]]]
        let resolved = try XCTUnwrap(try templates.json(value, literal: ["caption", "items.*.alt"]) as? [String: Any])
        XCTAssertEqual(resolved["caption"] as? String, "{{response.id}} oi")
        XCTAssertEqual(resolved["key"] as? Int, 7)
        let item = try XCTUnwrap((resolved["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["alt"] as? String, "{{x}}")
        XCTAssertEqual(item["key"] as? Int, 7)
        XCTAssertThrowsError(try TransferSpec.parse(#"{"version":1,"kind":3,"steps":[{"method":2,"url":"https://a.b/x","body":{"type":"json","value":{},"literal":["a..b"]}}]}"#))
    }

    // MARK: response body at rest (board #1240)

    private final class MemoryResponses: ResponseBodies {
        var bodies: [String: String] = [:]
        var reads = 0
        var writes = 0
        var failWrites = false

        func read(_ id: String) throws -> String? {
            reads += 1
            return bodies[id]
        }

        func write(_ id: String, _ body: String) throws {
            if failWrites { throw TransferError("Keychain unavailable") }
            writes += 1
            bodies[id] = body
        }

        func delete(_ id: String) { bodies[id] = nil }
    }

    private static let leak = #"{"token":"LEAK-123"}"#

    private func isolatedDefaults() -> UserDefaults {
        let name = "bt-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func storedRecord(_ defaults: UserDefaults, _ id: String) -> String {
        let data = defaults.dictionary(forKey: "dev.pam.background-transfer.v3")?[id] as? Data
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    func testTheResponseBodyIsNeverWrittenToUserDefaults() {
        let defaults = isolatedDefaults()
        let responses = MemoryResponses()
        let store = TransferStore(defaults: defaults, responses: responses)
        store.put(TransferRecord(id: "transfer-0001", kind: 2))
        store.update("transfer-0001") {
            $0.state = TransferStates.succeeded
            $0.statusCode = 201
            $0.responseBody = Self.leak
        }
        let stored = storedRecord(defaults, "transfer-0001")
        XCTAssertFalse(stored.contains("LEAK-123"), stored)
        XCTAssertFalse(stored.contains("responseBody"), stored)
        XCTAssertTrue(stored.contains("201"), stored)
        XCTAssertEqual(responses.bodies["transfer-0001"], Self.leak)
        XCTAssertEqual(store.get("transfer-0001")?.responseBody, Self.leak)
        XCTAssertEqual(store.get("transfer-0001")?.json["responseBody"] as? String, Self.leak)
    }

    func testARestartedStoreReadsTheBodyOnlyWhenTheRecordIsAskedFor() {
        let defaults = isolatedDefaults()
        let responses = MemoryResponses()
        let first = TransferStore(defaults: defaults, responses: responses)
        first.put(TransferRecord(id: "transfer-0001", kind: 2, tag: "chat"))
        first.update("transfer-0001") {
            $0.state = TransferStates.failed
            $0.responseBody = Self.leak
        }
        first.put(TransferRecord(id: "transfer-0002", kind: 2, tag: "chat"))
        responses.reads = 0
        let writes = responses.writes

        let restarted = TransferStore(defaults: defaults, responses: responses)
        XCTAssertEqual(responses.reads, 0)
        XCTAssertEqual(Set(restarted.unfinishedIDs()), ["transfer-0002"])
        XCTAssertEqual(restarted.finished(before: .max), ["transfer-0001"])
        XCTAssertEqual(responses.reads, 0)
        XCTAssertEqual(restarted.update("transfer-0001") { $0.message = "seen" }?.responseBody, Self.leak)
        XCTAssertEqual(restarted.get("transfer-0001")?.responseBody, Self.leak)
        XCTAssertEqual(responses.reads, 1)
        XCTAssertEqual(responses.writes, writes)
        let listed = Dictionary(uniqueKeysWithValues: restarted.all(tag: "chat").map { ($0.id, $0.responseBody) })
        XCTAssertEqual(listed, ["transfer-0001": Self.leak, "transfer-0002": ""])
    }

    func testAPlainTextBodyFromAnOlderVersionMovesToTheSealedStore() throws {
        let defaults = isolatedDefaults()
        let responses = MemoryResponses()
        // The 0.5.0 record: synthesized Codable with every property, the body included.
        let legacy = try JSONSerialization.data(withJSONObject: [
            "id": "transfer-0001", "kind": 2, "state": TransferStates.succeeded, "stage": TransferStages.done, "step": 1, "steps": 1,
            "transferred": 0, "total": 0, "attempt": 0, "message": "", "statusCode": 200, "responseBody": Self.leak,
            "createdAt": 1, "updatedAt": 1,
        ] as [String: Any])
        defaults.set(["transfer-0001": legacy], forKey: "dev.pam.background-transfer.v3")
        XCTAssertTrue(storedRecord(defaults, "transfer-0001").contains("LEAK-123"))

        let store = TransferStore(defaults: defaults, responses: responses)
        XCTAssertFalse(storedRecord(defaults, "transfer-0001").contains("LEAK-123"))
        XCTAssertEqual(responses.bodies["transfer-0001"], Self.leak)
        XCTAssertEqual(store.get("transfer-0001")?.responseBody, Self.leak)
        XCTAssertEqual(store.get("transfer-0001")?.statusCode, 200)
    }

    func testProgressKeepsTheBodyRetryClearsItAndRemoveDeletesIt() {
        let responses = MemoryResponses()
        let store = TransferStore(defaults: isolatedDefaults(), responses: responses)
        store.put(TransferRecord(id: "transfer-0001", kind: 2))
        store.update("transfer-0001") {
            $0.state = TransferStates.retrying
            $0.responseBody = Self.leak
        }
        let writes = responses.writes
        store.update("transfer-0001") { $0.state = TransferStates.running }
        store.progress("transfer-0001", transferred: 10, total: 100)
        XCTAssertEqual(responses.writes, writes)
        store.update("transfer-0001") {
            $0.state = TransferStates.queued
            $0.responseBody = ""
        }
        XCTAssertNil(responses.bodies["transfer-0001"])
        store.update("transfer-0001") { $0.responseBody = Self.leak }
        store.remove("transfer-0001")
        XCTAssertNil(responses.bodies["transfer-0001"])
        XCTAssertNil(store.get("transfer-0001"))
    }

    func testABodyThatCannotBeSealedStaysInMemoryOnly() {
        let defaults = isolatedDefaults()
        let responses = MemoryResponses()
        responses.failWrites = true
        let store = TransferStore(defaults: defaults, responses: responses)
        store.put(TransferRecord(id: "transfer-0001", kind: 2))
        store.update("transfer-0001") { $0.responseBody = Self.leak }
        XCTAssertFalse(storedRecord(defaults, "transfer-0001").contains("LEAK-123"))
        XCTAssertEqual(store.get("transfer-0001")?.responseBody, Self.leak)
    }

    func testTheSealedResponseFileIsNotPlainTextAndSurvivesTheSuccessCleanup() throws {
        let id = "resp-\(UUID().uuidString.prefix(8))"
        defer { TransferFiles.delete(id) }
        try TransferFiles.writeSpec(id, "{}")
        let responses = TransferFiles.Responses()
        try responses.write(id, Self.leak)
        let file = try TransferPaths.workDirectory(id).appendingPathComponent("response.enc")
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("LEAK-123"))
        TransferFiles.deletePayload(id)
        XCTAssertFalse(TransferFiles.hasSpec(id))
        XCTAssertEqual(try responses.read(id), Self.leak)
        XCTAssertEqual(try TransferPaths.workDirectory(id).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        responses.delete(id)
        XCTAssertNil(try responses.read(id))
        XCTAssertNil(try TransferFiles.Responses().read("no-such-transfer"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: TransferPaths.workRoot.appendingPathComponent("no-such-transfer").path))
    }

    func testARedirectToAnotherOriginDropsTheStepCredentials() throws {
        let spec = try TransferSpec.parse(#"""
        {"version":1,"kind":2,"steps":[{"method":3,"url":"https://API.example.com/upload","headers":[
          {"name":"Authorization","prefix":"Bearer ","secret":{"vault":"session"}},
          {"name":"X-Api-Key","secret":{"vault":"key"}},
          {"name":"X-Signature","secret":{"value":"s"}},
          {"name":"X-Trace","value":"t"}]}]}
        """#)
        let secrets = TransferRedirects.secretHeaders(of: spec.steps[0])
        XCTAssertEqual(secrets, ["Authorization", "X-Api-Key", "X-Signature"])
        let original = URL(string: "https://API.example.com/upload")
        func hop(_ url: String) -> URLRequest {
            var request = URLRequest(url: URL(string: url)!)
            for (name, value) in ["Authorization": "Bearer v", "X-Api-Key": "k", "X-Signature": "s", "Cookie": "sid=1", "Proxy-Authorization": "p", "X-Trace": "t"] {
                request.setValue(value, forHTTPHeaderField: name)
            }
            return request
        }
        for url in ["https://api.example.com/other", "https://api.example.com:443/x?y=1"] {
            var read = false
            let followed = TransferRedirects.follow(hop(url), from: original) { read = true; return secrets }
            XCTAssertEqual(followed, hop(url), url)
            XCTAssertFalse(read, "same-origin hops do not read the spec")
        }
        for url in ["https://cdn.example.com/upload", "https://api.example.com:8443/upload"] {
            let followed = try XCTUnwrap(TransferRedirects.follow(hop(url), from: original) { secrets }, url)
            for name in ["Authorization", "X-Api-Key", "X-Signature", "Cookie", "Proxy-Authorization"] {
                XCTAssertNil(followed.value(forHTTPHeaderField: name), "\(url) \(name)")
            }
            XCTAssertEqual(followed.value(forHTTPHeaderField: "X-Trace"), "t")
            XCTAssertEqual(followed.url, URL(string: url))
        }
        XCTAssertNil(TransferRedirects.follow(hop("http://api.example.com/upload"), from: original) { secrets })
        XCTAssertNil(TransferRedirects.follow(hop("https://cdn.example.com/upload"), from: original) { nil })
        XCTAssertNotNil(TransferRedirects.follow(hop("https://cdn.example.com/upload"), from: nil) { secrets })
    }

    /// Background sessions follow redirects without the delegate, so a step with
    /// credentials that ended on another origin is reported instead of passed.
    func testACredentialStepThatEndedOnAnotherOriginIsReported() throws {
        func step(_ headers: String) throws -> StepSpec {
            try TransferSpec.parse(#"{"version":1,"kind":2,"steps":[{"method":3,"url":"https://api.example.com/upload","headers":["# + headers + #"]}]}"#).steps[0]
        }
        let original = URL(string: "https://API.example.com/upload")
        let secret = try step(#"{"name":"X-Api-Key","secret":{"vault":"key"}}"#)
        let plainAuthorization = try step(#"{"name":"authorization","value":"Basic eA=="}"#)
        let noCredentials = try step(#"{"name":"X-Trace","value":"t"}"#)
        for credentialStep in [secret, plainAuthorization] {
            XCTAssertEqual(TransferRedirects.escapedOrigin(of: credentialStep, from: original, to: URL(string: "https://cdn.example.com/x?a=1")), "https://cdn.example.com:443")
            XCTAssertEqual(TransferRedirects.escapedOrigin(of: credentialStep, from: original, to: URL(string: "https://api.example.com:8443/upload")), "https://api.example.com:8443")
            XCTAssertNil(TransferRedirects.escapedOrigin(of: credentialStep, from: original, to: URL(string: "https://api.example.com:443/other")))
            XCTAssertNil(TransferRedirects.escapedOrigin(of: credentialStep, from: original, to: original))
            XCTAssertNil(TransferRedirects.escapedOrigin(of: credentialStep, from: nil, to: URL(string: "https://cdn.example.com/x")))
        }
        XCTAssertNil(TransferRedirects.escapedOrigin(of: noCredentials, from: original, to: URL(string: "https://cdn.example.com/x")))
    }

    /// A download that a background redirect took off-origin with the step's
    /// credentials is not saved: the file already at `saveTo` stays as it was.
    func testADownloadThatEndedOnAnotherOriginWithCredentialsIsNotSaved() throws {
        func step(_ headers: String) throws -> StepSpec {
            try TransferSpec.parse(#"{"version":1,"kind":1,"steps":[{"method":1,"url":"https://api.example.com/file","saveTo":"files/report.pdf","headers":["# + headers + #"]}]}"#).steps[0]
        }
        let original = URL(string: "https://api.example.com/file")
        let elsewhere = URL(string: "https://cdn.example.com/signed?sig=1")
        let samePlace = URL(string: "https://api.example.com/file?v=2")
        let secret = try step(#"{"name":"X-Api-Key","secret":{"vault":"key"}}"#)
        let cookie = try step(#"{"name":"Cookie","value":"s=1"}"#)
        let noCredentials = try step(#"{"name":"X-Trace","value":"t"}"#)
        for credentialStep in [secret, cookie] {
            XCTAssertEqual(credentialStep.saveTo, "files/report.pdf")
            XCTAssertFalse(TransferRedirects.keepsDownload(of: credentialStep, background: true, from: original, to: elsewhere))
            XCTAssertTrue(TransferRedirects.keepsDownload(of: credentialStep, background: true, from: original, to: samePlace))
            XCTAssertTrue(TransferRedirects.keepsDownload(of: credentialStep, background: true, from: original, to: original))
            // Foreground sessions strip the credentials in `follow`, so the body is the right origin's.
            XCTAssertTrue(TransferRedirects.keepsDownload(of: credentialStep, background: false, from: original, to: elsewhere))
        }
        // Without credentials the step keeps following redirects to a signed URL.
        XCTAssertTrue(TransferRedirects.keepsDownload(of: noCredentials, background: true, from: original, to: elsewhere))
    }
}
