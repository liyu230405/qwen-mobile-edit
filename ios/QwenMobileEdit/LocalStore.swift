import Foundation
import UIKit
import CryptoKit

// 每台设备一份本地缓存: Documents/Cache/<deviceID>/sessions.json + images/<hash>.jpg。
// 只管磁盘读写,不做网络请求。
enum LocalStore {
    private static func deviceDir(_ deviceID: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Cache").appendingPathComponent(deviceID)
    }

    private static func sessionsURL(_ deviceID: String) -> URL {
        deviceDir(deviceID).appendingPathComponent("sessions.json")
    }

    private static func imagesDir(_ deviceID: String) -> URL {
        deviceDir(deviceID).appendingPathComponent("images")
    }

    // 路径里有 ?, &, = 等字符,不能直接当文件名,用 sha256 取前 16 字节 hex 做文件名。
    private static func imageFileName(_ remotePath: String) -> String {
        let digest = SHA256.hash(data: Data(remotePath.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined() + ".jpg"
    }

    private static func imageURL(_ deviceID: String, _ remotePath: String) -> URL {
        imagesDir(deviceID).appendingPathComponent(imageFileName(remotePath))
    }

    static func loadSessions(deviceID: String) -> [SessionDetail] {
        guard let data = try? Data(contentsOf: sessionsURL(deviceID)) else { return [] }
        return (try? JSONDecoder().decode([SessionDetail].self, from: data)) ?? []
    }

    static func saveSessions(_ sessions: [SessionDetail], deviceID: String) {
        let url = sessionsURL(deviceID)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(sessions) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func loadImage(deviceID: String, remotePath: String) -> UIImage? {
        guard let data = try? Data(contentsOf: imageURL(deviceID, remotePath)) else { return nil }
        return UIImage(data: data)
    }

    static func saveImage(_ data: Data, deviceID: String, remotePath: String) {
        let dir = imagesDir(deviceID)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: imageURL(deviceID, remotePath), options: .atomic)
    }

    static func hasImage(deviceID: String, remotePath: String) -> Bool {
        FileManager.default.fileExists(atPath: imageURL(deviceID, remotePath).path)
    }

    private static var cacheRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Cache")
    }

    // Library/Caches:系统网络缓存(Cache.db)和图形驱动缓存,都能重建
    private static var systemCaches: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    private static func dirSize(_ dir: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        var total: Int64 = 0
        if let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys) {
            for case let url as URL in e {
                let v = try? url.resourceValues(forKeys: Set(keys))
                if v?.isRegularFile == true { total += Int64(v?.totalFileAllocatedSize ?? 0) }
            }
        }
        return total
    }

    /// 会话副本 + 下载过的图片 + Library/Caches,单位字节
    static func cacheSize() -> Int64 { dirSize(cacheRoot) + dirSize(systemCaches) }

    /// 只删能重新下载或重建的东西;最近参考图、相册、卡片是用户自己的数据,不动
    static func clearCache() {
        try? FileManager.default.removeItem(at: cacheRoot)
        URLCache.shared.removeAllCachedResponses()
        let items = (try? FileManager.default.contentsOfDirectory(at: systemCaches, includingPropertiesForKeys: nil)) ?? []
        for item in items { try? FileManager.default.removeItem(at: item) }
    }

    static func deleteDevice(deviceID: String) {
        try? FileManager.default.removeItem(at: deviceDir(deviceID))
    }
}

// 常用提示词: 分类存储,所有设备共用一份,存 UserDefaults。
// 老版本是扁平 [String],升级时整批塞进一个"默认"分类,不丢用户数据。
struct PromptCategory: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var prompts: [String]
}

final class PresetPromptStore: ObservableObject {
    @Published private(set) var categories: [PromptCategory]

    private static let key = "qwen_preset_categories"
    private static let legacyKey = "qwen_preset_prompts"
    private static let defaultCategoryName = "默认"

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([PromptCategory].self, from: data) {
            categories = decoded
        } else if let legacy = defaults.stringArray(forKey: Self.legacyKey), !legacy.isEmpty {
            categories = [PromptCategory(id: UUID().uuidString, name: Self.defaultCategoryName, prompts: legacy)]
            persist()
        } else {
            categories = []
        }
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(categories), forKey: Self.key)
    }

    // MARK: 分类

    func addCategory(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        categories.append(PromptCategory(id: UUID().uuidString, name: trimmed, prompts: []))
        persist()
    }

    func renameCategory(_ id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = categories.firstIndex(where: { $0.id == id }) else { return }
        categories[i].name = trimmed
        persist()
    }

    func removeCategory(_ id: String) {
        categories.removeAll { $0.id == id }
        persist()
    }

    func moveCategory(fromOffsets: IndexSet, toOffset: Int) {
        categories.move(fromOffsets: fromOffsets, toOffset: toOffset)
        persist()
    }

    // MARK: 分类内的提示词

    func add(_ text: String, to categoryID: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        guard !categories[i].prompts.contains(trimmed) else { return }
        categories[i].prompts.append(trimmed)
        persist()
    }

    func remove(_ text: String, from categoryID: String) {
        guard let i = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        categories[i].prompts.removeAll { $0 == text }
        persist()
    }

    func move(in categoryID: String, fromOffsets: IndexSet, toOffset: Int) {
        guard let i = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        categories[i].prompts.move(fromOffsets: fromOffsets, toOffset: toOffset)
        persist()
    }
}

// 最近使用的参考图: 所有设备共用,最多留 5 张。图片本身落盘到 Documents/RecentRefs,
// UserDefaults 只存文件名列表(新的在前)。
final class RecentRefStore: ObservableObject {
    @Published private(set) var fileNames: [String] = []

    private static let key = "qwen_recent_ref_files"
    private static let limit = 5

    private static var dir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("RecentRefs")
    }

    init() {
        fileNames = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
    }

    private func persist() {
        UserDefaults.standard.set(fileNames, forKey: Self.key)
    }

    func image(_ fileName: String) -> UIImage? {
        guard let data = try? Data(contentsOf: Self.dir.appendingPathComponent(fileName)) else { return nil }
        return UIImage(data: data)
    }

    // 每次用户把一张图加入参考图列表(拍照/相册/相册管理里选的)就调用一次。
    // 按内容去重,同一张图重复用只会把它挪到最前面,不会堆重复文件。
    func record(_ image: UIImage) {
        guard let data = image.jpegData(compressionQuality: 0.85) else { return }
        let digest = SHA256.hash(data: data)
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined() + ".jpg"

        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let url = Self.dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? data.write(to: url, options: .atomic)
        }

        fileNames.removeAll { $0 == name }
        fileNames.insert(name, at: 0)
        let dropped = fileNames.count > Self.limit ? Array(fileNames.suffix(from: Self.limit)) : []
        fileNames = Array(fileNames.prefix(Self.limit))
        persist()

        // 被挤出最近 5 张的文件直接删掉,不然磁盘会一直攒旧图。
        for old in dropped {
            try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(old))
        }
    }
}

// 按人物/用途分类的参考图相册: 所有设备共用。图片落盘到 Documents/Albums/<albumID>,
// UserDefaults 存"相册名 + 文件名列表"这份元数据。
struct AlbumMeta: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var fileNames: [String]
}

final class AlbumStore: ObservableObject {
    @Published private(set) var albums: [AlbumMeta]

    private static let key = "qwen_albums"

    private static var rootDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Albums")
    }

    private static func albumDir(_ albumID: String) -> URL {
        rootDir.appendingPathComponent(albumID)
    }

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([AlbumMeta].self, from: data) {
            albums = decoded
        } else {
            albums = []
        }
    }

    private func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(albums), forKey: Self.key)
    }

    func image(albumID: String, fileName: String) -> UIImage? {
        guard let data = try? Data(contentsOf: Self.albumDir(albumID).appendingPathComponent(fileName)) else { return nil }
        return UIImage(data: data)
    }

    func addAlbum(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        albums.append(AlbumMeta(id: UUID().uuidString, name: trimmed, fileNames: []))
        persist()
    }

    func renameAlbum(_ id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = albums.firstIndex(where: { $0.id == id }) else { return }
        albums[i].name = trimmed
        persist()
    }

    func removeAlbum(_ id: String) {
        albums.removeAll { $0.id == id }
        persist()
        try? FileManager.default.removeItem(at: Self.albumDir(id))
    }

    // 上传一张图到某个相册,返回保存后的文件名。
    func addImage(_ image: UIImage, to albumID: String) {
        guard let i = albums.firstIndex(where: { $0.id == albumID }),
              let data = image.jpegData(compressionQuality: 0.9) else { return }
        let dir = Self.albumDir(albumID)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: data)
        let name = digest.prefix(16).map { String(format: "%02x", $0) }.joined() + ".jpg"
        let url = dir.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? data.write(to: url, options: .atomic)
        }
        guard !albums[i].fileNames.contains(name) else { return }
        albums[i].fileNames.append(name)
        persist()
    }

    func removeImage(_ fileName: String, from albumID: String) {
        guard let i = albums.firstIndex(where: { $0.id == albumID }) else { return }
        albums[i].fileNames.removeAll { $0 == fileName }
        persist()
        try? FileManager.default.removeItem(at: Self.albumDir(albumID).appendingPathComponent(fileName))
    }
}
