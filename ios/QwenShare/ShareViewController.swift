import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

// 从相册/微信/浏览器「分享 → Qwen编辑」:写一句怎么改,直接提交到当前设备;
// 或者「存到 App 里再改」,下次打开 App 时载入工作台。
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        model.close = { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) }
        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        Task { await model.load(extensionContext?.inputItems as? [NSExtensionItem] ?? []) }
    }
}

@MainActor
final class ShareModel: ObservableObject {
    @Published var refs: [RefItem] = []
    @Published var prompt = ""
    @Published var devices: [Device] = []
    @Published var deviceID = ""
    @Published var loading = true
    @Published var submitting = false
    @Published var error: String?
    @Published var done: String?
    let cards = CardStore()
    var close: () -> Void = {}

    // 扩展内存上限约 120MB,手机原图要先缩
    private static let maxSide: CGFloat = 2048

    func load(_ items: [NSExtensionItem]) async {
        let shared = SharedDevices.load()
        devices = shared.devices
        deviceID = shared.activeID
        for provider in items.flatMap({ $0.attachments ?? [] }) where provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            if let img = await Self.loadImage(provider) { refs.append(RefItem(image: img.downscaled(maxSide: Self.maxSide))) }
            if refs.count >= RefRules.maxRefs { break }
        }
        loading = false
        if refs.isEmpty { error = "没读到图片" }
        if devices.isEmpty { error = "先打开一次 Qwen编辑 App,设备列表才会同步过来" }
    }

    private static func loadImage(_ provider: NSItemProvider) async -> UIImage? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier) { item, _ in
                switch item {
                case let img as UIImage: cont.resume(returning: img)
                case let url as URL: cont.resume(returning: (try? Data(contentsOf: url)).flatMap(UIImage.init(data:)))
                case let data as Data: cont.resume(returning: UIImage(data: data))
                default: cont.resume(returning: nil)
                }
            }
        }
    }

    func submit() async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let device = devices.first(where: { $0.id == deviceID }) else { return }
        submitting = true
        error = nil
        defer { submitting = false }
        do {
            let dangling = RefNumbering.danglingRefs(text, refCount: refs.count)
            if !dangling.isEmpty { throw NSError(domain: "prompt", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "提示词里的 \(dangling.joined(separator: "、")) 没有对应的图"]) }
            let form = GenerateForm(prompt: text, refImages: refs.map(\.image))
            guard let req = form.request(baseURL: device.baseURL) else { throw URLError(.badURL) }
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "server", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"])
            }
            struct R: Decodable { let task_id: String; let session_id: String }
            let r = try JSONDecoder().decode(R.self, from: data)
            PendingShares.add(PendingShare(taskId: r.task_id, sessionId: r.session_id, deviceID: device.id,
                                           created: Date().timeIntervalSince1970))
            done = "已提交到 \(device.name)。完成后会推送提醒(需要服务端配好 Bark/ntfy),打开 App 也能看到。"
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            close()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// 点卡片:图追加到后面,文字接在提示词末尾
    func useCard(_ card: Card) {
        var number: Int?
        if let f = card.fileNames.first, let img = cards.image(card, f) {
            guard let r = RefRules.addingCard(card, fileName: f, image: img, into: refs) else {
                error = "图片最多 \(RefRules.maxRefs) 张"; return
            }
            refs = r.refs
            number = r.number
        }
        let sep = prompt.isEmpty || prompt.hasSuffix(" ") ? "" : " "
        prompt += sep + RefRules.phrase(card, number: number) + " "
    }

    func saveForLater() {
        // 只存分享来的图;卡片图在 App 里重新选就行
        ShareInbox.put(refs.filter(\.isOwn).map(\.image), prompt: prompt)
        done = "已存好,打开 Qwen编辑 就能接着改"
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            close()
        }
    }
}

struct ShareView: View {
    @ObservedObject var model: ShareModel
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            if model.loading { ProgressView() }
                            ForEach(Array(model.refs.enumerated()), id: \.element.id) { i, item in
                                VStack(spacing: 2) {
                                    Image(uiImage: item.image).resizable().scaledToFill()
                                        .frame(width: 70, height: 70).clipShape(RoundedRectangle(cornerRadius: 8))
                                        .overlay(alignment: .topLeading) {
                                            Text("图\(i + 1)").font(.caption2.bold()).padding(.horizontal, 4)
                                                .background(.black.opacity(0.6), in: Capsule()).foregroundStyle(.white).padding(3)
                                        }
                                    Text(item.cardName.map { "@\($0)" } ?? "分享的图").font(.system(size: 9))
                                        .foregroundStyle(item.isOwn ? .secondary : Color.purple)
                                }
                            }
                        }
                    }
                }
                Section {
                    TextField("想怎么改?例:把背景换成海边", text: $model.prompt, axis: .vertical)
                        .lineLimit(2...5).focused($focused)
                    if !model.cards.cards.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(model.cards.cards) { c in
                                    Button("@\(c.name)") { model.useCard(c) }
                                    .buttonStyle(.bordered).font(.caption)
                                }
                            }
                        }
                    }
                }
                if model.devices.count > 1 {
                    Picker("设备", selection: $model.deviceID) {
                        ForEach(model.devices) { Text($0.name).tag($0.id) }
                    }
                }
                Section {
                    Button {
                        Task { await model.submit() }
                    } label: {
                        if model.submitting { ProgressView().frame(maxWidth: .infinity) }
                        else { Text("直接提交").frame(maxWidth: .infinity) }
                    }
                    .disabled(model.submitting || model.refs.isEmpty || model.devices.isEmpty
                              || model.prompt.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("存到 App 里再改(可以涂蒙版)") { model.saveForLater() }
                        .disabled(model.refs.isEmpty || model.submitting)
                }
                if let e = model.error { Text(e).foregroundStyle(.red).font(.caption) }
                if let d = model.done { Text(d).foregroundStyle(.green).font(.caption) }
            }
            .navigationTitle("Qwen编辑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { model.close() } }
            }
            .onAppear { focused = true }
        }
    }
}
