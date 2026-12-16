import Foundation
import PowerSync
import PowerSyncDevTools

func getAttachmentsDirectoryPath() throws -> String {
    guard let documentsURL = FileManager.default.urls(
        for: .documentDirectory,
        in: .userDomainMask
    ).first else {
        throw PowerSyncAttachmentError.invalidPath("Could not determine attachments directory path")
    }
    return documentsURL.appendingPathComponent("attachments").path
}

let logTag = "SystemManager"

/// We use the MainActor SupabaseConnector synchronously here, this requires specifying that SystemManager runs on the MainActor
/// We don't actually block the MainActor with anything
@Observable
@MainActor
final class SystemManager {
    let connector = SupabaseConnector()
    let schema = AppSchema
    let db: PowerSyncDatabaseProtocol

    let attachments: AttachmentQueue?

    init() {
        db = PowerSyncDatabase(
            schema: schema,
            dbFilename: "powersync-swift.sqlite"
        )
        attachments = Self.createAttachmentQueue(
            db: db,
            connector: connector
        )
        // PowerSync DevTools: prints a URL to open in a browser on this Mac, and an MCP endpoint.
        // Debug builds only; in a release build `start` returns nil.
        // POWERSYNC_DEVTOOLS_PAGE loads the DevTools page from another host, for example a local build.
        let pageBaseURL = ProcessInfo.processInfo.environment["POWERSYNC_DEVTOOLS_PAGE"].flatMap(URL.init(string:))
            ?? PowerSyncDevTools.defaultPageBaseURL
        // POWERSYNC_DEVTOOLS_TOKEN keeps the same token across launches, so an agent's MCP setup keeps working.
        let token = ProcessInfo.processInfo.environment["POWERSYNC_DEVTOOLS_TOKEN"]
        Task { [db] in
            self.devTools = try? await PowerSyncDevTools.start(database: db, token: token, pageBaseURL: pageBaseURL)
        }
    }

    @ObservationIgnored private var devTools: PowerSyncDevTools?

    /// Creates an AttachmentQueue if a Supabase Storage bucket has been specified in the config
    private static func createAttachmentQueue(
        db: PowerSyncDatabaseProtocol,
        connector: SupabaseConnector
    ) -> AttachmentQueue? {
        guard let bucket = connector.getStorageBucket() else {
            db.logger.info("No Supabase Storage bucket specified. Skipping attachment queue setup.", tag: logTag)
            return nil
        }

        do {
            let attachmentsDir = try getAttachmentsDirectoryPath()

            return AttachmentQueue(
                db: db,
                remoteStorage: SupabaseRemoteStorage(storage: bucket),
                attachmentsDirectory: attachmentsDir,
                watchAttachments: { try db.watch(
                    options: WatchOptions(
                        sql: "SELECT photo_id FROM \(TODOS_TABLE) WHERE photo_id IS NOT NULL",
                        parameters: [],
                        mapper: { cursor in
                            try WatchedAttachmentItem(
                                id: cursor.getString(name: "photo_id"),
                                fileExtension: "jpg"
                            )
                        }
                    )
                ) }
            )
        } catch {
            db.logger.error("Failed to initialize attachments queue: \(error)", tag: logTag)
            return nil
        }
    }

    func connect() async {
        do {
            try await connectChecked()
        } catch {
            print("Unexpected error: \(error.localizedDescription)") // Catches any other error
        }
    }

    func disconnect() async throws {
        do {
            try await db.disconnect()
        } catch {
            try? await attachments?.stopSyncing()
            throw error
        }

        try await attachments?.stopSyncing()
    }

    func connectAndSync(timeout: TimeInterval = 30) async throws {
        try await connectAndWaitForStatus()
        try await refreshFromRemote(timeout: timeout)
    }

    func connectAndWaitForStatus() async throws {
        try await connectChecked()
        await waitForConnectionStatus()
    }

    func connectChecked() async throws {
        // Passing a custom URL session is not required, but it can be used to intercept HTTP requests
        // or to configure additional headers like shown here.
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["x-my-custom-header": "example"]
        let session = URLSession(configuration: config)

        var options = ConnectOptions(
            clientConfiguration: SyncClientConfiguration(
                requestLogger: SyncRequestLoggerConfiguration(
                    requestLevel: .headers
                ) { message in
                    self.db.logger.debug(message, tag: "SyncRequest")
                },
                urlSession: session
            ),
            // This enables the requestCheckpoint method
            checkpointMode: .requests()
        )
        // Per-bucket download totals in PowerSync DevTools.
        options.diagnostics = true
        try await db.connect(
            endpoint: Secrets.powerSyncEndpoint,
            authenticator: connector,
            mutationUploader: connector.uploadData,
            options: options
        )
        try await attachments?.startSync()
        try await configureFts(db: db, schema: AppSchema)
    }

    private func waitForConnectionStatus() async {
        if db.currentStatus.connected || db.currentStatus.connecting {
            return
        }

        for await status in db.currentStatus.asFlow() {
            if status.connected || status.connecting {
                return
            }
        }
    }

    func version() async -> String {
        do {
            return try await db.getPowerSyncVersion()
        } catch {
            return error.localizedDescription
        }
    }

    /// Requests a remote checkpoint and waits until the local database has applied it.
    ///
    /// The demo uses this for pull-to-refresh so the refresh indicator only completes once
    /// changes available on the service have been synced locally.
    func refreshFromRemote(timeout: TimeInterval = 30) async throws {
        let checkpoint = try await db.requestCheckpoint()
        try await checkpoint.waitForSync(timeout: timeout)
    }

    func signOut() async throws {
        try await db.disconnectAndClear()
        try await connector.client.auth.signOut()
        try await attachments?.stopSyncing()
        try await attachments?.clearQueue()
    }

    func watchLists(_ callback: @escaping (_ lists: [ListContent]) -> Void) async {
        do {
            for try await lists in try db.watch(
                options: WatchOptions(
                    sql: "SELECT * FROM \(LISTS_TABLE)",
                    mapper: { cursor in
                        try ListContent(
                            id: cursor.getString(name: "id"),
                            name: cursor.getString(name: "name"),
                            createdAt: cursor.getString(name: "created_at"),
                            ownerId: cursor.getString(name: "owner_id")
                        )
                    }
                )
            ) {
                callback(lists)
            }
        } catch {
            print("Error in watch: \(error)")
        }
    }

    func insertList(_ list: NewListContent) async throws {
        _ = try await db.execute(
            sql: "INSERT INTO \(LISTS_TABLE) (id, created_at, name, owner_id) VALUES (uuid(), datetime(), ?, ?)",
            parameters: [list.name, connector.currentUserID]
        )
    }

    func deleteList(id: String) async throws {
        let attachmentIds = try await db.writeTransaction(callback: { transaction in
            let attachmentIDs = try transaction.getAll(
                sql: "SELECT photo_id FROM \(TODOS_TABLE) WHERE list_id = ? AND photo_id IS NOT NULL",
                parameters: [id]
            ) { cursor in
                try cursor.getString(index: 0)
            }

            _ = try transaction.execute(
                sql: "DELETE FROM \(LISTS_TABLE) WHERE id = ?",
                parameters: [id]
            )

            _ = try transaction.execute(
                sql: "DELETE FROM \(TODOS_TABLE) WHERE list_id = ?",
                parameters: [id]
            )

            return attachmentIDs
        })

        if let attachments {
            for id in attachmentIds {
                try await attachments.deleteFile(
                    attachmentId: id
                ) { _, _ in }
            }
        }
    }

    func watchTodos(_ listId: String, _ callback: @escaping (_ todos: [Todo]) -> Void) async {
        do {
            for try await todos in try db.watch(
                sql: """
                  SELECT 
                      t.*, a.local_uri
                  FROM
                      \(TODOS_TABLE) t
                      LEFT JOIN attachments a ON t.photo_id = a.id
                  WHERE 
                      t.list_id = ?
                  ORDER BY t.id;
                """,
                parameters: [listId],
                mapper: { cursor in
                    try Todo(
                        id: cursor.getString(name: "id"),
                        listId: cursor.getString(name: "list_id"),
                        photoId: cursor.getStringOptional(name: "photo_id"),
                        description: cursor.getString(name: "description"),
                        isComplete: cursor.getBoolean(name: "completed"),
                        createdAt: cursor.getString(name: "created_at"),
                        completedAt: cursor.getStringOptional(name: "completed_at"),
                        createdBy: cursor.getStringOptional(name: "created_by"),
                        completedBy: cursor.getStringOptional(name: "completed_by"),
                        photoUri: cursor.getStringOptional(name: "local_uri")
                    )
                }
            ) {
                callback(todos)
            }
        } catch {
            print("Error in watch: \(error)")
        }
    }

    func insertTodo(_ todo: NewTodo, _ listId: String) async throws {
        _ = try await db.execute(
            sql: "INSERT INTO \(TODOS_TABLE) (id, created_at, created_by, description, list_id, completed) VALUES (uuid(), datetime(), ?, ?, ?, ?)",
            parameters: [connector.currentUserID, todo.description, listId, todo.isComplete]
        )
    }

    func updateTodo(_ todo: Todo) async throws {
        // Do this to avoid needing to handle date time from Swift to Kotlin
        if todo.isComplete {
            _ = try await db.execute(
                sql: "UPDATE \(TODOS_TABLE) SET description = ?, completed = ?, completed_at = datetime(), completed_by = ? WHERE id = ?",
                parameters: [todo.description, todo.isComplete, connector.currentUserID, todo.id]
            )
        } else {
            _ = try await db.execute(
                sql: "UPDATE \(TODOS_TABLE) SET description = ?, completed = ?, completed_at = NULL, completed_by = NULL WHERE id = ?",
                parameters: [todo.description, todo.isComplete, todo.id]
            )
        }
    }

    func deleteTodo(todo: Todo) async throws {
        if let attachments, let photoId = todo.photoId {
            try await attachments.deleteFile(
                attachmentId: photoId
            ) { transaction, _ in
                try transaction.execute(
                    sql: "DELETE FROM \(TODOS_TABLE) WHERE id = ?",
                    parameters: [todo.id]
                )
            }
        } else {
            _ = try await db.writeTransaction { transaction in
                try transaction.execute(
                    sql: "DELETE FROM \(TODOS_TABLE) WHERE id = ?",
                    parameters: [todo.id]
                )
            }
        }
    }

    /// Searches across lists and todos using FTS.
    ///
    /// - Parameter searchTerm: The text to search for.
    /// - Returns: An array of search results, containing either `ListContent` or `Todo` objects.
    /// - Throws: An error if the database query fails.
    func searchListsAndTodos(searchTerm: String) async throws -> [AnyHashable] {
        let preparedSearchTerm = createSearchTermWithOptions(searchTerm)
        
        guard !preparedSearchTerm.isEmpty else {
            print("[FTS] Prepared search term is empty, returning no results.")
            return []
        }
        
        print("[FTS] Searching for term: \(preparedSearchTerm)")
        
        var results: [AnyHashable] = []
        
        // --- Search Lists ---
        let listSql = """
            SELECT l.*
            FROM \(LISTS_TABLE) l
            JOIN fts_\(LISTS_TABLE) fts ON l.id = fts.id
            WHERE fts.fts_\(LISTS_TABLE) MATCH ? ORDER BY fts.rank
        """
        do {
            let listsFound = try await db.getAll(
                sql: listSql,
                parameters: [preparedSearchTerm],
                mapper: { cursor in
                    try ListContent(
                        id: cursor.getString(name: "id"),
                        name: cursor.getString(name: "name"),
                        createdAt: cursor.getString(name: "created_at"),
                        ownerId: cursor.getString(name: "owner_id")
                    )
                }
            )
            results.append(contentsOf: listsFound)
            print("[FTS] Found \(listsFound.count) lists matching term.")
        } catch {
            print("[FTS] Error searching lists: \(error.localizedDescription)")
            throw error
        }
        
        
        // --- Search Todos ---
        let todoSql = """
            SELECT t.*
            FROM \(TODOS_TABLE) t
            JOIN fts_\(TODOS_TABLE) fts ON t.id = fts.id
            WHERE fts.fts_\(TODOS_TABLE) MATCH ? ORDER BY fts.rank
        """
        do {
            let todosFound = try await db.getAll(
                sql: todoSql,
                parameters: [preparedSearchTerm],
                mapper: { cursor in
                    try Todo(
                        id: cursor.getString(name: "id"),
                        listId: cursor.getString(name: "list_id"),
                        photoId: cursor.getStringOptional(name: "photo_id"),
                        description: cursor.getString(name: "description"),
                        isComplete: cursor.getBoolean(name: "completed"),
                        createdAt: cursor.getString(name: "created_at"),
                        completedAt: cursor.getStringOptional(name: "completed_at"),
                        createdBy: cursor.getStringOptional(name: "created_by"),
                        completedBy: cursor.getStringOptional(name: "completed_by")
                    )
                }
            )
            results.append(contentsOf: todosFound)
            print("[FTS] Found \(todosFound.count) todos matching term.")
        } catch {
            print("[FTS] Error searching todos: \(error.localizedDescription)")
            throw error
        }
        
        print("[FTS] Total results found: \(results.count)")
        return results
    }
    
    private func deleteTodoInTX(id: String, tx: ConnectionContext) throws {
        _ = try tx.execute(
            sql: "DELETE FROM \(TODOS_TABLE) WHERE id = ?",
            parameters: [id]
        )
    }
    
    /// Helper function to prepare the search term for FTS5 query syntax.
    private func createSearchTermWithOptions(_ searchTerm: String) -> String {
        let trimmedSearchTerm = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSearchTerm.isEmpty else {
            return ""
        }
        return "\(trimmedSearchTerm)*"
    }
}
