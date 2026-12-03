import Foundation

final class MockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "gitlab.example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let valid = request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "test-token"
        let range = request.value(forHTTPHeaderField: "Range")
        var code = valid ? (range == nil ? 200 : 206) : 401
        let headers = range == nil ? nil : ["Content-Range": "bytes 0-3/4"]
        var body = range == nil ? #"{"status":"running"}"# : "test"
        if valid {
            switch url.path {
            case "/api/v4/merge_requests":
                body = """
                    [{"web_url":"https://gitlab.example.com/group/project/-/merge_requests/12","project_id":1,"iid":12},
                     {"web_url":"https://gitlab.example.com/group/project/-/merge_requests/13","project_id":1,"iid":13}]
                    """
            case "/api/v4/projects/1/merge_requests/12":
                code = 500
            case "/api/v4/projects/1/merge_requests/13":
                body = #"{"state":"opened","head_pipeline":{"status":"running"}}"#
            default:
                break
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct NativeWorkerTests {
    static func main() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockProtocol.self]
        let client = GitLab(host: "gitlab.example.com", token: "test-token", configuration: configuration)
        let response = try client.object("projects/1/pipelines/1")
        precondition(response["status"] as? String == "running")
        let (_, ranged) = try client.fetch("projects/1/jobs/1/trace", range: "0-")
        precondition(ranged.statusCode == 206 && ranged.value(forHTTPHeaderField: "Content-Range") == "bytes 0-3/4")
        let downloaded = try client.readTrace("projects/1/jobs/1/trace", offset: 0) { file, response in
            precondition(response.statusCode == 206)
            return try file.read(upToCount: 4)
        }
        precondition(downloaded == Data("test".utf8))
        let invalidClient = GitLab(host: "gitlab.example.com", token: "bad", configuration: configuration)
        precondition((try? invalidClient.object("projects/1/pipelines/1")) == nil)
        let target = try Target("https://gitlab.example.com/group/project/-/merge_requests/12?tab=notes")
        precondition(target.project == "group/project")
        precondition(target.link == "https://gitlab.example.com/group/project/-/merge_requests/12")
        precondition((try? Target("http://gitlab.example.com/group/project/-/merge_requests/12")) == nil)
        precondition((try? Target("https://user@gitlab.example.com/group/project/-/merge_requests/12")) == nil)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try NativeWorker.prepareTaskDirectory(temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let queued = try JSONSerialization.data(withJSONObject: ["link": target.link + "?tab=notes"])
        try queued.write(to: temporary.appendingPathComponent("existing.json"))
        try NativeWorker.sync(client: client, directory: temporary)
        try NativeWorker.sync(client: client, directory: temporary)
        let files = try FileManager.default.contentsOfDirectory(atPath: temporary.path)
        precondition(files.count == 2)

        var polling = PollPolicy()
        polling.observed("failed")
        precondition(polling.interval == 60)
        for interval in [15.0, 30, 60, 120, 120] {
            polling.requestFailed()
            precondition(polling.interval == interval)
        }
        polling.observed("manual")
        precondition(polling.interval == 60)
        polling.observed("running")
        precondition(polling.interval == 15)
        polling.requestFailed()
        precondition(polling.interval == 15)

        let traceFile = temporary.appendingPathComponent("trace")
        var trace = TestTrace()
        let first = "[INFO] Tests run: 4, Failures: 0, Errors: 0, Skipped: 0 -- in ExampleTest\n"
        let second = "[INFO] Tests run: 9, Failures: 0, Errors: 0, Skipped: 0"
        let split = first.utf8.count
        let total = split + second.utf8.count
        try Data(first.utf8).write(to: traceFile)
        func consume(_ statusCode: Int, range: String? = nil, terminal: Bool = false) throws -> Bool {
            let handle = try FileHandle(forReadingFrom: traceFile)
            defer { try? handle.close() }
            let http = HTTPURLResponse(url: URL(string: target.link)!, statusCode: statusCode, httpVersion: nil,
                                       headerFields: range.map { ["Content-Range": $0] })!
            return try trace.consumeDownload(handle, response: http, terminal: terminal)
        }
        let firstReset = try consume(206, range: "bytes 0-\(split - 1)/\(total)", terminal: true)
        precondition(!firstReset && trace.count == 4 && !trace.finished)
        try Data(second.utf8).write(to: traceFile)
        let secondReset = try consume(206, range: "bytes \(split)-\(total - 1)/\(total)", terminal: true)
        precondition(!secondReset && trace.count == 9 && trace.finished)
        let truncated = try consume(416, range: "bytes */\(split)")
        precondition(truncated)
        trace = TestTrace()
        try Data(first.utf8).write(to: traceFile)
        _ = try consume(200)
        try Data((first + second).utf8).write(to: traceFile)
        _ = try consume(200)
        _ = try consume(416, range: "bytes */\(total)", terminal: true)
        precondition(trace.count == 9 && trace.finished)

        let partial = NativeWorker.testCount("""
        [INFO] Tests run: 3, Failures: 0, Errors: 0, Skipped: 0 -- in ExampleTest
        [INFO] Tests run: 4, Failures: 0, Errors: 0, Skipped: 0 -- in OtherTest
        """)
        precondition(partial.count == 7 && !partial.complete)
        let complete = NativeWorker.testCount("""
        [INFO] Tests run: 3, Failures: 0, Errors: 0, Skipped: 0 -- in ExampleTest
        [INFO] Tests run: 8, Failures: 0, Errors: 0, Skipped: 0
        """)
        precondition(complete.count == 8 && complete.complete)
        let colored = NativeWorker.testCount("\u{001B}[32m[INFO] Tests run: 6, Failures: 0, Errors: 0, Skipped: 0\u{001B}[0m")
        precondition(colored.count == 6 && colored.complete)
        var streaming = TestTrace()
        streaming.consume(Data("[INFO] Tests ru".utf8), atEnd: false)
        precondition(streaming.count == 0)
        streaming.consume(Data("n: 3, Failures: 0, Errors: 0, Skipped: 0 -- in ExampleTest\r\n".utf8), atEnd: false)
        precondition(streaming.count == 3)
        streaming.consume(Data("[INFO] Tests run: 4, Failures: 0, Errors: 0, Skipped: 0 -- in ExampleTest\n".utf8), atEnd: false)
        precondition(streaming.count == 4)
        let noise = Data(String(repeating: "Unrelated test output\n", count: 50_000).utf8)
        for _ in 0..<128 { streaming.consume(noise, atEnd: false) }
        streaming.consume(Data(repeating: 65, count: 128 * 1024), atEnd: false)
        streaming.consume(Data("\n[INFO] Tests run: 8, Failures: 0, Errors: 0, Skipped: 0".utf8), atEnd: true)
        precondition(streaming.finished && streaming.finalCount == 8 && streaming.count == 8)
        print("NativeWorker tests passed")
    }
}
