import Foundation
import PowerSync
import PowerSyncDevTools
import Testing

#if os(watchOS) && !targetEnvironment(simulator)
// An Apple Watch blocks the low-level networking that the server needs, so DevTools are compiled out.
@Suite("DevTools server")
struct DevToolsServerTests {
    @Test func isNotAvailable() async throws {
        let database = PowerSyncDatabase(schema: Schema(tables: []), dbFilename: ":memory:")
        #expect(try await PowerSyncDevTools.start(database: database) == nil)
    }
}
#else
@Suite("DevTools server")
struct DevToolsServerTests {
    private func openDatabase() -> PowerSyncDatabaseProtocol {
        PowerSyncDatabase(
            schema: Schema(tables: [Table(name: "todos", columns: [.text("description"), .integer("done")])]),
            dbFilename: ":memory:"
        )
    }

    private func request(
        _ devTools: PowerSyncDevTools,
        _ path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        token: String? = nil,
        origin: String? = nil
    ) async throws -> (Int, Data) {
        let base = devTools.mcpURL.deletingLastPathComponent()
        var request = URLRequest(url: URL(string: path, relativeTo: base)!)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as! HTTPURLResponse).statusCode, data)
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    @Test func servesThePageAndHostInfo() async throws {
        let devTools = try #require(try await PowerSyncDevTools.start(database: openDatabase()))
        defer { Task { await devTools.stop() } }

        let (pageStatus, page) = try await request(devTools, "/")
        #expect(pageStatus == 200)
        let html = String(decoding: page, as: UTF8.self)
        #expect(html.contains("<div id=\"app\">"))
        #expect(html.contains("src=\"https://powersync-ja.github.io/powersync-js/devtools/v1/assets/devtools.js\""))
        #expect(html.contains("href=\"https://powersync-ja.github.io/powersync-js/devtools/v1/assets/devtools.css\""))

        let (missingStatus, _) = try await request(devTools, "assets/devtools.js")
        #expect(missingStatus == 404)

        let (hostStatus, host) = try await request(devTools, "__powersync/host.json")
        #expect(hostStatus == 200)
        #expect(try json(host)["sdk"] as? String == "swift")
    }

    @Test func loadsThePageFromAnotherHost() async throws {
        let devTools = try #require(
            try await PowerSyncDevTools.start(
                database: openDatabase(),
                pageBaseURL: URL(string: "http://127.0.0.1:8790")!
            )
        )
        defer { Task { await devTools.stop() } }

        let (_, page) = try await request(devTools, "/")
        #expect(String(decoding: page, as: UTF8.self).contains("src=\"http://127.0.0.1:8790/assets/devtools.js\""))
    }

    @Test func rejectsOtherWebsites() async throws {
        let devTools = try #require(try await PowerSyncDevTools.start(database: openDatabase()))
        defer { Task { await devTools.stop() } }

        let (foreignStatus, _) = try await request(devTools, "__powersync/host.json", origin: "https://example.com")
        #expect(foreignStatus == 403)
        let (localStatus, _) = try await request(devTools, "__powersync/host.json", origin: "http://127.0.0.1:1234")
        #expect(localStatus == 200)
    }

    @Test func replaysTheLast64LogLines() async throws {
        let logger = DefaultLogger(minSeverity: .debug, writers: [])
        let database = PowerSyncDatabase(
            schema: Schema(tables: [Table(name: "todos", columns: [.text("description")])]),
            dbFilename: ":memory:",
            logger: logger
        )
        let devTools = try #require(try await PowerSyncDevTools.start(database: database))
        defer { Task { await devTools.stop() } }

        for line in 1...70 { logger.info("line \(line)", tag: "test") }
        try await Task.sleep(nanoseconds: 200_000_000)

        // A new page gets the last 64 lines in one event, with the sequence of the last line as its id.
        let (firstId, firstLines) = try await firstLogEvent(devTools, lastEventId: nil)
        // The SDK logs too (for example when it opens a connection), so only the bounds are checked.
        #expect(firstLines.count == 64)
        #expect(firstLines.contains("[test] line 70"))
        #expect(!firstLines.contains("[test] line 1"))

        // A page that reconnects only gets the lines it missed.
        logger.info("line 71", tag: "test")
        try await Task.sleep(nanoseconds: 200_000_000)
        let (_, missedLines) = try await firstLogEvent(devTools, lastEventId: firstId)
        #expect(missedLines.contains("[test] line 71"))
        #expect(!missedLines.contains("[test] line 70"))
    }

    /// Opens the event stream and returns the first log event: its id and its messages.
    private func firstLogEvent(_ devTools: PowerSyncDevTools, lastEventId: String?) async throws -> (String?, [String]) {
        let base = devTools.mcpURL.deletingLastPathComponent()
        var request = URLRequest(url: URL(string: "__powersync/events?token=\(devTools.token)", relativeTo: base)!)
        if let lastEventId { request.setValue(lastEventId, forHTTPHeaderField: "Last-Event-ID") }
        let (bytes, _) = try await URLSession.shared.bytes(for: request)
        var eventId: String?
        for try await line in bytes.lines {
            if line.hasPrefix("id: ") { eventId = String(line.dropFirst(4)) }
            guard line.hasPrefix("data: "), line.contains("\"newLogs\"") else { continue }
            let event = try json(Data(line.dropFirst(6).utf8))
            let messages = (event["payload"] as! [[String: Any]]).map { $0["message"] as! String }
            return (eventId, messages)
        }
        return (nil, [])
    }

    @Test func usesAFixedToken() async throws {
        let devTools = try #require(
            try await PowerSyncDevTools.start(database: openDatabase(), token: "fixedToken0123456789")
        )
        defer { Task { await devTools.stop() } }

        #expect(devTools.token == "fixedToken0123456789")
        #expect(devTools.url.absoluteString.hasSuffix("#token=fixedToken0123456789"))
        let (status, _) = try await request(
            devTools, "__powersync/rpc", method: "POST", body: ["method": "getSchema"], token: "fixedToken0123456789"
        )
        #expect(status == 200)
    }

    @Test(arguments: ["shorttoken", "has spaces in the token", "has-dash-0123456789", "hasénonascii0123456789"])
    func rejectsUnsafeTokens(_ token: String) async throws {
        await #expect(throws: PowerSyncDevToolsError.self) {
            _ = try await PowerSyncDevTools.start(database: openDatabase(), token: token)
        }
    }

    @Test func stopsWhenReleased() async throws {
        var devTools = try #require(try await PowerSyncDevTools.start(database: openDatabase()))
        let hostURL = URL(string: "__powersync/host.json", relativeTo: devTools.mcpURL.deletingLastPathComponent())!
        let (_, response) = try await URLSession.shared.data(from: hostURL)
        #expect((response as! HTTPURLResponse).statusCode == 200)

        devTools = try #require(try await PowerSyncDevTools.start(database: openDatabase()))
        // The released server closes its port, so requests are refused. Closing is asynchronous, so
        // retry for a while. Without the deinit, the port stays open and requests only time out.
        var refused = false
        let deadline = Date().addingTimeInterval(15)
        while !refused && Date() < deadline {
            var closedRequest = URLRequest(url: hostURL)
            closedRequest.timeoutInterval = 1
            do {
                _ = try await URLSession.shared.data(for: closedRequest)
                Issue.record("The released server still answered")
                break
            } catch let error as URLError where error.code == .cannotConnectToHost {
                refused = true
            } catch {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        #expect(refused)
        await devTools.stop()
    }

    @Test func rejectsRequestsWithoutTheToken() async throws {
        let devTools = try #require(try await PowerSyncDevTools.start(database: openDatabase()))
        defer { Task { await devTools.stop() } }

        let (status, _) = try await request(devTools, "__powersync/rpc", method: "POST", body: ["method": "getSchema"])
        #expect(status == 401)
        let (mcpStatus, _) = try await request(devTools, "__mcp", method: "POST", body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], token: "wrong")
        #expect(mcpStatus == 401)
    }

    @Test func runsReadsAndWritesOverRpc() async throws {
        let devTools = try #require(try await PowerSyncDevTools.start(database: openDatabase()))
        defer { Task { await devTools.stop() } }

        func runQuery(_ sql: String) async throws -> [String: Any] {
            let (_, data) = try await request(
                devTools, "__powersync/rpc", method: "POST",
                body: ["method": "runQuery", "params": ["sql": sql]], token: devTools.token
            )
            return try json(data)
        }

        _ = try await runQuery("INSERT INTO todos (id, description, done) VALUES (uuid(), 'from devtools', 0)")
        let response = try await runQuery("SELECT description, done, x'0102' AS blob, NULL AS empty FROM todos")
        let result = response["result"] as! [String: Any]
        #expect(result["columns"] as? [String] == ["description", "done", "blob", "empty"])
        let row = (result["rows"] as! [[Any]])[0]
        #expect(row[0] as? String == "from devtools")
        #expect(row[1] as? Int == 0)
        #expect((row[2] as? [String: String])?["binary"] == "AQI=")
        #expect(row[3] is NSNull)

        let crud = try await runQuery("SELECT count(*) AS n FROM ps_crud")["result"] as! [String: Any]
        #expect((crud["rows"] as! [[Any]])[0][0] as? Int == 1)

        let (_, schemaData) = try await request(
            devTools, "__powersync/rpc", method: "POST", body: ["method": "getSchema"], token: devTools.token
        )
        let tables = (try json(schemaData)["result"] as! [String: Any])["tables"] as! [[String: Any]]
        #expect(tables.first?["name"] as? String == "todos")
    }

    @Test func servesTheSixToolsOverMcp() async throws {
        let devTools = try #require(try await PowerSyncDevTools.start(database: openDatabase()))
        defer { Task { await devTools.stop() } }

        let (_, initData) = try await request(
            devTools, "__mcp", method: "POST",
            body: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]],
            token: devTools.token
        )
        #expect((try json(initData)["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")

        let (_, listData) = try await request(
            devTools, "__mcp", method: "POST", body: ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], token: devTools.token
        )
        let tools = ((try json(listData)["result"] as! [String: Any])["tools"] as! [[String: Any]]).map { $0["name"] as! String }
        #expect(tools == ["powersync_query", "powersync_schema", "powersync_info", "powersync_status", "powersync_upload-queue", "powersync_action"])

        let (_, callData) = try await request(
            devTools, "__mcp", method: "POST",
            body: ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "powersync_query", "arguments": ["sql": "SELECT 1 + 1 AS two"]]],
            token: devTools.token
        )
        let content = ((try json(callData)["result"] as! [String: Any])["content"] as! [[String: Any]])[0]["text"] as! String
        #expect(content.contains("\"two\""))
        #expect(content.contains("[[2]]"))
    }
}
#endif
