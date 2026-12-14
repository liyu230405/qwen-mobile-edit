import Foundation
import UIKit

final class DeviceStore: ObservableObject {
    @Published private(set) var devices: [Device]
    @Published var activeID: String

    private static let devicesKey = "qwen_devices"
    private static let activeKey = "qwen_active_device"

    init() {
        let defaults = UserDefaults.standard
        var migrated = false
        var loadedDevices: [Device]
        if let data = defaults.data(forKey: Self.devicesKey),
           let decoded = try? JSONDecoder().decode([Device].self, from: data),
           !decoded.isEmpty {
            loadedDevices = decoded
        } else {
            let oldURL = defaults.string(forKey: "serverBaseURL") ?? "http://127.0.0.1:8189"
            loadedDevices = [Device(id: UUID().uuidString, name: "Mac", baseURL: oldURL)]
            migrated = true
        }
        devices = loadedDevices
        activeID = defaults.string(forKey: Self.activeKey) ?? loadedDevices.first?.id ?? ""
        if migrated {
            defaults.set(try? JSONEncoder().encode(loadedDevices), forKey: Self.devicesKey)
        }
        SharedDevices.publish(devices, activeID: activeID)
    }

    var active: Device? { devices.first { $0.id == activeID } }
    var activeBaseURL: String { active?.baseURL ?? "" }

    func save() {
        let defaults = UserDefaults.standard
        defaults.set(try? JSONEncoder().encode(devices), forKey: Self.devicesKey)
        defaults.set(activeID, forKey: Self.activeKey)
        SharedDevices.publish(devices, activeID: activeID)  // 分享扩展读这一份
    }

    func add(_ name: String, _ baseURL: String) {
        let d = Device(id: UUID().uuidString, name: name, baseURL: baseURL)
        devices.append(d)
        if activeID.isEmpty { activeID = d.id }
        save()
    }

    func update(_ device: Device) {
        if let i = devices.firstIndex(where: { $0.id == device.id }) {
            devices[i] = device
            save()
        }
    }

    func remove(_ device: Device) {
        devices.removeAll { $0.id == device.id }
        if activeID == device.id { activeID = devices.first?.id ?? "" }
        save()
    }

    func setActive(_ id: String) {
        guard devices.contains(where: { $0.id == id }) else { return }
        activeID = id
        save()
    }
}

struct GenerateResponse: Decodable {
    let task_id: String
    let prompt_id: String
    let seed: Int
    let session_id: String
}

struct TaskStatus: Decodable {
    let state: String
    let phase: String?
    let step: Int?
    let total: Int?
    let eta: Int?
    let ahead: Int?
    let images: [String]?
    let error: String?
}

struct SessionSummary: Codable, Identifiable {
    let id: String
    let title: String
    let updated: Double
    let count: Int
    let thumb: String?
}

struct Turn: Codable, Identifiable {
    let id: String
    let created: Double
    let state: String
    let seed: Int
    let image: String?
    let prompt: String
    let display_prompt: String?
    let negative: String?
    let refs: [String]
    let mask: String?
    let from_turn: String?
    let params: TurnParams?
    let error: String?
}

struct TurnParams: Codable {
    let width: Int?
    let height: Int?
    let steps: Int?
    let cfg: Double?
    let ref_resolution: Int?
    let size_from_ref: Bool?
    let inpaint: Bool?
    let denoise: Double?
    let ref_tags: Bool?
    let has_base: Bool?
}

struct SessionDetail: Codable, Identifiable {
    let id: String
    let title: String
    let created: Double
    let turns: [Turn]
    let updated: Double
}

enum APIError: Error, LocalizedError {
    case badURL
    case server(String)

    var errorDescription: String? {
        switch self {
        case .badURL: return "服务器地址不对,检查设置里的地址"
        case .server(let msg): return msg
        }
    }
}

struct LauncherStatus: Decodable {
    let comfyui: Bool
    let mobile_api: Bool
}

final class APIClient {
    var baseURL: String

    init(baseURL: String) {
        self.baseURL = baseURL
    }

    private func url(_ path: String) -> URL? {
        URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines) + path)
    }

    func absoluteImageURL(_ path: String) -> URL? {
        url(path)
    }

    // 启动器监听同一台机器的 8190 端口，和生图服务(8189)分开进程,
    // 用 launchd 常驻,几乎不会跟着 ComfyUI 一起挂,所以能负责把 ComfyUI/mobile_api 拉起来。
    private var launcherURL: String {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colonRange = trimmed.range(of: ":", options: .backwards),
           trimmed.distance(from: colonRange.upperBound, to: trimmed.endIndex) <= 5,
           trimmed[colonRange.upperBound...].allSatisfy(\.isNumber) {
            trimmed = String(trimmed[..<colonRange.lowerBound])
        }
        return trimmed + ":8190"
    }

    func launcherStatus(timeout: TimeInterval = 3) async throws -> LauncherStatus {
        guard let url = URL(string: launcherURL + "/status") else { throw APIError.badURL }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkResponse(response, data: data)
        return try JSONDecoder().decode(LauncherStatus.self, from: data)
    }

    func launcherStart(timeout: TimeInterval = 5) async throws {
        guard let url = URL(string: launcherURL + "/start") else { throw APIError.badURL }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkResponse(response, data: data)
    }

    func generate(_ form: GenerateForm) async throws -> GenerateResponse {
        guard let request = form.request(baseURL: baseURL) else { throw APIError.badURL }
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkResponse(response, data: data)
        return try JSONDecoder().decode(GenerateResponse.self, from: data)
    }

    func status(taskId: String) async throws -> TaskStatus {
        guard let url = url("/api/status?id=\(taskId)") else { throw APIError.badURL }
        let (data, response) = try await URLSession.shared.data(from: url)
        try Self.checkResponse(response, data: data)
        return try JSONDecoder().decode(TaskStatus.self, from: data)
    }

    func sessions() async throws -> [SessionSummary] {
        guard let url = url("/api/sessions") else { throw APIError.badURL }
        let (data, response) = try await URLSession.shared.data(from: url)
        try Self.checkResponse(response, data: data)
        return try JSONDecoder().decode([SessionSummary].self, from: data)
    }

    func session(id: String) async throws -> SessionDetail {
        guard let url = url("/api/session?id=\(id)") else { throw APIError.badURL }
        let (data, response) = try await URLSession.shared.data(from: url)
        try Self.checkResponse(response, data: data)
        return try JSONDecoder().decode(SessionDetail.self, from: data)
    }

    func deleteSession(id: String) async throws {
        guard let url = url("/api/session/delete") else { throw APIError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["id": id])
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkResponse(response, data: data)
    }

    func renameSession(id: String, title: String) async throws {
        guard let url = url("/api/session/rename") else { throw APIError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["id": id, "title": title])
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.checkResponse(response, data: data)
    }

    func interrupt() async throws {
        guard let url = url("/api/interrupt") else { throw APIError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = "{}".data(using: .utf8)
        _ = try await URLSession.shared.data(for: request)
    }

    func fetchImageData(path: String) async throws -> Data {
        guard let url = url(path) else { throw APIError.badURL }
        let (data, response) = try await URLSession.shared.data(from: url)
        try Self.checkResponse(response, data: data)
        return data
    }

    func fetchImage(path: String) async throws -> UIImage {
        let data = try await fetchImageData(path: path)
        guard let image = UIImage(data: data) else {
            throw APIError.server("图片解码失败")
        }
        return image
    }

    private static func checkResponse(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if !(200...299).contains(http.statusCode) {
            let body = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw APIError.server(body)
        }
    }
}

// MARK: - 后台等待

struct WaitResult: Decodable {
    let state: String
    let error: String?
    let title: String?
}

// 切到后台后 iOS 很快挂起 App,轮询的 Task 跟着停住,通知要等回到 App 才补发。
// 这里把"等任务结束"交给系统代管的后台 URLSession:连接挂在服务端 /api/wait 上,
// 由系统进程维护,任务一结束系统就唤醒(或重新拉起)App,在 delegate 里发本地通知。
final class BackgroundWaiter: NSObject, URLSessionDownloadDelegate {
    static let shared = BackgroundWaiter()
    private static let identifier = "com.liyu.qwenmobileedit.wait"
    private static let maxRetries = 5

    // 系统唤醒 App 处理后台事件时交来的回调,事件处理完要调用
    var systemCompletionHandler: (() -> Void)?

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForResource = 3 * 3600
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    // App 启动时调用,让被重新拉起的 App 接上系统里仍挂着的任务
    func activate() { _ = session }

    func watch(taskId: String, baseURL: String) {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: base + "/api/wait?id=\(taskId)") else { return }
        let session = self.session
        session.getAllTasks { tasks in
            if tasks.contains(where: { Self.taskId(of: $0) == taskId }) { return }
            let task = session.downloadTask(with: url)
            task.taskDescription = "\(taskId)#0"
            task.resume()
        }
    }

    // taskDescription 记 "任务ID#已重试次数",App 被重新拉起后靠它认出这是哪个任务
    private static func taskId(of task: URLSessionTask) -> String? {
        task.taskDescription?.split(separator: "#").first.map(String.init)
    }

    private static func retryCount(of task: URLSessionTask) -> Int {
        task.taskDescription?.split(separator: "#").last.flatMap { Int($0) } ?? 0
    }

    // 连接被断开(服务重启、网络切换)或服务端等满上限时重新挂一次
    private func retry(_ task: URLSessionTask) {
        guard let id = Self.taskId(of: task), let url = task.originalRequest?.url else { return }
        let n = Self.retryCount(of: task)
        guard n < Self.maxRetries else { return }
        let next = session.downloadTask(with: url)
        next.taskDescription = "\(id)#\(n + 1)"
        next.earliestBeginDate = Date().addingTimeInterval(15)
        next.resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = Self.taskId(of: downloadTask) else { return }
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200,
              let data = try? Data(contentsOf: location),
              let result = try? JSONDecoder().decode(WaitResult.self, from: data) else {
            retry(downloadTask)
            return
        }
        switch result.state {
        case "done":
            NotificationHelper.notify(taskId: id, title: "图片编辑完成", body: result.title ?? "生成已完成")
        case "error":
            NotificationHelper.notify(taskId: id, title: "生成出错", body: result.error ?? "未知错误")
        case "timeout":
            retry(downloadTask)
        default:
            break  // interrupted(用户自己停的)和 unknown(会话已删)不提醒
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        retry(task)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            self.systemCompletionHandler?()
            self.systemCompletionHandler = nil
        }
    }
}
