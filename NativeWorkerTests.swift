import Foundation

final class MockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "gitlab.example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let valid = request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "test-token"
        let range = request.value(forHTTPHeaderField: "Range")
        let code = valid ? (range == nil ? 200 : 206) : 401
        let headers = range == nil ? nil : ["Content-Range": "bytes 0-3/4"]
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"status":"running"}"#.utf8))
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
        let invalidClient = GitLab(host: "gitlab.example.com", token: "bad", configuration: configuration)
        precondition((try? invalidClient.object("projects/1/pipelines/1")) == nil)
        let target = try Target("https://gitlab.example.com/group/project/-/merge_requests/12?tab=notes")
        precondition(target.project == "group/project")
        precondition(target.link == "https://gitlab.example.com/group/project/-/merge_requests/12")
        precondition((try? Target("http://gitlab.example.com/group/project/-/merge_requests/12")) == nil)
        precondition((try? Target("https://user@gitlab.example.com/group/project/-/merge_requests/12")) == nil)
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
        print("NativeWorker tests passed")
    }
}
