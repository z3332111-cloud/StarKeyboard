import UIKit

/// 表情符號、顏文字、特殊符號共用的面板（含「我的表符」）；自製貼圖是獨立的一個（kind = .stickers）
final class EmojiPanelView: UIView {
    enum Kind: String {
        case emoji, kaomoji, symbols, stickers
    }

    enum AddOption { case type, clipboardText, clipboardImage, clipboardImageCutout }

    private enum TabContent {
        case recent
        case mine
        case list([String])
        /// 貼圖的一個分類
        case folder(String)
        /// 最後一個分頁「📁 分類」：點了打開分類選單，不是真的分頁
        case folderMenu
        /// 表情符號第一個分頁「🔍」：點了用鍵盤打字找表情，不是真的分頁
        case search
    }

    private enum ItemRef {
        case text(String)
        case custom(String)
        case sticker(StickerRef)
        case add
    }

    var onInsert: ((String) -> Void)?
    /// 點了貼圖：交出貼圖的檔案和這次的大小（nil＝照設定的大小）
    var onCopySticker: ((URL, Int?) -> Void)?
    var onAdd: ((AddOption) -> Void)?
    var onBack: (() -> Void)?
    var onBackspace: (() -> Void)?
    /// 新增貼圖分類（nil）或重新命名（舊名字）：交給鍵盤開打字框
    var onEditFolder: ((String?) -> Void)?
    var onMessage: ((String) -> Void)?
    /// 用打字找表情符號
    var onSearch: (() -> Void)?
    var style: KeyboardStyle {
        didSet {
            grid.style = style
            bar.style = style
            styleAddMenu()
        }
    }

    let kind: Kind
    private let store: EmoticonStore
    private let grid: ChipGridView
    private let bar: PanelBottomBar
    private var tabs: [(title: String, content: TabContent)] = []
    private var refs: [ItemRef] = []
    private var current = 0
    /// 貼圖的小圖：只留最近看到的（約 60 張），其他的滑到再讀
    private let images: NSCache<NSUUID, UIImage> = {
        let c = NSCache<NSUUID, UIImage>()
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()
    private static let imageQueue = DispatchQueue(label: "star.stickers", qos: .userInitiated)
    private var stickerURLs: [UUID: URL] = [:]
    private let addMenu = UIView()
    private let addStack = UIStackView()
    /// 臨時的選單（貼圖分類、把貼圖移到哪個分類）
    private let sheet = UIView()
    private let sheetScroll = UIScrollView()
    private let sheetStack = UIStackView()

    init(kind: Kind, store: EmoticonStore, style: KeyboardStyle) {
        self.kind = kind
        self.store = store
        self.style = style
        grid = ChipGridView(style: style)
        bar = PanelBottomBar(style: style)
        super.init(frame: .zero)

        let categories: [SymbolCategory]
        switch kind {
        case .emoji:
            tabs = [(title: "🔍", content: TabContent.search), (title: "🕘", content: TabContent.recent), (title: "⭐", content: TabContent.mine)]
            categories = SymbolData.emoji
        case .kaomoji:
            tabs = [(title: "最近", content: TabContent.recent), (title: "我的", content: TabContent.mine)]
            categories = SymbolData.kaomoji
        case .symbols:
            tabs = [(title: "最近", content: TabContent.recent), (title: "我的", content: TabContent.mine)]
            categories = SymbolData.symbols
        case .stickers:
            tabs = []
            categories = []
        }
        for cat in categories {
            tabs.append((title: cat.title, content: TabContent.list(cat.items)))
        }

        addSubview(grid)
        addSubview(bar)
        if kind == .stickers { stickerTabs() } else { bar.setTabs(tabs.map { $0.title }) }
        bar.onTab = { [weak self] i in self?.tabTapped(i) }
        bar.onBack = { [weak self] in self?.onBack?() }
        bar.onBackspace = { [weak self] in self?.onBackspace?() }

        grid.onSelect = { [weak self] i in self?.tapped(i) }
        grid.canDelete = { [weak self] i in
            guard let self = self, i < self.refs.count else { return false }
            switch self.refs[i] {
            case .custom, .sticker: return true
            default: return false
            }
        }
        grid.onDelete = { [weak self] i in self?.delete(i) }
        grid.loadImage = { [weak self] id, done in self?.loadImage(id, done: done) }
        grid.onLongPress = { [weak self] i in
            guard let self = self else { return }
            // 長按貼圖：這次要貼小、中、大（不改平常的設定），或是進入整理
            if self.kind == .stickers, !self.grid.isEditingItems, i < self.refs.count, case .sticker(let r) = self.refs[i] {
                self.stickerSizeSheet(r)
                return
            }
            switch self.tabs[self.current].content {
            case .mine, .folder: self.grid.isEditingItems.toggle()
            default: return
            }
        }

        buildAddMenu()
        buildSheet()
        let hasRecent = !store.recents(kind.rawValue).isEmpty
        let first = kind == .emoji ? 1 : 0   // 表情符號前面多一個 🔍
        select(tab: kind == .stickers ? 0 : (hasRecent ? first : first + 2))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let barH: CGFloat = 40
        grid.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - barH)
        bar.frame = CGRect(x: 0, y: bounds.height - barH, width: bounds.width, height: barH)
        addMenu.frame = bounds
        addStack.frame = CGRect(x: 24, y: 10, width: bounds.width - 48, height: bounds.height - 20)
        sheet.frame = bounds
        sheetScroll.frame = CGRect(x: 24, y: 8, width: bounds.width - 48, height: bounds.height - 16)
        layoutSheet()
    }

    func reload() {
        if kind == .stickers { stickerTabs() }
        select(tab: min(current, tabs.count - 1))
    }

    // MARK: 貼圖分類

    /// 現在看的貼圖分類（「全部」是 nil）；新增的貼圖放進這裡
    var currentFolder: String? {
        guard current < tabs.count, case .folder(let name) = tabs[current].content else { return nil }
        return name
    }

    /// 貼圖的分頁：全部、每個分類、最後是「📁 分類」
    private func stickerTabs() {
        tabs = [(title: "🖼 全部", content: TabContent.mine)]
            + store.stickerFolders.map { (title: $0, content: TabContent.folder($0)) }
            + [(title: "📁 分類", content: TabContent.folderMenu)]
        bar.setTabs(tabs.map { $0.title })
    }

    /// 打開某個分類（剛新增或改名之後）
    func selectFolder(_ name: String) {
        stickerTabs()
        let i = tabs.firstIndex { if case .folder(let n) = $0.content { return n == name } else { return false } } ?? 0
        select(tab: i)
    }

    private func tabTapped(_ i: Int) {
        guard i < tabs.count else { return }
        if case .folderMenu = tabs[i].content {
            bar.selectedTab = current
            showFolderMenu()
            return
        }
        if case .search = tabs[i].content {
            bar.selectedTab = current
            onSearch?()
            return
        }
        select(tab: i)
    }

    private func showFolderMenu() {
        var options: [(String, (() -> Void)?)] = [("＋ 新增分類", { [weak self] in self?.onEditFolder?(nil) })]
        if let name = currentFolder {
            options.append(("✏️ 重新命名「\(name)」", { [weak self] in self?.onEditFolder?(name) }))
            options.append(("🗑 移除「\(name)」（貼圖會留在「全部」）", { [weak self] in
                guard let self = self else { return }
                self.store.removeStickerFolder(name)
                self.stickerTabs()
                self.select(tab: 0)
                self.onMessage?("已移除分類「\(name)」，貼圖都還在「全部」")
            }))
        } else if !store.stickerFolders.isEmpty {
            options.append(("想改名或移除：先點下面那個分類，再按「📁 分類」", nil))
        }
        options.append(("要把貼圖放進分類：按住貼圖，再點一下那張", nil))
        options.append(("取消", nil))
        showSheet(options)
    }

    /// 整理模式點了貼圖：刪掉，或移到某個分類
    private func stickerSizeSheet(_ ref: StickerRef) {
        let usual = KeyboardSettings.shared.stickerSize
        var options: [(String, (() -> Void)?)] = [("這次要貼多大？（不會改到平常的設定）", nil)]
        for (i, size) in StickerTools.sizes.enumerated() {
            options.append(("\(size.title)張\(i == usual ? "（平常）" : "")", { [weak self] in
                guard let self = self, let url = self.store.stickerURL(ref) else { return }
                self.onCopySticker?(url, i)
            }))
        }
        options.append(("✏️ 整理貼圖（刪除、移到分類）", { [weak self] in self?.grid.isEditingItems = true }))
        options.append(("取消", nil))
        showSheet(options)
    }

    private func stickerActions(_ ref: StickerRef) {
        var options: [(String, (() -> Void)?)] = []
        for name in store.stickerFolders where name != ref.category {
            options.append(("📁 移到「\(name)」", { [weak self] in self?.move(ref, to: name) }))
        }
        if ref.category != nil {
            options.append(("📤 移出分類（只留在「全部」）", { [weak self] in self?.move(ref, to: nil) }))
        }
        if store.stickerFolders.isEmpty {
            options.append(("還沒有分類：先按下面的「📁 分類」新增", nil))
        }
        options.append(("🗑 刪除這張貼圖", { [weak self] in
            guard let self = self else { return }
            guard self.store.removeSticker(ref) else {
                self.onMessage?("現在存不進去（空間不夠或手機剛鎖上），貼圖沒有刪")
                return
            }
            self.images.removeObject(forKey: ref.id as NSUUID)
            self.reloadKeepingEdit()
        }))
        options.append(("取消", nil))
        showSheet(options)
    }

    private func move(_ ref: StickerRef, to folder: String?) {
        store.moveSticker(ref.id, to: folder)
        reloadKeepingEdit()
        onMessage?(folder.map { "已移到「\($0)」" } ?? "已移出分類")
    }

    private func reloadKeepingEdit() {
        let editing = grid.isEditingItems
        select(tab: current)
        grid.isEditingItems = editing
    }

    private func buildSheet() {
        sheet.isHidden = true
        sheetStack.axis = .vertical
        sheetStack.spacing = 6
        sheetScroll.addSubview(sheetStack)
        sheet.addSubview(sheetScroll)
        addSubview(sheet)
    }

    private func layoutSheet() {
        let w = sheetScroll.bounds.width
        let h = CGFloat(sheetStack.arrangedSubviews.count) * 46
        sheetStack.frame = CGRect(x: 0, y: 0, width: w, height: max(0, h - 6))
        sheetScroll.contentSize = CGSize(width: w, height: h)
    }

    /// 一排一排的按鈕；沒有動作的是說明文字或「取消」，點了就關掉
    private func showSheet(_ options: [(String, (() -> Void)?)]) {
        sheetStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let t = style.theme
        sheet.backgroundColor = t.backgroundTop.withAlphaComponent(0.95)
        for (title, action) in options {
            let b = UIButton(type: .system)
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .rounded(action == nil ? 14 : 16, action == nil ? .regular : .semibold)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.7
            b.layer.cornerRadius = 12
            b.backgroundColor = action == nil ? .clear : t.key
            b.setTitleColor(t.keyText.withAlphaComponent(action == nil ? 0.75 : 1), for: .normal)
            b.heightAnchor.constraint(equalToConstant: 40).isActive = true
            b.addAction(UIAction { [weak self] _ in
                self?.sheet.isHidden = true
                action?()
            }, for: .touchUpInside)
            sheetStack.addArrangedSubview(b)
        }
        sheet.isHidden = false
        bringSubviewToFront(sheet)
        sheetScroll.contentOffset = .zero
        setNeedsLayout()
    }

    private func select(tab i: Int) {
        current = i
        bar.selectedTab = i
        grid.isEditingItems = false
        switch tabs[i].content {
        case .recent:
            refs = store.recents(kind.rawValue).map { .text($0) }
            grid.cellStyle = kind == .kaomoji ? .chip : .square
        case .mine:
            switch kind {
            case .symbols:
                refs = [.add] + store.customSymbols.map { .custom($0) }
                grid.cellStyle = .square
            case .stickers:
                refs = [.add] + store.stickers.map { .sticker($0) }
                grid.cellStyle = .square
            default:
                // 貼圖搬到獨立的「我的貼圖」，這裡只放自己的表符
                refs = [.add] + store.custom.map { .custom($0) }
                grid.cellStyle = .chip
            }
        case .list(let items):
            refs = items.map { .text($0) }
            grid.cellStyle = kind == .kaomoji ? .chip : .square
        case .folder(let name):
            refs = [.add] + store.stickers.filter { $0.category == name }.map { .sticker($0) }
            grid.cellStyle = .square
        case .folderMenu, .search:
            refs = []
        }
        var items: [ChipGridView.Item] = []
        var kept: [ItemRef] = []
        stickerURLs = [:]
        for ref in refs {
            switch ref {
            case .text(let s), .custom(let s):
                items.append(.text(s))
                kept.append(ref)
            case .sticker(let r):
                if let url = store.stickerURL(r), FileManager.default.fileExists(atPath: url.path) {
                    stickerURLs[r.id] = url
                    items.append(.image(r.id))
                    kept.append(ref)
                }
            case .add:
                items.append(.add)
                kept.append(ref)
            }
        }
        refs = kept
        grid.items = items
        grid.scrollToTop()
    }

    var visibleStickers: [(id: UUID, cell: ChipCell)] { grid.visibleImages }

    /// 記憶體不夠時：放掉沒在畫面上的貼圖小圖（滑到再讀），面板不關
    func trimImages() {
        images.removeAllObjects()
    }

    /// 在背景把貼圖讀成小圖（整張 512 的貼圖一張就 1MB）。一張一張讀，格子滑走了還沒輪到的就取消
    private func loadImage(_ id: UUID, done: @escaping (UIImage?) -> Void) -> DispatchWorkItem? {
        if let img = images.object(forKey: id as NSUUID) { done(img); return nil }
        guard let url = stickerURLs[id] else { done(nil); return nil }
        let work = DispatchWorkItem { [weak self] in
            guard self != nil else { return }   // 面板已經關了
            let img = autoreleasepool { UIImage.downsampled(url: url, maxSide: 180) }
            DispatchQueue.main.async {
                if let img = img, let cg = img.cgImage {
                    self?.images.setObject(img, forKey: id as NSUUID, cost: cg.bytesPerRow * cg.height)
                }
                done(img)
            }
        }
        Self.imageQueue.async(execute: work)
        return work
    }

    private func tapped(_ i: Int) {
        guard i < refs.count else { return }
        switch refs[i] {
        case .text(let s), .custom(let s):
            onInsert?(s)
            store.pushRecent(s, kind: kind.rawValue)
        case .sticker(let r):
            if let url = store.stickerURL(r) { onCopySticker?(url, nil) }
        case .add:
            addMenu.isHidden = false
        }
    }

    private func delete(_ i: Int) {
        guard i < refs.count else { return }
        switch refs[i] {
        case .custom(let s): if kind == .symbols { store.removeSymbol(s) } else { store.removeCustom(s) }
        case .sticker(let r):
            // 貼圖：問要刪掉還是移到分類
            stickerActions(r)
            return
        default: return
        }
        let editing = grid.isEditingItems
        select(tab: current)
        grid.isEditingItems = editing
    }

    // MARK: 新增選單

    private func buildAddMenu() {
        addMenu.isHidden = true
        addStack.axis = .vertical
        addStack.spacing = 6
        addStack.distribution = .fillEqually
        let options: [(String, AddOption?)]
        switch kind {
        case .symbols:
            options = [
                ("⌨️  用鍵盤打新的符號（空白隔開可以加好幾個）", .type),
                ("📋  把剪貼簿的文字加進來", .clipboardText),
                ("取消", nil),
            ]
        case .stickers:
            options = [
                ("🖼  貼上剛複製的圖片（相簿選好幾張拷貝，可以一次加）", .clipboardImage),
                ("✂️  貼上並去掉純色背景（白底、黑底）", .clipboardImageCutout),
                ("取消", nil),
            ]
        default:
            options = [
                ("⌨️  用鍵盤打一個新的表符", .type),
                ("📋  把剪貼簿的文字加進來（一行一個，可以一次加很多）", .clipboardText),
                ("取消", nil),
            ]
        }
        for (title, option) in options {
            let b = UIButton(type: .system)
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .rounded(16, option == nil ? .regular : .semibold)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.65
            b.layer.cornerRadius = 12
            b.addAction(UIAction { [weak self] _ in
                self?.addMenu.isHidden = true
                if let option = option { self?.onAdd?(option) }
            }, for: .touchUpInside)
            addStack.addArrangedSubview(b)
        }
        if kind == .stickers {
            // 貼出去的大小：小是以前的大小，中、大比較清楚
            let size = UISegmentedControl(items: StickerTools.sizes.map { "貼出去：\($0.title)" })
            size.selectedSegmentIndex = KeyboardSettings.shared.stickerSize
            size.addAction(UIAction { [weak size] _ in
                guard let size = size else { return }
                KeyboardSettings.shared.stickerSize = size.selectedSegmentIndex
            }, for: .valueChanged)
            addStack.insertArrangedSubview(size, at: addStack.arrangedSubviews.count - 1)
            // Discord 會把貼上的 PNG 壓成白底，選 GIF 就能保留透明背景
            let format = UISegmentedControl(items: ["PNG（一般）", "GIF（DC 透明背景）"])
            format.selectedSegmentIndex = KeyboardSettings.shared.stickerGif ? 1 : 0
            format.addAction(UIAction { [weak format] _ in
                guard let format = format else { return }
                KeyboardSettings.shared.stickerGif = format.selectedSegmentIndex == 1
            }, for: .valueChanged)
            addStack.insertArrangedSubview(format, at: addStack.arrangedSubviews.count - 1)
        }
        addMenu.addSubview(addStack)
        addSubview(addMenu)
        styleAddMenu()
    }

    private func styleAddMenu() {
        let t = style.theme
        addMenu.backgroundColor = t.backgroundTop.withAlphaComponent(0.92)
        for case let b as UIButton in addStack.arrangedSubviews {
            b.backgroundColor = t.key
            b.setTitleColor(t.keyText, for: .normal)
        }
    }
}

/// 展開的候選字（全部列出來）
final class CandidatePanelView: UIView {
    /// 第幾個、手指按下去那一刻的編號
    var onSelect: ((Int, AnyHashable?) -> Void)?
    var onPress: ((Int) -> AnyHashable?)?
    private var pressed: AnyHashable?
    /// 查一個字的部首；有的話上面會出現一排部首可以篩選
    var radicalOf: ((Character) -> String?)?
    var onBack: (() -> Void)?
    var onBackspace: (() -> Void)?
    var style: KeyboardStyle {
        didSet {
            grid.style = style
            bar.style = style
            backgroundColor = style.theme.backgroundBottom.withAlphaComponent(1)
        }
    }

    private let grid: ChipGridView
    private let bar: PanelBottomBar
    private var displayedCandidates: [String] = []
    // 部首篩選：上面一排部首，點了只留那個部首的單字
    private let radicalScroll = UIScrollView()
    private var radicalFilter: String?
    private var shownIndex: [Int] = []

    init(style: KeyboardStyle) {
        self.style = style
        grid = ChipGridView(style: style)
        bar = PanelBottomBar(style: style, backTitle: "▲")
        super.init(frame: .zero)
        backgroundColor = style.theme.backgroundBottom.withAlphaComponent(1)
        grid.cellStyle = .chip
        grid.onSelect = { [weak self] i in
            guard let self = self, i < self.shownIndex.count else { return }
            let at = self.shownIndex[i]
            let pressed = self.pressed
            self.pressed = nil
            self.onSelect?(at, pressed)
        }
        grid.onPress = { [weak self] i in
            guard let self = self else { return }
            self.pressed = i < self.shownIndex.count ? self.onPress?(self.shownIndex[i]) : nil
        }
        bar.onBack = { [weak self] in self?.onBack?() }
        bar.onBackspace = { [weak self] in self?.onBackspace?() }
        radicalScroll.showsHorizontalScrollIndicator = false
        addSubview(radicalScroll)
        addSubview(grid)
        addSubview(bar)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setCandidates(_ texts: [String]) {
        guard texts != displayedCandidates else { return }
        displayedCandidates = texts
        radicalFilter = nil
        applyFilter()
    }

    /// 候選裡單字的部首，出現越多次的排越前面
    private var radicalList: [String] {
        guard let of = radicalOf else { return [] }
        var count: [String: Int] = [:]
        var order: [String] = []
        for t in displayedCandidates where t.count == 1 {
            guard let r = of(t.first!) else { continue }
            if count[r] == nil { order.append(r) }
            count[r, default: 0] += 1
        }
        return order.sorted { count[$0]! > count[$1]! }
    }

    private func applyFilter() {
        shownIndex = displayedCandidates.indices.filter { i in
            guard let f = radicalFilter else { return true }
            let t = displayedCandidates[i]
            return t.count == 1 && radicalOf?(t.first!) == f
        }
        grid.items = shownIndex.map { .text(displayedCandidates[$0]) }
        grid.scrollToTop()
        buildRadicalRow()
        setNeedsLayout()
    }

    private func buildRadicalRow() {
        radicalScroll.subviews.forEach { $0.removeFromSuperview() }
        let list = radicalList
        radicalScroll.isHidden = list.count < 2
        guard list.count >= 2 else { return }
        var x: CGFloat = 8
        for (title, value) in [("全部", nil as String?)] + list.map { ("部首 " + $0, Optional($0)) } {
            let b = UIButton(type: .custom)
            let on = radicalFilter == value
            b.setTitle(value == nil ? title : value!, for: .normal)
            b.titleLabel?.font = KeyFonts.font(style.fontID, size: value == nil ? 14 : 17, weight: on ? .bold : .regular)
            b.setTitleColor(on ? style.theme.accentText : style.theme.keyText, for: .normal)
            b.backgroundColor = on ? style.theme.accent : style.theme.key.withAlphaComponent(0.7)
            b.layer.cornerRadius = 12
            let w: CGFloat = value == nil ? 52 : 40
            b.frame = CGRect(x: x, y: 4, width: w, height: 30)
            b.addAction(UIAction { [weak self] _ in
                self?.radicalFilter = value
                self?.applyFilter()
            }, for: .touchUpInside)
            radicalScroll.addSubview(b)
            x += w + 6
        }
        radicalScroll.contentSize = CGSize(width: x + 2, height: 38)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let barH: CGFloat = 40
        let top: CGFloat = radicalScroll.isHidden ? 0 : 38
        radicalScroll.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top)
        grid.frame = CGRect(x: 0, y: top, width: bounds.width, height: bounds.height - barH - top)
        bar.frame = CGRect(x: 0, y: bounds.height - barH, width: bounds.width, height: barH)
    }
}
