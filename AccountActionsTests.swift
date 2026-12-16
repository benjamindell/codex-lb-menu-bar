import Foundation

private final class MockAccountProtocol: URLProtocol {
    @MainActor static var handle: ((URLRequest) async -> (Int, Data))!
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task { @MainActor in
            let (status, data) = await Self.handle(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@main enum AccountActionsTests {
    private static func testWeeklyCapacity() throws {
        func remaining(_ accounts: [String]) throws -> Double? {
            let rows = accounts.enumerated().map { index, fields in
                """
                {"accountId":"\(index)","email":"test@example.invalid","displayName":"Test",
                "routingPolicy":"normal",\(fields)}
                """
            }
            let data = Data("{\"accounts\":[\(rows.joined(separator: ","))]}".utf8)
            return try JSONDecoder().decode(DashboardOverview.self, from: data).weeklyRemainingPercent
        }

        let lite = """
        "planType":"prolite","status":"active","windowMinutesSecondary":10080,"usage":{"secondaryRemainingPercent":48}
        """
        let maxPlan = """
        "planType":"promax","status":"active","usage":{"secondaryRemainingPercent":90}
        """
        let plus = """
        "planType":"plus","status":"active","windowMinutesPrimary":300,"windowMinutesSecondary":10080,
        "usage":{"primaryRemainingPercent":100,"secondaryRemainingPercent":0}
        """
        let blended = try remaining([lite, maxPlan, plus])
        assert(blended == (48.0 * 5 + 90.0 * 25) / 31)
        assert(menuBarTitle(weeklyRemaining: blended) == "80%")
        let exhausted = try remaining([plus])
        assert(exhausted == 0)

        let missing = try remaining([
            #""planType":"plus","status":"active","usage":{"primaryRemainingPercent":100,"monthlyRemainingPercent":90}"#,
            #""planType":"pro","status":"active","windowMinutesSecondary":300,"usage":{"secondaryRemainingPercent":80}"#,
            #""planType":"promax","status":"paused","usage":{"secondaryRemainingPercent":75}"#
        ])
        assert(missing == nil)

        let limited = try remaining([
            #""planType":"plus","status":"rate_limited","usage":{"primaryRemainingPercent":0,"secondaryRemainingPercent":60}"#,
            #""planType":"prolite","status":"quota_exceeded","usage":{"secondaryRemainingPercent":0}"#,
            #""planType":"pro","status":"active","usage":{"primaryRemainingPercent":100}"#
        ])
        assert(limited == 10)

        let weeklyPrimary = try remaining([
            #""planType":"pro","status":"active","windowMinutesPrimary":10080,"usage":{"primaryRemainingPercent":53}"#
        ])
        assert(weeklyPrimary == 53)
    }

    @MainActor static func main() async throws {
        try testWeeklyCapacity()
        let suite = "AccountActionsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.baseURLString = "https://account-actions-test.invalid"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockAccountProtocol.self]

        var status = "active"
        var mutationPaths: [String] = []
        var failMutation = false
        var holdMutation = false
        var creditReads = 0
        var pending: CheckedContinuation<Void, Never>?
        func overviewData() -> Data {
            Data("""
            {"accounts":[{"accountId":"test-account","email":"test@example.invalid","displayName":"Test",
            "planType":"pro","routingPolicy":"normal","status":"\(status)","availableResetCredits":\(status == "paused" ? 0 : 2)}]}
            """.utf8)
        }
        MockAccountProtocol.handle = { request in
            let path = request.url!.path
            if path == "/api/dashboard-auth/session" {
                return (200, Data("""
                {"authenticated":true,"passwordRequired":false,"totpRequiredOnLogin":false,
                "guestAccessEnabled":false,"guestPasswordRequired":false,"role":"admin"}
                """.utf8))
            }
            if path == "/api/dashboard/overview" { return (200, overviewData()) }
            if path == "/api/accounts/test-account/rate-limit-reset-credits" {
                assert(request.httpMethod == "GET")
                creditReads += 1
                return (200, Data("{\"availableCount\":0,\"credits\":[]}".utf8))
            }
            assert(request.httpMethod == "POST" && request.httpBody == nil)
            assert(path == "/api/accounts/test-account/pause" || path == "/api/accounts/test-account/reactivate")
            mutationPaths.append(path)
            if holdMutation { await withCheckedContinuation { pending = $0 } }
            if failMutation { return (403, Data("Write access required".utf8)) }
            status = path.hasSuffix("/pause") ? "paused" : "active"
            return (200, Data("{\"status\":\"\(status == "paused" ? "paused" : "reactivated")\"}".utf8))
        }
        let model = StatusViewModel(settings: settings, sessionConfiguration: configuration)
        model.overview = try JSONDecoder().decode(DashboardOverview.self, from: overviewData())
        let active = model.overview!.accounts[0]
        let resetStore = model.resetStore(for: active)
        await resetStore.load()
        assert(resetStore.snapshot?.availableCount == 0)

        holdMutation = true
        let pause = Task { await model.changeAccountState(active, action: .pause) }
        for _ in 0..<1_000 {
            if pending != nil { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        precondition(pending != nil, "The mocked pause request must start: \(model.accountActionErrors)")
        assert(model.changingAccountIDs.contains(active.id))
        await model.changeAccountState(active, action: .pause)
        assert(mutationPaths.count == 1, "Duplicate clicks must not send another mutation")
        pending?.resume()
        holdMutation = false
        await pause.value
        assert(model.changingAccountIDs.isEmpty)
        assert(model.overview?.accounts.first?.status == "paused", "Refresh must reflect the confirmed pause")
        assert(model.accountActionErrors.isEmpty)
        assert(resetStore.snapshot == nil, "Pause must discard stale reset details")
        assert(model.overview!.accounts[0].availableResetCredits == 0, "Reproduce the server's paused zero")
        assert(resetStore.availability.count == 2, "Paused zero must not replace the known inventory")
        let readsBeforePaused = creditReads
        await resetStore.load()
        assert(creditReads == readsBeforePaused, "Do not read unavailable credits while paused")
        let previousRefresh = model.lastRefreshedAt
        model.refresh()
        for _ in 0..<1_000 {
            if model.lastRefreshedAt != previousRefresh && !model.isRefreshing { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        assert(model.lastRefreshedAt != previousRefresh, "The paused overview refresh must finish")
        assert(resetStore.availability.count == 2, "Repeated paused refreshes must retain the count")

        await model.changeAccountState(active, action: .pause)
        assert(mutationPaths.count == 1, "A stale menu action must not mutate a changed account")
        let paused = model.overview!.accounts[0]
        failMutation = true
        await model.changeAccountState(paused, action: .resume)
        assert(model.overview?.accounts.first?.status == "paused", "Failure must preserve confirmed status")
        assert(model.accountActionErrors[active.id]?.contains("403") == true)
        assert(model.changingAccountIDs.isEmpty, "Failure must release the busy state")

        failMutation = false
        await model.changeAccountState(paused, action: .resume)
        assert(model.overview?.accounts.first?.status == "active")
        assert(model.accountActionErrors.isEmpty)
        await resetStore.load()
        assert(resetStore.snapshot?.availableCount == 0)
        model.refresh()
        for _ in 0..<1_000 {
            if resetStore.snapshot == nil { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        assert(resetStore.snapshot == nil, "An unchanged overview count of two must invalidate cached zero")
        assert(mutationPaths == ["/api/accounts/test-account/pause", "/api/accounts/test-account/reactivate", "/api/accounts/test-account/reactivate"])
        print("Account action tests passed (mocked HTTP; no live accounts changed)")
    }
}
