import Foundation
import PowerSync

/// Errors from ``PowerSyncDevTools/start(database:port:token:pageBaseURL:)``.
public enum PowerSyncDevToolsError: Error, CustomStringConvertible {
    /// The token is shorter than 16 characters, or has characters other than ASCII letters and digits.
    case invalidToken

    public var description: String {
        switch self {
        case .invalidToken:
            "The DevTools token needs at least 16 letters and digits."
        }
    }
}

/// PowerSync DevTools for a running app: a small server on the device's loopback interface that
/// serves the DevTools page and MCP tools for coding agents.
///
/// The server serves a short HTML page that loads the page's script and stylesheet from
/// ``defaultPageBaseURL``, the hosted build of `@powersync/diagnostics-ui`. The page has the
/// server's own origin, so browsers neither block its calls to the app nor ask for permission.
///
/// ```swift
/// let devTools = try await PowerSyncDevTools.start(database: db)
/// ```
///
/// The server exists in debug builds only. In a release build of the app this library compiles
/// without it, and `start` returns `nil`.
///
/// The page and MCP endpoint are reachable from the same machine only: the Mac for a simulator or a
/// macOS app. The printed URL carries a token that every request must present: random, unless the
/// app passes its own.
public final class PowerSyncDevTools: Sendable {
    /// The hosted DevTools page for protocol version 1.
    public static let defaultPageBaseURL = URL(string: "https://powersync-ja.github.io/powersync-js/devtools/v1/")!

    /// The DevTools page, including the token.
    public let url: URL
    /// The MCP endpoint. Send the token as `Authorization: Bearer <token>`.
    public let mcpURL: URL
    public let token: String

    #if POWERSYNC_DEVTOOLS && canImport(Network) && (!os(watchOS) || targetEnvironment(simulator))
    private let server: HTTPServer
    private let agent: DevToolsAgent

    private init(url: URL, mcpURL: URL, token: String, server: HTTPServer, agent: DevToolsAgent) {
        self.url = url
        self.mcpURL = mcpURL
        self.token = token
        self.server = server
        self.agent = agent
    }
    /// Stops the server when the app releases this object.
    deinit {
        server.stop()
        Task { [agent] in await agent.stop() }
    }
    #else
    // Never called: `start` returns nil when the server is compiled out.
    private init() {
        url = URL(fileURLWithPath: "/")
        mcpURL = url
        token = ""
    }
    #endif

    /// Starts DevTools for `database` and prints the page URL. `port` 0 picks a free port.
    ///
    /// `token` is the secret that every request must send. By default it is random and changes on
    /// every start. Pass a fixed token, for example from an environment variable of your Xcode
    /// scheme, to keep a coding agent's MCP configuration working across restarts. It must have at
    /// least 16 letters and digits.
    ///
    /// `pageBaseURL` is where the page's `assets/devtools.js` and `assets/devtools.css` are hosted.
    /// Change it only to test another build of the page.
    ///
    /// Returns `nil` in release builds, and on an Apple Watch, which blocks the network listener that
    /// the server needs. The watchOS simulator allows it, so DevTools work there.
    public static func start(
        database: any PowerSyncDatabaseProtocol,
        port: UInt16 = 0,
        token: String? = nil,
        pageBaseURL: URL = defaultPageBaseURL
    ) async throws -> PowerSyncDevTools? {
        #if POWERSYNC_DEVTOOLS && canImport(Network) && (!os(watchOS) || targetEnvironment(simulator))
        if let token, !isValidToken(token) { throw PowerSyncDevToolsError.invalidToken }
        let token = token ?? randomToken()
        let agent = DevToolsAgent(database: database)
        let router = Router(agent: agent, token: token, page: shellPage(pageBaseURL: pageBaseURL))
        let server = try HTTPServer(port: port) { request, responder in
            await router.handle(request, responder)
        }
        let boundPort = try await server.start()
        await agent.start()

        let base = "http://127.0.0.1:\(boundPort)"
        let devTools = PowerSyncDevTools(
            url: URL(string: "\(base)/#token=\(token)")!,
            mcpURL: URL(string: "\(base)/__mcp")!,
            token: token,
            server: server,
            agent: agent
        )
        print("PowerSync DevTools: \(devTools.url.absoluteString)")
        print("PowerSync DevTools MCP: \(devTools.mcpURL.absoluteString) (header Authorization: Bearer \(token))")
        return devTools
        #else
        return nil
        #endif
    }

    public func stop() async {
        #if POWERSYNC_DEVTOOLS && canImport(Network) && (!os(watchOS) || targetEnvironment(simulator))
        server.stop()
        await agent.stop()
        #endif
    }
}

#if POWERSYNC_DEVTOOLS && canImport(Network) && (!os(watchOS) || targetEnvironment(simulator))
/// The page the server serves at `/`: it loads the hosted script and stylesheet, and explains the
/// problem when they cannot be loaded, for example without internet access.
private func shellPage(pageBaseURL: URL) -> Data {
    // A quote would end the HTML attributes and the script string below.
    var base = pageBaseURL.absoluteString.replacingOccurrences(of: "'", with: "%27")
    if !base.hasSuffix("/") { base += "/" }
    let failure = "PowerSync DevTools could not load its page from \(base). DevTools needs internet access."
    return Data("""
    <!doctype html>
    <html lang="en">
      <head>
        <meta charset="UTF-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0" />
        <title>PowerSync DevTools</title>
        <link rel="icon" href="\(base)powersync-icon.svg" />
        <link rel="stylesheet" crossorigin href="\(base)assets/devtools.css" />
        <script type="module" crossorigin src="\(base)assets/devtools.js" onerror="document.body.textContent = '\(failure)'"></script>
      </head>
      <body style="margin: 0">
        <div id="app"></div>
      </body>
    </html>
    """.utf8)
}

/// The token goes into the printed link and the event stream URL unchanged, so it must be URL-safe.
private func isValidToken(_ token: String) -> Bool {
    token.count >= 16 && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
}

private func randomToken() -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
}

/// Maps requests to the page files, the DevTools protocol and MCP.
private struct Router: Sendable {
    let agent: DevToolsAgent
    let token: String
    let page: Data

    func handle(_ request: HTTPRequest, _ responder: HTTPResponder) async {
        // Browsers send `Origin` on cross-origin requests; only loopback pages may call in.
        if let origin = request.header("origin"), !Self.isLoopback(origin) {
            responder.sendJSON(status: 403, .object(["error": .object(["message": "Forbidden origin"])]))
            return
        }

        switch (request.method, request.path) {
        case ("GET", "/__powersync/host.json"):
            responder.sendJSON(.object(["protocol": 1, "sdk": "swift"]))
        case ("POST", "/__powersync/rpc"):
            guard authorized(request) else { return unauthorized(responder) }
            await rpc(request, responder)
        case ("GET", "/__powersync/events"):
            guard authorized(request) else { return unauthorized(responder) }
            let ids = SubscriptionBox()
            let stream = responder.startEventStream { [agent] in
                Task { if let id = ids.id { await agent.unsubscribe(id) } }
            }
            ids.id = await agent.subscribe(stream, lastLogSequence: request.header("last-event-id").flatMap { Int($0) })
        case ("POST", "/__mcp"):
            guard authorized(request) else { return unauthorized(responder) }
            guard let message = JsonValue.parse(request.body) else {
                return responder.sendJSON(status: 400, .object(["error": "Invalid JSON"]))
            }
            if let reply = await MCPTools.handle(message, agent: agent) {
                responder.sendJSON(reply)
            } else {
                responder.send(status: 202, contentType: "application/json", body: Data())
            }
        case ("GET", "/"), ("GET", "/index.html"):
            responder.send(status: 200, contentType: "text/html; charset=utf-8", body: page)
        case ("GET", _):
            responder.send(status: 404, contentType: "text/plain", body: Data("Not found".utf8))
        default:
            responder.sendJSON(status: 405, .object(["error": "Method not allowed"]))
        }
    }

    private func rpc(_ request: HTTPRequest, _ responder: HTTPResponder) async {
        guard let message = JsonValue.parse(request.body), let method = message["method"]?.stringValue else {
            return responder.sendJSON(status: 400, .object(["error": .object(["message": "Invalid request"])]))
        }
        let params = message["params"]
        do {
            let result: JsonValue
            switch method {
            case "runQuery":
                guard let sql = params?["sql"]?.stringValue else { throw DevToolsError.badRequest("runQuery needs sql") }
                result = try await agent.runQuery(sql: sql, params: params?["params"]?.arrayValue ?? [])
            case "getSchema":
                result = await agent.getSchema()
            case "getInfo":
                // The page decodes the token to show the user id, as on the web.
                result = await agent.getInfo(includeToken: true)
            case "action":
                guard let action = params?["action"]?.stringValue else { throw DevToolsError.badRequest("action needs action") }
                try await agent.action(name: action, args: params?["args"])
                result = .null
            default:
                throw DevToolsError.badRequest("Unknown method: \(method)")
            }
            responder.sendJSON(.object(["result": result]))
        } catch {
            responder.sendJSON(.object(["error": .object(["message": .string(String(describing: error))])]))
        }
    }

    private func authorized(_ request: HTTPRequest) -> Bool {
        let presented = request.header("authorization").map { $0.replacingOccurrences(of: "Bearer ", with: "") }
            ?? request.query["token"]
        guard let presented, presented.utf8.count == token.utf8.count else { return false }
        // Compares every byte, so the time taken does not reveal the token.
        return zip(presented.utf8, token.utf8).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func unauthorized(_ responder: HTTPResponder) {
        responder.sendJSON(status: 401, .object(["error": .object(["message": "Missing or wrong DevTools token"])]))
    }

    private static func isLoopback(_ origin: String) -> Bool {
        guard let host = URL(string: origin)?.host else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }
}

/// Holds the event subscription id until the stream closes.
private final class SubscriptionBox: @unchecked Sendable {
    var id: UUID?
}
#endif
