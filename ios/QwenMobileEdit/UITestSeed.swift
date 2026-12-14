import UIKit

// 只在 UI 测试传 -uitest-seed 启动参数时生效:清空本地数据,写入一台指向假后端的设备、常用提示词、最近参考图
enum UITestSeed {
    static func applyIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-uitest-seed") else { return }
        let d = UserDefaults.standard
        for key in d.dictionaryRepresentation().keys { d.removeObject(forKey: key) }
        for key in AppGroup.defaults.dictionaryRepresentation().keys { AppGroup.defaults.removeObject(forKey: key) }
        let device = Device(id: "uitest", name: "测试机", baseURL: "http://127.0.0.1:8189")
        d.set(try? JSONEncoder().encode([device]), forKey: "qwen_devices")
        d.set(device.id, forKey: "qwen_active_device")
        let cats = [PromptCategory(id: "c1", name: "默认", prompts: ["把背景换成海边", "改成胶片色调"])]
        d.set(try? JSONEncoder().encode(cats), forKey: "qwen_preset_categories")
        let img = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48)).image { _ in
            UIColor.orange.setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        RecentRefStore().record(img)

        // 角色卡「小明」(蓝色主图)、姿势卡「叉腰」;旧相册迁移标记置上,免得测试里再跑迁移
        AppGroup.defaults.set(true, forKey: "albums_migrated_v1")
        let cards = CardStore()
        for c in cards.cards { cards.remove(c.id) }
        let face = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).image { _ in
            UIColor.systemBlue.setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        let xm = cards.upsert(Card(id: "xm", kind: .character, name: "小明", text: "", fileNames: []))
        cards.addImage(face, to: xm.id)
        cards.upsert(Card(id: "cy", kind: .pose, name: "叉腰", text: "双手叉腰", fileNames: []))
    }
}
