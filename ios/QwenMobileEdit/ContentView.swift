import SwiftUI
import PhotosUI
import Photos
import UserNotifications

// MARK: - Per-device session state

@MainActor
final class DeviceSession: ObservableObject {
    let deviceID: String
    @Published var session: SessionDetail?
    /// 参考图栏:自己放的图在前,卡片带来的图在后。只改这个数组要走下面的方法,提示词里的「图N」才会跟着变
    @Published var refs: [RefItem] = [] {
        didSet { if refs.first?.id != oldValue.first?.id { mask = nil } }  // 底图换了，旧蒙版作废
    }
    var ownRefs: [RefItem] { refs.filter(\.isOwn) }
    /// 图1 是不是自己放的图(局部重绘、更弱、跟参考图尺寸都只对它有意义)
    var hasBase: Bool { refs.first?.isOwn == true }
    @Published var mask: UIImage?
    @Published var refTags = UserDefaults.standard.bool(forKey: "ref_tags_enabled") {
        didSet { UserDefaults.standard.set(refTags, forKey: "ref_tags_enabled") }
    }

    private func apply(_ new: [RefItem]) {
        let m = RefRules.mapping(from: refs, to: new)
        refs = new
        promptText = RefNumbering.renumber(promptText, mapping: m)
    }

    /// 加一张自己的图(拍照、相册、最近、分享、上一轮结果);满 6 张返回 false
    @discardableResult
    func addOwn(_ image: UIImage) -> Bool {
        guard let new = RefRules.insertingOwn(image, into: refs) else { return false }
        apply(new)
        return true
    }

    func removeRef(at idx: Int) {
        guard refs.indices.contains(idx) else { return }
        var new = refs
        new.remove(at: idx)
        apply(new)
    }

    /// 自己的图之间换顺序:挪到图1(局部重绘、更弱都以图1为底图)
    func moveRefToFront(_ idx: Int) {
        guard idx > 0, refs.indices.contains(idx), refs[idx].isOwn else { return }
        var new = refs
        new.insert(new.remove(at: idx), at: 0)
        apply(new)
    }

    /// 选用卡片:角色/服装把图加进参考图栏,返回要插进输入框的文字;满了返回 nil
    func useCard(_ card: Card, fileName: String?, store: CardStore) -> String? {
        let f = fileName ?? card.fileNames.first
        guard let f, let img = store.image(card, f) else { return RefRules.phrase(card, number: nil) }
        guard let r = RefRules.addingCard(card, fileName: f, image: img, into: refs) else { return nil }
        refs = r.refs  // 卡片图追加在最后,不影响已有编号
        return RefRules.phrase(card, number: r.number)
    }

    /// 换一批新的自己的图(继续改某张结果、分享进来)
    func replaceAll(with images: [UIImage]) {
        apply(images.prefix(RefRules.maxRefs).map { RefItem(image: $0) })
    }
    @Published var pendingFrom: String?
    @Published var promptText: String = ""
    @Published var steps: Double = 20
    @Published var seedText: String = ""
    @Published var sizeFromRef = true
    @Published var width: Double = 1024
    @Published var height: Double = 1024
    @Published var statusText: String = ""
    @Published var isSubmitting = false
    @Published var errorMessage: String?
    @Published var saveToast: String?

    init(deviceID: String) { self.deviceID = deviceID }

    func resetChat() {
        session = nil; pendingFrom = nil; refs = []; mask = nil
        promptText = ""; statusText = ""
    }
}

final class DeviceSessionStore: ObservableObject {
    private var cache: [String: DeviceSession] = [:]

    @MainActor
    func get(_ id: String) -> DeviceSession {
        if let s = cache[id] { return s }
        let s = DeviceSession(deviceID: id)
        cache[id] = s
        return s
    }
}

// MARK: - Root view

struct ContentView: View {
    @StateObject private var deviceStore = DeviceStore()
    @StateObject private var sessionStore = DeviceSessionStore()
    @StateObject private var presetPrompts = PresetPromptStore()
    @StateObject private var recentRefs = RecentRefStore()
    @StateObject private var albums = AlbumStore()
    @StateObject private var cards = CardStore()

    var body: some View {
        DeviceContentView(
            deviceStore: deviceStore,
            sessionStore: sessionStore,
            deviceSession: sessionStore.get(deviceStore.activeID),
            presetPrompts: presetPrompts,
            recentRefs: recentRefs,
            albums: albums,
            cards: cards,
            client: APIClient(baseURL: deviceStore.activeBaseURL)
        )
    }
}

// MARK: - 主界面(按当前选中设备渲染,后台任务按设备独立)

struct DeviceContentView: View {
    @ObservedObject var deviceStore: DeviceStore
    @ObservedObject var sessionStore: DeviceSessionStore
    @ObservedObject var deviceSession: DeviceSession
    @ObservedObject var presetPrompts: PresetPromptStore
    @ObservedObject var recentRefs: RecentRefStore
    @ObservedObject var albums: AlbumStore
    @ObservedObject var cards: CardStore
    let client: APIClient
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var editor = PromptEditorController()

    @State private var showSettings = false
    @State private var showSessions = false
    @State private var showPresetPicker = false
    @State private var showRecentRefPicker = false
    @State private var showCardPicker = false
    @State private var selectedItem: PhotosPickerItem?
    @State private var showCamera = false
    @State private var viewerImagePath: String?
    @State private var maskEditorImage: UIImage?
    @State private var comfyOnline: Bool?
    @State private var apiOnline: Bool?
    @State private var checkingService = false
    @State private var startingService = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                serviceStatusBar
                chatArea
                Divider()
                workbench
            }
            .contentShape(Rectangle())
            .onTapGesture { editor.resignFocus() }
            .onAppear {
                // 旧版参考图相册并进角色卡(只跑一次,旧文件留着不删)
                cards.migrateAlbumsIfNeeded(albums.albums.map { a in
                    (a.name, a.fileNames.compactMap { albums.image(albumID: a.id, fileName: $0) })
                })
                intakeShares()
            }
            .onChange(of: scenePhase) { if $0 == .active { intakeShares(); cards.reload() } }
            .onOpenURL { _ in intakeShares() }
            .navigationTitle(deviceSession.session?.title ?? "新对话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSessions = true } label: { Image(systemName: "list.bullet") }
                }
                ToolbarItem(placement: .principal) {
                    Menu {
                        ForEach(deviceStore.devices) { device in
                            Button {
                                deviceStore.setActive(device.id)
                            } label: {
                                if device.id == deviceStore.activeID {
                                    Label(device.name, systemImage: "checkmark")
                                } else {
                                    Text(device.name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(deviceStore.active?.name ?? "未选设备")
                                .font(.subheadline.bold())
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                        .foregroundStyle(.primary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        if deviceSession.isSubmitting {
                            Button("停止") { Task { try? await client.interrupt() } }
                                .foregroundStyle(.red)
                        }
                        Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(deviceStore: deviceStore, presetPrompts: presetPrompts, albums: albums, cards: cards)
            }
            .sheet(isPresented: $showSessions) {
                SessionsView(client: client, deviceID: deviceSession.deviceID, onSelect: { id in
                    Task { await openSession(id) }
                    showSessions = false
                }, onNew: {
                    deviceSession.resetChat()
                    showSessions = false
                })
            }
            .sheet(isPresented: $showCamera) {
                CameraPicker(image: Binding(
                    get: { nil },
                    set: { img in
                        if let img { addOwnRef(img) }
                    }
                ))
            }
            .fullScreenCover(item: Binding(
                get: { viewerImagePath.map { ImagePathItem(path: $0) } },
                set: { viewerImagePath = $0?.path }
            )) { item in
                ImageViewerView(client: client, deviceID: deviceSession.deviceID, path: item.path)
            }
            .overlay(alignment: .bottom) {
                if let saveToast = deviceSession.saveToast {
                    Text(saveToast)
                        .font(.footnote)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.black.opacity(0.8))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                        .padding(.bottom, 90)
                }
            }
            .alert("出错了", isPresented: .constant(deviceSession.errorMessage != nil), actions: {
                Button("好") { deviceSession.errorMessage = nil }
            }, message: { Text(deviceSession.errorMessage ?? "") })
            .task(id: deviceStore.activeID) {
                comfyOnline = nil
                apiOnline = nil
                await checkServiceStatus()
            }
        }
    }

    // MARK: 服务状态条

    private var serviceStatusBar: some View {
        let bothOnline = comfyOnline == true && apiOnline == true
        return Group {
            if !bothOnline {
                HStack(spacing: 8) {
                    statusDot(comfyOnline)
                    Text("ComfyUI")
                    statusDot(apiOnline)
                    Text("转发服务")
                    Spacer()
                    if checkingService {
                        ProgressView().controlSize(.small)
                    } else {
                        Button {
                            Task { await checkServiceStatus() }
                        } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain)
                    }
                    Button {
                        Task { await startRemoteService() }
                    } label: {
                        if startingService {
                            HStack(spacing: 4) { ProgressView().controlSize(.small); Text("启动中…") }
                        } else {
                            Text("一键起服务")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(startingService)
                }
                .font(.caption)
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color(.secondarySystemBackground))
            }
        }
    }

    private func statusDot(_ online: Bool?) -> some View {
        let color: Color = online == nil ? .gray : (online! ? .green : .red)
        return Circle().fill(color).frame(width: 8, height: 8)
    }

    private func checkServiceStatus() async {
        checkingService = true
        defer { checkingService = false }
        do {
            let s = try await client.launcherStatus()
            comfyOnline = s.comfyui
            apiOnline = s.mobile_api
        } catch {
            comfyOnline = nil
            apiOnline = nil
        }
    }

    private func startRemoteService() async {
        startingService = true
        defer { startingService = false }
        do {
            try await client.launcherStart()
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await checkServiceStatus()
                if comfyOnline == true && apiOnline == true { break }
            }
        } catch {
            deviceSession.errorMessage = "启动指令发不出去: \(error.localizedDescription)"
        }
    }

    // MARK: 对话区

    private var chatArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    if let session = deviceSession.session, !session.turns.isEmpty {
                        ForEach(Array(session.turns.enumerated()), id: \.element.id) { index, turn in
                            turnView(turn, round: index + 1, session: session)
                                .id(turn.id)
                        }
                    } else {
                        Text("拍照或选图,写下想怎么改,开始第一轮")
                            .foregroundStyle(.secondary)
                            .padding(.top, 60)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding()
            }
            .onChange(of: deviceSession.session?.turns.count) { _ in
                if let lastId = deviceSession.session?.turns.last?.id {
                    withAnimation { proxy.scrollTo(lastId, anchor: .bottom) }
                }
            }
        }
    }

    private func turnView(_ turn: Turn, round: Int, session: SessionDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(turn.prompt)
                .font(.subheadline)
                .onLongPressGesture {
                    UIPasteboard.general.string = turn.prompt
                    deviceSession.saveToast = "已复制提示词"
                    Task {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        deviceSession.saveToast = nil
                    }
                }
            if !turn.refs.isEmpty {
                HStack(spacing: 6) {
                    ForEach(Array(turn.refs.enumerated()), id: \.offset) { i, refPath in
                        RemoteImage(client: client, deviceID: deviceSession.deviceID, path: refPath) { image in
                            image.resizable().scaledToFill()
                        }
                        .frame(width: 50, height: 50)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(alignment: .topLeading) { refBadge(i + 1) }
                        .onTapGesture {
                            viewerImagePath = refPath
                        }
                    }
                }
            }
            let fromIdx = turn.from_turn.flatMap { ft in session.turns.firstIndex(where: { $0.id == ft }) }
            Text("第 \(round) 轮\(fromIdx != nil ? " · 基于第 \(fromIdx! + 1) 轮" : "")\(turn.params?.inpaint == true ? " · 局部重绘" : "")\(strengthLabel(turn)) · \(turn.params?.steps ?? 0) 步 · 种子 \(turn.seed)")
                .font(.caption2).foregroundStyle(.secondary)

            if let image = turn.image {
                RemoteImage(client: client, deviceID: deviceSession.deviceID, path: image) { img in
                    img.resizable().scaledToFit()
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .onTapGesture {
                    viewerImagePath = image
                }

                HStack(spacing: 8) {
                    Button("继续改这张图") { Task { await useAsRef(turn, round: round) } }
                        .buttonStyle(.borderedProminent)
                    Button("局部重绘") { Task { await useAsRef(turn, round: round, inpaint: true) } }
                        .buttonStyle(.bordered)
                    Button("保存到相册") { Task { await saveToPhotos(path: image) } }
                        .buttonStyle(.bordered)
                    Button("复用参数") { reuseParams(turn) }
                        .buttonStyle(.bordered)
                }
                .font(.caption)
                // 更弱/更强都以图1为底图,只有这一轮的图1是要改的图时才有意义
                if turn.params?.inpaint != true, !turn.refs.isEmpty, turn.params?.has_base ?? true {
                    HStack(spacing: 8) {
                        Text("同一条指令再跑:").font(.caption2).foregroundStyle(.secondary)
                        Button("更弱一点") { Task { await tweak(turn, stronger: false) } }
                            .disabled(deviceSession.isSubmitting || (turn.params?.denoise ?? 1) <= weakerSteps.last! + 0.001)
                        Button("更强一点") { Task { await tweak(turn, stronger: true) } }
                            .disabled(deviceSession.isSubmitting)
                    }
                    .buttonStyle(.bordered).font(.caption)
                }
            } else if turn.state == "error" {
                Text("出错: \(turn.error ?? "未知错误")")
                    .font(.footnote).foregroundStyle(.red)
                    .padding().background(Color(.secondarySystemBackground)).clipShape(RoundedRectangle(cornerRadius: 10))
            } else if turn.state == "interrupted" {
                Text("已停止")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding().background(Color(.secondarySystemBackground)).clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                HStack {
                    ProgressView()
                    Text(deviceSession.statusText.isEmpty ? "生成中…" : deviceSession.statusText)
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding().background(Color(.secondarySystemBackground)).clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: 工作台

    private var workbench: some View {
        VStack(spacing: 8) {
            if !deviceSession.refs.isEmpty {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(Array(deviceSession.refs.enumerated()), id: \.element.id) { idx, item in
                            refThumb(item, idx: idx)
                        }
                    }
                    .padding(.top, 6)
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                PromptTextView(text: $deviceSession.promptText,
                               placeholder: "描述画面或怎么改;点图片角标插入「图1」,打 @ 用卡片",
                               controller: editor)
                    .frame(height: 76)
                    .accessibilityIdentifier("promptInput")

                if !presetPrompts.categories.isEmpty {
                    Button {
                        showPresetPicker = true
                    } label: {
                        Image(systemName: "text.badge.star")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("presetButton")
                }

                if !recentRefs.fileNames.isEmpty {
                    Button {
                        showRecentRefPicker = true
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("recentRefButton")
                }
            }
            .sheet(isPresented: $showPresetPicker) {
                PresetPromptPickerView(presetPrompts: presetPrompts) { text in
                    if deviceSession.promptText.isEmpty { deviceSession.promptText = text } else { editor.insert(text) }
                    showPresetPicker = false
                }
            }
            .sheet(isPresented: $showRecentRefPicker) {
                RecentRefPickerView(recentRefs: recentRefs) { img in
                    addOwnRef(img, record: false)
                    showRecentRefPicker = false
                }
            }

            MentionSuggestionBar(cards: cards, controller: editor) { card in
                pickCard(card, fileName: nil, replacingMention: true)
            }

            HStack {
                Picker("尺寸", selection: Binding(
                    get: { "\(Int(deviceSession.width))x\(Int(deviceSession.height))" },
                    set: { val in
                        let parts = val.split(separator: "x").compactMap { Double($0) }
                        if parts.count == 2 { deviceSession.width = parts[0]; deviceSession.height = parts[1] }
                    }
                )) {
                    Text("竖版 3:4").tag("768x1024")
                    Text("方图 1:1").tag("1024x1024")
                    Text("横版 4:3").tag("1024x768")
                }
                .pickerStyle(.menu)

                Stepper("步数 \(Int(deviceSession.steps))", value: $deviceSession.steps, in: 4...40, step: 1)
                    .labelsHidden()
                Text("\(Int(deviceSession.steps))步").font(.caption)

                Spacer()

                if deviceSession.hasBase {
                    Toggle("跟参考图", isOn: $deviceSession.sizeFromRef).labelsHidden().font(.caption)
                    Text("跟参考图").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .font(.caption)

            if deviceSession.refs.count > 1 {
                Toggle(isOn: $deviceSession.refTags) {
                    Text("把「图N」转成模型的图片标签(试验)").font(.caption2).foregroundStyle(.secondary)
                }
                .toggleStyle(.switch).controlSize(.mini)
            }

            if deviceSession.mask != nil {
                HStack {
                    Label("局部重绘：只改涂红的区域", systemImage: "paintbrush.fill")
                        .font(.caption2).foregroundStyle(.red)
                    Spacer()
                    Button("改蒙版") { maskEditorImage = deviceSession.refs.first?.image }.font(.caption2)
                    Button("取消") { deviceSession.mask = nil }.font(.caption2)
                }
            } else if deviceSession.hasBase {
                Button {
                    maskEditorImage = deviceSession.refs.first?.image
                } label: {
                    Label("涂抹图1做局部重绘", systemImage: "paintbrush")
                }
                .font(.caption2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 10) {
                Button { showCamera = true } label: { Image(systemName: "camera") }
                    .buttonStyle(.bordered)
                PhotosPicker(selection: $selectedItem, matching: .images) { Image(systemName: "photo.on.rectangle") }
                    .buttonStyle(.bordered)
                Button { showCardPicker = true } label: { Image(systemName: "person.text.rectangle") }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("cardButton")

                Button {
                    Task { await submit() }
                } label: {
                    if deviceSession.isSubmitting {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        Text("生成").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(deviceSession.isSubmitting || deviceSession.promptText.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if !deviceSession.statusText.isEmpty {
                Text(deviceSession.statusText).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding()
        .onChange(of: selectedItem) { newItem in
            Task {
                if let newItem,
                   let data = try? await newItem.loadTransferable(type: Data.self),
                   let uiImage = UIImage(data: data) {
                    addOwnRef(uiImage)
                }
                selectedItem = nil
            }
        }
        .fullScreenCover(item: Binding(
            get: { maskEditorImage.map { MaskEditTarget(image: $0) } },
            set: { if $0 == nil { maskEditorImage = nil } }
        )) { target in
            MaskEditorView(image: target.image, initialMask: deviceSession.mask) { mask in
                deviceSession.mask = mask
                maskEditorImage = nil
            } onCancel: {
                maskEditorImage = nil
            }
        }
        .sheet(isPresented: $showCardPicker) {
            CardPickerView(cards: cards) { card, fileName in
                showCardPicker = false
                pickCard(card, fileName: fileName, replacingMention: false)
            }
        }
    }

    // MARK: 操作

    private func openSession(_ id: String) async {
        if let cached = LocalStore.loadSessions(deviceID: deviceSession.deviceID).first(where: { $0.id == id }) {
            deviceSession.session = cached
            deviceSession.pendingFrom = nil
            deviceSession.refs = []
        }
        do {
            let fresh = try await client.session(id: id)
            deviceSession.session = fresh
            deviceSession.pendingFrom = nil
            deviceSession.refs = []
            var all = LocalStore.loadSessions(deviceID: deviceSession.deviceID)
            all.removeAll { $0.id == id }
            all.append(fresh)
            LocalStore.saveSessions(all, deviceID: deviceSession.deviceID)
            if let last = fresh.turns.last, last.state == "running" {
                deviceSession.isSubmitting = true
                await poll(taskId: last.id, sessionId: fresh.id)
            }
        } catch {
            if deviceSession.session == nil {
                deviceSession.errorMessage = error.localizedDescription
            }
        }
    }

    private func useAsRef(_ turn: Turn, round: Int, inpaint: Bool = false) async {
        do {
            guard let path = turn.image else { return }
            let image = try await client.fetchImage(path: path)
            deviceSession.promptText = ""
            deviceSession.replaceAll(with: [image])
            deviceSession.pendingFrom = turn.id
            deviceSession.sizeFromRef = true
            deviceSession.promptText = ""
            deviceSession.statusText = "已载入第 \(round) 轮结果,写下要怎么改"
            if inpaint { maskEditorImage = image }
        } catch {
            deviceSession.errorMessage = error.localizedDescription
        }
    }

    private func reuseParams(_ turn: Turn) {
        deviceSession.promptText = turn.prompt
        if let s = turn.params?.steps { deviceSession.steps = Double(s) }
        deviceSession.seedText = String(turn.seed)
        if let w = turn.params?.width { deviceSession.width = Double(w) }
        if let h = turn.params?.height { deviceSession.height = Double(h) }
    }

    private func submit() async {
        let prompt = deviceSession.promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        deviceSession.isSubmitting = true
        deviceSession.statusText = "提交中…"

        do {
            let dangling = RefNumbering.danglingRefs(prompt, refCount: deviceSession.refs.count)
            if !dangling.isEmpty {
                throw NSError(domain: "prompt", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    "提示词里的 \(Set(dangling).sorted().joined(separator: "、")) 没有对应的参考图,改一下再提交"])
            }
            // 所见即所提交:输入框里的文字、参考图栏里的图,原样发出去
            var form = GenerateForm(prompt: prompt)
            form.width = Int(deviceSession.width)
            form.height = Int(deviceSession.height)
            form.steps = Int(deviceSession.steps)
            form.seed = Int(deviceSession.seedText) ?? -1
            // 图1 是卡片图(没有要改的图)时,输出尺寸不该跟着卡片照片走
            form.sizeFromRef = deviceSession.hasBase && deviceSession.sizeFromRef
            form.sessionId = deviceSession.session?.id
            form.fromTurn = deviceSession.hasBase ? deviceSession.pendingFrom : nil
            form.refTags = deviceSession.refTags
            form.refImages = deviceSession.refs.map(\.image)
            form.mask = deviceSession.hasBase ? deviceSession.mask : nil
            form.hasBase = deviceSession.hasBase
            let res = try await client.generate(form)
            // 拿到 task_id 立刻挂后台等待,不等 session 详情和 poll() 跑起来——
            // 如果用户在这之间切后台,submit() 这个 async 函数本身会被系统挂起,
            // 挂得晚了后台任务就没挂上,之后等多久都不会有通知。
            BackgroundWaiter.shared.watch(taskId: res.task_id, baseURL: client.baseURL)
            deviceSession.session = try await client.session(id: res.session_id)
            deviceSession.pendingFrom = nil
            deviceSession.mask = nil
            deviceSession.promptText = ""
            await poll(taskId: res.task_id, sessionId: res.session_id)
        } catch {
            deviceSession.errorMessage = error.localizedDescription
            deviceSession.statusText = "失败"
            deviceSession.isSubmitting = false
        }
    }

    // MARK: 更强 / 更弱

    /// 更弱:从图1的 latent 出发,重绘强度一档档往下降,保留更多原图。档位待真机实测再调
    private var weakerSteps: [Double] { [0.85, 0.7, 0.55] }

    private func strengthLabel(_ turn: Turn) -> String {
        guard let d = turn.params?.denoise, d < 1 else { return "" }
        return " · 强度 \(Int((d * 100).rounded()))%"
    }

    private func tweak(_ turn: Turn, stronger: Bool) async {
        guard let session = deviceSession.session, !turn.refs.isEmpty else { return }
        deviceSession.isSubmitting = true
        deviceSession.statusText = "提交中…"
        do {
            var form = GenerateForm(prompt: turn.prompt)
            form.negative = turn.negative ?? ""
            form.steps = turn.params?.steps ?? 20
            form.width = turn.params?.width ?? 1024
            form.height = turn.params?.height ?? 1024
            form.refResolution = turn.params?.ref_resolution ?? 768
            form.sizeFromRef = turn.params?.size_from_ref ?? true
            form.refTags = turn.params?.ref_tags ?? false
            form.sessionId = session.id
            form.fromTurn = turn.id
            var refs: [UIImage] = []
            for path in turn.refs { refs.append(try await client.fetchImage(path: path)) }
            if stronger {
                // 更强:拿这一轮的结果当图1,同一条指令再叠一次
                guard let out = turn.image else { deviceSession.isSubmitting = false; return }
                refs[0] = try await client.fetchImage(path: out)
                form.seed = -1
            } else {
                let cur = turn.params?.denoise ?? 1.0
                form.denoise = weakerSteps.first { $0 < cur - 0.001 } ?? weakerSteps.last!
                form.seed = turn.seed  // 只改强度,其他不变,才看得出差别
            }
            form.refImages = refs
            let res = try await client.generate(form)
            BackgroundWaiter.shared.watch(taskId: res.task_id, baseURL: client.baseURL)
            deviceSession.session = try await client.session(id: res.session_id)
            await poll(taskId: res.task_id, sessionId: res.session_id)
        } catch {
            deviceSession.errorMessage = error.localizedDescription
            deviceSession.statusText = "失败"
            deviceSession.isSubmitting = false
        }
    }

    private func addOwnRef(_ img: UIImage, record: Bool = true) {
        if deviceSession.addOwn(img) {
            if record { recentRefs.record(img) }
        } else {
            flash("参考图最多 \(RefRules.maxRefs) 张,先删一张")
        }
    }

    /// 选用卡片:图进参考图栏,文字插进输入框
    private func pickCard(_ card: Card, fileName: String?, replacingMention: Bool) {
        guard let phrase = deviceSession.useCard(card, fileName: fileName, store: cards) else {
            flash("参考图最多 \(RefRules.maxRefs) 张,先删一张再用 @\(card.name)")
            return
        }
        editor.insert(phrase + " ", replacingMention: replacingMention)
    }

    private func flash(_ text: String) {
        deviceSession.saveToast = text
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            deviceSession.saveToast = nil
        }
    }

    private func refThumb(_ item: RefItem, idx: Int) -> some View {
        VStack(spacing: 2) {
            ZStack(alignment: .topTrailing) {
                Image(uiImage: item.image).resizable().scaledToFill()
                    .frame(width: 50, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(item.isOwn ? .clear : .purple, lineWidth: 2))
                    .overlay(alignment: .bottomLeading) {
                        if idx == 0, deviceSession.mask != nil {
                            Image(systemName: "paintbrush.fill")
                                .font(.caption2).padding(3)
                                .background(.red, in: Circle()).foregroundStyle(.white)
                                .offset(x: -4, y: 4)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        Button { editor.insert("图\(idx + 1)") } label: { refBadge(idx + 1) }
                    }
                    .onTapGesture { if idx == 0, item.isOwn { maskEditorImage = item.image } }
                    .contextMenu {
                        Button("插入「图\(idx + 1)」") { editor.insert("图\(idx + 1)") }
                        if idx > 0, item.isOwn { Button("设为图1(要改的图)") { deviceSession.moveRefToFront(idx) } }
                        if idx == 0, item.isOwn { Button("涂抹做局部重绘") { maskEditorImage = item.image } }
                        Button("移除", role: .destructive) { deviceSession.removeRef(at: idx) }
                    }
                Button {
                    deviceSession.removeRef(at: idx)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white, .black.opacity(0.6))
                }
                .offset(x: 6, y: -6)
            }
            Text(item.cardName.map { "@\($0)" } ?? (idx == 0 ? "要改的图" : "参考"))
                .font(.system(size: 9)).foregroundStyle(item.isOwn ? .secondary : Color.purple)
                .lineLimit(1).frame(width: 54)
                .accessibilityIdentifier("refLabel\(idx + 1)")
        }
    }

    private func refBadge(_ n: Int) -> some View {
        Text("图\(n)").font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(.black.opacity(0.65), in: Capsule()).foregroundStyle(.white)
            .padding(2)
    }

    // MARK: 分享扩展交来的东西

    private func intakeShares() {
        let inbox = ShareInbox.take()
        if !inbox.images.isEmpty {
            deviceSession.resetChat()
            deviceSession.replaceAll(with: inbox.images)
            for img in inbox.images.prefix(RefRules.maxRefs) { recentRefs.record(img) }
            if let p = inbox.prompt { deviceSession.promptText = p }
            deviceSession.statusText = "已载入分享来的 \(inbox.images.count) 张图"
        }
        let pending = PendingShares.take()
        for p in pending {
            if let d = deviceStore.devices.first(where: { $0.id == p.deviceID }) {
                BackgroundWaiter.shared.watch(taskId: p.taskId, baseURL: d.baseURL)
            }
        }
        if inbox.images.isEmpty, let last = pending.last(where: { $0.deviceID == deviceStore.activeID }) {
            Task { await openSession(last.sessionId) }
        }
    }

    private func persistCurrentSession() {
        guard let current = deviceSession.session else { return }
        var all = LocalStore.loadSessions(deviceID: deviceSession.deviceID)
        all.removeAll { $0.id == current.id }
        all.append(current)
        LocalStore.saveSessions(all, deviceID: deviceSession.deviceID)
    }

    // 轮询在独立的 deviceSession 上写状态,不同设备各跑各的,互不阻塞、互不覆盖
    private func poll(taskId: String, sessionId: String) async {
        // 切后台后这个循环会被系统挂起,另外交给后台 URLSession 盯着,任务结束时由它发通知。
        // submit() 里拿到 task_id 已经挂过一次,这里是兜底(watch 内部会去重,不会重复挂)。
        BackgroundWaiter.shared.watch(taskId: taskId, baseURL: client.baseURL)
        while true {
            do {
                let status = try await client.status(taskId: taskId)
                switch status.state {
                case "queued":
                    deviceSession.statusText = "排队中(前面还有 \(status.ahead ?? 0) 个)"
                case "running":
                    let stepsText = (status.phase == "采样") ? " \(status.step ?? 0)/\(status.total ?? 0) 步" : ""
                    let etaText = status.eta.map { "预计还需 \($0) 秒" } ?? "剩余时间估算中…"
                    deviceSession.statusText = "\(status.phase ?? "")\(stepsText) · \(etaText)"
                case "done":
                    deviceSession.session = try await client.session(id: sessionId)
                    persistCurrentSession()
                    deviceSession.statusText = "完成"
                    deviceSession.isSubmitting = false
                    NotificationHelper.notify(taskId: taskId, title: "图片编辑完成", body: deviceSession.session?.title ?? "生成已完成")
                    return
                case "error":
                    deviceSession.session = try await client.session(id: sessionId)
                    persistCurrentSession()
                    deviceSession.statusText = "出错: \(status.error ?? "")"
                    deviceSession.isSubmitting = false
                    NotificationHelper.notify(taskId: taskId, title: "生成出错", body: status.error ?? "未知错误")
                    return
                case "interrupted":
                    deviceSession.session = try await client.session(id: sessionId)
                    persistCurrentSession()
                    deviceSession.statusText = "已停止"
                    deviceSession.isSubmitting = false
                    return
                default:
                    deviceSession.statusText = "等待中…"
                }
            } catch {
                deviceSession.statusText = "查询失败: \(error.localizedDescription)"
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func saveToPhotos(path: String) async {
        do {
            let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if status == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            }
            let image = try await client.fetchImage(path: path)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }
            deviceSession.saveToast = "已保存到相册"
        } catch {
            deviceSession.saveToast = "保存失败: \(error.localizedDescription)"
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        deviceSession.saveToast = nil
    }
}

// MARK: - 图片大图查看

struct ImagePathItem: Identifiable {
    let path: String
    var id: String { path }
}

struct ImageViewerView: View {
    let client: APIClient
    let deviceID: String
    let path: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteImage(client: client, deviceID: deviceID, path: path) { img in
                img.resizable().scaledToFit()
            }
        }
        .onTapGesture { dismiss() }
        .overlay(alignment: .topTrailing) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title)
                    .foregroundStyle(.white, .black.opacity(0.6))
            }
            .padding()
        }
    }
}

// MARK: - 远程图片加载组件

struct RemoteImage<Content: View>: View {
    let client: APIClient
    let deviceID: String
    let path: String
    let content: (Image) -> Content

    @State private var uiImage: UIImage?

    var body: some View {
        Group {
            if let uiImage {
                content(Image(uiImage: uiImage))
            } else {
                Color(.secondarySystemBackground)
                    .task {
                        if let cached = LocalStore.loadImage(deviceID: deviceID, remotePath: path) {
                            uiImage = cached
                            return
                        }
                        guard let data = try? await client.fetchImageData(path: path) else { return }
                        LocalStore.saveImage(data, deviceID: deviceID, remotePath: path)
                        uiImage = UIImage(data: data)
                    }
            }
        }
    }
}

// MARK: - 历史对话列表

struct SessionsView: View {
    let client: APIClient
    let deviceID: String
    let onSelect: (String) -> Void
    let onNew: () -> Void

    @State private var sessions: [SessionSummary] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Button("+ 新对话") { onNew() }
                ForEach(sessions) { s in
                    Button {
                        onSelect(s.id)
                    } label: {
                        HStack {
                            if let thumb = s.thumb {
                                RemoteImage(client: client, deviceID: deviceID, path: thumb) { img in
                                    img.resizable().scaledToFill()
                                }
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            VStack(alignment: .leading) {
                                Text(s.title).foregroundStyle(.primary)
                                Text("\(s.count) 轮").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) {
                            Task {
                                try? await client.deleteSession(id: s.id)
                                await load()
                            }
                        }
                    }
                }
            }
            .navigationTitle("历史对话")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        // 先用本地缓存立刻显示,断网也能翻历史
        sessions = LocalStore.loadSessions(deviceID: deviceID)
            .sorted { $0.updated > $1.updated }
            .map { SessionSummary(id: $0.id, title: $0.title, updated: $0.updated, count: $0.turns.count,
                                  thumb: $0.turns.last(where: { $0.image != nil })?.image) }
        // 再跟电脑对账:电脑删了的本地也删,电脑更新过的重新拉
        guard let remote = try? await client.sessions() else { return }
        var local = Dictionary(uniqueKeysWithValues: LocalStore.loadSessions(deviceID: deviceID).map { ($0.id, $0) })
        let remoteIDs = Set(remote.map(\.id))
        local = local.filter { remoteIDs.contains($0.key) }
        for summary in remote {
            if local[summary.id]?.updated != summary.updated {
                if let detail = try? await client.session(id: summary.id) {
                    local[summary.id] = detail
                }
            }
        }
        let merged = Array(local.values)
        LocalStore.saveSessions(merged, deviceID: deviceID)
        sessions = remote
    }
}

// MARK: - 设备管理与设置

struct SettingsView: View {
    @ObservedObject var deviceStore: DeviceStore
    @ObservedObject var presetPrompts: PresetPromptStore
    @ObservedObject var albums: AlbumStore
    @ObservedObject var cards: CardStore
    @Environment(\.dismiss) private var dismiss

    @State private var editing: Device?
    @State private var isAdding = false
    @State private var cacheBytes: Int64?
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            List {
                Section("素材与提示词") {
                    NavigationLink {
                        PromptCategoryManagerView(presetPrompts: presetPrompts)
                    } label: {
                        Label("常用提示词(\(presetPrompts.categories.count) 个分类)", systemImage: "text.badge.star")
                    }
                    NavigationLink {
                        CardLibraryView(cards: cards)
                    } label: {
                        Label("卡片库:角色 / 服装 / 姿势(\(cards.cards.count) 张)", systemImage: "person.text.rectangle")
                    }
                }

                Section {
                    HStack {
                        Label("缓存", systemImage: "internaldrive")
                        Spacer()
                        Text(cacheBytes.map { $0 == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "计算中…")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("cacheSize")
                    }
                    Button("清除缓存", role: .destructive) { confirmClear = true }
                        .disabled((cacheBytes ?? 0) == 0)
                        .confirmationDialog("清除缓存?", isPresented: $confirmClear, titleVisibility: .visible) {
                            Button("清除", role: .destructive) {
                                LocalStore.clearCache()
                                cacheBytes = LocalStore.cacheSize()
                            }
                        } message: {
                            Text("会删掉下载过的图片和历史会话副本,之后打开会从电脑重新下载;电脑不在线时就看不到历史图了。最近参考图、相册和卡片不受影响。")
                        }
                } header: {
                    Text("存储")
                }
                .task { cacheBytes = await Task.detached { LocalStore.cacheSize() }.value }

                Section("设备") {
                ForEach(deviceStore.devices) { device in
                    Button {
                        deviceStore.setActive(device.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(device.name).foregroundStyle(.primary)
                                Text(device.baseURL).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if device.id == deviceStore.activeID {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            deviceStore.remove(device)
                        } label: { Label("删除", systemImage: "trash") }
                    }
                    .contextMenu {
                        Button("编辑") { editing = device }
                        Button("设为当前") { deviceStore.setActive(device.id) }
                    }
                }

                    Button {
                        isAdding = true
                    } label: {
                        Label("添加设备", systemImage: "plus.circle")
                    }
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(item: $editing) { device in
                DeviceEditView(deviceStore: deviceStore, device: device, isAdding: false)
            }
            .sheet(isPresented: $isAdding) {
                DeviceEditView(deviceStore: deviceStore, device: nil, isAdding: true)
            }
        }
    }
}

// 点输入框旁按钮弹出的选择器: 先横向选分类,再点具体提示词。
struct PresetPromptPickerView: View {
    @ObservedObject var presetPrompts: PresetPromptStore
    @Environment(\.dismiss) private var dismiss
    let onPick: (String) -> Void

    @State private var selectedCategoryID: String?

    private var currentCategory: PromptCategory? {
        presetPrompts.categories.first { $0.id == selectedCategoryID } ?? presetPrompts.categories.first
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if presetPrompts.categories.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(presetPrompts.categories) { cat in
                                Button(cat.name) {
                                    selectedCategoryID = cat.id
                                }
                                .buttonStyle(.bordered)
                                .tint((currentCategory?.id == cat.id) ? .accentColor : .gray)
                            }
                        }
                        .padding(.horizontal).padding(.vertical, 8)
                    }
                }
                List(currentCategory?.prompts ?? [], id: \.self) { text in
                    Button {
                        onPick(text)
                    } label: {
                        Text(text).foregroundStyle(.primary)
                    }
                }
            }
            .navigationTitle("常用提示词")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

// 设置里的提示词分类管理: 分类的增删改名,以及每个分类下提示词的增删排序。
struct PromptCategoryManagerView: View {
    @ObservedObject var presetPrompts: PresetPromptStore
    @State private var newCategoryName = ""
    @State private var newPromptByCategory: [String: String] = [:]
    @State private var renaming: PromptCategory?
    @State private var renameText = ""

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("新建分类名(如:A的照片风格)", text: $newCategoryName)
                    Button("添加") {
                        presetPrompts.addCategory(newCategoryName)
                        newCategoryName = ""
                    }
                    .disabled(newCategoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            ForEach(presetPrompts.categories) { cat in
                Section {
                    ForEach(cat.prompts, id: \.self) { text in
                        Text(text).lineLimit(2)
                    }
                    .onDelete { offsets in
                        for i in offsets { presetPrompts.remove(cat.prompts[i], from: cat.id) }
                    }
                    .onMove { from, to in
                        presetPrompts.move(in: cat.id, fromOffsets: from, toOffset: to)
                    }
                    HStack {
                        TextField("新增提示词", text: Binding(
                            get: { newPromptByCategory[cat.id] ?? "" },
                            set: { newPromptByCategory[cat.id] = $0 }
                        ))
                        Button("添加") {
                            presetPrompts.add(newPromptByCategory[cat.id] ?? "", to: cat.id)
                            newPromptByCategory[cat.id] = ""
                        }
                        .disabled((newPromptByCategory[cat.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    HStack {
                        Text(cat.name)
                        Spacer()
                        Button("重命名") { renaming = cat; renameText = cat.name }
                            .font(.caption)
                        Button(role: .destructive) { presetPrompts.removeCategory(cat.id) } label: {
                            Text("删除分类").font(.caption)
                        }
                    }
                }
            }
        }
        .navigationTitle("常用提示词")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { EditButton() } }
        .alert("重命名分类", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("分类名", text: $renameText)
            Button("取消", role: .cancel) { renaming = nil }
            Button("确定") {
                if let cat = renaming { presetPrompts.renameCategory(cat.id, to: renameText) }
                renaming = nil
            }
        }
    }
}

// 输入框旁"最近"按钮弹出的面板: 最近用过的最多 5 张参考图,点一下直接加入当前参考图列表。
struct RecentRefPickerView: View {
    @ObservedObject var recentRefs: RecentRefStore
    @Environment(\.dismiss) private var dismiss
    let onPick: (UIImage) -> Void

    private let columns = [GridItem(.adaptive(minimum: 90), spacing: 8)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(recentRefs.fileNames, id: \.self) { name in
                        if let img = recentRefs.image(name) {
                            Button {
                                onPick(img)
                            } label: {
                                Image(uiImage: img).resizable().scaledToFill()
                                    .frame(width: 90, height: 90)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .accessibilityIdentifier("recentRefCell")
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("最近使用的参考图")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

struct DeviceEditView: View {
    @ObservedObject var deviceStore: DeviceStore
    let device: Device?
    let isAdding: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var baseURL: String
    @State private var starting = false
    @State private var statusText: String = ""
    @State private var comfyOnline: Bool?
    @State private var apiOnline: Bool?

    init(deviceStore: DeviceStore, device: Device?, isAdding: Bool) {
        self.deviceStore = deviceStore
        self.device = device
        self.isAdding = isAdding
        _name = State(initialValue: device?.name ?? "")
        _baseURL = State(initialValue: device?.baseURL ?? "http://")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("设备信息") {
                    TextField("名称(如:Mac、游戏本)", text: $name)
                    TextField("地址(http://ip:8189)", text: $baseURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Text("局域网用电脑的局域网 IP,出门在外用 Tailscale IP,端口 8189")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if !isAdding {
                    Section("生图服务状态") {
                        HStack {
                            statusDot(comfyOnline)
                            Text("ComfyUI")
                            Spacer()
                            statusDot(apiOnline)
                            Text("转发服务")
                        }
                        .font(.footnote)

                        Button {
                            Task { await checkStatus() }
                        } label: { Text("查看状态") }
                        .disabled(starting)

                        Button {
                            Task { await startServices() }
                        } label: {
                            if starting {
                                HStack { ProgressView(); Text("正在拉起…") }
                            } else {
                                Text("一键起服务").bold()
                            }
                        }
                        .disabled(starting)

                        if !statusText.isEmpty {
                            Text(statusText).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(isAdding ? "添加设备" : "编辑设备")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || baseURL.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                if !isAdding { Task { await checkStatus() } }
            }
        }
    }

    private func statusDot(_ online: Bool?) -> some View {
        let color: Color = online == nil ? .gray : (online! ? .green : .red)
        return Circle().fill(color).frame(width: 8, height: 8)
    }

    private var tempClient: APIClient { APIClient(baseURL: baseURL) }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespaces)
        if isAdding {
            deviceStore.add(trimmedName, trimmedURL)
        } else if var d = device {
            d.name = trimmedName
            d.baseURL = trimmedURL
            deviceStore.update(d)
        }
        dismiss()
    }

    private func checkStatus() async {
        do {
            let s = try await tempClient.launcherStatus()
            comfyOnline = s.comfyui
            apiOnline = s.mobile_api
            statusText = (s.comfyui && s.mobile_api) ? "服务都在跑" : "有服务没起来,点「一键起服务」"
        } catch {
            comfyOnline = nil
            apiOnline = nil
            statusText = "连不上这台电脑,检查地址和网络"
        }
    }

    private func startServices() async {
        starting = true
        defer { starting = false }
        do {
            try await tempClient.launcherStart()
            statusText = "已发出启动指令,模型加载要等一会…"
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await checkStatus()
                if comfyOnline == true && apiOnline == true { break }
            }
        } catch {
            statusText = "启动指令发不出去: \(error.localizedDescription)"
        }
    }
}

#Preview {
    ContentView()
}

// MARK: - 局部重绘蒙版编辑器

struct MaskEditTarget: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// 一笔：点坐标按图片宽高归一化到 0...1，笔宽按图片宽度归一化，和屏幕显示尺寸无关
struct MaskStroke {
    var points: [CGPoint]
    var width: CGFloat
    var erase: Bool
}

struct MaskEditorView: View {
    let image: UIImage
    let initialMask: UIImage?
    let onDone: (UIImage?) -> Void
    let onCancel: () -> Void

    @State private var strokes: [MaskStroke] = []
    @State private var current: MaskStroke?
    @State private var brush: CGFloat = 0.06
    @State private var erasing = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                GeometryReader { geo in
                    let rect = fitRect(image.size, in: geo.size)
                    ZStack(alignment: .topLeading) {
                        Image(uiImage: image).resizable().scaledToFit()
                            .frame(width: rect.width, height: rect.height)
                        if let initialMask {
                            Image(uiImage: initialMask).resizable()
                                .frame(width: rect.width, height: rect.height)
                                .colorMultiply(.red).blendMode(.screen).opacity(0.45)
                                .allowsHitTesting(false)
                        }
                        Canvas { ctx, size in
                            for s in strokes + (current.map { [$0] } ?? []) {
                                draw(s, in: &ctx, size: size)
                            }
                        }
                        .frame(width: rect.width, height: rect.height)
                        .opacity(0.5)
                        .allowsHitTesting(false)
                    }
                    .frame(width: rect.width, height: rect.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                        let p = CGPoint(x: v.location.x / rect.width, y: v.location.y / rect.height)
                        if current == nil { current = MaskStroke(points: [], width: brush, erase: erasing) }
                        current?.points.append(p)
                    }.onEnded { _ in
                        if let c = current { strokes.append(c) }
                        current = nil
                    })
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }

                HStack {
                    Picker("", selection: $erasing) {
                        Label("涂抹", systemImage: "paintbrush").tag(false)
                        Label("橡皮", systemImage: "eraser").tag(true)
                    }
                    .pickerStyle(.segmented).frame(width: 150)
                    Image(systemName: "circle.fill").font(.system(size: 6))
                    Slider(value: $brush, in: 0.015...0.15)
                    Image(systemName: "circle.fill").font(.system(size: 16))
                }
                HStack {
                    Button("撤销") { _ = strokes.popLast() }.disabled(strokes.isEmpty)
                    Spacer()
                    Button("清空", role: .destructive) { strokes = [] }.disabled(strokes.isEmpty)
                }
                Text(initialMask != nil && strokes.isEmpty
                     ? "保留上次的蒙版；重新涂抹会替换它"
                     : "涂红的地方会被重画，其余部分保持原样")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding()
            .background(Color.black.opacity(0.9).ignoresSafeArea())
            .preferredColorScheme(.dark)
            .navigationTitle("涂抹要修改的区域")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: onCancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onDone(strokes.isEmpty ? initialMask : renderMask())
                    }
                    .disabled(strokes.isEmpty && initialMask == nil)
                }
            }
        }
    }

    private func fitRect(_ img: CGSize, in box: CGSize) -> CGSize {
        let s = min(box.width / img.width, box.height / img.height)
        return CGSize(width: img.width * s, height: img.height * s)
    }

    private func path(_ s: MaskStroke, size: CGSize) -> Path {
        var p = Path()
        let pts = s.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
        guard let first = pts.first else { return p }
        p.move(to: first)
        if pts.count == 1 { p.addLine(to: CGPoint(x: first.x + 0.1, y: first.y)) }
        for q in pts.dropFirst() { p.addLine(to: q) }
        return p
    }

    private func draw(_ s: MaskStroke, in ctx: inout GraphicsContext, size: CGSize) {
        let style = StrokeStyle(lineWidth: s.width * size.width, lineCap: .round, lineJoin: .round)
        if s.erase {
            ctx.blendMode = .clear
            ctx.stroke(path(s, size: size), with: .color(.black), style: style)
            ctx.blendMode = .normal
        } else {
            ctx.stroke(path(s, size: size), with: .color(.red), style: style)
        }
    }

    /// 按原图像素尺寸输出：白=重画，黑=保留
    private func renderMask() -> UIImage {
        let px = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: px, format: fmt).image { r in
            let cg = r.cgContext
            UIColor.black.setFill(); cg.fill(CGRect(origin: .zero, size: px))
            cg.setLineCap(.round); cg.setLineJoin(.round)
            for s in strokes {
                cg.setStrokeColor((s.erase ? UIColor.black : UIColor.white).cgColor)
                cg.setLineWidth(s.width * px.width)
                cg.addPath(path(s, size: px).cgPath)
                cg.strokePath()
            }
        }
    }
}
