import SwiftUI
import UIKit

// 提示词输入框:SwiftUI 的 TextField 拿不到光标,点「图1」角标或选卡片时要插在光标处,所以包一层 UITextView。
final class PromptEditorController: ObservableObject {
    fileprivate weak var textView: UITextView?
    @Published var mentionQuery: String?   // 光标前正在输入的 @xxx,没有则为 nil

    /// 在光标处插入;atMention 为 true 时替换掉光标前正在输入的 @xxx
    func insert(_ s: String, replacingMention: Bool = false) {
        guard let tv = textView else { return }
        var range = tv.selectedRange
        if replacingMention, let q = mentionQuery {
            let len = (q as NSString).length + 1
            range = NSRange(location: max(0, range.location - len), length: len)
        }
        let current = tv.text as NSString? ?? ""
        let needsSpaceBefore = range.location > 0 && !s.hasPrefix(" ")
            && !(current.substring(with: NSRange(location: range.location - 1, length: 1)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            && s.hasPrefix("@")
        let piece = (needsSpaceBefore ? " " : "") + s
        let updated = current.replacingCharacters(in: range, with: piece)
        tv.text = updated
        tv.selectedRange = NSRange(location: range.location + (piece as NSString).length, length: 0)
        tv.delegate?.textViewDidChange?(tv)
        tv.becomeFirstResponder()
    }

    func resignFocus() { textView?.resignFirstResponder() }

    fileprivate func updateMention(_ tv: UITextView) {
        let text = tv.text as NSString? ?? ""
        let caret = tv.selectedRange.location
        guard caret <= text.length else { mentionQuery = nil; return }
        let before = text.substring(to: caret)
        guard let at = before.lastIndex(of: "@") else { mentionQuery = nil; return }
        let q = String(before[before.index(after: at)...])
        mentionQuery = q.contains(where: { $0.isWhitespace }) || q.count > 12 ? nil : q
    }
}

struct PromptTextView: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    @ObservedObject var controller: PromptEditorController

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.font = .preferredFont(forTextStyle: .body)
        tv.adjustsFontForContentSizeCategory = true
        tv.backgroundColor = .secondarySystemBackground
        tv.layer.cornerRadius = 8
        tv.textContainerInset = UIEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        tv.isScrollEnabled = true
        tv.delegate = context.coordinator
        tv.text = text

        let ph = UILabel()
        ph.text = placeholder
        ph.font = tv.font
        ph.textColor = .placeholderText
        ph.numberOfLines = 2
        ph.translatesAutoresizingMaskIntoConstraints = false
        ph.tag = 999
        tv.addSubview(ph)
        NSLayoutConstraint.activate([
            ph.leadingAnchor.constraint(equalTo: tv.leadingAnchor, constant: 9),
            ph.topAnchor.constraint(equalTo: tv.topAnchor, constant: 8),
            ph.widthAnchor.constraint(equalTo: tv.widthAnchor, constant: -18),
        ])
        ph.isHidden = !text.isEmpty

        let bar = UIToolbar()
        bar.items = [UIBarButtonItem(systemItem: .flexibleSpace),
                     UIBarButtonItem(title: "完成", primaryAction: UIAction { _ in tv.resignFirstResponder() })]
        bar.sizeToFit()
        tv.inputAccessoryView = bar

        controller.textView = tv
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text {
            tv.text = text
            tv.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
        tv.viewWithTag(999)?.isHidden = !text.isEmpty
        controller.textView = tv
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PromptTextView
        init(_ p: PromptTextView) { parent = p }

        func textViewDidChange(_ tv: UITextView) {
            parent.text = tv.text
            tv.viewWithTag(999)?.isHidden = !tv.text.isEmpty
            parent.controller.updateMention(tv)
        }

        func textViewDidChangeSelection(_ tv: UITextView) {
            parent.controller.updateMention(tv)
        }

        func textViewDidEndEditing(_ tv: UITextView) {
            parent.controller.mentionQuery = nil
        }
    }
}

/// 打 @ 时浮在输入框上方的卡片补全条
struct MentionSuggestionBar: View {
    @ObservedObject var cards: CardStore
    @ObservedObject var controller: PromptEditorController
    /// 选中后由调用方处理:加图、插文字(会替换掉正在输入的 @xxx)
    let onPick: (Card) -> Void

    var body: some View {
        if let q = controller.mentionQuery {
            let hits = cards.suggestions(for: q)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if hits.isEmpty {
                        Text(cards.cards.isEmpty ? "还没有卡片,去 设置 → 卡片库 新建" : "没有叫「\(q)」的卡片")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(hits) { card in
                        Button {
                            onPick(card)
                        } label: {
                            Label(card.name, systemImage: card.kind.icon).font(.caption)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }
}
