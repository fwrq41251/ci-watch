import Foundation
import Security
import CryptoKit

struct WorkerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum GitLabCredentials {
    static func query(host: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.ci-watch.gitlab",
         kSecAttrAccount as String: host.lowercased()]
    }

    static func save(_ token: String, host: String) throws {
        let key = query(host: host)
        let data = Data(token.utf8)
        let status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = key
            item[kSecValueData as String] = data
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw WorkerError(message: "无法保存钥匙串凭据（\(added)）") }
        } else if status != errSecSuccess {
            throw WorkerError(message: "无法更新钥匙串凭据（\(status)）")
        }
    }

    static func load(host: String) throws -> String? {
        var key = query(host: host)
        key[kSecReturnData as String] = true
        key[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(key as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            throw WorkerError(message: "无法读取钥匙串凭据（\(status)）")
        }
        return token
    }
}

struct Target {
    let host: String
    let project: String
    let kind: String
    let number: Int
    let link: String

    init(_ value: String) throws {
        guard let url = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let hostname = url.host,
              url.user == nil, url.password == nil else {
            throw WorkerError(message: "请输入有效的 GitLab HTTPS 链接")
        }
        let parts = url.path.components(separatedBy: "/").filter { !$0.isEmpty }
        guard let separator = parts.firstIndex(of: "-"), separator >= 2,
              parts.count > separator + 2, ["merge_requests", "pipelines"].contains(parts[separator + 1]),
              let number = Int(parts[separator + 2]), number > 0,
              parts[..<separator].allSatisfy({ $0 != "." && $0 != ".." && $0 != "-" }) else {
            throw WorkerError(message: "请输入 GitLab 的 MR 或流水线 HTTPS 链接")
        }
        host = hostname.lowercased() + (url.port.map { ":\($0)" } ?? "")
        project = parts[..<separator].joined(separator: "/")
        kind = parts[separator + 1]
        self.number = number
        var canonical = URLComponents()
        canonical.scheme = "https"
        canonical.host = hostname.lowercased()
        canonical.port = url.port
        canonical.path = "/\(project)/-/\(kind)/\(number)"
        guard let link = canonical.url?.absoluteString else { throw WorkerError(message: "无效的链接") }
        self.link = link
    }
}

final class GitLabRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard request.url?.scheme == "https",
              request.url?.host?.lowercased() == task.originalRequest?.url?.host?.lowercased(),
              request.url?.port == task.originalRequest?.url?.port else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

final class GitLab {
    let host: String
    let token: String
    private let redirects = GitLabRedirects()
    private let configuration: URLSessionConfiguration
    private lazy var session = URLSession(configuration: configuration, delegate: redirects, delegateQueue: nil)
    init(host: String) throws {
        self.host = host
        configuration = .ephemeral
        guard let token = try GitLabCredentials.load(host: host), !token.isEmpty else {
            throw WorkerError(message: "请在设置中为 \(host) 配置访问令牌")
        }
        self.token = token
    }

    init(host: String, token: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.host = host
        self.token = token
        self.configuration = configuration
    }

    func data(_ path: String, query: [String: String] = [:]) throws -> Data {
        try fetch(path, query: query).0
    }

    func fetch(_ path: String, query: [String: String] = [:], range: String? = nil) throws -> (Data, HTTPURLResponse) {
        let request = try makeRequest(path, query: query, range: range)
        return try waitForRequest { complete in
            session.dataTask(with: request) { data, response, error in
                complete(Result {
                    (data ?? Data(), try Self.check(response, error: error, range: range))
                })
            }
        }
    }

    func readTrace<ResultValue>(
        _ path: String, offset: Int, read: (FileHandle, HTTPURLResponse) throws -> ResultValue
    ) throws -> ResultValue {
        let range = "\(offset)-"
        let request = try makeRequest(path, query: [:], range: range)
        let (handle, response): (FileHandle, HTTPURLResponse) = try waitForRequest { complete in
            session.downloadTask(with: request) { location, response, error in
                complete(Result {
                    let http = try Self.check(response, error: error, range: range)
                    let file = http.statusCode == 416 ? URL(fileURLWithPath: "/dev/null") : location
                    guard let file else { throw WorkerError(message: "测试日志下载失败") }
                    return (try FileHandle(forReadingFrom: file), http)
                })
            }
        }
        defer { try? handle.close() }
        return try read(handle, response)
    }

    private func makeRequest(_ path: String, query: [String: String], range: String?) throws -> URLRequest {
        guard var components = URLComponents(string: "https://\(host)/api/v4/\(path)") else {
            throw WorkerError(message: "无效的 GitLab 主机")
        }
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw WorkerError(message: "无法构造 GitLab 请求") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN")
        if let range {
            request.setValue("bytes=\(range)", forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        return request
    }

    private static func check(_ response: URLResponse?, error: Error?, range: String?) throws -> HTTPURLResponse {
        if let error { throw error }
        guard let response = response as? HTTPURLResponse else {
            throw WorkerError(message: "无效的 GitLab 响应")
        }
        guard (200..<300).contains(response.statusCode) || (range != nil && response.statusCode == 416) else {
            throw WorkerError(message: "GitLab 请求失败（HTTP \(response.statusCode)）")
        }
        return response
    }

    private func waitForRequest<Value>(
        _ makeTask: (@escaping (Result<Value, Error>) -> Void) -> URLSessionTask
    ) throws -> Value {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Value, Error>?
        let task = makeTask {
            result = $0
            semaphore.signal()
        }
        task.resume()
        guard semaphore.wait(timeout: .now() + 35) == .success, let result else {
            task.cancel()
            throw WorkerError(message: "GitLab 请求超时")
        }
        return try result.get()
    }

    func json(_ path: String, query: [String: String] = [:]) throws -> Any {
        try JSONSerialization.jsonObject(with: data(path, query: query))
    }

    func object(_ path: String, query: [String: String] = [:]) throws -> [String: Any] {
        guard let value = try json(path, query: query) as? [String: Any] else {
            throw WorkerError(message: "GitLab 返回了无效数据")
        }
        return value
    }

    func list(_ path: String, query: [String: String] = [:]) throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        var page = 1
        while true {
            var fields = query
            fields["per_page"] = "100"
            fields["page"] = String(page)
            guard let batch = try json(path, query: fields) as? [[String: Any]] else {
                throw WorkerError(message: "GitLab 返回了无效列表")
            }
            all += batch
            if batch.count < 100 { return all }
            page += 1
        }
    }
}

struct TestTrace {
    private static let maxLineBytes = 64 * 1024
    private static let summary = try! NSRegularExpression(
        pattern: #"\[(?:INFO|WARNING|ERROR)\]\s+Tests run: (\d+), Failures: \d+, Errors: \d+, Skipped: \d+(.*)$"#
    )
    private static let color = try! NSRegularExpression(pattern: "\u{001B}\\[[0-9;]*m")
    private var offset = 0
    private var pending = Data()
    private var droppingLine = false
    private var classes: [String: Int] = [:]
    private(set) var finalCount: Int?
    private(set) var finished = false

    var count: Int { finalCount ?? classes.values.reduce(0, +) }

    mutating func update(client: GitLab, path: String, terminal: Bool) throws {
        let reset = try client.readTrace(path, offset: offset) { file, response in
            try consumeDownload(file, response: response, terminal: terminal)
        }
        if reset {
            self = TestTrace()
            try client.readTrace(path, offset: 0) { file, response in
                _ = try consumeDownload(file, response: response, terminal: terminal)
            }
        }
    }

    mutating func consumeDownload(_ file: FileHandle, response: HTTPURLResponse, terminal: Bool) throws -> Bool {
        let header = response.value(forHTTPHeaderField: "Content-Range") ?? ""
        if response.statusCode == 416 {
            if header.hasPrefix("bytes */"), let actual = UInt64(header.dropFirst(8)), actual < UInt64(offset) {
                return true
            }
            if terminal { consume(Data(), atEnd: true) }
            return false
        }
        let size = try file.seekToEnd()
        var atEnd = terminal
        switch response.statusCode {
        case 200:
            if size < UInt64(offset) { self = TestTrace() }
            try file.seek(toOffset: UInt64(offset))
        case 206:
            let expected = "bytes \(offset)-"
            let span = header.dropFirst(expected.count).split(separator: "/", omittingEmptySubsequences: false)
            guard header.hasPrefix(expected), span.count == 2, size > 0,
                  let last = UInt64(span[0]), last >= UInt64(offset),
                  last - UInt64(offset) == size - 1 else {
                throw WorkerError(message: "测试日志字节范围不连续")
            }
            atEnd = terminal && (UInt64(span[1]).map { $0 > 0 && $0 - 1 == last } ?? true)
            try file.seek(toOffset: 0)
        default:
            throw WorkerError(message: "无法读取测试日志")
        }
        while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
            consume(bytes, atEnd: false)
        }
        if atEnd { consume(Data(), atEnd: true) }
        return false
    }

    mutating func consume(_ bytes: Data, atEnd: Bool) {
        offset += bytes.count
        bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var start = 0
            for index in buffer.indices where buffer[index] == 10 || buffer[index] == 13 {
                append(buffer[start..<index])
                finishLine()
                start = index + 1
            }
            append(buffer[start..<buffer.count])
        }
        if atEnd {
            finishLine()
            finished = true
        }
    }

    private mutating func append(_ bytes: Slice<UnsafeRawBufferPointer>) {
        guard !droppingLine, !bytes.isEmpty else { return }
        guard bytes.count <= Self.maxLineBytes - pending.count else {
            pending.removeAll(keepingCapacity: true)
            droppingLine = true
            return
        }
        pending.append(contentsOf: bytes)
    }

    private mutating func finishLine() {
        defer {
            pending.removeAll(keepingCapacity: true)
            droppingLine = false
        }
        guard !droppingLine, pending.range(of: Self.summaryMarker) != nil else { return }
        autoreleasepool {
            let line = String(decoding: pending, as: UTF8.self)
            let clean = Self.color.stringByReplacingMatches(
                in: line, range: NSRange(line.startIndex..., in: line), withTemplate: ""
            )
            let range = NSRange(clean.startIndex..., in: clean)
            guard let match = Self.summary.firstMatch(in: clean, range: range),
                  let countRange = Range(match.range(at: 1), in: clean),
                  let suffixRange = Range(match.range(at: 2), in: clean),
                  let count = Int(clean[countRange]) else { return }
            let suffix = clean[suffixRange].trimmingCharacters(in: .whitespaces)
            if let marker = suffix.range(of: "-- in ", options: .backwards) {
                classes[String(suffix[marker.upperBound...])] = count
            } else if suffix.isEmpty || suffix.hasPrefix(", Flakes:") || suffix.hasPrefix("<<<") {
                finalCount = count
                classes.removeAll()
            }
        }
    }

    private static let summaryMarker = Data("Tests run:".utf8)
}

struct PollPolicy {
    private(set) var interval: TimeInterval = 15
    private var failures = 0

    static func isIdle(_ status: String) -> Bool {
        ["failed", "manual"].contains(status)
    }

    mutating func observed(_ status: String) {
        failures = 0
        interval = Self.isIdle(status) ? 60 : 15
    }

    mutating func requestFailed() {
        let delays: [TimeInterval] = [15, 30, 60, 120]
        interval = delays[failures]
        failures = min(failures + 1, delays.count - 1)
    }
}

enum NativeWorker {
    static let taskDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CI Watch/Tasks")

    static func runIfRequested() -> Bool {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let mode = args.first, ["--request-file", "--queue-only", "--sync", "--import-token", "--check-auth"].contains(mode) else { return false }
        do {
            guard args.count >= 2 else { throw WorkerError(message: "缺少参数") }
            if mode == "--import-token" {
                let token = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty else { throw WorkerError(message: "访问令牌为空") }
                try GitLabCredentials.save(token, host: args[1])
            } else if mode == "--check-auth" {
                _ = try GitLab(host: args[1]).object("user")
            } else if mode == "--request-file" { try watch(file: URL(fileURLWithPath: args[1])) }
            else if mode == "--sync" { try sync(host: args[1]) }
            else {
                guard args.count >= 3, args[1] == "--url" else { throw WorkerError(message: "缺少链接") }
                try enqueue(args[2])
            }
        } catch {
            if mode == "--request-file" { emit(["status": "error", "message": error.localizedDescription]) }
            else { fputs(error.localizedDescription + "\n", stderr) }
            exit(2)
        }
        exit(0)
    }

    static func emit(_ value: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: value),
              let line = String(data: data, encoding: .utf8) else { return }
        print(line)
        fflush(stdout)
    }

    static func encodedProject(_ project: String) -> String {
        project.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? project
    }

    static func enqueue(_ value: String) throws {
        let target = try Target(value)
        guard try !queuedLinks(in: taskDirectory).contains(target.link) else { return }
        try writeTask(target, in: taskDirectory)
    }

    static func prepareTaskDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private static func queuedLinks(in directory: URL) throws -> Set<String> {
        try prepareTaskDirectory(directory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                options: [.skipsHiddenFiles])
        return Set(files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let task = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let link = task["link"] as? String else { return nil }
            return try? Target(link).link
        })
    }

    private static func writeTask(_ target: Target, in directory: URL) throws {
        let digest = SHA256.hash(data: Data(target.link.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent("\(digest).json")
        if FileManager.default.fileExists(atPath: file.path) {
            return
        }
        let label = "\(target.project.split(separator: "/").last ?? "") \(target.kind == "merge_requests" ? "!" : "#")\(target.number)"
        let task: [String: Any] = ["title": label, "link": target.link,
            "directory": FileManager.default.homeDirectoryForCurrentUser.path, "python": "",
            "arguments": [], "path": "", "added": Date().timeIntervalSince1970]
        let data = try JSONSerialization.data(withJSONObject: task)
        try data.write(to: file, options: .atomic)
    }

    static func sync(host: String) throws {
        try sync(client: GitLab(host: host), directory: taskDirectory)
    }

    static func sync(client: GitLab, directory: URL) throws {
        let requests = try client.list("merge_requests", query: ["scope": "created_by_me", "state": "opened"])
        var visited = try queuedLinks(in: directory)
        for request in requests {
            guard let link = request["web_url"] as? String, let target = try? Target(link),
                  let project = request["project_id"] as? Int, let iid = request["iid"] as? Int,
                  visited.insert(target.link).inserted else { continue }
            let detail = try client.object("projects/\(project)/merge_requests/\(iid)")
            guard detail["state"] as? String == "opened",
                  let head = detail["head_pipeline"] as? [String: Any],
                  let status = head["status"] as? String,
                  !["success", "canceled", "skipped"].contains(status) else { continue }
            try writeTask(target, in: directory)
        }
    }

    static func watch(file: URL) throws {
        let data = try Data(contentsOf: file)
        guard let task = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = task["link"] as? String else {
            throw WorkerError(message: "旧任务缺少 MR 或流水线链接，请重新添加")
        }
        let target = try Target(link)
        let client = try GitLab(host: target.host)
        var lastPipeline: Int?
        var lastProject = target.project
        var baseline: Int?
        var baselineChecked = Date.distantPast
        var traces: [Int: TestTrace] = [:]
        var polling = PollPolicy()
        var idleProgress: (status: String, updatedAt: String?, finishedAt: String?)?
        while true {
            do {
                var project = target.project
                var pipelineID: Int? = target.kind == "pipelines" ? target.number : nil
                var title: String?
                var branch: String?
                if target.kind == "merge_requests" {
                    let mr = try client.object("projects/\(encodedProject(project))/merge_requests/\(target.number)")
                    if ["closed", "merged"].contains(mr["state"] as? String ?? "") {
                        emit(["status": "closed"])
                        return
                    }
                    title = "!\(target.number) · \(mr["title"] as? String ?? "")"
                    branch = mr["source_branch"] as? String
                    if let head = mr["head_pipeline"] as? [String: Any], let id = head["id"] as? Int {
                        pipelineID = id
                        project = (head["project_id"] as? Int).map(String.init) ?? project
                        lastProject = project
                    } else {
                        pipelineID = lastPipeline
                        project = lastProject
                    }
                }
                guard let id = pipelineID else {
                    emit(["status": "discovering", "title": title ?? "等待流水线"])
                    polling.observed("discovering")
                    Thread.sleep(forTimeInterval: polling.interval)
                    continue
                }
                if id != lastPipeline {
                    baseline = nil
                    baselineChecked = .distantPast
                    traces.removeAll()
                    idleProgress = nil
                }
                lastPipeline = id
                let prefix = "projects/\(encodedProject(project))"
                let pipeline = try client.object("\(prefix)/pipelines/\(id)")
                guard let status = pipeline["status"] as? String else { throw WorkerError(message: "流水线状态缺失") }
                let idle = PollPolicy.isIdle(status)
                let revision = (status: status, updatedAt: pipeline["updated_at"] as? String,
                                finishedAt: pipeline["finished_at"] as? String)
                if !idle { idleProgress = nil }
                var output: [String: Any] = ["status": status, "pipeline": id]
                output["branch"] = branch ?? pipeline["ref"]
                output["title"] = title
                output["url"] = pipeline["web_url"]
                output["started_at"] = pipeline["started_at"]
                output["finished_at"] = pipeline["finished_at"]
                output["duration"] = pipeline["duration"]
                if let sha = pipeline["sha"] as? String { output["commit"] = String(sha.prefix(12)) }
                var statusOutput = output
                statusOutput["status_only"] = true
                emit(statusOutput)
                if status == "success" { return }
                if idle, let idleProgress, idleProgress == revision {
                    polling.observed(status)
                    Thread.sleep(forTimeInterval: polling.interval)
                    continue
                }
                do {
                    var traceRequestFailed = false
                    let jobs = try client.list("\(prefix)/pipelines/\(id)/jobs", query: ["include_retried": "false"])
                    let counted = jobs.filter { !($0["status"] as? String == "manual" && $0["allow_failure"] as? Bool == true) }
                    let end = ["success", "failed", "canceled", "skipped"]
                    output["finished"] = counted.filter { end.contains($0["status"] as? String ?? "") }.count
                    output["total"] = counted.count
                    output["active"] = counted.filter { $0["status"] as? String == "running" }.compactMap { $0["name"] as? String }.sorted()
                    let shards = jobs.filter {
                        $0["stage"] as? String == "test" &&
                        (($0["name"] as? String)?.range(of: #"^test(?: [1-9]\d*/[1-9]\d*)?$"#, options: .regularExpression) != nil)
                    }
                    if !shards.isEmpty {
                        let shardIDs = Set(shards.compactMap { $0["id"] as? Int })
                        if shards.allSatisfy({ $0["status"] as? String == "success" }),
                           let reportCount = reportTotal(client: client, prefix: prefix, pipeline: id, expectedIDs: shardIDs) {
                            output["tests_finished"] = reportCount
                            output["tests_total"] = reportCount
                            output["tests_complete"] = true
                            output["tests_partial"] = false
                            emit(output)
                            if idle { idleProgress = revision }
                            polling.observed(status)
                            Thread.sleep(forTimeInterval: polling.interval)
                            continue
                        }
                        if baseline == nil && Date().timeIntervalSince(baselineChecked) > 120 {
                            baselineChecked = Date()
                            baseline = previousTotal(client: client, prefix: prefix, pipeline: pipeline, shardCount: shards.count)
                        }
                        let lock = NSLock()
                        var available = Array(repeating: false, count: shards.count)
                        var updatedTraces = traces
                        let workerCount = min(shards.count, 3)
                        DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
                            for index in stride(from: worker, to: shards.count, by: workerCount) {
                                let shard = shards[index]
                                guard let jobID = shard["id"] as? Int, let status = shard["status"] as? String else { continue }
                                var trace = traces[jobID] ?? TestTrace()
                                let terminal = end.contains(status)
                                let readable = terminal || status == "running" || status == "canceling"
                                let started = !terminal || shard["started_at"] is String
                                do {
                                    if readable, started, !trace.finished {
                                        try autoreleasepool {
                                            try trace.update(client: client, path: "\(prefix)/jobs/\(jobID)/trace", terminal: terminal)
                                        }
                                    }
                                    lock.lock()
                                    updatedTraces[jobID] = trace
                                    available[index] = !terminal || !started || trace.finished
                                    lock.unlock()
                                } catch {
                                    lock.lock()
                                    traceRequestFailed = true
                                    lock.unlock()
                                }
                            }
                        }
                        traces = updatedTraces.filter { shardIDs.contains($0.key) }
                        let count = traces.values.reduce(0) { $0 + $1.count }
                        let partial = available.contains(false)
                        let complete = !partial && traces.count == shards.count &&
                            traces.values.allSatisfy { $0.finalCount != nil }
                        output["tests_finished"] = count
                        output["tests_total"] = complete ? count : baseline
                        output["tests_complete"] = complete
                        output["tests_partial"] = partial
                    }
                    emit(output)
                    if idle, output["tests_partial"] as? Bool != true { idleProgress = revision }
                    if traceRequestFailed && !idle { polling.requestFailed() }
                    else { polling.observed(status) }
                } catch {
                    if idle { polling.observed(status) }
                    else { polling.requestFailed() }
                }
                if ["canceled", "skipped"].contains(status) { exit(1) }
            } catch {
                emit(["status": "retrying", "message": error.localizedDescription])
                polling.requestFailed()
            }
            Thread.sleep(forTimeInterval: polling.interval)
        }
    }

    static func testCount(_ trace: String) -> (count: Int, complete: Bool) {
        var progress = TestTrace()
        progress.consume(Data(trace.utf8), atEnd: true)
        return (progress.count, progress.finalCount != nil)
    }

    static func reportTotal(client: GitLab, prefix: String, pipeline: Int, expectedIDs: Set<Int>) -> Int? {
        guard let report = try? client.object("\(prefix)/pipelines/\(pipeline)/test_report_summary"),
              let suites = report["test_suites"] as? [[String: Any]] else { return nil }
        for suite in suites where suite["name"] as? String == "test" {
            if let ids = suite["build_ids"] as? [Int], Set(ids) == expectedIDs,
               let count = suite["total_count"] as? Int { return count }
        }
        return nil
    }

    static func previousTotal(client: GitLab, prefix: String, pipeline: [String: Any], shardCount: Int) -> Int? {
        guard let id = pipeline["id"] as? Int, let ref = pipeline["ref"] as? String else { return nil }
        func total(ref: String) -> Int? {
            guard let candidates = try? client.json("\(prefix)/pipelines", query: [
                "ref": ref, "status": "success", "order_by": "id", "sort": "desc", "per_page": "10"
            ]) as? [[String: Any]] else { return nil }
            for candidate in candidates.filter({ ($0["id"] as? Int ?? id) < id }).prefix(3) {
                guard let previous = candidate["id"] as? Int,
                      let report = try? client.object("\(prefix)/pipelines/\(previous)/test_report_summary"),
                      let suites = report["test_suites"] as? [[String: Any]] else { continue }
                for suite in suites where suite["name"] as? String == "test" {
                    if let ids = suite["build_ids"] as? [Int], Set(ids).count == shardCount,
                       let count = suite["total_count"] as? Int, count > 0 { return count }
                }
            }
            return nil
        }
        if let count = total(ref: ref) { return count }
        if let project = try? client.object(prefix), let defaultBranch = project["default_branch"] as? String,
           defaultBranch != ref { return total(ref: defaultBranch) }
        return nil
    }
}
