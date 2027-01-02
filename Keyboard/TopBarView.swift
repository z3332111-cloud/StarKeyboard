import UIKit

// 立即把按下事件交給選字按鈕；真正開始滑動時仍取消選取，避免誤送字。
private final class CandidateScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

enum ToolbarItem: String, CaseIterable {
    case clipboard, emoji, kaomoji, stickers, symbols, fancy, translate, handwriting, voice, settings, dismiss

    /// 設定裡「上面那一排按鈕」的名字
    var title: String {
        switch self {
        case .clipboard: return "剪貼簿"
        case .emoji: return "表情符號"
        case .kaomoji: return "顏文字"
        case .stickers: return "我的貼圖"
        case .symbols: return "特殊符號"
        case .fancy: return "花式字"
        case .translate: return "翻譯"
        case .handwriting: return "手寫"
        case .voice: return "語音"
        case .settings: return "設定（不能關）"
        case .dismiss: return "收起鍵盤"
        }
    }
}

/// 鍵盤最上面那一條：沒在打字時是工具列，打注音時是候選字，新增表符或翻譯時是編輯框
final class TopBarView: UIView {
    enum Trailing { case expand, close }
    /// 「貼上」鍵什麼時候出現：剪貼簿沒有文字就沒有；很久以前複製的只放在工具列，不擋候選字
    enum PasteKey { case none, toolbarOnly, always }

    enum Content {
        case toolbar
        case candidates(composition: String, items: [String], trailing: Trailing)
        // source：翻譯時的「原文語言」按鈕（其他編輯框不用就是 nil）
        case editor(prompt: String, text: String, extra: String, confirm: String, source: String? = nil)
    }

    var onScriptToggle: (() -> Void)?
    var scriptTitle: String? {
        didSet {
            scriptButton.setTitle(scriptTitle, for: .normal)
            scriptButton.accessibilityLabel = scriptTitle == "繁" ? "目前繁體，點一下切換簡體" : "目前簡體，點一下切換繁體"
        }
    }
    private let scriptButton = UIButton(type: .system)
    /// 把剛複製的貼在游標的位置，手指不用去碰文字框。換了要重新 show 才會更新
    var pasteKey: PasteKey = .none
    var onPaste: (() -> Void)?
    private let pasteButton = UIButton(type: .system)
    var onToolbar: ((ToolbarItem) -> Void)?
    /// 第幾個、手指按下去那一刻的編號（onCandidateDown 給的）。放開時由鍵盤核對，對不上就不能送
    var onCandidate: ((Int, AnyHashable?) -> Void)?
    /// 手指剛按下第幾個：這是哪一欄、什麼字、用掉哪幾個音
    var onCandidateDown: ((Int) -> AnyHashable?)?
    /// 測試用：真的按一下那顆按鈕（按下、放開）
    func pressCandidate(_ i: Int, whileDown: () -> Void = {}) {
        guard candidateButtons.indices.contains(i) else { return }
        candidateButtons[i].sendActions(for: .touchDown)
        whileDown()
        candidateButtons[i].sendActions(for: .touchUpInside)
    }
    /// 長按候選字：移除不要的詞
    var onCandidateLongPress: ((Int, AnyHashable?) -> Void)?
    /// 選字列變高時字也變大。
    var candidateFontSize: CGFloat = 24
    var onHeightDrag: ((CGFloat) -> Void)?
    var onTrailing: ((Trailing) -> Void)?
    var onEditor: ((Bool) -> Void)?
    var onEditorExtra: (() -> Void)?
    var onEditorSource: (() -> Void)?
    var style: KeyboardStyle {
        didSet { applyStyle() }
    }
    var isPhotoAdjusting = false {
        didSet { updatePhotoAdjustmentLook() }
    }

    private var content: Content = .toolbar
    private var hasSource = false
    private var trailing: Trailing = .expand
    private let backdropView = KeyboardBackdropView()
    private let foxTexture = CALayer()
    private let foxShade = CALayer()
    private var nativeGlass: KeyboardGlassSurface?
    private let toolbar = UIStackView()
    private var toolbarButtons: [UIButton] = []
    /// 使用者關掉的按鈕（設定鍵永遠留著，不然就回不來了）
    var hiddenTools: Set<ToolbarItem> = [] {
        didSet {
            for (item, b) in zip(ToolbarItem.allCases, toolbarButtons) {
                b.isHidden = item != .settings && hiddenTools.contains(item)
            }
        }
    }
    private let compositionScroll = UIScrollView()
    private let compositionLabel = UILabel()
    private var scrollCompositionToEnd = false
    private let candidateScroll = CandidateScrollView()
    private var candidateButtons: [UIButton] = []
    private let trailingButton = UIButton(type: .system)
    private let editorLabel = UILabel()
    private let editorSave = UIButton(type: .system)
    private let editorCancel = UIButton(type: .system)
    private let editorExtra = UIButton(type: .system)
    private let editorSource = UIButton(type: .system)
    private let separator = UIView()
    private let heightGrip = UIView()
    private let gripLine = CALayer()
    /// 插畫主題的選字列畫成圓角膠囊（設定裡可以改成滿版）
    private var roundedBar: Bool { style.barRounded && (style.isFoxLetter || RoyalKeyArt.themes[style.theme.id] != nil) }

    init(style: KeyboardStyle) {
        self.style = style
        super.init(frame: .zero)
        isOpaque = false
        addSubview(backdropView)
        backdropView.layer.addSublayer(foxTexture)
        backdropView.layer.addSublayer(foxShade)

        toolbar.axis = .horizontal
        toolbar.distribution = .fillEqually
        for item in ToolbarItem.allCases {
            let b = UIButton(type: .system)
            switch item {
            case .clipboard: b.setImage(Self.icon("doc.on.clipboard"), for: .normal)
            case .emoji: b.setImage(Self.icon("face.smiling"), for: .normal)
            case .kaomoji: b.setTitle("(•ᴗ•)", for: .normal)
            case .stickers: b.setImage(Self.icon("photo.on.rectangle.angled"), for: .normal); b.accessibilityLabel = "我的貼圖"
            case .symbols: b.setTitle("※", for: .normal)
            case .fancy: b.setTitle("𝒜", for: .normal)
            case .translate: b.setImage(Self.icon("translate"), for: .normal)
            case .handwriting: b.setImage(Self.icon("hand.draw"), for: .normal)
            case .voice: b.setImage(Self.icon("mic"), for: .normal); b.accessibilityLabel = "語音輸入說明"
            case .settings: b.setImage(Self.icon("gearshape"), for: .normal)
            case .dismiss: b.setImage(Self.icon("keyboard.chevron.compact.down"), for: .normal)
            }
            b.titleLabel?.font = .rounded(15, .semibold)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.6
            b.addAction(UIAction { [weak self] _ in self?.onToolbar?(item) }, for: .touchUpInside)
            toolbar.addArrangedSubview(b)
            toolbarButtons.append(b)
        }
        addSubview(toolbar)
        scriptButton.titleLabel?.font = .rounded(15, .bold)
        scriptButton.addAction(UIAction { [weak self] _ in self?.onScriptToggle?() }, for: .touchUpInside)
        addSubview(scriptButton)
        pasteButton.setTitle("貼上", for: .normal)
        pasteButton.titleLabel?.font = .rounded(14, .bold)
        pasteButton.accessibilityLabel = "貼上剛複製的文字"
        pasteButton.addAction(UIAction { [weak self] _ in self?.onPaste?() }, for: .touchUpInside)
        addSubview(pasteButton)

        compositionLabel.font = .rounded(15, .bold)
        compositionScroll.showsHorizontalScrollIndicator = false
        compositionScroll.addSubview(compositionLabel)
        addSubview(compositionScroll)
        candidateScroll.delaysContentTouches = false
        candidateScroll.showsHorizontalScrollIndicator = false
        candidateScroll.alwaysBounceHorizontal = true
        addSubview(candidateScroll)
        heightGrip.accessibilityLabel = "拖曳調整選字列高度"
        heightGrip.isAccessibilityElement = true
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragBarHeight(_:)))
        heightGrip.addGestureRecognizer(drag)
        heightGrip.layer.addSublayer(gripLine)
        addSubview(heightGrip)
        trailingButton.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.onTrailing?(self.trailing)
        }, for: .touchUpInside)
        addSubview(trailingButton)

        editorLabel.font = .rounded(17)
        editorLabel.lineBreakMode = .byTruncatingHead
        addSubview(editorLabel)
        editorCancel.setTitle("取消", for: .normal)
        editorSave.setTitle("儲存", for: .normal)
        editorCancel.titleLabel?.font = .rounded(16)
        editorSave.titleLabel?.font = .rounded(16, .bold)
        editorCancel.addAction(UIAction { [weak self] _ in self?.onEditor?(false) }, for: .touchUpInside)
        editorSave.addAction(UIAction { [weak self] _ in self?.onEditor?(true) }, for: .touchUpInside)
        editorExtra.setTitle("(•ᴗ•)", for: .normal)
        editorExtra.titleLabel?.font = .rounded(14, .semibold)
        editorExtra.titleLabel?.adjustsFontSizeToFitWidth = true
        editorExtra.titleLabel?.minimumScaleFactor = 0.6
        editorExtra.addAction(UIAction { [weak self] _ in self?.onEditorExtra?() }, for: .touchUpInside)
        addSubview(editorExtra)
        editorSource.titleLabel?.font = .rounded(14, .semibold)
        editorSource.titleLabel?.adjustsFontSizeToFitWidth = true
        editorSource.titleLabel?.minimumScaleFactor = 0.6
        editorSource.addAction(UIAction { [weak self] _ in self?.onEditorSource?() }, for: .touchUpInside)
        addSubview(editorSource)
        addSubview(editorCancel)
        addSubview(editorSave)

        addSubview(separator)
        applyStyle()
        show(.toolbar)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func icon(_ name: String) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium))
    }

    func show(_ newContent: Content) {
        // 同一次更新完成文字與版面，避免快速輸入時按鈕標題淡出再出現。
        UIView.performWithoutAnimation {
            WaitTrace.part("換候選字") { applyContent(newContent) }
            WaitTrace.part("排候選字") { layoutIfNeeded() }
        }
    }

    private func applyContent(_ newContent: Content) {
        content = newContent
        var isToolbar = false, isCandidates = false, isEditor = false
        switch newContent {
        case .toolbar:
            isToolbar = true
        case let .candidates(composition, items, trailing):
            isCandidates = true
            if compositionLabel.text != composition {
                compositionLabel.text = composition
                scrollCompositionToEnd = true
            }
            self.trailing = trailing
            trailingButton.setImage(Self.icon(trailing == .expand ? "chevron.down" : "xmark"), for: .normal)
            trailingButton.isHidden = items.isEmpty && trailing == .expand
            rebuildCandidates(Array((Self.testFilter.map { items.filter($0) } ?? items).prefix(40)))
        case let .editor(prompt, text, extra, confirm, source):
            isEditor = true
            editorSource.setTitle(source, for: .normal)
            hasSource = source != nil
            editorLabel.text = prompt + (text.contains("▏") ? text : text + "▏")
            editorExtra.setTitle(extra, for: .normal)
            editorSave.setTitle(confirm, for: .normal)
        }
        scriptButton.isHidden = scriptTitle == nil || isEditor
        pasteButton.isHidden = !(isToolbar && pasteKey != .none || isCandidates && pasteKey == .always)
        toolbar.isHidden = !isToolbar
        compositionScroll.isHidden = !isCandidates || (compositionLabel.text ?? "").isEmpty
        candidateScroll.isHidden = !isCandidates
        trailingButton.isHidden = trailingButton.isHidden || !isCandidates
        editorLabel.isHidden = !isEditor
        editorSave.isHidden = !isEditor
        editorCancel.isHidden = !isEditor
        editorExtra.isHidden = !isEditor
        editorSource.isHidden = !isEditor || !hasSource
        setNeedsLayout()
    }

    /// 測試找原因用：選字列只放哪些字。平常是 nil，全部都放
    static var testFilter: ((String) -> Bool)?

    /// 候選字按鈕：只多了計時，看得出系統排按鈕裡面的字花多久
    private final class CandidateButton: UIButton {
        override func layoutSubviews() { WaitTrace.part("按鈕裡的字") { super.layoutSubviews() } }
    }

    private var pressedCandidate: AnyHashable?
    fileprivate var heldCandidate: AnyHashable?

    private func rebuildCandidates(_ items: [String]) {
        let changed = candidateButtons.map { $0.title(for: .normal) ?? "" } != items
        while candidateButtons.count > items.count {
            candidateButtons.removeLast().removeFromSuperview()
        }
        while candidateButtons.count < items.count {
            let i = candidateButtons.count
            // system 按鈕換標題會有轉場；候選字改用 custom，直接顯示新文字。
            let b = CandidateButton(type: .custom)
            b.tag = i
            b.addAction(UIAction { [weak self, weak b] _ in self?.pressedCandidate = self?.onCandidateDown?(b?.tag ?? i) }, for: .touchDown)
            b.addAction(UIAction { [weak self] _ in
                guard let self = self else { return }
                let pressed = self.pressedCandidate
                self.pressedCandidate = nil
                // 按下去之後、放開之前候選可能換了：由鍵盤照編號找那時候看到的那一個
                self.onCandidate?(i, pressed)
            }, for: .touchUpInside)
            b.addAction(UIAction { [weak self] _ in self?.pressedCandidate = nil }, for: [.touchCancel, .touchUpOutside])
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(candidateHeld(_:)))
            hold.minimumPressDuration = 0.6
            hold.delegate = self
            b.addGestureRecognizer(hold)
            candidateScroll.addSubview(b)
            candidateButtons.append(b)
        }
        // Reuse existing buttons while typing instead of allocating up to 40 per refresh.
        for (i, text) in items.enumerated() {
            let b = candidateButtons[i]
            if b.title(for: .normal) != text { WaitTrace.part("設按鈕文字") { b.setTitle(text, for: .normal) } }
            // 字加粗；第一個（按空白會送出的）放在主題色的膠囊裡，一眼就看得到
            let font = WaitTrace.part("找字型") { KeyFonts.font(style.fontID, text: text, size: candidateFontSize, weight: i == 0 ? .heavy : .semibold) }
            WaitTrace.part("設按鈕字型") { b.titleLabel?.font = font }
            if i == 0 {
                let pill = style.candidatePill
                b.backgroundColor = pill.fill.withAlphaComponent(style.usesNativeGlassBar ? 0.85 : 1)
                b.setTitleColor(pill.text, for: .normal)
                b.layer.shadowColor = style.theme.shadow.cgColor
                b.layer.shadowOpacity = (style.usesNativeGlassBar || style.isFoxLetter) ? 0.12 : 0.6
                b.layer.shadowRadius = 2
                b.layer.shadowOffset = CGSize(width: 0, height: 1.5)
            } else {
                b.setTitleColor(style.theme.keyText, for: .normal)
            }
        }
        if changed { candidateScroll.contentOffset = .zero }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdropView.frame = roundedBar ? bounds.insetBy(dx: 4, dy: 4) : bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        foxTexture.frame = backdropView.bounds
        foxShade.frame = backdropView.bounds
        backdropView.layer.cornerRadius = roundedBar ? backdropView.bounds.height / 2 : 0
        CATransaction.commit()
        let glassBounds = bounds.insetBy(dx: min(4, bounds.width / 2), dy: min(4, bounds.height / 2))
        nativeGlass?.frame = glassBounds
        nativeGlass?.setCornerRadius(min(14, glassBounds.height / 2))
        let w = bounds.width, h = bounds.height
        let scriptW: CGFloat = scriptButton.isHidden ? 0 : 44
        let pasteW: CGFloat = pasteButton.isHidden ? 0 : 50
        toolbar.frame = CGRect(x: 4, y: 0, width: w - 8 - scriptW - pasteW, height: h)
        separator.frame = CGRect(x: 0, y: h - 0.5, width: w, height: 0.5)

        let hasComposition = !compositionScroll.isHidden
        let top: CGFloat = hasComposition ? 18 : 0
        compositionScroll.frame = CGRect(x: 12, y: 1, width: max(0, w - 60 - scriptW - pasteW), height: 17)
        let readingWidth = ceil(compositionLabel.intrinsicContentSize.width)
        compositionLabel.frame = CGRect(x: 0, y: 0, width: max(compositionScroll.bounds.width, readingWidth), height: 17)
        compositionScroll.contentSize = compositionLabel.bounds.size
        let lastOffset = max(0, compositionScroll.contentSize.width - compositionScroll.bounds.width)
        if scrollCompositionToEnd {
            // 新輸入保持最後按的音可見，也能往回滑查看整段未送出的注音。
            compositionScroll.setContentOffset(CGPoint(x: lastOffset, y: 0), animated: false)
            scrollCompositionToEnd = false
        } else if compositionScroll.contentOffset.x > lastOffset && !compositionScroll.isDragging && !compositionScroll.isDecelerating {
            compositionScroll.setContentOffset(CGPoint(x: lastOffset, y: 0), animated: false)
        }
        let trailingW: CGFloat = trailingButton.isHidden ? 0 : 44
        trailingButton.frame = CGRect(x: w - 44, y: 0, width: 44, height: h)
        scriptButton.frame = CGRect(x: w - trailingW - scriptW, y: 0, width: scriptW, height: h)
        // 畫成小膠囊，和旁邊的候選字分得開
        let pasteH = min(30, max(18, h - 8))
        pasteButton.frame = CGRect(x: w - trailingW - scriptW - pasteW + 3, y: (h - pasteH) / 2, width: max(0, pasteW - 6), height: pasteH)
        pasteButton.layer.cornerRadius = pasteH / 2
        // 調高度的小把手：下緣正中間一條細細的（像 iPhone 最下面那條），不再佔掉左邊的位置
        heightGrip.frame = CGRect(x: w / 2 - 22, y: max(0, h - 9), width: 44, height: 9)
        gripLine.frame = CGRect(x: 8, y: 3, width: 28, height: 3)
        gripLine.backgroundColor = style.theme.keyText.withAlphaComponent(0.3).cgColor
        gripLine.cornerRadius = 1.5
        bringSubviewToFront(heightGrip)
        candidateScroll.frame = CGRect(x: 0, y: top, width: max(0, w - trailingW - scriptW - pasteW), height: h - top)
        var x: CGFloat = 6
        let ch = candidateScroll.bounds.height
        for (i, b) in candidateButtons.enumerated() {
            let font = WaitTrace.part("找字型") { KeyFonts.font(style.fontID, text: b.title(for: .normal), size: candidateFontSize, weight: i == 0 ? .heavy : .semibold) }
            WaitTrace.part("設按鈕字型") { b.titleLabel?.font = font }
            let text = b.title(for: .normal) ?? ""
            let textW = WaitTrace.part(text.unicodeScalars.contains { $0.properties.isEmojiPresentation } ? "量表情寬度" : "量字寬") {
                (text as NSString).size(withAttributes: [.font: b.titleLabel?.font ?? UIFont.systemFont(ofSize: 20)]).width
            }
            let bw = max(40, ceil(textW) + 22)
            if i == 0 {
                // 膠囊：上下留一點空，左右也留一點才不會跟下一個字黏在一起
                let pill = CGRect(x: x, y: 1, width: bw, height: max(20, ch - 2))
                b.frame = pill
                b.layer.cornerRadius = pill.height / 2
                // 給陰影現成的形狀，iPhone 才不用每一幀從按鈕內容重算陰影（打字時會卡）
                WaitTrace.part("陰影") { b.layer.shadowPath = UIBezierPath(roundedRect: b.bounds, cornerRadius: pill.height / 2).cgPath }
                x += bw + 4
            } else {
                b.frame = CGRect(x: x, y: 0, width: bw, height: ch)
                x += bw
            }
            // 第一個候選字（按空白會送出的）字下面畫底線
            WaitTrace.part("底線") { underline(b, on: i == 0 && style.candidateUnderline, textWidth: ceil(textW)) }
        }
        candidateScroll.contentSize = CGSize(width: x + 6, height: candidateScroll.bounds.height)

        // 翻譯時多一顆「從：原文語言」，打的字區域變窄一點
        let sourceW: CGFloat = hasSource ? 70 : 0
        editorLabel.frame = CGRect(x: 12, y: 0, width: w - 222 - sourceW, height: h)
        editorSource.frame = CGRect(x: w - 208 - sourceW, y: 0, width: sourceW, height: h)
        editorExtra.frame = CGRect(x: w - 208, y: 0, width: 72, height: h)
        editorCancel.frame = CGRect(x: w - 136, y: 0, width: 64, height: h)
        editorSave.frame = CGRect(x: w - 70, y: 0, width: 64, height: h)
    }

    private func underline(_ b: UIButton, on: Bool, textWidth: CGFloat) {
        let name = "candidateUnderline"
        var line = b.layer.sublayers?.first { $0.name == name }
        guard on else { line?.isHidden = true; return }
        if line == nil {
            let l = CALayer()
            l.name = name
            b.layer.addSublayer(l)
            line = l
        }
        let font = b.titleLabel?.font ?? UIFont.systemFont(ofSize: candidateFontSize)
        let y = min(b.bounds.height - 3, b.bounds.height / 2 + font.lineHeight / 2 - 1)
        line?.frame = CGRect(x: (b.bounds.width - textWidth) / 2, y: y, width: textWidth, height: 2)
        line?.backgroundColor = (b.titleColor(for: .normal) ?? style.theme.keyText).cgColor
        line?.cornerRadius = 1
        line?.isHidden = false
    }

    @objc private func dragBarHeight(_ gesture: UIPanGestureRecognizer) {
        let dy = gesture.translation(in: self).y
        guard dy != 0 else { return }
        onHeightDrag?(dy)
        gesture.setTranslation(.zero, in: self)
    }

    private func applyStyle() {
        let t = style.theme
        // 底色單獨過渡，工具列、選字與編輯文字維持原本的清晰度。
        let packBar = style.themeLook != nil && t.id != "cat-outline"
        // 半透明：看得到後面的背景照片
        let clear = style.barTranslucent
        backdropView.backgroundColor = packBar ? t.specialKey.withAlphaComponent(clear ? 0.45 : 1)
            : (t.isDark ? UIColor.black.withAlphaComponent(clear ? 0.15 : 0.35) : UIColor.white.withAlphaComponent(clear ? 0.25 : 0.6))
        backdropView.layer.cornerRadius = roundedBar ? 16 : 0
        backdropView.layer.borderWidth = roundedBar ? 0.65 : 0
        backdropView.layer.borderColor = roundedBar ? t.keyText.withAlphaComponent(0.3).cgColor : nil
        foxTexture.contents = style.isFoxLetter ? FoxLetterWatercolor.backdrop : nil
        foxTexture.contentsRect = CGRect(x: 0.2, y: 0.3, width: 0.6, height: 0.6)
        foxTexture.isHidden = !style.isFoxLetter
        foxShade.backgroundColor = UIColor.black.withAlphaComponent(clear ? 0.35 : 0.65).cgColor
        foxTexture.opacity = clear ? 0.5 : 1
        foxShade.isHidden = !style.isFoxLetter
        if style.usesNativeGlassBar {
            if nativeGlass == nil {
                let glass = KeyboardGlassSurface()
                insertSubview(glass, aboveSubview: backdropView)
                nativeGlass = glass
            }
            nativeGlass?.configure(tint: t.backgroundTop.withAlphaComponent(0.12), isDark: t.isDark)
        } else {
            nativeGlass?.removeFromSuperview()
            nativeGlass = nil
        }
        backdropView.isHidden = style.usesNativeGlassBar
        separator.isHidden = style.usesNativeGlassBar
        updatePhotoAdjustmentLook()
        setNeedsLayout()
        let tint = t.isDark ? t.keyText : t.specialText
        for b in toolbarButtons {
            b.tintColor = tint
            b.setTitleColor(tint, for: .normal)
        }
        compositionLabel.textColor = t.keyText
        scriptButton.tintColor = tint
        pasteButton.tintColor = tint
        pasteButton.backgroundColor = tint.withAlphaComponent(0.14)
        trailingButton.tintColor = tint
        editorLabel.textColor = t.keyText
        editorCancel.tintColor = tint
        editorExtra.tintColor = tint
        editorSource.tintColor = tint
        editorSave.tintColor = t.isDark ? t.accent : t.specialText
        separator.backgroundColor = t.shadow.withAlphaComponent(0.4)
        if case .candidates = content { show(content) }
    }

    private func updatePhotoAdjustmentLook() {
        // 玻璃父視圖保持 alpha = 1；調照片時隱藏材質，其他內容各自淡化。
        for child in subviews {
            if child is KeyboardGlassSurface {
                child.isHidden = isPhotoAdjusting
            } else {
                child.alpha = isPhotoAdjusting ? 0.35 : 1
            }
        }
    }
}

/// 面板最下面那條：返回鍵盤、分頁、刪除
final class PanelBottomBar: UIView {
    var onAdd: (() -> Void)?
    var showsAdd = false { didSet { addButton.isHidden = !showsAdd; setNeedsLayout() } }
    private let addButton = UIButton(type: .system)
    var onBack: (() -> Void)?
    var onBackspace: (() -> Void)?
    var onTab: ((Int) -> Void)?
    var style: KeyboardStyle {
        didSet { applyStyle() }
    }
    var selectedTab = 0 {
        didSet { applyStyle() }
    }
    var showsBackspace = true {
        didSet { deleteButton.isHidden = !showsBackspace }
    }

    private let backButton = UIButton(type: .system)
    private let deleteButton = UIButton(type: .system)
    private let scroll = UIScrollView()
    private var tabButtons: [UIButton] = []
    private var repeatTimer: Timer?

    init(style: KeyboardStyle, backTitle: String = "ABC") {
        self.style = style
        super.init(frame: .zero)
        backButton.setTitle(backTitle, for: .normal)
        backButton.titleLabel?.font = .rounded(15, .bold)
        backButton.layer.cornerRadius = 8
        backButton.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .touchUpInside)
        addSubview(backButton)

        deleteButton.setImage(UIImage(systemName: "delete.left"), for: .normal)
        deleteButton.layer.cornerRadius = 8
        deleteButton.addAction(UIAction { [weak self] _ in self?.startDeleting() }, for: .touchDown)
        for event: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
            deleteButton.addAction(UIAction { [weak self] _ in self?.stopDeleting() }, for: event)
        }
        addSubview(deleteButton)

        addButton.setTitle("＋", for: .normal)
        addButton.titleLabel?.font = .rounded(22, .semibold)
        addButton.accessibilityLabel = "新增剪貼簿資料夾"
        addButton.isHidden = true
        addButton.addAction(UIAction { [weak self] _ in self?.onAdd?() }, for: .touchUpInside)
        addSubview(addButton)
        scroll.showsHorizontalScrollIndicator = false
        addSubview(scroll)
        applyStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setTabs(_ titles: [String]) {
        tabButtons.forEach { $0.removeFromSuperview() }
        tabButtons = titles.enumerated().map { (i, title) in
            let b = UIButton(type: .system)
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .rounded(title.count <= 2 ? 19 : 14, .semibold)
            b.layer.cornerRadius = 8
            b.addAction(UIAction { [weak self] _ in
                self?.selectedTab = i
                self?.onTab?(i)
            }, for: .touchUpInside)
            scroll.addSubview(b)
            return b
        }
        applyStyle()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        backButton.frame = CGRect(x: 4, y: 3, width: 56, height: h - 6)
        deleteButton.frame = CGRect(x: bounds.width - 56, y: 3, width: 52, height: h - 6)
        let edge = showsBackspace ? deleteButton.frame.minX - 4 : bounds.width - 4
        addButton.frame = CGRect(x: edge - 44, y: 0, width: 44, height: h)
        let right = edge - (showsAdd ? 44 : 0)
        scroll.frame = CGRect(x: 64, y: 0, width: right - 64, height: h)
        var x: CGFloat = 0
        for b in tabButtons {
            let title = b.title(for: .normal) ?? ""
            let w = max(40, (title as NSString).size(withAttributes: [.font: b.titleLabel?.font ?? UIFont.systemFont(ofSize: 15)]).width + 20)
            b.frame = CGRect(x: x, y: 3, width: w, height: h - 6)
            x += w + 2
        }
        scroll.contentSize = CGSize(width: x, height: h)
    }

    private func applyStyle() {
        let t = style.theme
        addButton.tintColor = t.specialText
        backButton.backgroundColor = t.specialKey.withAlphaComponent(style.keyAlpha)
        backButton.setTitleColor(t.specialText, for: .normal)
        deleteButton.backgroundColor = t.specialKey.withAlphaComponent(style.keyAlpha)
        deleteButton.tintColor = t.specialText
        for (i, b) in tabButtons.enumerated() {
            let selected = i == selectedTab
            b.backgroundColor = selected ? t.key.withAlphaComponent(style.keyAlpha) : .clear
            b.setTitleColor(selected ? t.keyText : t.keyText.withAlphaComponent(0.6), for: .normal)
        }
    }

    func revealSelectedTab() {
        layoutIfNeeded()
        guard tabButtons.indices.contains(selectedTab) else { return }
        scroll.scrollRectToVisible(tabButtons[selectedTab].frame, animated: false)
    }

    private func startDeleting() {
        onBackspace?()
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            self?.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] timer in
                guard let self = self, self.window != nil else { timer.invalidate(); return }
                self.onBackspace?()
            }
        }
    }

    /// 按著刪除時面板被關掉、或切走 App：不會收到「放開」，要自己停，不然會一直刪
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopDeleting() }
    }

    var isDeleting: Bool { repeatTimer != nil }

    private func stopDeleting() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}

/// 可以捲動的方塊格子（表情符號、顏文字、候選字都用這個）
final class ChipGridView: UIView, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    enum Item {
        case text(String)
        case image(UUID)   // 圖要顯示時才向 loadImage 拿，不先全部解開
        case add
    }

    enum CellStyle { case square, chip }

    var items: [Item] = [] {
        didSet { collectionView.reloadData() }
    }
    var cellStyle: CellStyle = .square {
        didSet { collectionView.collectionViewLayout.invalidateLayout() }
    }
    var isEditingItems = false {
        didSet { collectionView.reloadData() }
    }
    var canDelete: (Int) -> Bool = { _ in false }
    /// 拿一張小圖；回傳的工作在格子滑走時會取消
    var loadImage: ((UUID, @escaping (UIImage?) -> Void) -> DispatchWorkItem?)?
    var onSelect: ((Int) -> Void)?
    var onDelete: ((Int) -> Void)?
    var onLongPress: ((Int) -> Void)?
    var style: KeyboardStyle {
        didSet { collectionView.reloadData() }
    }

    private let collectionView: UICollectionView

    init(style: KeyboardStyle) {
        self.style = style
        let layout = UICollectionViewFlowLayout()
        layout.minimumInteritemSpacing = 6
        layout.minimumLineSpacing = 6
        layout.sectionInset = UIEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)
        collectionView.backgroundColor = .clear
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.delaysContentTouches = false
        collectionView.alwaysBounceVertical = true
        collectionView.register(ChipCell.self, forCellWithReuseIdentifier: "chip")
        let lp = UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:)))
        collectionView.addGestureRecognizer(lp)
        addSubview(collectionView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if collectionView.frame != bounds {
            collectionView.frame = bounds
            collectionView.collectionViewLayout.invalidateLayout()
        }
    }

    func scrollToTop() {
        collectionView.setContentOffset(.zero, animated: false)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "chip", for: indexPath) as! ChipCell
        let i = indexPath.item
        cell.configure(items[i], cellStyle: cellStyle, style: style, showDelete: isEditingItems && canDelete(i), loadImage: loadImage)
        return cell
    }

    /// 滑走的格子放掉圖；滑回來、系統直接拿舊格子出來用時再讀一次
    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if !collectionView.visibleCells.contains(cell) { (cell as? ChipCell)?.releaseImage() }
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? ChipCell)?.loadIfNeeded()
    }

    /// 測試用：看得到的格子，和它應該是哪一張圖
    var visibleImages: [(id: UUID, cell: ChipCell)] {
        collectionView.indexPathsForVisibleItems.compactMap { ip in
            guard case .image(let id)? = items.indices.contains(ip.item) ? items[ip.item] : nil,
                  let cell = collectionView.cellForItem(at: ip) as? ChipCell else { return nil }
            return (id, cell)
        }
    }

    /// 手指按下第幾格
    var onPress: ((Int) -> Void)?
    func collectionView(_ collectionView: UICollectionView, didHighlightItemAt indexPath: IndexPath) { onPress?(indexPath.item) }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let i = indexPath.item
        if isEditingItems && canDelete(i) {
            onDelete?(i)
        } else {
            onSelect?(i)
        }
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        switch items[indexPath.item] {
        case .image:
            return CGSize(width: 70, height: 70)
        case .add:
            return cellStyle == .square ? CGSize(width: 42, height: 42) : CGSize(width: 64, height: 40)
        case .text(let s):
            if cellStyle == .square { return CGSize(width: 42, height: 42) }
            let w = (s as NSString).size(withAttributes: [.font: ChipCell.chipFont]).width
            return CGSize(width: min(max(44, ceil(w) + 24), max(44, collectionView.bounds.width - 16)), height: 40)
        }
    }

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let ip = collectionView.indexPathForItem(at: g.location(in: collectionView)) else { return }
        onLongPress?(ip.item)
    }
}

final class ChipCell: UICollectionViewCell {
    static let chipFont = UIFont.systemFont(ofSize: 17)

    private let label = UILabel()
    private let imageView = UIImageView()
    private let badge = UILabel()
    /// 這格應該放哪一張圖
    private var wanted: UUID?
    private var loadImage: ((UUID, @escaping (UIImage?) -> Void) -> DispatchWorkItem?)?
    private var loading: DispatchWorkItem?
    /// 第幾次要圖：舊的那次晚回來就不理它（同一張圖滑走又滑回來也分得出來）
    private var request = 0
    private var waiting = false
    var shownImage: UIImage? { imageView.image }

    func loadIfNeeded() {
        guard let id = wanted, imageView.image == nil, !waiting, let loadImage = loadImage else { return }
        request += 1
        waiting = true
        let mine = request
        let work = loadImage(id) { [weak self] img in
            guard let self = self, self.request == mine else { return }
            self.waiting = false
            self.loading = nil
            self.imageView.image = img
            self.label.isHidden = img != nil
            if img == nil { self.label.text = "⚠️" }   // 讀不到的圖：看得出來是什麼狀況，不要一片空白
        }
        if waiting { loading = work }
    }

    /// 放掉圖（還知道自己該放哪一張，要用時再讀）
    func releaseImage() {
        request += 1
        loading?.cancel()
        loading = nil
        waiting = false
        imageView.image = nil
    }

    private func dropImage() {
        releaseImage()
        wanted = nil
        loadImage = nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        dropImage()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.layer.cornerRadius = 10
        contentView.clipsToBounds = true
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.6
        contentView.addSubview(label)
        imageView.contentMode = .scaleAspectFit
        contentView.addSubview(imageView)
        badge.text = "✕"
        badge.font = .systemFont(ofSize: 11, weight: .bold)
        badge.textColor = .white
        badge.textAlignment = .center
        badge.backgroundColor = UIColor(hex: 0xFF5A6E)
        badge.layer.cornerRadius = 9
        badge.clipsToBounds = true
        addSubview(badge)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ item: ChipGridView.Item, cellStyle: ChipGridView.CellStyle, style: KeyboardStyle, showDelete: Bool,
                   loadImage: ((UUID, @escaping (UIImage?) -> Void) -> DispatchWorkItem?)?) {
        dropImage()
        let t = style.theme
        label.textColor = t.keyText
        label.isHidden = false
        imageView.isHidden = true
        switch item {
        case .text(let s):
            label.text = s
            label.font = cellStyle == .square ? .systemFont(ofSize: 28) : Self.chipFont
            contentView.backgroundColor = cellStyle == .square ? .clear : t.key.withAlphaComponent(style.keyAlpha * 0.9)
        case .image(let id):
            label.isHidden = true
            imageView.isHidden = false
            wanted = id
            self.loadImage = loadImage
            loadIfNeeded()
            contentView.backgroundColor = t.key.withAlphaComponent(style.keyAlpha * 0.6)
        case .add:
            label.text = "＋"
            label.font = .rounded(22, .bold)
            label.textColor = t.specialText
            contentView.backgroundColor = t.specialKey.withAlphaComponent(style.keyAlpha)
        }
        badge.isHidden = !showDelete
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = contentView.bounds.insetBy(dx: 4, dy: 0)
        imageView.frame = contentView.bounds.insetBy(dx: 4, dy: 4)
        badge.frame = CGRect(x: bounds.width - 16, y: -2, width: 18, height: 18)
    }

    override var isHighlighted: Bool {
        didSet { contentView.alpha = isHighlighted ? 0.5 : 1 }
    }
}

extension TopBarView: UIGestureRecognizerDelegate {
    /// 手指剛碰到：記住按住的是哪個詞
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let b = g.view as? UIButton { holdStarted(on: b) }
        return true
    }

    @objc fileprivate func candidateHeld(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let b = g.view as? UIButton else { return }
        longPressed(b)
    }

    /// 按滿時間了。按住的期間候選換了，鍵盤照編號就知道，不會移除到別的詞
    func longPressed(_ b: UIButton) { onCandidateLongPress?(b.tag, heldCandidate) }

    func holdStarted(on b: UIButton) { heldCandidate = onCandidateDown?(b.tag) }
}
