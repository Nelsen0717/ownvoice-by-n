import Foundation

enum VoiceError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let s) = self { return s }; return nil }
}

@MainActor
final class EngineClient {
    private var process: Process?
    private var input: FileHandle?
    private var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var buffer = Data()
    private var epoch = 0
    private var timeouts: [String: Task<Void, Never>] = [:]
    var progress: ((String) -> Void)?
    /// 啟動引擎時多帶的環境變數（會議中辨識的總開關開著時是 OWNVOICE_MEETING_LIVE=1）；啟動那一刻讀一次。
    var extraEnvironment: () -> [String: String] = { [:] }
    let root: URL
    let data: URL

    init(root: URL, data: URL) { self.root = root; self.data = data }

    private func start() throws {
        if process?.isRunning == true { return }
        let executable = root.appendingPathComponent(".venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw VoiceError.message("本機引擎尚未安裝。請執行專案的安裝程式。")
        }
        let p = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        epoch += 1
        let run = epoch
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        p.arguments = ["-f", root.appendingPathComponent("engine/local-only.sb").path,
                       executable.path, "-u", root.appendingPathComponent("engine/server.py").path]
        p.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["OWNVOICE_DATA_DIR"] = data.path
        env["HF_HUB_OFFLINE"] = "1"; env["TRANSFORMERS_OFFLINE"] = "1"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"; env["TOKENIZERS_PARALLELISM"] = "false"
        env["PATH"] = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["OWNVOICE_MEETING_LIVE"] = nil
        for (key, value) in extraEnvironment() { env[key] = value }
        launchedEnvironment = extraEnvironment()
        p.environment = env
        p.standardInput = stdin; p.standardOutput = stdout; p.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            if !bytes.isEmpty { Task { @MainActor in
                guard self?.epoch == run else { return }
                self?.receive(bytes)
            } }
        }
        // Drain diagnostic output; never persist dictated/private text in logs.
        stderr.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
        p.terminationHandler = { [weak self] terminated in
            Task { @MainActor in
                guard let self else { return }
                guard self.process === terminated else { return }
                self.pending.values.forEach { $0.resume(throwing: VoiceError.message("本機引擎已停止，原文仍保留，可以重試。")) }
                self.pending.removeAll(); self.timeouts.values.forEach { $0.cancel() }; self.timeouts.removeAll()
                self.process = nil
            }
        }
        try p.run()
        process = p; input = stdin.fileHandleForWriting
    }

    private func receive(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<end]); buffer.removeSubrange(...end)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = obj["id"] as? String else { continue }
            if obj["event"] as? String == "progress" {
                progress?(obj["message"] as? String ?? "正在本機處理…"); continue
            }
            guard let callback = pending.removeValue(forKey: id) else { continue }
            timeouts.removeValue(forKey: id)?.cancel()
            if obj["ok"] as? Bool == true {
                callback.resume(returning: obj["result"] as? [String: Any] ?? [:])
            } else {
                let err = (obj["error"] as? String) ?? (obj["error"] as? [String: Any])?["message"] as? String ?? "處理未完成，原文已保留。"
                callback.resume(throwing: VoiceError.message(err))
            }
        }
    }

    /// 這個引擎行程啟動時帶的額外環境變數（還沒啟動是 nil）。
    private(set) var launchedEnvironment: [String: String]?
    var isRunning: Bool { process?.isRunning == true }
    var isIdle: Bool { pending.isEmpty }

    /// 引擎閒著（沒有任何指令在路上）才重開，讓新的環境變數生效；回傳有沒有重開。下一個指令會自己再啟動引擎。
    @discardableResult
    func relaunchIfIdle() -> Bool {
        guard isRunning, pending.isEmpty else { return false }
        stop(message: "引擎重新啟動")
        launchedEnvironment = nil
        return true
    }

    /// 每個指令最多等多久；超過就當引擎卡住、整個停掉（口述的指令也一樣）。
    static func timeout(_ op: String, textLength: Int = 0) -> UInt64 {
        switch op {
        case "synthesize": return 360
        case "transcribe": return 180
        case "translate", "ask": return 240
        // 邊說邊辨識：每一步只處理幾秒聲音、說完只剩尾巴；超過就當卡住，這次改走整段辨識。
        case "stream_step": return 30
        case "stream_finish": return 60
        // 會議中辨識：只有一套逾時。排程那一側 8 秒先到、乾淨地關掉這一場（不再送）；
        // 引擎真的卡死時這裡最晚 10 秒整個停掉重開，排在後面的口述照「引擎當掉」的處理走（見 MeetingLive.swift 的排程說明）。
        case "meeting_live_start", "meeting_live_step", "meeting_live_stop": return 10
        case "polish" where textLength > 1_000: return 360
        default: return 90
        }
    }

    func call(_ op: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        try Task.checkCancellation()
        try start()
        let id = UUID().uuidString
        var data = try JSONSerialization.data(withJSONObject: ["id": id, "op": op, "args": args])
        data.append(10)
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            let textLength = (args["text"] as? String)?.count ?? 0
            let seconds = Self.timeout(op, textLength: textLength)
            timeouts[id] = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
                guard let self, self.pending[id] != nil else { return }
                self.stop(message: "處理超過預期時間，已停止本機模型。原文仍在，可以重試。")
            }
            do { try input?.write(contentsOf: data) }
            catch { timeouts.removeValue(forKey: id)?.cancel(); pending.removeValue(forKey: id)?.resume(throwing: error) }
        }
    }

    func stop(message: String = "已取消，原文仍保留。") {
        epoch += 1
        (process?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        (process?.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        process?.terminate()
        process = nil
        pending.values.forEach { $0.resume(throwing: VoiceError.message(message)) }
        pending.removeAll(); timeouts.values.forEach { $0.cancel() }; timeouts.removeAll()
        try? input?.close(); input = nil; buffer.removeAll()
    }
}
