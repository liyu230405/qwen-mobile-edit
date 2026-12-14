import SwiftUI
import PhotosUI

// 设置 → 卡片库:角色 / 服装 / 姿势 三类卡片的增删改
struct CardLibraryView: View {
    @ObservedObject var cards: CardStore
    @State private var editing: Card?

    var body: some View {
        List {
            Section {
                Text("选用卡片时(输入框里打 @,或点工作台的卡片按钮):角色、服装的主图会直接加进参考图栏,输入框里插入「图N中的人物」;姿势卡直接插入那段文字。插进去的东西都看得见、能改。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(CardKind.allCases) { kind in
                Section(kind.label) {
                    ForEach(cards.cards(of: kind)) { card in
                        Button { editing = card } label: { CardRow(cards: cards, card: card) }
                            .swipeActions {
                                Button(role: .destructive) { cards.remove(card.id) } label: { Label("删除", systemImage: "trash") }
                            }
                    }
                    Button {
                        editing = Card(id: UUID().uuidString, kind: kind, name: "", text: "", fileNames: [])
                    } label: {
                        Label("新建\(kind.label)卡", systemImage: "plus.circle")
                    }
                }
            }
        }
        .navigationTitle("卡片库")
        .sheet(item: $editing) { card in
            CardEditView(cards: cards, original: card)
        }
    }
}

struct CardRow: View {
    @ObservedObject var cards: CardStore
    let card: Card

    var body: some View {
        HStack(spacing: 10) {
            if let f = card.fileNames.first, let img = cards.image(card, f) {
                Image(uiImage: img).resizable().scaledToFill()
                    .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                Image(systemName: card.kind.icon).frame(width: 40, height: 40)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("@\(card.name)").foregroundStyle(.primary)
                Text(card.text.isEmpty ? "\(card.fileNames.count) 张图" : card.text)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// 工作台里的卡片按钮:分三栏选卡片;角色卡可以展开挑别的图
struct CardPickerView: View {
    @ObservedObject var cards: CardStore
    let onPick: (Card, String?) -> Void   // fileName 为 nil 表示用主图
    @Environment(\.dismiss) private var dismiss
    @State private var kind: CardKind = .character
    @State private var expanded: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $kind) {
                    ForEach(CardKind.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).padding()
                List {
                    if cards.cards(of: kind).isEmpty {
                        Text("还没有\(kind.label)卡,去 设置 → 卡片库 新建").foregroundStyle(.secondary)
                    }
                    ForEach(cards.cards(of: kind)) { card in
                        Button { onPick(card, nil) } label: { CardRow(cards: cards, card: card) }
                        if card.fileNames.count > 1 {
                            DisclosureGroup("换一张图", isExpanded: Binding(
                                get: { expanded == card.id }, set: { expanded = $0 ? card.id : nil })) {
                                ScrollView(.horizontal) {
                                    HStack {
                                        ForEach(card.fileNames, id: \.self) { f in
                                            if let img = cards.image(card, f) {
                                                Button { onPick(card, f) } label: {
                                                    Image(uiImage: img).resizable().scaledToFill()
                                                        .frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 6))
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("选卡片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}

struct CardEditView: View {
    @ObservedObject var cards: CardStore
    let original: Card
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var text = ""
    @State private var pickerItem: PhotosPickerItem?
    @State private var error: String?

    private var current: Card? { cards.cards.first { $0.id == original.id } }
    private var isNew: Bool { current == nil }

    var body: some View {
        NavigationStack {
            Form {
                Section("名字(提示词里写 @名字)") {
                    TextField("如:小明", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section(original.kind == .pose ? "姿势提示词" : "描述") {
                    TextField(original.kind.textHint, text: $text, axis: .vertical).lineLimit(2...6)
                }
                Section {
                    imagesRow
                } header: {
                    Text(original.kind == .character ? "照片(第 1 张是主图,长按可设为主图)" : "图片")
                } footer: {
                    Text(footer)
                }
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
            }
            .navigationTitle(isNew ? "新建\(original.kind.label)卡" : "编辑\(original.kind.label)卡")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if isNew { cards.remove(original.id) }  // 新卡先加了图又取消,把图一起清掉
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save() } }
            }
            .onAppear {
                name = current?.name ?? original.name
                text = current?.text ?? original.text
            }
            .onChange(of: pickerItem) { item in
                Task {
                    guard let item, let data = try? await item.loadTransferable(type: Data.self),
                          let img = UIImage(data: data) else { return }
                    ensureSaved()
                    cards.addImage(img, to: original.id)
                    pickerItem = nil
                }
            }
        }
    }

    private var footer: String {
        switch original.kind {
        case .character: return "选用时默认只带主图,占 1 个参考图名额;需要别的角度时在选卡片时点「换一张图」。"
        case .outfit: return "可以只放图、只写描述,或两者都有。有图时会说「穿上图N中的服装」。"
        case .pose: return "姿势卡主要靠提示词。放一张示意图会加上「参照图N的姿势」,效果要实测,不一定准。"
        }
    }

    private var imagesRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(current?.fileNames ?? [], id: \.self) { f in
                    if let c = current, let img = cards.image(c, f) {
                        ZStack(alignment: .topTrailing) {
                            Image(uiImage: img).resizable().scaledToFill()
                                .frame(width: 72, height: 72).clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .bottomLeading) {
                                    if f == c.fileNames.first {
                                        Text("主图").font(.system(size: 9, weight: .bold)).padding(.horizontal, 4)
                                            .background(.blue, in: Capsule()).foregroundStyle(.white).padding(3)
                                    }
                                }
                                .contextMenu {
                                    if f != c.fileNames.first { Button("设为主图") { cards.setMainImage(f, of: c.id) } }
                                }
                            Button { cards.removeImage(f, from: c.id) } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .offset(x: 6, y: -6)
                        }
                    }
                }
                if (current?.fileNames.count ?? 0) < CardStore.maxImagesPerCard {
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Image(systemName: "plus").frame(width: 72, height: 72)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    /// 加图之前卡片得先存在;临时名字在保存时会被校验替换
    private func ensureSaved() {
        guard current == nil else { return }
        cards.upsert(Card(id: original.id, kind: original.kind, name: name.isEmpty ? "未命名\(original.id.prefix(4))" : name,
                          text: text, fileNames: []))
    }

    private func save() {
        if let e = cards.validate(name: name, excluding: original.id) { error = e; return }
        if original.kind == .pose, text.trimmingCharacters(in: .whitespaces).isEmpty {
            error = "姿势卡要写一段姿势提示词"; return
        }
        if original.kind != .pose, text.trimmingCharacters(in: .whitespaces).isEmpty, (current?.fileNames.isEmpty ?? true) {
            error = "至少放一张图或写一段描述"; return
        }
        cards.upsert(Card(id: original.id, kind: original.kind, name: name, text: text, fileNames: current?.fileNames ?? []))
        dismiss()
    }
}
