import XCTest

// 需要先起假后端: python server/tests/fake_backend.py(需要 fastapi、uvicorn、Pillow、aiohttp)
final class MainFlowTests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uitest-seed"]
        app.launch()
        addUIInterruptionMonitor(withDescription: "通知权限") { alert in
            // 只处理权限弹框;「图片编辑完成」横幅也会触发这里,不能当弹框去点
            guard alert.elementType == .alert, alert.buttons.count >= 2 else { return false }
            alert.buttons.element(boundBy: 1).tap(); return true
        }
        app.tap()
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    /// 模拟器第一次弹键盘会盖一层「滑行输入」引导页
    private func dismissKeyboardTip() {
        let c = app.buttons["Continue"]
        if c.waitForExistence(timeout: 1) { c.tap() }
    }

    private func closeKeyboard() {
        dismissKeyboardTip()
        if app.toolbars.buttons["完成"].exists { app.toolbars.buttons["完成"].tap() }
    }

    /// 从「最近使用的参考图」弹窗里选第一张(只在弹窗内找,别点到工作台的参考图栏)
    private func pickRecentRef() {
        app.buttons["recentRefButton"].tap()
        let bar = app.navigationBars["最近使用的参考图"]
        XCTAssertTrue(bar.waitForExistence(timeout: 3), "最近参考图弹窗没出来")
        app.buttons.matching(identifier: "recentRefCell").firstMatch.tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 3))
    }

    private var promptValue: String { (app.textViews["promptInput"].value as? String) ?? "" }

    func test1_PresetPromptButtonFillsPrompt() {
        let btn = app.buttons["presetButton"]
        XCTAssertTrue(btn.waitForExistence(timeout: 5))
        btn.tap()
        let item = app.buttons["把背景换成海边"]
        XCTAssertTrue(item.waitForExistence(timeout: 3), "常用提示词弹窗没出来")
        shot("常用提示词弹窗")
        item.tap()
        XCTAssertEqual(promptValue, "把背景换成海边")
    }

    func test2_RecentRefThenGenerateThenWeaker() {
        pickRecentRef()
        XCTAssertTrue(app.buttons["图1"].waitForExistence(timeout: 3), "参考图角标没出现")

        app.buttons["图1"].tap()  // 点角标插入「图1」
        dismissKeyboardTip()
        app.textViews["promptInput"].typeText("的背景换成海边")
        XCTAssertEqual(promptValue, "图1的背景换成海边")
        closeKeyboard()

        app.buttons["生成"].tap()
        XCTAssertTrue(app.buttons["继续改这张图"].waitForExistence(timeout: 20), "生成结果没出来")
        shot("生成完成")

        app.buttons["更弱一点"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '强度 85%'")).firstMatch.waitForExistence(timeout: 20))
        shot("更弱一点完成")
    }

    func test4_ClearCache() {
        app.buttons["presetButton"].tap()
        app.buttons["改成胶片色调"].tap()
        app.buttons["生成"].tap()
        XCTAssertTrue(app.buttons["继续改这张图"].waitForExistence(timeout: 20), "生成结果没出来")

        sleep(4)  // 等完成横幅收起,不然会挡住右上角设置按钮
        app.buttons["gearshape"].tap()
        let size = app.staticTexts["cacheSize"]
        XCTAssertTrue(size.waitForExistence(timeout: 3))
        let before = size.label
        XCTAssertFalse(before.contains("Zero") || before.hasPrefix("0"), "生成过图片,缓存不该是 0:\(before)")
        app.swipeUp()
        app.buttons["清除缓存"].tap()
        let confirm = app.buttons["清除"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3), "确认框没出来")
        shot("清除缓存确认")
        confirm.tap()
        // 清完后只剩正在使用的网络缓存数据库空壳,应小于 100 KB
        let after = size.label
        XCTAssertTrue(after.hasSuffix("bytes") || after.contains("Zero") || after.hasPrefix("0")
                      || (after.hasSuffix("KB") && (Double(after.split(separator: " ")[0]) ?? 999) < 100),
                      "清除后还剩 \(after)(清除前 \(before))")
        shot("清除缓存后")
        app.buttons["关闭"].tap()
        XCTAssertTrue(app.buttons["继续改这张图"].exists, "清缓存后当前对话不该消失")
    }

    func test3_PoseCardInsertsText() {
        let input = app.textViews["promptInput"]
        input.tap(); dismissKeyboardTip(); input.typeText("@叉")
        let sugg = app.buttons["叉腰"]
        XCTAssertTrue(sugg.waitForExistence(timeout: 3), "@ 补全没出来")
        sugg.tap()
        XCTAssertEqual(promptValue, "双手叉腰 ", "姿势卡应直接展开成文字")
        closeKeyboard()
        app.buttons["生成"].tap()
        XCTAssertTrue(app.scrollViews.staticTexts["双手叉腰"].waitForExistence(timeout: 20), "对话里显示实际提交的内容")
        shot("姿势卡")
    }

    func test5_CharacterCardVisibleAndRenumbers() {
        // 先放一张自己的图(橙色),再 @小明
        pickRecentRef()
        let input = app.textViews["promptInput"]
        input.tap(); dismissKeyboardTip()
        input.typeText("把图1的人换成@小")
        app.buttons["小明"].tap()
        XCTAssertEqual(promptValue, "把图1的人换成图2中的人物 ")
        XCTAssertEqual(app.staticTexts["refLabel1"].label, "要改的图")
        XCTAssertEqual(app.staticTexts["refLabel2"].label, "@小明", "卡片图要出现在参考图栏并标出来")
        shot("角色卡进参考图栏")

        // 再加一张自己的图:应插在小明前面,小明变图3,文字跟着改
        closeKeyboard()
        pickRecentRef()
        XCTAssertEqual(app.staticTexts["refLabel3"].label, "@小明")
        XCTAssertEqual(promptValue, "把图1的人换成图3中的人物 ")

        // 删掉第 2 张自己的图:小明回到图2
        app.buttons.matching(identifier: "xmark.circle.fill").element(boundBy: 1).tap()
        XCTAssertEqual(promptValue, "把图1的人换成图2中的人物 ")

        app.buttons["生成"].tap()
        XCTAssertTrue(app.buttons["继续改这张图"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["更弱一点"].exists, "图1是自己的图,应该能调强度")
        shot("角色卡生成")
    }

    func test6_CardOnlyHasNoBaseControls() {
        // 不放自己的图,只用卡片:不该出现局部重绘、更弱更强、跟参考图
        app.buttons["cardButton"].tap()
        app.buttons.containing(NSPredicate(format: "label CONTAINS '@小明'")).firstMatch.tap()
        XCTAssertEqual(app.staticTexts["refLabel1"].label, "@小明")
        XCTAssertFalse(app.buttons["涂抹图1做局部重绘"].exists)
        XCTAssertFalse(app.switches["跟参考图"].exists)
        app.textViews["promptInput"].tap(); dismissKeyboardTip()
        app.textViews["promptInput"].typeText("在海边散步")
        closeKeyboard()
        app.buttons["生成"].tap()
        XCTAssertTrue(app.buttons["继续改这张图"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["更弱一点"].exists, "图1是卡片照片,不该出现更弱更强")
        shot("只用卡片")
    }
}
