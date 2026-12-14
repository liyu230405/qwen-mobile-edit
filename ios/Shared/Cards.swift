import Foundation
import UIKit
import CryptoKit

// 卡片库:角色 / 服装 / 姿势。提示词里写 @名字,提交前展开成参考图 + 一段提示词。
// 存在 App Group 里,分享扩展里也能用 @。

enum CardKind: String, Codable, CaseIterable, Identifiable {
    case character, outfit, pose
    var id: String { rawValue }
    var label: String {
        switch self {
        case .character: return "角色"
        case .outfit: return "服装"
        case .pose: return "姿势"
        }
    }
    var icon: String {
        switch self {
        case .character: return "person.crop.circle"
        case .outfit: return "tshirt"
        case .pose: return "figure.stand"
        }
    }
    var textHint: String {
        switch self {
        case .character: return "外貌描述(可选),如:黑色短发,戴圆框眼镜"
        case .outfit: return "服装描述,如:米色长款风衣,腰带系结"
        case .pose: return "姿势提示词,如:双手叉腰,身体微侧,重心在左腿"
        }
    }
}

struct Card: Codable, Identifiable, Hashable {
    var id: String
    var kind: CardKind
    var name: String
    var text: String
    var fileNames: [String]
}

final class CardStore: ObservableObject {
    static let maxImagesPerCard = 12  // 第 1 张是主图,选用时默认只带主图
    @Published private(set) var cards: [Card] = []

    private static let key = "cards_v1"
    private static var rootDir: URL { AppGroup.container.appendingPathComponent("Cards") }
    private static func dir(_ id: String) -> URL { rootDir.appendingPathComponent(id) }

    init() { reload() }

    func reload() {
        cards = AppGroup.defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([Card].self, from: $0) } ?? []
    }

    private func persist() {
        AppGroup.defaults.set(try? JSONEncoder().encode(cards), forKey: Self.key)
    }

    func cards(of kind: CardKind) -> [Card] { cards.filter { $0.kind == kind } }

    func image(_ card: Card, _ fileName: String) -> UIImage? {
        UIImage(contentsOfFile: Self.dir(card.id).appendingPathComponent(fileName).path)
    }

    func images(of card: Card) -> [UIImage] { card.fileNames.compactMap { image(card, $0) } }

    /// 名字不能有空格和 @,也不能和别的卡重名(@ 匹配靠名字)
    func validate(name: String, excluding id: String?) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty { return "名字不能为空" }
        if n.contains(where: { $0.isWhitespace || $0 == "@" }) { return "名字里不能有空格或 @" }
        if cards.contains(where: { $0.name == n && $0.id != id }) { return "已经有叫「\(n)」的卡片了" }
        return nil
    }

    @discardableResult
    func upsert(_ card: Card) -> Card {
        var c = card
        c.name = c.name.trimmingCharacters(in: .whitespacesAndNewlines)
        c.text = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let i = cards.firstIndex(where: { $0.id == c.id }) { cards[i] = c } else { cards.append(c) }
        persist()
        return c
    }

    func remove(_ id: String) {
        cards.removeAll { $0.id == id }
        persist()
        try? FileManager.default.removeItem(at: Self.dir(id))
    }

    func addImage(_ image: UIImage, to id: String) {
        guard let i = cards.firstIndex(where: { $0.id == id }),
              cards[i].fileNames.count < Self.maxImagesPerCard,
              let data = image.downscaled(maxSide: 2048).jpegData(compressionQuality: 0.9) else { return }
        let name = SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined() + ".jpg"
        guard !cards[i].fileNames.contains(name) else { return }
        let d = Self.dir(id)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try? data.write(to: d.appendingPathComponent(name), options: .atomic)
        cards[i].fileNames.append(name)
        persist()
    }

    /// 主图排第一,选用卡片时默认带它
    func setMainImage(_ fileName: String, of id: String) {
        guard let i = cards.firstIndex(where: { $0.id == id }),
              let j = cards[i].fileNames.firstIndex(of: fileName), j > 0 else { return }
        cards[i].fileNames.remove(at: j)
        cards[i].fileNames.insert(fileName, at: 0)
        persist()
    }

    /// 旧版「参考图相册」并进角色卡,只跑一次;旧相册文件不删,出问题还能找回
    func migrateAlbumsIfNeeded(_ albums: [(name: String, images: [UIImage])]) {
        let key = "albums_migrated_v1"
        guard !AppGroup.defaults.bool(forKey: key) else { return }
        for album in albums {
            var name = album.name.filter { !$0.isWhitespace && $0 != "@" }
            if name.isEmpty { name = "人物" }
            var unique = name, k = 2
            while cards.contains(where: { $0.name == unique }) { unique = "\(name)\(k)"; k += 1 }
            let card = upsert(Card(id: UUID().uuidString, kind: .character, name: unique, text: "", fileNames: []))
            for img in album.images.prefix(Self.maxImagesPerCard) { addImage(img, to: card.id) }
        }
        AppGroup.defaults.set(true, forKey: key)
    }

    func removeImage(_ fileName: String, from id: String) {
        guard let i = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[i].fileNames.removeAll { $0 == fileName }
        persist()
        try? FileManager.default.removeItem(at: Self.dir(id).appendingPathComponent(fileName))
    }

    /// 输入框里 @ 后面的补全候选
    func suggestions(for query: String) -> [Card] {
        let q = query.lowercased()
        let hits = q.isEmpty ? cards : cards.filter { $0.name.lowercased().contains(q) }
        return hits.sorted { a, b in
            let ap = a.name.lowercased().hasPrefix(q), bp = b.name.lowercased().hasPrefix(q)
            return ap != bp ? ap : a.name < b.name
        }
    }
}

// MARK: - 参考图条目

/// 参考图栏里的一张图。cardID 为 nil 是自己放进来的图(照片、上一轮结果),否则来自某张卡片。
/// 规则:自己的图永远排在卡片图前面,所以只要有自己的图,图1 就是要改的那张。
struct RefItem: Identifiable {
    let id = UUID()
    var image: UIImage
    var cardID: String? = nil
    var cardName: String? = nil
    var fileName: String? = nil

    var isOwn: Bool { cardID == nil }
}

enum RefRules {
    static let maxRefs = 6

    /// 新顺序下每张图的编号变化:旧编号 -> 新编号(被删的为 nil),用来改写提示词里的「图N」
    static func mapping(from old: [RefItem], to new: [RefItem]) -> [Int: Int?] {
        var m: [Int: Int?] = [:]
        for (i, item) in old.enumerated() {
            m[i + 1] = new.firstIndex { $0.id == item.id }.map { $0 + 1 }
        }
        return m
    }

    /// 自己的图插在卡片图前面
    static func insertingOwn(_ image: UIImage, into refs: [RefItem]) -> [RefItem]? {
        guard refs.count < maxRefs else { return nil }
        var out = refs
        out.insert(RefItem(image: image), at: refs.filter(\.isOwn).count)
        return out
    }

    /// 卡片的图追加在最后;同一张卡同一张图已经在栏里就复用它的编号
    static func addingCard(_ card: Card, fileName: String, image: UIImage, into refs: [RefItem]) -> (refs: [RefItem], number: Int)? {
        if let i = refs.firstIndex(where: { $0.cardID == card.id && $0.fileName == fileName }) { return (refs, i + 1) }
        guard refs.count < maxRefs else { return nil }
        let item = RefItem(image: image, cardID: card.id, cardName: card.name, fileName: fileName)
        return (refs + [item], refs.count + 1)
    }

    /// 选用卡片时插进输入框的那段文字
    static func phrase(_ card: Card, number: Int?) -> String {
        let note = card.text.isEmpty ? "" : "(\(card.text))"
        switch card.kind {
        case .character:
            guard let n = number else { return card.text.isEmpty ? card.name : card.text }
            return "图\(n)中的人物\(note)"
        case .outfit:
            guard let n = number else { return card.text.isEmpty ? card.name : card.text }
            return "图\(n)中的服装\(note)"
        case .pose:
            let base = card.text.isEmpty ? card.name : card.text
            return number.map { "\(base),参照图\($0)的姿势" } ?? base
        }
    }
}

// MARK: - 参考图编号

enum RefNumbering {
    /// 参考图删除/换位后,把提示词里的「图N」改到新编号。
    /// mapping[旧编号] = 新编号;被删掉的图改成「图?」,提交前会拦下来提醒
    static func renumber(_ text: String, mapping: [Int: Int?]) -> String {
        let pattern = try! NSRegularExpression(pattern: "图(\\d+)")
        let ns = text as NSString
        var out = text
        for m in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let old = Int(ns.substring(with: m.range(at: 1))), let target = mapping[old] else { continue }
            let rep = target.map { "图\($0)" } ?? "图?"
            out = (out as NSString).replacingCharacters(in: m.range, with: rep)
        }
        return out
    }

    /// 提示词里引用了不存在的图(编号超出或已删)
    static func danglingRefs(_ text: String, refCount: Int) -> [String] {
        let pattern = try! NSRegularExpression(pattern: "图(\\d+|\\?)")
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            let s = ns.substring(with: m.range(at: 1))
            if let n = Int(s), (1...max(1, refCount)).contains(n), refCount > 0 { return nil }
            return "图" + s
        }
    }
}
