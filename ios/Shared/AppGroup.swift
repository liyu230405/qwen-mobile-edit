import Foundation
import UIKit

// App 和分享扩展共用的数据都放在 App Group 里:设备列表、卡片库、分享收件箱、分享提交的任务。
enum AppGroup {
    static let id = "group.com.liyu.qwenmobileedit"
    static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }

    // 没有 App Group 权限时(签名没配好)退回到各自的 Documents,App 本身照常能用
    static var container: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
}

struct Device: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var baseURL: String
}

// 主 App 每次改设备都同步一份到 App Group,分享扩展只读
enum SharedDevices {
    private static let devicesKey = "shared_devices"
    private static let activeKey = "shared_active_device"

    static func publish(_ devices: [Device], activeID: String) {
        AppGroup.defaults.set(try? JSONEncoder().encode(devices), forKey: devicesKey)
        AppGroup.defaults.set(activeID, forKey: activeKey)
    }

    static func load() -> (devices: [Device], activeID: String) {
        let data = AppGroup.defaults.data(forKey: devicesKey)
        let devices = data.flatMap { try? JSONDecoder().decode([Device].self, from: $0) } ?? []
        return (devices, AppGroup.defaults.string(forKey: activeKey) ?? devices.first?.id ?? "")
    }
}

// 分享扩展直接提交的任务,主 App 下次打开时接手(挂后台等待、打开对应会话)
struct PendingShare: Codable {
    let taskId: String
    let sessionId: String
    let deviceID: String
    let created: Double
}

enum PendingShares {
    private static let key = "pending_shares"

    static func add(_ p: PendingShare) {
        var all = load()
        all.append(p)
        AppGroup.defaults.set(try? JSONEncoder().encode(Array(all.suffix(20))), forKey: key)
    }

    static func load() -> [PendingShare] {
        AppGroup.defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([PendingShare].self, from: $0) } ?? []
    }

    static func take() -> [PendingShare] {
        let all = load()
        AppGroup.defaults.removeObject(forKey: key)
        return all
    }
}

// 「存到 App 里再改」:图片落盘到收件箱,主 App 打开时载入工作台
enum ShareInbox {
    private static var dir: URL { AppGroup.container.appendingPathComponent("Inbox") }
    private static let promptKey = "inbox_prompt"

    static func put(_ images: [UIImage], prompt: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, img) in images.enumerated() {
            guard let data = img.jpegData(compressionQuality: 0.9) else { continue }
            let name = String(format: "%.0f-%02d.jpg", Date().timeIntervalSince1970 * 1000, i)
            try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
        }
        let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty { AppGroup.defaults.set(p, forKey: promptKey) }
    }

    static func take() -> (images: [UIImage], prompt: String?) {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jpg" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let images = files.compactMap { UIImage(contentsOfFile: $0.path) }
        for f in files { try? FileManager.default.removeItem(at: f) }
        let prompt = AppGroup.defaults.string(forKey: promptKey)
        AppGroup.defaults.removeObject(forKey: promptKey)
        return (images, prompt)
    }
}

// 生成请求的 multipart 拼装,主 App 和分享扩展共用
struct GenerateForm {
    var prompt: String
    var displayPrompt: String? = nil
    var negative: String = ""
    var width = 1024
    var height = 1024
    var steps = 20
    var cfg = 1.0
    var seed = -1
    var refResolution = 768
    var sizeFromRef = true
    var sessionId: String? = nil
    var fromTurn: String? = nil
    var refTags = false
    var denoise = 1.0
    var hasBase = true
    var refImages: [UIImage] = []
    var mask: UIImage? = nil

    func request(baseURL: String) -> URLRequest? {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: base + "/api/generate") else { return nil }
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        func file(_ name: String, _ filename: String, _ type: String, _ data: Data) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(type)\r\n\r\n".data(using: .utf8)!)
            body.append(data)
            body.append("\r\n".data(using: .utf8)!)
        }
        field("prompt", prompt)
        if let displayPrompt { field("display_prompt", displayPrompt) }
        field("negative", negative)
        field("width", String(width))
        field("height", String(height))
        field("steps", String(steps))
        field("cfg", String(cfg))
        field("seed", String(seed))
        field("ref_resolution", String(refResolution))
        field("size_from_ref", sizeFromRef ? "true" : "false")
        field("ref_tags", refTags ? "true" : "false")
        field("denoise", String(denoise))
        field("has_base", hasBase ? "true" : "false")
        if let sessionId { field("session_id", sessionId) }
        if let fromTurn { field("from_turn", fromTurn) }
        for (i, image) in refImages.enumerated() {
            if let jpeg = image.jpegData(compressionQuality: 0.9) { file("images", "ref\(i).jpg", "image/jpeg", jpeg) }
        }
        // 局部重绘:蒙版对应第 1 张参考图,白色=要重画,黑色=保持不变
        if let mask, let png = mask.pngData() { file("mask", "mask.png", "image/png", png) }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body
        return request
    }
}

extension UIImage {
    /// 长边压到 maxSide 以内。分享扩展内存上限低,手机原图要先缩
    func downscaled(maxSide: CGFloat) -> UIImage {
        let longSide = max(size.width, size.height) * scale
        guard longSide > maxSide else { return self }
        let k = maxSide / longSide
        let target = CGSize(width: size.width * scale * k, height: size.height * scale * k)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
