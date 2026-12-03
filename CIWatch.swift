import AppKit
import SwiftUI
import UserNotifications

struct Snapshot: Decodable {
    let status: String
    let branch: String?
    let commit: String?
    let pipeline: Int?
    let url: URL?
    let title: String?
    let finished: Int?
    let startedAt: String?
    let finishedAt: String?
    let duration: TimeInterval?
    let total: Int?
    let active: [String]?
    let message: String?
    let testsFinished: Int?
    let testsTotal: Int?
    let testsComplete: Bool?
    let testsPartial: Bool?
    let statusOnly: Bool?

    enum CodingKeys: String, CodingKey {
        case status, branch, commit, pipeline, url, title, finished, total, active, message, duration
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case testsFinished = "tests_finished"
        case testsTotal = "tests_total"
        case testsComplete = "tests_complete"
        case testsPartial = "tests_partial"
        case statusOnly = "status_only"
    }

    var finishedDate: Date? { Self.parseDate(finishedAt) }

    var runningSince: Date? {
        guard status == "running" || status == "canceling" else { return nil }
        return Self.parseDate(startedAt)
    }

    var finalDuration: TimeInterval? {
        guard ["success", "failed", "canceled", "skipped"].contains(status) else { return nil }
        if let start = Self.parseDate(startedAt), let finish = finishedDate, finish >= start {
            return finish.timeIntervalSince(start)
        }
        return duration.flatMap { $0 >= 0 ? $0 : nil }
    }

    static func durationText(_ duration: TimeInterval) -> String {
        let seconds = Int(duration.rounded(.down))
        let hours = seconds / 3600
        let minutes = seconds / 60 % 60
        let remainder = seconds % 60
        if hours > 0 { return "\(hours) 小时 \(minutes) 分 \(remainder) 秒" }
        if minutes > 0 { return "\(minutes) 分 \(remainder) 秒" }
        return "\(remainder) 秒"
    }

    private static func parseDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        return fractionalDate.date(from: value) ?? date.date(from: value)
    }

    private static let date = ISO8601DateFormatter()
    private static let fractionalDate: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter
    }()

    var label: String {
        switch status {
        case "discovering": return "等待 GitLab 创建流水线"
        case "created": return "流水线已创建"
        case "pending", "preparing": return "等待 Runner"
        case "running": return "流水线运行中"
        case "waiting_for_resource": return "等待 CI 资源"
        case "scheduled": return "已计划"
        case "manual": return "等待手动操作"
        case "success": return "流水线成功"
        case "failed": return "流水线失败"
        case "canceled": return "流水线已取消"
        case "canceling": return "正在取消流水线"
        case "skipped": return "流水线已跳过"
        case "closed": return "MR 已关闭"
        default: return status
        }
    }
}

struct WatchRequest: Decodable {
    let title: String
    let link: URL?
    let directory: String
    let python: String
    let arguments: [String]
    let path: String
    let added: Double
}

struct PipelineResult {
    let identifier: String
    let title: String
    let body: String
    let url: URL

    init?(snapshot: Snapshot, request: WatchRequest, added: Double? = nil) {
        guard snapshot.status == "success" || snapshot.status == "failed",
              let pipeline = snapshot.pipeline,
              let url = snapshot.url,
              let finished = snapshot.finishedDate,
              finished.timeIntervalSince1970 >= (added ?? request.added) else { return nil }
        identifier = "\(url.absoluteString)|\(snapshot.status)|\(finished.timeIntervalSince1970)"
        title = "GitLab CI · \(snapshot.label)"
        let elapsed = snapshot.finalDuration.map { " · 耗时 \(Snapshot.durationText($0))" } ?? ""
        body = "\(snapshot.title ?? snapshot.branch ?? request.title) · #\(pipeline)\(elapsed)"
        self.url = url
    }

}

final class ResultNotifications: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private let defaults = UserDefaults.standard
    private let storageKey = "NotifiedPipelineResults"
    private lazy var sent = Set(defaults.stringArray(forKey: storageKey) ?? [])
    private var pending: Set<String> = []

    func start() {
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, error in
            if let error { NSLog("CI Watch notification permission: %@", error.localizedDescription) }
        }
    }

    func post(_ result: PipelineResult) {
        let identifier = result.identifier
        guard !sent.contains(identifier), pending.insert(identifier).inserted else { return }
        let content = UNMutableNotificationContent()
        content.title = result.title
        content.body = result.body
        content.sound = .default
        content.userInfo = ["pipelineURL": result.url.absoluteString]
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] allowed, error in
            guard let self else { return }
            guard allowed else {
                DispatchQueue.main.async { self.finish(identifier, sent: false, error: error) }
                return
            }
            self.center.add(request) { error in
                DispatchQueue.main.async { self.finish(identifier, sent: error == nil, error: error) }
            }
        }
    }

    private func finish(_ identifier: String, sent delivered: Bool, error: Error?) {
        pending.remove(identifier)
        if let error { NSLog("CI Watch notification: %@", error.localizedDescription) }
        guard delivered else { return }
        sent.insert(identifier)
        defaults.set(Array(sent), forKey: storageKey)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completion([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completion: @escaping () -> Void
    ) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let link = response.notification.request.content.userInfo["pipelineURL"] as? String,
              let url = URL(string: link), url.scheme == "https", url.host != nil else {
            completion()
            return
        }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
            completion()
        }
    }
}

final class Watch: ObservableObject, Identifiable {
    let id: URL
    let request: WatchRequest
    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var problem: String?
    @Published private(set) var retrying = false
    @Published private(set) var ended = false
    private let notifications: ResultNotifications
    private let onFinished: (Watch) -> Void
    private let onUpdate: (Watch) -> Void
    private(set) var notificationAdded: Double
    private var process: Process?

    init(file: URL, request: WatchRequest, notifications: ResultNotifications,
         onFinished: @escaping (Watch) -> Void, onUpdate: @escaping (Watch) -> Void) {
        id = file
        self.request = request
        self.notifications = notifications
        self.onFinished = onFinished
        self.onUpdate = onUpdate
        let stored = UserDefaults.standard.object(forKey: "NotificationStart:\(file.path)") as? Double
        self.notificationAdded = min(request.added, stored ?? request.added)
    }

    func start() {
        guard process == nil else { return }
        snapshot = nil
        problem = nil
        retrying = false
        ended = false
        let worker = Process()
        worker.currentDirectoryURL = URL(fileURLWithPath: request.directory, isDirectory: true)
        worker.executableURL = Bundle.main.executableURL
        worker.arguments = ["--request-file", id.path]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = request.path
        worker.environment = environment
        worker.standardInput = FileHandle.nullDevice
        let output = Pipe()
        worker.standardOutput = output
        worker.standardError = output
        do {
            try worker.run()
            process = worker
        } catch {
            problem = error.localizedDescription
            ended = true
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let decoder = JSONDecoder()
            let reader = output.fileHandleForReading
            var pending = Data()
            var lastDiagnostic: String?
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    if let update = try? decoder.decode(Snapshot.self, from: line) {
                        DispatchQueue.main.async { [weak self] in self?.receive(update) }
                    } else {
                        lastDiagnostic = String(data: line, encoding: .utf8)
                    }
                }
            }
            worker.waitUntilExit()
            let diagnostic = lastDiagnostic
            let exitCode = worker.terminationStatus
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.process = nil
                self.ended = true
                self.retrying = false
                if exitCode == 0 && ["success", "closed"].contains(self.snapshot?.status ?? "") {
                    self.onFinished(self)
                    return
                }
                guard self.problem == nil, exitCode != 0 else { return }
                let reportedResults = ["failed", "canceled", "manual", "skipped"]
                if exitCode == 1, let status = self.snapshot?.status, reportedResults.contains(status) {
                    return
                }
                self.problem = diagnostic ?? "监听进程已退出（\(exitCode)）"
            }
        }
    }

    func stop() {
        if let process, process.isRunning {
            process.terminate()
        }
    }

    func includeNotifications(since added: Double) {
        notificationAdded = min(notificationAdded, added)
        UserDefaults.standard.set(notificationAdded, forKey: "NotificationStart:\(id.path)")
        if let snapshot, let result = PipelineResult(snapshot: snapshot, request: request, added: notificationAdded) {
            notifications.post(result)
        }
    }

    private func receive(_ update: Snapshot) {
        retrying = update.status == "retrying"
        problem = update.message
        if !retrying && update.status != "error" {
            if update.statusOnly != true || snapshot?.pipeline != update.pipeline ||
                snapshot?.url != update.url || snapshot?.status != update.status ||
                snapshot?.startedAt != update.startedAt || snapshot?.finishedAt != update.finishedAt ||
                snapshot?.duration != update.duration {
                snapshot = update
            }
            if let result = PipelineResult(snapshot: update, request: request, added: notificationAdded) {
                notifications.post(result)
            }
            onUpdate(self)
        }
    }
}

final class WatchList: ObservableObject {
    let notifications = ResultNotifications()
    @Published private(set) var watched: [Watch] = []
    @Published private(set) var error: String?
    @Published private(set) var adding = false
    @Published private(set) var syncing = false
    @Published private(set) var syncError: String?
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let tasks = NativeWorker.taskDirectory

    func refresh() {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: tasks, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ).filter { $0.pathExtension == "json" }
        } catch {
            return
        }
        let known = Set(watched.map(\.id))
        let incoming = files.filter { !known.contains($0) }.compactMap { file -> Watch? in
            guard let data = try? Data(contentsOf: file),
                  let request = try? JSONDecoder().decode(WatchRequest.self, from: data) else { return nil }
            return Watch(file: file, request: request, notifications: notifications, onFinished: { [weak self] watch in
                guard let self, self.watched.contains(where: { $0 === watch }) else { return }
                self.remove(watch)
            }, onUpdate: { [weak self] watch in self?.reconcileDuplicates(for: watch) })
        }
        let present = Set(files)
        let removed = watched.filter { !present.contains($0.id) }
        guard !incoming.isEmpty || !removed.isEmpty else { return }
        removed.forEach { $0.stop() }
        watched = (watched.filter { present.contains($0.id) } + incoming)
            .sorted { $0.request.added > $1.request.added }
        incoming.forEach { $0.start() }
    }

    func add(_ link: String, completed: @escaping (Bool) -> Void) {
        guard !adding else { return }
        adding = true
        error = nil
        runCommand(["--queue-only", "--url", link], failure: "添加监听失败") { problem in
            self.error = problem
            self.adding = false
            self.refresh()
            completed(problem == nil)
        }
    }

    func sync() {
        guard !syncing else { return }
        guard let host = UserDefaults.standard.string(forKey: "GitLabHost")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return
        }
        syncing = true
        runCommand(["--sync", host], failure: "同步 MR 失败") { problem in
            self.syncError = problem
            self.syncing = false
            self.refresh()
        }
    }

    private func runCommand(_ arguments: [String], failure: String, completed: @escaping (String?) -> Void) {
        let path = "/opt/homebrew/bin:/usr/local/bin:\(home.path)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        DispatchQueue.global(qos: .userInitiated).async {
            let worker = Process()
            worker.executableURL = Bundle.main.executableURL
            worker.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = path
            worker.environment = environment
            worker.standardInput = FileHandle.nullDevice
            let output = Pipe()
            worker.standardOutput = output
            worker.standardError = output
            let problem: String?
            do {
                try worker.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                worker.waitUntilExit()
                let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                problem = worker.terminationStatus == 0 ? nil : (message.isEmpty ? failure : message)
            } catch {
                problem = error.localizedDescription
            }
            DispatchQueue.main.async {
                completed(problem)
            }
        }
    }

    func remove(_ watch: Watch) {
        do {
            try FileManager.default.removeItem(at: watch.id)
        } catch let failure as CocoaError where failure.code == .fileNoSuchFile {
        } catch {
            self.error = error.localizedDescription
            return
        }
        watch.stop()
        UserDefaults.standard.removeObject(forKey: "NotificationStart:\(watch.id.path)")
        watched.removeAll { $0.id == watch.id }
    }

    private func reconcileDuplicates(for watch: Watch) {
        guard let url = watch.snapshot?.url,
              watched.contains(where: { $0 === watch }) else { return }
        let matches = watched.filter { $0.snapshot?.url == url }
        let mergeRequests = matches.filter { $0.request.link?.path.contains("/-/merge_requests/") == true }
        guard mergeRequests.count == 1, let preferred = mergeRequests.first else { return }
        for duplicate in matches where duplicate !== preferred && duplicate.request.link?.path.contains("/-/merge_requests/") != true {
            preferred.includeNotifications(since: duplicate.notificationAdded)
            remove(duplicate)
        }
    }

    func stop() {
        watched.forEach { $0.stop() }
    }
}

struct MenuView: View {
    @ObservedObject var watches: WatchList
    @State private var link = ""
    @AppStorage("GitLabHost") private var gitLabHost = ""
    @State private var hostDraft = ""
    @State private var tokenDraft = ""
    @State private var credentialError: String?
    @State private var editingHost = false
    @FocusState private var linkFocused: Bool

    private var linkValue: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if watches.watched.isEmpty {
                emptyState
            } else {
                HStack(spacing: 6) {
                    Text("监听任务").font(.caption.weight(.semibold))
                    Text(watches.watched.count.formatted())
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 8)
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(watches.watched) { watch in
                            WatchView(watch: watch, remove: { watches.remove(watch) })
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { hostDraft = gitLabHost }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(.indigo.gradient, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                Text("CI Watch").font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: watches.sync) {
                    Label(watches.syncing ? "同步中…" : "同步我的 MR", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .disabled(watches.syncing)
                Button {
                    hostDraft = gitLabHost
                    editingHost.toggle()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .help("配置 GitLab 主机")
            }

            if gitLabHost.isEmpty || editingHost {
                VStack(alignment: .leading, spacing: 6) {
                    Text("配置 GitLab 主机以自动同步 MR")
                        .font(.caption.weight(.medium))
                    HStack {
                        TextField("例如 gitlab.example.com", text: $hostDraft)
                            .textFieldStyle(.roundedBorder)
                        Button("保存") {
                            let host = hostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            do {
                                if !tokenDraft.isEmpty { try GitLabCredentials.save(tokenDraft, host: host) }
                                guard try GitLabCredentials.load(host: host) != nil else {
                                    credentialError = "请输入 GitLab 访问令牌"
                                    return
                                }
                            } catch {
                                credentialError = error.localizedDescription
                                return
                            }
                            gitLabHost = host
                            tokenDraft = ""
                            credentialError = nil
                            editingHost = false
                            watches.sync()
                        }
                        .disabled(hostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  hostDraft.contains("/") || hostDraft.contains(" "))
                    }
                    SecureField("GitLab 访问令牌（保存到钥匙串）", text: $tokenDraft)
                        .textFieldStyle(.roundedBorder)
                    Text(credentialError ?? "需要具有 read_api 权限的访问令牌。")
                        .font(.caption2)
                        .foregroundStyle(credentialError == nil ? Color.secondary : Color.red)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "link")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("GitLab MR 或流水线链接", text: $link)
                    .font(.callout)
                    .textFieldStyle(.plain)
                    .focused($linkFocused)
                    .disabled(watches.adding)
                    .onSubmit(add)
                Button(action: add) {
                    Label(watches.adding ? "添加中…" : "添加", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
                .disabled(watches.adding || linkValue.isEmpty)
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(linkFocused ? Color.accentColor : Color.primary.opacity(0.10))
                    .allowsHitTesting(false)
            }

            if let error = watches.error ?? watches.syncError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .help(error)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.path")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.indigo)
                .frame(width: 48, height: 48)
                .background(Color.indigo.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)
            Text("暂无监听任务").font(.callout.weight(.semibold))
            Text("粘贴链接，或同步你在 GitLab 上的 MR。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func add() {
        let value = linkValue
        guard !value.isEmpty else { return }
        watches.add(value) { added in
            if added { link = "" }
        }
    }
}

struct WatchView: View {
    @ObservedObject var watch: Watch
    let remove: () -> Void

    var body: some View {
        let snapshot = watch.snapshot
        let title = snapshot?.title ?? watch.request.title
        let watchingTests = snapshot?.testsFinished != nil
        let estimated = watchingTests && snapshot?.testsComplete != true
        let finished = snapshot?.testsFinished ?? snapshot?.finished ?? 0
        let total = (watchingTests ? snapshot?.testsTotal : snapshot?.total) ?? 0
        let percent = total > 0 ? min(finished * 100 / total, estimated ? 99 : 100) : 0
        let fraction = total > 0
            ? min(Double(finished) / Double(total), estimated ? 0.99 : 1)
            : 0
        let status = statusAppearance
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(title)
                HStack(spacing: 8) {
                    if let url = snapshot?.url ?? watch.request.link {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right")
                                .frame(width: 22, height: 22)
                        }
                        .help("在 GitLab 中打开")
                        .accessibilityLabel("在 GitLab 中打开")
                    }
                    Button(action: remove) {
                        Image(systemName: "xmark")
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .help("移除监听")
                    .accessibilityLabel("移除监听")
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Label {
                    Text(status.title)
                } icon: {
                    Image(systemName: status.icon).foregroundStyle(status.tint)
                }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(status.tint.opacity(0.13), in: Capsule())
                if let start = snapshot?.runningSince {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        elapsedLabel(max(0, context.date.timeIntervalSince(start)))
                    }
                } else if let duration = snapshot?.finalDuration {
                    elapsedLabel(duration)
                }
                if let pipeline = snapshot?.pipeline {
                    Text("#\(String(pipeline))")
                }
                if let commit = snapshot?.commit {
                    Text(String(commit.prefix(8))).monospaced()
                }
                Spacer(minLength: 0)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)

            if total > 0 {
                let value = "\(estimated ? "≈" : "")\(percent)%"
                VStack(spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        progressCaption(snapshot)
                        Spacer(minLength: 0)
                        Text(value)
                            .font(.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit())
                    }
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.10))
                            Capsule().fill(status.tint.gradient)
                                .frame(width: geometry.size.width * max(0, fraction))
                        }
                    }
                    .frame(height: 6)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(progressLabel(snapshot))
                .accessibilityValue(value)
            } else if snapshot?.pipeline == nil && (watch.problem == nil || watch.retrying) {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
                    .accessibilityLabel("等待流水线")
            } else if snapshot?.pipeline != nil {
                progressCaption(snapshot)
            }

            if let problem = watch.problem {
                Text(problem).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(3).textSelection(.enabled).help(problem)
            } else if let active = snapshot?.active, !active.isEmpty {
                let jobs = active.joined(separator: "、")
                Text("运行中 · \(jobs)")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).help(jobs)
            } else if snapshot?.status == "failed" {
                Text("等待同一条流水线重试").font(.caption2).foregroundStyle(.secondary)
            }
            if snapshot?.testsPartial == true && watch.problem == nil {
                Text("部分分片日志暂不可读")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if watch.ended && watch.problem != nil {
                Button("重新查询", action: watch.start)
                    .font(.caption.weight(.medium)).buttonStyle(.bordered)
            }
        }
        .padding(11)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(Color.primary.opacity(0.09))
                .allowsHitTesting(false)
        }
    }

    private func elapsedLabel(_ duration: TimeInterval) -> some View {
        Label(Snapshot.durationText(duration), systemImage: "clock")
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("耗时 \(Snapshot.durationText(duration))")
    }

    private func progressCaption(_ snapshot: Snapshot?) -> some View {
        Text(progressLabel(snapshot))
            .monospacedDigit()
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
    }

    private func progressLabel(_ snapshot: Snapshot?) -> String {
        if let finished = snapshot?.testsFinished {
            guard let total = snapshot?.testsTotal else { return "\(finished) 个用例已有结果 · 总量待确认" }
            if snapshot?.testsComplete == true { return "测试完成 · \(finished) 个用例已有结果" }
            if finished >= total { return "\(finished) 个用例已有结果 · 达到历史总量" }
            return "\(finished) / 约 \(total) 个用例已有结果"
        }
        if let finished = snapshot?.finished, let total = snapshot?.total, total > 0 {
            return "\(finished) / \(total) 个作业已结束"
        }
        return "暂无计入进度的作业"
    }

    private var statusAppearance: (title: String, icon: String, tint: Color) {
        if watch.retrying { return ("连接中断，正在重试", "arrow.clockwise", .orange) }
        if watch.problem != nil { return ("监听出错", "exclamationmark.circle", .red) }
        guard let snapshot = watch.snapshot else { return ("正在连接", "clock", .secondary) }
        switch snapshot.status {
        case "running": return ("运行中", "play.fill", .accentColor)
        case "failed": return ("失败", "xmark.circle.fill", .red)
        case "success": return ("成功", "checkmark.circle.fill", .green)
        case "manual": return ("等待手动操作", "hand.raised", .orange)
        default: return (snapshot.label, "clock", .secondary)
        }
    }
}

final class WatchPanel: NSPanel {
    static let preferredSize = NSSize(width: 460, height: 467)
    var dismiss: (() -> Void)?

    override var canBecomeKey: Bool { true }

    func pasteLink(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        guard isKeyWindow, modifiers == .command, event.charactersIgnoringModifiers == "v",
              let editor = firstResponder as? NSTextView, editor.isFieldEditor, editor.isEditable else {
            return false
        }
        editor.paste(nil)
        return true
    }

    static func frame(below anchor: NSRect, within visible: NSRect) -> NSRect {
        let margin = min(8, visible.width / 4, visible.height / 4)
        let available = visible.insetBy(dx: margin, dy: margin)
        let width = min(preferredSize.width, available.width)
        let height = min(preferredSize.height, available.height)
        let x = min(max(anchor.maxX - width, available.minX), available.maxX - width)
        let top = min(max(anchor.minY - margin, available.minY + height), available.maxY)
        return NSRect(x: x, y: top - height, width: width, height: height)
    }

    override func cancelOperation(_ sender: Any?) {
        dismiss?()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let watches = WatchList()
    private lazy var panel = makePanel()
    private var statusItem: NSStatusItem?
    private var taskDirectorySource: DispatchSourceFileSystemObject?
    private var taskDirectoryRetry: Timer?
    private var syncTimer: Timer?
    private var outsideClickMonitor: Any?
    private var pasteMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        watches.notifications.start()
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if let panel = (event.window ?? NSApp.keyWindow) as? WatchPanel, panel.pasteLink(with: event) {
                return nil
            }
            return event
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(systemSymbolName: "waveform.path", accessibilityDescription: "GitLab CI")
        icon?.isTemplate = true
        item.button?.image = icon
        item.button?.toolTip = "GitLab CI · 右键可退出"
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        observeTaskDirectory()
        let sync = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.watches.sync() }
        RunLoop.main.add(sync, forMode: .common)
        syncTimer = sync
        watches.sync()
    }

    private func observeTaskDirectory() {
        taskDirectorySource?.cancel()
        taskDirectorySource = nil
        let directory = NativeWorker.taskDirectory
        let descriptor: Int32
        do {
            try NativeWorker.prepareTaskDirectory(directory)
            descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC)
        } catch {
            descriptor = -1
        }
        guard descriptor >= 0 else {
            if taskDirectoryRetry == nil {
                let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                    self?.observeTaskDirectory()
                }
                RunLoop.main.add(timer, forMode: .common)
                taskDirectoryRetry = timer
            }
            watches.refresh()
            return
        }
        taskDirectoryRetry?.invalidate()
        taskDirectoryRetry = nil
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .revoke], queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self, let events = self.taskDirectorySource?.data else { return }
            if !events.intersection([.delete, .rename, .revoke]).isEmpty {
                self.observeTaskDirectory()
            } else {
                self.watches.refresh()
            }
        }
        source.setCancelHandler { close(descriptor) }
        taskDirectorySource = source
        source.resume()
        watches.refresh()
    }

    private func makePanel() -> WatchPanel {
        let panel = WatchPanel(
            contentRect: NSRect(origin: .zero, size: WatchPanel.preferredSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.title = "GitLab CI"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.dismiss = { [weak self] in self?.hidePanel() }
        let background = RoundedRectangle(cornerRadius: 16)
        let view = MenuView(watches: watches)
            .background(.regularMaterial, in: background)
            .clipShape(background)
            .overlay {
                background.strokeBorder(Color.primary.opacity(0.12)).allowsHitTesting(false)
            }
        let content = NSHostingView(rootView: view)
        content.sizingOptions = []
        panel.contentView = content
        return panel
    }

    @objc private func statusItemClicked(_ button: NSStatusBarButton) {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp ||
               (event.type == .leftMouseUp && event.modifierFlags.contains(.control)) {
            hidePanel()
            let menu = NSMenu()
            let quit = menu.addItem(
                withTitle: "退出 CI Watch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"
            )
            quit.target = NSApp
            menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: button.bounds.minY), in: button)
            return
        }
        if panel.isVisible && panel.occlusionState.contains(.visible) {
            hidePanel()
            return
        }
        guard positionPanel() else { return }
        watches.refresh()
        panel.makeKeyAndOrderFront(nil)
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                guard let self else { return }
                let point = NSEvent.mouseLocation
                if !self.panel.frame.contains(point) && self.statusButtonFrame?.contains(point) != true {
                    self.hidePanel()
                }
            }
        }
    }

    private var statusButtonFrame: NSRect? {
        guard let button = statusItem?.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func positionPanel() -> Bool {
        guard let anchor = statusButtonFrame else { return false }
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? statusItem?.button?.window?.screen ?? NSScreen.main else { return false }
        panel.setFrame(WatchPanel.frame(below: anchor, within: screen.visibleFrame), display: panel.isVisible)
        return true
    }

    private func hidePanel() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        panel.orderOut(nil)
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if panel.isVisible && !positionPanel() {
            hidePanel()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let pasteMonitor {
            NSEvent.removeMonitor(pasteMonitor)
        }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        taskDirectorySource?.cancel()
        taskDirectoryRetry?.invalidate()
        syncTimer?.invalidate()
        watches.stop()
    }
}

@main
struct CIWatchMain {
    static func main() {
        if NativeWorker.runIfRequested() { return }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
