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
        guard var components = URLComponents(string: "https://\(host)/api/v4/\(path)") else {
            throw WorkerError(message: "无效的 GitLab 主机")
        }
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw WorkerError(message: "无法构造 GitLab 请求") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN")
        if let range { request.setValue("bytes=\(range)", forHTTPHeaderField: "Range") }
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<(Data, HTTPURLResponse), Error>?
        session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error { result = .failure(error); return }
            guard let response = response as? HTTPURLResponse else {
                result = .failure(WorkerError(message: "无效的 GitLab 响应")); return
            }
            guard (200..<300).contains(response.statusCode) || (range != nil && response.statusCode == 416) else {
                result = .failure(WorkerError(message: "GitLab 请求失败（HTTP \(response.statusCode)）")); return
            }
            result = .success((data ?? Data(), response))
        }.resume()
        guard semaphore.wait(timeout: .now() + 35) == .success, let result else {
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
        try FileManager.default.createDirectory(at: taskDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let existing = try FileManager.default.contentsOfDirectory(at: taskDirectory, includingPropertiesForKeys: nil)
        for file in existing where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let task = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let link = task["link"] as? String, (try? Target(link).link) == target.link { return }
        }
        let digest = SHA256.hash(data: Data(target.link.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = taskDirectory.appendingPathComponent("\(digest).json")
        let label = "\(target.project.split(separator: "/").last ?? "") \(target.kind == "merge_requests" ? "!" : "#")\(target.number)"
        let task: [String: Any] = ["title": label, "link": target.link,
            "directory": FileManager.default.homeDirectoryForCurrentUser.path, "python": "",
            "arguments": [], "path": "", "added": Date().timeIntervalSince1970]
        let data = try JSONSerialization.data(withJSONObject: task)
        try data.write(to: file, options: .atomic)
    }

    static func sync(host: String) throws {
        let client = try GitLab(host: host)
        let requests = try client.list("merge_requests", query: ["scope": "created_by_me", "state": "opened"])
        for request in requests {
            guard let link = request["web_url"] as? String, let project = request["project_id"] as? Int,
                  let iid = request["iid"] as? Int else { continue }
            let detail = try client.object("projects/\(project)/merge_requests/\(iid)")
            guard detail["state"] as? String == "opened",
                  let head = detail["head_pipeline"] as? [String: Any],
                  let status = head["status"] as? String,
                  !["success", "canceled", "skipped"].contains(status) else { continue }
            try enqueue(link)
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
        var traces: [Int: Data] = [:]
        while true {
            do {
                var project = target.project
                var pipelineID: Int? = target.kind == "pipelines" ? target.number : nil
                var title: String?
                var branch: String?
                if target.kind == "merge_requests" {
                    let mr = try client.object("projects/\(encodedProject(project))/merge_requests/\(target.number)")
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
                    Thread.sleep(forTimeInterval: 15)
                    continue
                }
                if id != lastPipeline {
                    baseline = nil
                    baselineChecked = .distantPast
                    traces.removeAll()
                }
                lastPipeline = id
                let prefix = "projects/\(encodedProject(project))"
                let pipeline = try client.object("\(prefix)/pipelines/\(id)")
                guard let status = pipeline["status"] as? String else { throw WorkerError(message: "流水线状态缺失") }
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
                do {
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
                            Thread.sleep(forTimeInterval: 15)
                            continue
                        }
                        if baseline == nil && Date().timeIntervalSince(baselineChecked) > 120 {
                            baselineChecked = Date()
                            baseline = previousTotal(client: client, prefix: prefix, pipeline: pipeline, shardCount: shards.count)
                        }
                        let lock = NSLock()
                        var results: [(Int, Bool)?] = Array(repeating: nil, count: shards.count)
                        var updatedTraces = traces
                        DispatchQueue.concurrentPerform(iterations: shards.count) { index in
                            guard let jobID = shards[index]["id"] as? Int else { return }
                            do {
                                let previous = traces[jobID] ?? Data()
                                let (body, response) = try client.fetch("\(prefix)/jobs/\(jobID)/trace", range: "\(previous.count)-")
                                let trace: Data
                                switch response.statusCode {
                                case 200: trace = body
                                case 206:
                                    let expected = "bytes \(previous.count)-"
                                    guard response.value(forHTTPHeaderField: "Content-Range")?.hasPrefix(expected) == true else {
                                        throw WorkerError(message: "测试日志字节范围不连续")
                                    }
                                    trace = previous + body
                                case 416:
                                    let header = response.value(forHTTPHeaderField: "Content-Range") ?? ""
                                    let size = header.hasPrefix("bytes */") ? Int(header.dropFirst(8)) : nil
                                    trace = size.map { $0 < previous.count } == true
                                        ? try client.data("\(prefix)/jobs/\(jobID)/trace") : previous
                                default: throw WorkerError(message: "无法读取测试日志")
                                }
                                let result = testCount(String(decoding: trace, as: UTF8.self))
                                lock.lock()
                                updatedTraces[jobID] = trace
                                results[index] = (result.count, result.complete)
                                lock.unlock()
                            } catch {}
                        }
                        traces = updatedTraces.filter { shardIDs.contains($0.key) }
                        let count = results.compactMap { $0?.0 }.reduce(0, +)
                        let partial = results.contains { $0 == nil }
                        let complete = !partial && results.allSatisfy { $0?.1 == true }
                        output["tests_finished"] = count
                        output["tests_total"] = complete ? count : baseline
                        output["tests_complete"] = complete
                        output["tests_partial"] = partial
                    }
                    emit(output)
                } catch {}
                if ["canceled", "skipped"].contains(status) { exit(1) }
            } catch {
                emit(["status": "retrying", "message": error.localizedDescription])
            }
            Thread.sleep(forTimeInterval: 15)
        }
    }

    static func testCount(_ trace: String) -> (count: Int, complete: Bool) {
        let pattern = #"\[(?:INFO|WARNING|ERROR)\]\s+Tests run: (\d+), Failures: \d+, Errors: \d+, Skipped: \d+(.*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return (0, false) }
        var classes: [String: Int] = [:]
        var final: Int?
        for line in trace.components(separatedBy: .newlines) {
            let clean = line.replacingOccurrences(of: "\u{001B}\\[[0-9;]*m", with: "", options: .regularExpression)
            let range = NSRange(clean.startIndex..., in: clean)
            guard let match = regex.firstMatch(in: clean, range: range),
                  let countRange = Range(match.range(at: 1), in: clean),
                  let suffixRange = Range(match.range(at: 2), in: clean),
                  let count = Int(clean[countRange]) else { continue }
            let suffix = String(clean[suffixRange]).trimmingCharacters(in: .whitespaces)
            if let marker = suffix.range(of: "-- in ", options: .backwards) {
                classes[String(suffix[marker.upperBound...])] = count
            } else if suffix.isEmpty || suffix.hasPrefix(", Flakes:") || suffix.hasPrefix("<<<") {
                final = count
            }
        }
        return (final ?? classes.values.reduce(0, +), final != nil)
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
