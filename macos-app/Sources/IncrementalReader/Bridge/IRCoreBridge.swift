import Foundation

enum IRBridgeError: LocalizedError {
    case coreError(String)
    case decodingError(String)

    var errorDescription: String? {
        switch self {
        case .coreError(let msg): return msg
        case .decodingError(let msg): return "解码失败: \(msg)"
        }
    }
}

/// Thread-safe Swift bridge over the Mutex-protected Rust `IrHandle`.
final class IRCoreBridge: @unchecked Sendable {
    private let handle: OpaquePointer
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init(appDataDir: String? = nil, dbPath: String? = nil, modelDir: String? = nil) {
        let resolvedAppDir = appDataDir ?? {
            let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            return appSup.appendingPathComponent("com.incrementalreader.native").path
        }()
        let h: OpaquePointer? = resolvedAppDir.withCString { appPtr in
            if let db = dbPath, let md = modelDir {
                return db.withCString { dbPtr in
                    md.withCString { mdPtr in ir_create(appPtr, dbPtr, mdPtr) }
                }
            } else if let db = dbPath {
                return db.withCString { dbPtr in ir_create(appPtr, dbPtr, nil) }
            } else if let md = modelDir {
                return md.withCString { mdPtr in ir_create(appPtr, nil, mdPtr) }
            } else {
                return ir_create(appPtr, nil, nil)
            }
        }
        guard let valid = h else {
            fatalError("ir_create returned null handle")
        }
        self.handle = valid
    }

    deinit {
        ir_destroy(handle)
    }

    private func decodeCString<T: Decodable>(_ ptr: UnsafeMutablePointer<CChar>?) throws -> T {
        guard let ptr = ptr else {
            throw IRBridgeError.coreError("FFI returned null string")
        }
        defer { ir_free_string(ptr) }
        let str = String(cString: ptr)
        guard let data = str.data(using: .utf8) else {
            throw IRBridgeError.decodingError("Invalid UTF-8")
        }
        do {
            let env = try decoder.decode(FFIEnvelope<T>.self, from: data)
            if env.ok, let payload = env.data {
                return payload
            }
            throw IRBridgeError.coreError(env.error ?? "Unknown Rust error")
        } catch let err as IRBridgeError {
            throw err
        } catch {
            throw IRBridgeError.decodingError("\(error.localizedDescription)")
        }
    }

    func getAppStatus() throws -> AppStatus {
        try decodeCString(ir_get_app_status(handle))
    }

    func configureWorkspace(modelDir: String, dbPath: String? = nil) throws -> AppStatus {
        try modelDir.withCString { mPtr in
            if let db = dbPath {
                return try db.withCString { dPtr in
                    try decodeCString(ir_configure_workspace(handle, mPtr, dPtr))
                }
            } else {
                return try decodeCString(ir_configure_workspace(handle, mPtr, nil))
            }
        }
    }

    func getTree() throws -> TreeResponse {
        try decodeCString(ir_get_tree(handle))
    }

    func getNode(_ nodeId: Int64) throws -> NodeDetailResponse {
        try decodeCString(ir_get_node(handle, nodeId))
    }

    func createNode(_ payload: CreateNodePayload) throws -> NodeFull {
        let data = try encoder.encode(payload)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        return try json.withCString { ptr in
            try decodeCString(ir_create_node(handle, ptr))
        }
    }

    func patchNode(_ nodeId: Int64, updates: PatchNodePayload) throws -> NodeFull {
        let data = try encoder.encode(updates)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        return try json.withCString { ptr in
            try decodeCString(ir_patch_node(handle, nodeId, ptr))
        }
    }

    func reorderNode(nodeId: Int64, targetId: Int64, position: String) throws {
        let _: EmptyAck = try position.withCString { ptr in
            try decodeCString(ir_reorder_node(handle, nodeId, targetId, ptr))
        }
    }

    func createExtract(nodeId: Int64, selectedText: String) throws -> NodeFull {
        try selectedText.withCString { ptr in
            try decodeCString(ir_create_extract(handle, nodeId, ptr))
        }
    }

    func createCloze(nodeId: Int64, selectedText: String) throws -> NodeFull {
        try selectedText.withCString { ptr in
            try decodeCString(ir_create_cloze(handle, nodeId, ptr))
        }
    }

    func getQueue(limit: Int32 = 30, forceRecompute: Bool = false) throws -> QueueResponse {
        try decodeCString(ir_get_queue(handle, limit, forceRecompute))
    }

    func reviewItem(nodeId: Int64, gradeRaw: Int32, durationMs: Int64) throws -> ReviewResult {
        try decodeCString(ir_review_item(handle, nodeId, gradeRaw, durationMs))
    }

    func topicAction(nodeId: Int64, action: String, durationMs: Int64) throws -> TopicActionResult {
        try action.withCString { ptr in
            try decodeCString(ir_topic_action(handle, nodeId, ptr, durationMs))
        }
    }

    func undoLast() throws -> UndoResult {
        try decodeCString(ir_undo_last(handle))
    }

    func searchNodes(query: String, limit: Int32 = 30) throws -> [SearchHit] {
        try query.withCString { ptr in
            try decodeCString(ir_search_nodes(handle, ptr, limit))
        }
    }

    func importSupermemo(xmlPath: String, historyPath: String?) throws -> ImportSupermemoResponse {
        try xmlPath.withCString { xPtr in
            if let hp = historyPath, !hp.isEmpty {
                return try hp.withCString { hPtr in
                    try decodeCString(ir_import_supermemo(handle, xPtr, hPtr))
                }
            } else {
                return try decodeCString(ir_import_supermemo(handle, xPtr, nil))
            }
        }
    }

    func importMarkdown(mdPath: String, parentId: Int64?, priority: Double) throws -> NodeFull {
        try mdPath.withCString { ptr in
            try decodeCString(ir_import_markdown(handle, ptr, parentId ?? 0, priority))
        }
    }

    func importWebUrl(url: String, parentId: Int64?, priority: Double) throws -> NodeFull {
        try url.withCString { ptr in
            try decodeCString(ir_import_web_url(handle, ptr, parentId ?? 0, priority))
        }
    }

    func listMappings() throws -> MappingsListResponse {
        try decodeCString(ir_list_mappings(handle))
    }

    func activateMapping(profileName: String) throws -> ReplaySummary {
        try profileName.withCString { ptr in
            try decodeCString(ir_activate_mapping(handle, ptr))
        }
    }

    func runBenchmark() throws -> BenchmarkComparison {
        try decodeCString(ir_run_benchmark(handle))
    }

    func getSettings() throws -> AppSettingsModel {
        try decodeCString(ir_get_settings(handle))
    }

    func updateSettings(_ settings: AppSettingsModel) throws -> AppSettingsModel {
        let data = try encoder.encode(settings)
        let json = String(data: data, encoding: .utf8) ?? "{}"
        return try json.withCString { ptr in
            try decodeCString(ir_update_settings(handle, ptr))
        }
    }

    func getStats() throws -> CollectionStats {
        try decodeCString(ir_get_stats(handle))
    }

    func exportCollection(rootId: Int64, format: String, outputPath: String) throws -> ExportResult {
        try format.withCString { fPtr in
            try outputPath.withCString { oPtr in
                try decodeCString(ir_export_collection(handle, rootId, fPtr, oPtr))
            }
        }
    }

    func prepareKopiaStaging(includeMedia: Bool) throws -> KopiaStagingInfo {
        try decodeCString(ir_prepare_kopia_staging(handle, includeMedia))
    }

    func flushStateSync() {
        if let ptr = ir_flush_state(handle) {
            ir_free_string(ptr)
        }
    }
}
