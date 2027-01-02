import UIKit
import AudioToolbox
import Vision
import CoreImage
import ImageIO

private final class KeyboardInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
    var onWindowChange: (() -> Void)?
    /// 還沒放掉的底板有幾個。有人回報系統會抓著底板不放（控制器已經放掉了），比畫面多就是這種情況
    static var alive = 0
    static let all = NSHashTable<KeyboardInputView>.weakObjects()
    override init(frame: CGRect, inputViewStyle: UIInputView.Style) { Self.alive += 1; super.init(frame: frame, inputViewStyle: inputViewStyle); Self.all.add(self) }
    required init?(coder: NSCoder) { fatalError("不從檔案建立") }
    deinit { Self.alive -= 1 }

    /// 控制器已經放掉了。還掛在畫面上就先不動，等離開畫面才拆
    private(set) var abandoned = false
    func abandon() {
        abandoned = true
        onWindowChange = nil
        emptyIfLeft()
    }
    private func emptyIfLeft() {
        guard abandoned, window == nil else { return }
        for v in subviews { v.removeFromSuperview() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        emptyIfLeft()
        onWindowChange?()
    }
}

class KeyboardViewController: UIInputViewController {   // 不是 final：測試要換成假的輸入框
    private enum Metrics {
        static let barHeight: CGFloat = 64
    }

    private enum SuggestionSource { case association, handwriting, spelling, glide, paste }

    /// 上面那條編輯框的用途：新增表符，或是先打中文再翻譯
    private enum EditorPurpose { case emoticon, symbol, clipboardSearch, translate, fancy, shortcutPhrase, shortcutCode, clipboardCategory, clipboardItem, emojiSearch }
    private var renamingCategory: String?
    /// 打字框在幫「貼圖」取分類名字（不是剪貼簿）
    private var namingStickerFolder = false
    /// 新增貼圖時正在看的分類：新的貼圖放進去
    private var stickerFolderForAdd: String?
    private var editingClipID: UUID?
    /// 編輯框裡的游標位置（第幾個字後面）；nil = 永遠在最後面
    private var editorCursor: Int?
    private var folderNameBox: FolderNameBox!
    private var namingFolder: Bool { editorText != nil && editorPurpose == .clipboardCategory }
    /// 改剪貼簿：用和新增資料夾一樣的小對話框
    private var editingClipBox: Bool { editorText != nil && editorPurpose == .clipboardItem && editorResult == nil }
    /// 搜尋剪貼簿：上面一個小框打關鍵字，候選列列出找到的
    private var searchingClip: Bool { editorText != nil && editorPurpose == .clipboardSearch && editorResult == nil }
    private var clipResults: [ClipItem] = []
    /// 搜尋表情符號：上面一個小框打中文，候選列列出找到的表情
    private var searchingEmoji: Bool { editorText != nil && editorPurpose == .emojiSearch && editorResult == nil }
    private var folderBoxHeight: CGFloat { (namingFolder || searchingClip || searchingEmoji) ? 84 : (editingClipBox ? FolderNameBox.clipHeight : 0) }

    /// 編輯框顯示的字：有游標時只顯示游標附近，中間放 ▏ 表示游標
    private func editorDisplay(_ text: String) -> String {
        guard let c = editorCursor else { return text }
        let chars = Array(text)
        let i = max(0, min(chars.count, c))
        let before = chars[max(0, i - 14)..<i]
        let after = chars[i..<min(chars.count, i + 10)]
        return (i > 14 ? "…" : "") + String(before) + "▏" + String(after) + (chars.count - i > 10 ? "…" : "")
    }

    private func editorLabel(_ p: EditorPurpose) -> String {
        switch p {
        case .emoticon: return "表符："
        case .symbol: return "新增符號："
        case .translate: return "翻譯："
        case .fancy: return "花式文字："
        case .shortcutPhrase: return "片語內容："
        case .shortcutCode: return "縮寫："
        case .clipboardCategory: return "分類名稱："
        case .clipboardItem: return "編輯剪貼簿："
        case .clipboardSearch: return "搜尋剪貼簿："
        case .emojiSearch: return "搜尋表情："
        }
    }

    private func editorConfirmTitle(_ p: EditorPurpose) -> String {
        switch p {
        case .translate: return "翻譯"
        case .fancy: return "變花樣"
        case .shortcutPhrase: return "下一步"
        default: return "儲存"
        }
    }

    private let settings = KeyboardSettings.shared
    private var clipboardTransferIfUsed: ClipboardTransferController?
    private var clipboardTransfer: ClipboardTransferController {
        if let made = clipboardTransferIfUsed { return made }
        let made = ClipboardTransferController(presenter: self, store: clipStore, style: { [unowned self] in self.style }) { [weak self] in
            (self?.panelView as? ClipboardPanelView)?.reload()
        }
        clipboardTransferIfUsed = made
        return made
    }
    // 剪貼簿、表符、貼圖清單、快速片語：整個鍵盤共用一份。
    // iOS 會同時留著好幾個舊鍵盤畫面（紀錄看過 14 個），以前每個畫面各讀一份（剪貼簿長文字可能好幾 MB），
    // 而且舊畫面裡的舊資料可能蓋掉新存的
    private static var sharedClip: ClipboardStore?
    private static var sharedEmo: EmoticonStore?
    private static var sharedShortcuts: ShortcutStore?
    private static let sharedChecker = UITextChecker()
    private var clipStore: ClipboardStore {
        if let s = Self.sharedClip { return s }
        let s = ClipboardStore(fileURL: Storage.url("clipboard.json"), limit: settings.clipLimit)
        Self.sharedClip = s
        return s
    }
    private var emoStore: EmoticonStore {
        if let s = Self.sharedEmo { return s }
        let s = EmoticonStore(directory: Storage.directory)
        Self.sharedEmo = s
        return s
    }
    private var learningModels: [UserPhraseModel] = []
    private var emojiSearch: EmojiSearch?
    /// 搜尋表情符號找到的
    private var emojiResults: [String] = []
    /// 字典在背景讀進記憶體。按鍵當下不開 SQLite。
    private var zhuyinEngineStore: ZhuyinEngine?
    private var pinyinEngineStore: PinyinEngine?
    private var converterStore: ChineseConverter?
    private var engine: ZhuyinEngine? { zhuyinEngineStore }
    private var pinyinEngine: PinyinEngine? { pinyinEngineStore }
    private var converter: ChineseConverter? { converterStore }
    private var candidateGeneration = 0
    private var textChecker: UITextChecker { Self.sharedChecker }
    /// 剛剛自動修正的字：馬上按刪除就改回原本打的
    private var lastAutocorrect: (original: String, corrected: String)?

    private var fuzzyOptions: ZhuyinEngine.FuzzyOptions {
        ZhuyinEngine.FuzzyOptions(keyNeighbors: settings.fuzzyKeys, tones: settings.fuzzyTones, phonetic: settings.fuzzyPhonetic)
    }

    // 狀態
    private var mode: InputMode = .zhuyin
    private var layer: KeyboardLayer = .letters
    private var shift: ShiftState = .off
    private var lastShiftTap = Date.distantPast
    private var lastSpaceTime = Date.distantPast
    private let zhuyin = ZhuyinSession()
    private var composer: ZhuyinComposer {
        get { zhuyin.composer }
        set { zhuyin.composer = newValue }
    }
    private var kanaBuffer = ""              // 日文：還沒送出的羅馬拼音
    private var pinyinBuffer = ""            // 拼音：還沒送出的字母
    private var candidateOriginals: [String] = []   // 拼音候選轉簡體前的原文（學習、聯想詞用）
    private var hangul = HangulComposer()
    private var hangulShown = ""             // 韓文：已經放進輸入框、還在拼的那個字
    private var candidates: [Candidate] = []
    /// 每個字的部首（候選字面板用部首篩選）
    private var radicals: [Character: String] = [:]
    private var suggestions: [String] = []
    private var suggestionSource: SuggestionSource = .association
    private var panel: PanelKind?
    private var editorText: String?          // 編輯框裡的字（nil = 沒在用編輯框）
    private var editorPurpose: EditorPurpose = .emoticon
    private var editorReturnPanel: PanelKind?
    /// 編輯框打完後的結果（翻譯、花式文字）：點一個送出，最後一個「✏️ 修改」回去改
    private var editorResult: (title: String, items: [String])?
    /// 新增快捷片語：先打片語內容，再打縮寫
    private var pendingPhrase = ""
    private var shortcutStore: ShortcutStore {
        if let s = Self.sharedShortcuts { return s }
        let s = ShortcutStore(fileURL: Storage.url("shortcuts.json"))
        Self.sharedShortcuts = s
        return s
    }
    /// 英文滑行輸入（字表在背景載入）
    private var glide: GlideDecoder?
    private var glideLoading = false
    private var lastGlide: String?
    private var translating = false
    /// 快速翻譯：直接把輸入框裡的字換成翻譯（original 原文、current 現在輸入框裡的字）
    private var quick: (original: String, current: String)?
    private var lastReturnTitle = ""
    private var backgroundImage: UIImage? {
        didSet { CrashTrail.photoCount += (backgroundImage == nil ? 0 : 1) - (oldValue == nil ? 0 : 1) }
    }
    private var clipboardTimer: Timer?
    private var heightConstraint: NSLayoutConstraint?
    private let layoutDiagnostics = KeyboardLayoutDiagnostics()
    /// 看不見的「量高度用的尺」：上下貼齊鍵盤，iOS 照它決定鍵盤多高
    private let heightRuler = UIView()
    private var toastToken = 0
    private lazy var haptic = UIImpactFeedbackGenerator(style: .light)
    /// 移動游標時每動一格的輕輕「喀」
    private lazy var tick = UISelectionFeedbackGenerator()
    /// 連續上下換行時要回到的直排位置（左右移動後重算）
    private var goalColumn: Int?

    // 畫面
    private let backdropView = KeyboardBackdropView()
    private let gradientLayer = CAGradientLayer()
    private let foxPaperLayer = CALayer()
    private let backgroundImageView = UIImageView()
    private var photoAdjustView: PhotoAdjustView?
    /// 邊看鍵盤邊調大小（蓋在選字列的位置）
    private var sizeBar: SizeAdjustBar?
    private let tintOverlay = UIView()
    private var topBar: TopBarView!
    /// 選字列上面走來走去的小動物（設定裡選了才有）
    private let catView = WalkerView()
    private var catUpdateQueued = false
    /// 走道高度：橫放時螢幕矮、搜尋和改名字時上面有別的東西，就先不放
    private var catLaneHeight: CGFloat {
        let width = viewIfLoaded?.bounds.width ?? 0
        let wide = width == 0 || width >= 240   // 還沒排版時是 0；太窄就整條收起來，不要擠
        return settings.walker?.kind.isReady == true && wide && !isLandscape && folderBoxHeight == 0 && sizeBar == nil ? WalkerArt.size.height : 0
    }
    private let contentView = UIView()
    private var grid: KeyboardGridView!
    private var panelView: UIView?
    private var candidatePanel: CandidatePanelView?
    private var handwritingView: HandwritingView?
    private let toastLabel = UILabel()

    private var style: KeyboardStyle { Self.lowLoad ? settings.style().light : settings.style() }

    /// 一打開就快滿了：先用最省的樣子打字（系統字、沒有圖、不動），設定不改；真的清出空間才換回來
    private(set) static var lowLoad = false
    /// 清完、再量過了
    private static var lowCleaned = false
    private static var lowTold = false
    /// 剩這麼多就把外觀換回來；照片再等一下、要更多才放
    static let enoughForLook = 45.0, enoughForPhoto = 50.0

    /// 建立畫面、讀任何大東西之前先看還剩多少。以前是邊清邊照常載入，清完之前就可能被系統關掉
    private func checkRoomFirst() {
        guard CrashTrail.remainingBelow(Self.enoughForLook) else { Self.lowLoad = false; return }
        guard !Self.lowLoad else { return }   // 載入時剛看過
        dropPhoto()
        for s in Self.screens.allObjects where s !== self && s.isViewLoaded && !s.viewIsShowing { s.releaseHidden() }
        Self.releaseShared()
        KeyFonts.trim()
        URLCache.shared.removeAllCachedResponses()
        // 先清再決定：清完就夠的話直接用原本的樣子，不要先變簡單再慢慢換回來
        CrashTrail.giveBackFreed()
        guard CrashTrail.remainingBelow(Self.enoughForLook) else { CrashTrail.stage("清一下就夠了"); return }
        Self.lowLoad = true
        CrashTrail.stage("快滿了，先用省記憶體的樣子")
        cleanThenMeasure()
    }

    /// 引擎可能正在查字，要在背景等它查完才能清；清完才再量一次
    private func cleanThenMeasure() {
        Self.lowCleaned = false
        trimEngines {
            Self.lowCleaned = true
            CrashTrail.stage("背景清完")
            Self.noteMemoryDetail("一打開就偏高，清完")
            // 夠了就馬上換回來，不等每秒看一次的那一輪
            Self.screens.allObjects.first { $0.viewIsShowing }?.restoreLook()
        }
    }

    /// 每秒看一次：清完了、夠了、手停下來了，才把原本的樣子換回來
    private func restoreLook() {
        guard Self.lowLoad, Self.lowCleaned, viewIsShowing else { return }
        guard CrashTrail.remainingMB() >= Self.enoughForLook else {
            if !Self.lowTold { Self.lowTold = true; toast("記憶體快滿了，先用簡單的樣子。收起鍵盤再打開就會恢復") }
            return
        }
        guard !isComposing, panelView == nil, CACurrentMediaTime() - lastKeyTime > 1.5 else { return }
        Self.lowLoad = false
        CrashTrail.stage("夠了，換回原本的樣子前")
        applyStyle()
        rebuildKeys()
        refreshTopBar()
        CrashTrail.stage("換回原本的樣子後")
        // 照片、字表、聲音等這一輪畫好、再量一次才放
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.viewIsShowing, !Self.lowLoad, !CrashTrail.remainingBelow(Self.enoughForPhoto) else { return }
            self.loadGlideWords()
            self.prepareKeySound()
            self.refreshCat()
            self.loadBackground(inBackground: true)
        }
    }

    private func dropPhoto() {
        photoLoading = false
        photoGeneration += 1
        photoTicket.cancel()
        backgroundImage = nil
        backgroundImageView.image = nil
        loadedPhoto = nil
        skippedPhoto = true
        glassKey = ""
    }

    /// 注音或日文正在組字
    private var isComposing: Bool { composer.isComposing || !kanaBuffer.isEmpty || !pinyinBuffer.isEmpty }

    // MARK: - 生命週期

    override func loadView() {
        view = KeyboardInputView(frame: .zero, inputViewStyle: .keyboard)
        (view as? KeyboardInputView)?.onWindowChange = { [weak self] in
            self?.layoutDiagnostics.record("inputView.didMoveToWindow", force: true)
        }
        // 保留系統鍵盤材質，讓自訂背景邊緣能銜接系統管理的區域。
        view.backgroundColor = .clear
        view.isOpaque = false
    }

    /// 現在還活著的鍵盤畫面有幾個（應該是 1；一直變多就是舊的沒放掉，記憶體會越用越多）
    private(set) static var alive = 0
    static var aliveBoards: Int { KeyboardInputView.alive }
    /// 測試用：控制器放掉了、底板還在的有幾個，裡面還有東西的有幾個，其中一個的位址（查是誰抓著）
    static var leftBoards: (count: Int, notEmpty: Int, address: String?) {
        autoreleasepool {
            let left = KeyboardInputView.all.allObjects.filter { $0.abandoned }
            return (left.count, left.filter { !$0.subviews.isEmpty || $0.layer.contents != nil }.count,
                    left.first.map { String(UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()), radix: 16) })
        }
    }
    private var counted = false
    private static var made = 0
    /// 這個畫面的編號（當掉紀錄用）
    private let screenID: Int = { made += 1; return made }()
    /// 測試時不要真的結束程式
    static var allowsRestart = true
    /// 測試用：假裝記憶體偏高；要重新開始時改成叫這個
    static var pretendHigh = false
    static var onRestart: (() -> Void)?
    /// 測試用：現在有沒有畫面在顯示
    var showingNow: Bool { viewIsShowing }
    /// 模擬器測試用：測試程式裡沒有字典、字表，指到打包好的鍵盤
    static var testResources: URL?
    static func resource(_ name: String, _ ext: String) -> URL? {
        testResources.map { $0.appendingPathComponent(name + "." + ext) } ?? Bundle.main.url(forResource: name, withExtension: ext)
    }
    /// 模擬器測試用：解開過幾張照片、其中幾張解開時已經沒人要了
    static var photoDecodes = (all: 0, stale: 0)
    /// 模擬器測試用：這個畫面現在拿著什麼大東西
    var holding: (glide: Bool, photo: Bool) { (glide != nil, backgroundImage != nil) }
    var dictionaryReady: Bool { zhuyinEngineStore != nil }
    var candidateCount: Int { candidates.count }
    var panelIsOpen: Bool { panelView != nil }
    var openPanelView: UIView? { panelView }
    var typedReadings: [String] { composer.readings }
    /// 畫面上的候選是照最後打的注音查的（不是上一拍的）
    var candidatesAreCurrent: Bool { !candidates.isEmpty && zhuyin.isFresh }
    /// 前文也是最新的
    var candidatesMatchText: Bool { !candidates.isEmpty && zhuyin.isFresh(after: candidateContext) }
    func forgetQueries() { engine?.trimCaches() }
    func showClipboardTransfer() { clipboardTransfer.show() }
    var shownCandidates: [String] { candidates.map { $0.text } }
    /// 測試用：還沒送出的拼音字母、假名
    var typedLetters: String { pinyinBuffer + kanaBuffer }
    /// 測試用：把候選換成這幾個（字、用掉幾個音）
    func showCandidatesForTest(_ list: [(text: String, span: Int)]) {
        zhuyin.candidates = list.map { Candidate(text: $0.text, span: $0.span, kind: .phrase) }
        candidates = zhuyin.candidates
        refreshTopBar()
    }
    /// 所有還活著的鍵盤畫面（不會讓它們多活）。當掉紀錄看過 iOS 留著 6 個、158MB：
    /// 新的畫面出現時，叫其他沒在顯示的畫面把大東西都放掉
    private static let screens = NSHashTable<KeyboardViewController>.weakObjects()
    /// 最近一次有新畫面載入的時間（剛載入、還沒顯示時不要重新開始）
    private static var lastLoad: CFTimeInterval = 0
    /// 已經放掉按鍵、照片、聲音（收起來了），下次出現再做
    private var isLight = false

    deinit {
        if counted {
            Self.alive -= 1
            CrashTrail.screenCount = Self.alive
            if backgroundImage != nil { CrashTrail.photoCount -= 1 }
            CrashTrail.screens.released(screenID)
        }
        // 就算系統還抓著底板，裡面的按鍵、圖片也要跟著放掉
        (viewIfLoaded as? KeyboardInputView)?.abandon()
        for id in soundIDs.values { AudioServicesDisposeSystemSoundID(id) }
    }

    // 角色主題連續三次一載入就當掉（3 秒內結束）：先換回原本的主題，不然鍵盤一打開就退，連設定都進不去。
    // 只算真的當掉：3 秒後、鍵盤收起來、切到別的 App 都會歸零（以前只看有沒有撐過 5 秒，iOS 常常沒顯示就把鍵盤收掉，會被誤算）
    private var foxFellBack: String?

    private func guardFoxLaunch() {
        let id = settings.themeID
        guard !ThemePacks.files(id).isEmpty else { settings.foxLaunches = 0; return }
        // 圖被移除了，或是舊版留下的小狐狸設定（現在要下載）：先換回去，到 ⚙ 再下載
        if !ThemePacks.isReady(id) {
            settings.themeID = settings.themeBeforeFox
            foxFellBack = "這個主題的圖不見了，先換回原本的主題；到 ⚙ 可以重新下載"
            return
        }
        if settings.foxLaunches >= 3 {
            settings.foxLaunches = 0
            settings.themeID = settings.themeBeforeFox
            foxFellBack = "主題剛剛好像讓鍵盤當掉，先換回原本的主題；可以到 ⚙ 再選一次"
            return
        }
        settings.foxLaunches += 1
        clearFoxLaunchSoon()
    }

    /// 每種主題都要聽（以前寫在上面那段，沒用插畫主題時整段被跳過）
    private func listenToHost() {
        NotificationCenter.default.addObserver(self, selector: #selector(hostInBackground), name: .NSExtensionHostDidEnterBackground, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(hostLeft), name: .NSExtensionHostWillResignActive, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(hostIsBack), name: .NSExtensionHostWillEnterForeground, object: nil)
        // 手機解鎖、學習檔讀得到了：補讀（鎖定中打開鍵盤時讀不到檔）
        NotificationCenter.default.addObserver(self, selector: #selector(protectedDataBack),
                                               name: Notification.Name("UIApplicationProtectedDataDidBecomeAvailable"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(protectedDataBack), name: .NSExtensionHostWillEnterForeground, object: nil)
    }

    /// 撐過 3 秒就不是當掉
    private func clearFoxLaunchSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.settings.foxLaunches = 0 }
    }

    /// 切到別的 App：鍵盤可能被系統收掉，不算當掉
    @objc private func hostLeft() {
        settings.foxLaunches = 0
    }
    @objc private func hostInBackground() {
        hostLeft()
        if viewIsShowing { CrashTrail.screens.host(inBackground: true) }
    }
    @objc private func hostIsBack() { if viewIsShowing { CrashTrail.screens.host(inBackground: false) } }

    override func viewDidLoad() {
        super.viewDidLoad()
        WaitTrace.part("載入鍵盤") { didLoad() }
    }

    private func didLoad() {
        CrashTrail.install()
        counted = true
        Self.alive += 1
        Self.screens.add(self)
        Self.lastLoad = CACurrentMediaTime()
        CrashTrail.screenCount = Self.alive
        CrashTrail.stage("建立畫面前")
        checkRoomFirst()
        CrashTrail.screens.note("畫面\(screenID) 載入（\(Int(CrashTrail.footprintMB()))MB，畫面 \(Self.alive) 個、底板 \(Self.aliveBoards) 個）")
        guardFoxLaunch()
        listenToHost()
        // 讓 iOS 照我們自己設的高度（不然「鍵盤高度」滑桿會被系統的預設高度蓋掉）
        (view as? UIInputView)?.allowsSelfSizing = true
        heightRuler.isUserInteractionEnabled = false
        heightRuler.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(heightRuler, at: 0)
        NSLayoutConstraint.activate([
            heightRuler.topAnchor.constraint(equalTo: view.topAnchor),
            heightRuler.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            heightRuler.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            heightRuler.widthAnchor.constraint(equalToConstant: 1),
        ])
        let modes = settings.enabledModes
        mode = modes.contains(settings.lastMode) ? settings.lastMode : modes[0]

        view.clipsToBounds = true   // 照片放大後會超出鍵盤，超出的部分不要畫
        view.addSubview(backdropView)
        backdropView.layer.insertSublayer(gradientLayer, at: 0)
        backdropView.layer.addSublayer(foxPaperLayer)
        foxPaperLayer.contentsRect = CGRect(x: 0, y: 0.2, width: 1, height: 0.8)
        foxPaperLayer.isHidden = true
        backgroundImageView.contentMode = .scaleAspectFill
        backgroundImageView.clipsToBounds = true
        backdropView.addSubview(backgroundImageView)
        backdropView.addSubview(tintOverlay)

        topBar = TopBarView(style: style)
        view.addSubview(topBar)
        view.addSubview(catView)
        folderNameBox = FolderNameBox()
        folderNameBox.isHidden = true
        folderNameBox.onSave = { [weak self] in self?.confirmEditor() }
        folderNameBox.onCancel = { [weak self] in
            guard let self = self else { return }
            // 改剪貼簿的 endEditor 自己會打開剪貼簿
            let wasClip = self.editorPurpose == .clipboardItem
            let wasSticker = self.namingStickerFolder
            let wasEmoji = self.editorPurpose == .emojiSearch
            self.endEditor()
            if wasSticker { self.openPanel(.stickers) } else if wasEmoji { self.openPanel(.emoji) } else if !wasClip { self.openPanel(.clipboard) }
        }
        // 改剪貼簿：點文字就把游標移過去（按住空白鍵滑也可以）
        folderNameBox.onTapIndex = { [weak self] i in
            guard let self = self, self.editorPurpose == .clipboardItem, let t = self.editorText else { return }
            if self.isComposing { self.commitAll() }
            self.editorCursor = min(i, self.editorText?.count ?? t.count)
            self.refreshTopBar()
        }
        view.addSubview(folderNameBox)
        view.addSubview(contentView)
        grid = KeyboardGridView(style: style)
        contentView.addSubview(grid)

        toastLabel.font = .rounded(14, .semibold)
        toastLabel.textAlignment = .center
        toastLabel.layer.cornerRadius = 14
        toastLabel.clipsToBounds = true
        toastLabel.alpha = 0
        toastLabel.numberOfLines = 2
        view.addSubview(toastLabel)

        view.isMultipleTouchEnabled = true
        contentView.isMultipleTouchEnabled = true
        wireCallbacks()
        // 照片等 viewWillAppear 再讀（那邊會先輪播換照片，這裡讀了常常馬上又換掉，白白解開一張大圖）
        applyStyle()
        rebuildKeys()
        refreshTopBar()
        CrashTrail.stage("建立畫面後")
        preloadDictionary()
    }

    private var dictionaryFailures = 0
    /// 測試時縮短
    static var dictionaryRetry = 3.0
    /// 鍵盤一出現就在背景把字典索引建好。這一段不碰畫面。
    /// 字典和選字記憶整個鍵盤只載入一份（SharedEngines），iOS 同時留著好幾個鍵盤畫面時也共用
    private func preloadDictionary() {
        SharedEngines.get { [weak self] shared in
            guard let self = self else { return }
            guard let shared else {
                // 一時打不開：打的字都還留著，過幾秒再試；收起來再打開也會再試
                self.dictionaryFailures += 1
                CrashTrail.mark("字典打不開（第 \(self.dictionaryFailures) 次）")
                guard self.viewIsShowing, self.dictionaryFailures < 20 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.dictionaryRetry) { [weak self] in
                    guard let self = self, self.viewIsShowing, self.engine == nil else { return }
                    self.preloadDictionary()
                }
                return
            }
            self.dictionaryFailures = 0
            shared.zhuyin.fuzzy = self.fuzzyOptions
            self.zhuyinEngineStore = shared.zhuyin
            self.zhuyin.engine = shared.zhuyin
            self.pinyinEngineStore = shared.pinyin
            self.converterStore = shared.converter
            self.radicals = shared.radicals
            self.learningModels = shared.learning
            self.emojiSearch = shared.emoji
            if !shared.prefixes.isEmpty { self.composer.validPrefixes = shared.prefixes }
            if !shared.fullSyllables.isEmpty { self.composer.validSyllables = shared.fullSyllables }
            // 字典好之前就打的字：在背景查，不要讓主畫面等
            if self.isComposing { self.refreshCandidatesSoon() }
            CrashTrail.mark("字典好了")
            CrashTrail.screens.note("畫面\(self.screenID) 拿到字典")
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        WaitTrace.part("打開鍵盤") { willAppear() }
    }

    private func willAppear() {
        if let ending = CrashTrail.start(screenID) { lastEnding = ending }
        viewIsShowing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, self.viewIsShowing else { return }
            _ = CrashTrail.screens.settle(self.screenID) { id in
                Self.screens.allObjects.contains { $0.screenID == id && $0.viewIsShowing && $0.viewIfLoaded?.window != nil }
            }
        }
        appearedAt = CACurrentMediaTime()
        Self.opens += 1
        CrashTrail.stage("第 \(Self.opens) 次打開")
        checkRoomFirst()
        Boards.newSession()
        isLight = false
        if engine == nil { preloadDictionary() }   // 之前沒載成功的再試；正在載的不會重複載
        retryLearningLoad()
        retryStores()
        CrashTrail.mark("主題 \(settings.themeID)、照片 \(settings.hasBackground ? "有" : "無")、空白鍵 \(settings.spaceStyle)、畫面 \(Self.alive) 個、底板 \(Self.aliveBoards) 個、字體 \(settings.fontID)")
        // iOS 留著的舊畫面：沒在顯示的全部放掉按鍵、照片、聲音（有些舊畫面沒收到「收起來」就被留著）
        var lightened = 0, others = 0, inWindow = 0
        for other in Self.screens.allObjects where other !== self {
            others += 1
            guard other.isViewLoaded else { continue }
            // 剛說要出現、還沒掛上去的也不能放
            if other.viewIsShowing, other.view.window != nil || CACurrentMediaTime() - other.appearedAt < 5 { inWindow += 1; continue }
            if other.releaseHidden() { lightened += 1 }
        }
        if others > 0 {
            CrashTrail.mark("其他畫面 \(others) 個：這次放掉 \(lightened) 個、還掛在畫面上 \(inWindow) 個")
        }
        if Self.lowLoad {
            CrashTrail.mark("記憶體偏高，先清暫存、先用省記憶體的樣子（\(CrashTrail.breakdown())）")
            cleanThenMeasure()   // 上面又放掉了舊畫面，再清一次才量得準
        } else if Self.memoryIsHigh {
            // 系統沒說還剩多少，只知道用得偏多：照常顯示，在背景清
            trimEngines()
            URLCache.shared.removeAllCachedResponses()
        }
        layoutDiagnostics.record("viewWillAppear.beforeUpdates", force: true)
        loadGlideWords()
        prepareKeySound()
        // 背景照片輪播
        settings.rotatePhoto()
        // 收起來時拿掉的按鍵先排回來，再套主題（玻璃、透明度、空白鍵圖片才會套到新的按鍵上）
        if let grid = grid, !grid.hasKeys { rebuildKeys() }
        // 照片在背景解開，鍵盤先出來（以前在這裡卡住要等照片解完）
        loadBackground(inBackground: true)
        applyStyle()
        checkPasteKey()
        captureClipboard()
        checkForUpdate()
        clipboardTimer?.invalidate()
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkPasteKey()
            self?.captureClipboard()
            self?.easeMemory()
            self?.saveAgainIfNeeded()
        }
        rebuildKeys()
        updateAutoShift()
        startLiveLook()
        refreshCat()
        laidOutSinceAppear = false
        sameField(.appeared)
        CrashTrail.mark("準備好了")
        CrashTrail.stage("準備好了")
    }

    /// 出現後第一次排版（當掉紀錄用：知道是排版前還是排版後出事）
    private var laidOutSinceAppear = true

    // MARK: - App 裡邊調邊看：App 拖滑桿時，鍵盤馬上跟著變

    private var liveLookTimer: Timer?
    /// 最後一次按鍵的時間（打字時暫停跟 App 對設定）
    private var lastKeyTime: CFTimeInterval = 0
    private var liveLookCount = -1

    private var currentLook: LiveLook {
        var l = LiveLook()
        l.heightScale = Double(settings.heightScale)
        l.fontScale = Double(settings.fontScale)
        l.gapScale = Double(settings.gapScale)
        l.shapeScale = Double(settings.shapeScale)
        l.keyAlpha = Double(settings.keyAlpha)
        l.backgroundFade = Double(settings.backgroundFade)
        return l
    }

    private func startLiveLook() {
        guard hasFullAccess else { return }
        // 先套用 App 調過的，再把鍵盤現在的值告訴 App（App 的滑桿才會從現在的位置開始）。
        // App 選的主題／字體還在下載（或上次沒下載完）時不要回報：不然會把鍵盤「還沒換」的舊主題傳回去，App 又被換回舊的
        lookReady = false
        let asked = currentLook, had = pickedHere
        Boards.ask("App 選的樣子 \(screenID)", { (LiveLook.changeCount, LiveLook.read(), AppPick.changeCount, AppPick.read()) }) { [weak self] lookCount, look, count, pick in
            guard let self = self, self.viewIsShowing else { return }
            let changedHere = self.pickedHere != had
            // 等回答的時候使用者自己又調過：以剛調的為準
            if let look, look.from == "app", look.look != asked, self.currentLook == asked { self.applyLiveLook(look.look) }
            self.liveLookCount = lookCount
            self.appPickCount = count
            // 問的時候使用者在鍵盤裡選了別的主題：那是比較新的，晚到的這份不能蓋過去
            self.publishLook(pick: changedHere || !self.take(pick) && !self.resumePendingPick())
        }
        pollBackup()
        liveLookTimer?.invalidate()
        var tick = 0
        liveLookTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            // 問剪貼簿要跨程序，會讓按鍵慢一拍：正在打字（1.5 秒內按過鍵）就先不問
            guard CACurrentMediaTime() - self.lastKeyTime > 1.5 else { return }
            tick += 1
            self.pollBackup()
            guard self.lookReady else { return }
            // App 的主題分頁不用那麼即時：大約 2 秒看一次就好
            let look = self.liveLookCount, pick = self.appPickCount, alsoPick = tick % 5 == 0, asked = self.currentLook, had = self.pickedHere
            Boards.ask("App 有沒有調 \(self.screenID)", { () -> (Int, (look: LiveLook, from: String)?, Int, (from: String, id: String, values: [String: Any])?) in
                let a = LiveLook.changeCount, b = alsoPick ? AppPick.changeCount : pick
                return (a, a == look ? nil : LiveLook.read(), b, b == pick ? nil : AppPick.read())
            }) { [weak self] newLook, read, newPick, picked in
                // 等回答的時候自己又寫過：這次的不算
                guard let self = self, self.viewIsShowing, self.lookReady, self.liveLookCount == look, self.appPickCount == pick else { return }
                self.liveLookCount = newLook
                self.appPickCount = newPick
                // 問的時候使用者在鍵盤裡選了別的：那是比較新的，改成告訴 App
                if picked != nil, self.pickedHere != had { self.publishLook(pick: true) } else { self.take(picked) }
                if let read, read.from == "app", read.look != asked, self.currentLook == asked { self.applyLiveLook(read.look) }
            }
        }
    }

    /// 已經把鍵盤現在的樣子告訴 App 了（還沒有之前，先不要看 App 改了什麼）
    private var lookReady = false
    private var publishing = false, alsoPublishPick = false
    /// 現在用的主題、字體、按鍵音：和問 App 之前比，就知道使用者自己有沒有換過
    private var pickedHere: [String] { [settings.themeID, settings.fontID, settings.keySoundStyle] }
    private func publishLook(pick: Bool) {
        lookReady = false
        if pick { alsoPublishPick = true }
        guard !publishing else { return }   // 上一次還沒寫完：寫完會再看一次要不要補
        publishing = true
        let look = currentLook, pick = alsoPublishPick, lookCount = liveLookCount, pickCount = appPickCount
        alsoPublishPick = false
        Boards.ask("告訴 App \(screenID)", { () -> (Int?, Int?) in
            // 上次看過之後 App 又寫了新的：不要蓋掉，下一輪會讀到
            (LiveLook.changeCount == lookCount ? look.publish(from: "keyboard") : nil,
             pick && AppPick.changeCount == pickCount ? AppPick.publish(from: "keyboard") : nil)
        }) { [weak self] a, b in
            guard let self = self else { return }
            if let a { self.liveLookCount = a }
            if let b { self.appPickCount = b }
            self.publishing = false
            // 等的時候又調過：再說一次最新的
            if look != self.currentLook || self.alsoPublishPick { self.publishLook(pick: false) } else { self.lookReady = true }
        }
    }

    // MARK: - App 的主題、按鍵、字體、聲音分頁

    private var appPickCount = -1

    /// App 選了新的樣子就套用；回傳這次有沒有套用
    @discardableResult
    private func take(_ pick: (from: String, id: String, values: [String: Any])?) -> Bool {
        guard let pick, pick.from == "app", !pick.id.isEmpty,
              pick.id != UserDefaults.standard.string(forKey: "lastAppPick") else { return false }
        UserDefaults.standard.set(pick.id, forKey: "lastAppPick")
        applyAppPick(pick.values)
        return true
    }

    private func applyAppPick(_ incoming: [String: Any]) {
        var values = incoming
        let theme = values.removeValue(forKey: "themeID") as? String
        let font = values.removeValue(forKey: "fontID") as? String
        let changed = AppPick.apply(values)
        if changed.contains("keySound") || changed.contains("keySoundStyle") { prepareKeySound() }
        var waiting = false
        // 新的選擇進來：之前還沒下載完的就不要了
        Self.pendingTheme = nil
        Self.pendingFont = nil
        // 主題：圖已經在鍵盤裡就直接換，不然鍵盤自己下載一份（好了才換）。
        // 先記成「等下載」：下載失敗、鍵盤中途被收掉或重新開始，下次打開會再試，不會就這樣忘掉
        if let theme, theme != settings.themeID, KeyboardTheme.all.contains(where: { $0.id == theme }) || theme == "custom" {
            if ThemePacks.isReady(theme) {
                Self.useTheme(theme)
            } else {
                Self.pendingTheme = theme
                if hasFullAccess { downloadTheme(theme) } else { toast("App 選了新主題：鍵盤要開啟「允許完整取用」才能下載") }
                waiting = true
            }
        }
        // 字體：自己匯入的字體只在鍵盤裡，App 不會傳；要下載的同上
        if let font, font != settings.fontID, let f = KeyFont(rawValue: font) {
            if f.bundled || FontPacks.isReady(font) {
                settings.fontID = font
            } else {
                Self.pendingFont = font
                if hasFullAccess { downloadFont(font) } else { toast("App 選了新字體：鍵盤要開啟「允許完整取用」才能下載") }
                waiting = true
            }
        }
        // 備用字體：鍵盤裡還沒有就自己下載一份（好了才用得到）
        let fallback = settings.fontFallbackID
        if fallback != KeyFont.system.rawValue, let f = KeyFont(rawValue: fallback), !f.bundled,
           !FontPacks.isReady(fallback), hasFullAccess {
            FontPacks.download(fallback) { [weak self] ok in if ok { self?.settingsChanged() } }
        }
        settingsChanged()
        if !waiting { toast("已換成 App 裡選的樣子") }
    }

    // MARK: App 選的主題／字體還在下載

    /// App 選了、鍵盤還沒下載好的主題和字體（存起來：鍵盤被收掉、重新開始後還記得）
    private static var pendingTheme: String? {
        get { UserDefaults.standard.string(forKey: "pendingAppTheme") }
        set { UserDefaults.standard.set(newValue, forKey: "pendingAppTheme") }
    }
    private static var pendingFont: String? {
        get { UserDefaults.standard.string(forKey: "pendingAppFont") }
        set { UserDefaults.standard.set(newValue, forKey: "pendingAppFont") }
    }
    /// 一個主題／字體最多自動重試幾次（沒網路時不要每次打開都一直下載）
    private static var pendingTries: Int {
        get { UserDefaults.standard.integer(forKey: "pendingAppTries") }
        set { UserDefaults.standard.set(newValue, forKey: "pendingAppTries") }
    }
    /// 正在下載的主題、字體（整個鍵盤共用；下載中不要自己重新開始）
    private static var downloading = Set<String>()

    /// 換主題（記住原本的，給插畫主題出問題時換回去）
    private static func useTheme(_ id: String) {
        let settings = KeyboardSettings.shared
        if ThemeLook.named(settings.themeID) == nil && settings.themeID != FoxLetterTheme.id {
            settings.themeBeforeFox = settings.themeID
        }
        settings.themeID = id
    }

    /// 鍵盤打開時：上次 App 選的還沒換好，就接著換（好了直接換，沒好再下載一次）。回傳是不是還在等
    private func resumePendingPick() -> Bool {
        var changed = false
        if let theme = Self.pendingTheme {
            if theme == settings.themeID {
                Self.pendingTheme = nil
            } else if ThemePacks.isReady(theme) {
                Self.useTheme(theme)
                Self.pendingTheme = nil
                changed = true
            } else if !Self.downloading.contains(theme) {
                if Self.pendingTries >= 3 || !hasFullAccess {
                    Self.pendingTheme = nil
                    toast("App 選的主題「\(KeyboardTheme.named(theme).name)」一直下載不下來，先用現在的；可以到 App 再選一次")
                } else {
                    Self.pendingTries += 1
                    downloadTheme(theme)
                }
            }
        }
        if let font = Self.pendingFont {
            if font == settings.fontID {
                Self.pendingFont = nil
            } else if FontPacks.isReady(font) {
                settings.fontID = font
                Self.pendingFont = nil
                changed = true
            } else if !Self.downloading.contains(font) {
                if Self.pendingTries >= 3 || !hasFullAccess {
                    Self.pendingFont = nil
                } else {
                    Self.pendingTries += 1
                    downloadFont(font)
                }
            }
        }
        if Self.pendingTheme == nil && Self.pendingFont == nil { Self.pendingTries = 0 }
        if changed {
            settingsChanged()
            toast("已換成 App 裡選的樣子")
        }
        return Self.pendingTheme != nil || Self.pendingFont != nil
    }

    // MARK: - 全部備份（App 的「備份與搬家」）

    /// 整個鍵盤共用一個：傳到一半換了畫面也接得上
    private static var backupSide: BackupKeyboardSide?
    private var backupTimer: Timer?
    private static var backupDirectory: URL { Storage.directory.appendingPathComponent("backup-transfer", isDirectory: true) }

    /// App 有沒有要備份或還原；正在傳的時候看快一點
    private static var backupCount = -2
    private func pollBackup() {
        if Self.backupSide?.isBusy == true { pollBackupNow(); return }
        Boards.ask("備份 \(screenID)", { PasteboardBoard.fromApp.changeCount }) { [weak self] count in
            guard let self = self, self.viewIsShowing, count != Self.backupCount else { return }
            Self.backupCount = count
            self.pollBackupNow()
        }
    }

    private func pollBackupNow() {
        let side: BackupKeyboardSide
        if let s = Self.backupSide { side = s } else {
            try? FileManager.default.removeItem(at: Self.backupDirectory)   // 上次傳到一半留下來的
            side = BackupKeyboardSide(inbox: PasteboardBoard.fromApp, outbox: PasteboardBoard.fromKeyboard, directory: Self.backupDirectory)
            Self.backupSide = side
        }
        side.host = self
        side.poll()
        guard side.isBusy else {
            backupTimer?.invalidate()
            backupTimer = nil
            return
        }
        guard backupTimer == nil else { return }
        CrashTrail.mark("開始傳備份")
        backupTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in self?.pollBackup() }
    }

    /// 字典可能還在載入：等它好了再做（最多 20 秒）
    private func whenEnginesReady(tries: Int = 66, _ body: @escaping (ZhuyinEngine?, ZhuyinEngine?) -> Void) {
        if let z = engine, let p = pinyinEngine?.engine { body(z, p); return }
        guard tries > 0 else { body(nil, nil); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.whenEnginesReady(tries: tries - 1, body) }
    }

    private func collectBackup(_ zhuyin: ZhuyinEngine, _ pinyin: ZhuyinEngine, clipboard: Bool) throws -> BackupContents {
        // 還有清單沒讀回來（或合併後沒存成）：檔案裡少了這段時間新加的，不能當成完整備份
        guard !clipboard || clipStore.reloadIfLocked(), shortcutStore.reloadIfLocked(), emoStore.reloadIfLocked() else { throw BackupFailure.unreadable }
        var c = BackupContents()
        let z = try zhuyin.backupLearning(), p = try pinyin.backupLearning()
        c.add("learned.json", z.data)
        c.add("learned-pinyin.json", p.data)
        c.summary["words"] = z.words + p.words
        if clipboard {
            try c.addStored("clipboard.json")
            c.summary["clips"] = clipStore.items.count
        }
        try c.addStored("shortcuts.json")
        c.summary["shortcuts"] = shortcutStore.items.count
        try c.addStored("emoticons.json")
        c.summary["emoticons"] = emoStore.custom.count + emoStore.customSymbols.count
        c.summary["stickers"] = emoStore.stickers.filter { ref in
            emoStore.stickerURL(ref).map { c.add("stickers/" + ref.file, file: $0) } ?? false
        }.count
        let photos = settings.photos.filter {
            c.add("photos/" + $0.file, file: KeyboardSettings.photoDirectory.appendingPathComponent($0.file))
        }
        c.add("photos.json", try JSONEncoder().encode(photos))
        c.summary["photos"] = photos.count
        let fonts = UserFonts.all.filter { item in
            UserFonts.url(item.id).map { c.add(UserFonts.backupName(item), file: $0) } ?? false
        }
        c.add("fonts.json", try JSONEncoder().encode(fonts))
        c.summary["fonts"] = fonts.count
        for f in SpaceArt.backupFiles { c.add(f.name, file: f.url) }
        c.add("settings.json", try BackupSettings.collect())
        return c
    }

    /// 把拿出來的備份一樣一樣合併。某一樣有問題就跳過、最後說是哪一樣，其他的照樣合併
    private func mergeBackup(_ dir: URL, _ zhuyin: ZhuyinEngine, _ pinyin: ZhuyinEngine) throws -> [String: Int] {
        var result: [String: Int] = [:]
        var problems: [String] = []
        func part(_ title: String, _ file: String, _ body: (Data) throws -> Void) {
            let url = dir.appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            do { try body(Data(contentsOf: url)) } catch { problems.append(title) }
        }
        part("選字記憶", "learned.json") { result["words", default: 0] += try zhuyin.mergeLearning($0) }
        part("拼音選字記憶", "learned-pinyin.json") { result["words", default: 0] += try pinyin.mergeLearning($0) }
        var look: [String: Any] = [:]
        part("設定", "settings.json") { look = try BackupSettings.decode($0) }
        // 剪貼簿上限先照備份的（比較大才換），不然放不下
        if let limit = look["clipLimit"] as? Int, limit > settings.clipLimit {
            settings.clipLimit = limit
            clipStore.limit = limit
        }
        look["clipLimit"] = nil
        part("剪貼簿", "clipboard.json") {
            let r = try clipStore.mergeBackup($0)
            result["clips"] = r.added
            result["skippedClips"] = r.skipped
        }
        part("快捷片語", "shortcuts.json") { result["shortcuts"] = try shortcutStore.mergeBackup($0) }
        part("表符和貼圖", "emoticons.json") {
            let r = try emoStore.mergeBackup($0, files: dir.appendingPathComponent("stickers"))
            result["emoticons"] = r.emoticons
            result["stickers"] = r.stickers
            result["missing", default: 0] += r.missing
        }
        part("背景照片", "photos.json") {
            let list = try JSONDecoder().decode([KeyboardSettings.BgPhoto].self, from: $0)
            let photos = dir.appendingPathComponent("photos")
            result["missing", default: 0] += list.filter { p in
                !settings.photos.contains { $0.file == p.file } && !FileManager.default.fileExists(atPath: photos.appendingPathComponent(p.file).path)
            }.count
            result["photos"] = try settings.restorePhotos(list, index: look["photoIndex"] as? Int ?? 0, from: dir.appendingPathComponent("photos"))
        }
        look["photoIndex"] = nil
        part("自己的字體", "fonts.json") {
            result["fonts"] = try UserFonts.restore(try JSONDecoder().decode([UserFonts.Item].self, from: $0), from: dir)
        }
        do { try SpaceArt.restore(from: dir) } catch { problems.append("空白鍵圖案") }
        restoreLook(look)
        guard problems.isEmpty else {
            throw BackupFailure.message("這幾樣沒有還原：\(problems.joined(separator: "、"))。其他的都合併好了，可以再試一次。")
        }
        return result
    }

    /// 外觀和輸入設定換成備份裡的。主題、字體鍵盤裡還沒有就去下載（和 App 選了新主題一樣）
    private func restoreLook(_ look: [String: Any]) {
        guard !look.isEmpty else { return }
        var picked: [String: Any] = [:]
        for (key, value) in look {
            if AppPick.keys.contains(key) { picked[key] = value } else { UserDefaults.standard.set(value, forKey: key) }
        }
        if let font = picked["fontID"] as? String, font.hasPrefix("user:") {
            picked["fontID"] = nil
            if UserFonts.url(font) != nil { settings.fontID = font }
        }
        applyAppPick(picked)
        // 告訴 App 現在的樣子，不然下次打開 App 又會把舊的大小、主題傳回來
        if hasFullAccess {
            publishLook(pick: Self.pendingTheme == nil && Self.pendingFont == nil)
        }
    }

    private func applyLiveLook(_ l: LiveLook) {
        settings.heightScale = CGFloat(l.heightScale)
        settings.fontScale = CGFloat(l.fontScale)
        settings.gapScale = CGFloat(l.gapScale)
        settings.shapeScale = CGFloat(l.shapeScale)
        settings.keyAlpha = CGFloat(l.keyAlpha)
        settings.backgroundFade = CGFloat(l.backgroundFade)
        settingsChanged()
    }

    /// 上次鍵盤沒有正常收起來：打開後提醒可以到 ⚙ 複製紀錄
    private var lastEnding: ScreenLog.Ending?
    /// 打字中記憶體快滿時已經清過一次
    private var easedMemory = false
    private var easedPanel = false

    /// 剪貼簿、片語、表符剛剛沒存成：每 10 秒補存一次，第一次跟使用者說
    private var saveTries = 0
    private func saveAgainIfNeeded() {
        guard Self.sharedClip?.file.needsSave == true || Self.sharedEmo?.file.needsSave == true || Self.sharedShortcuts?.file.needsSave == true
        else { saveTries = 0; return }
        saveTries += 1
        if saveTries % 10 == 1 {
            let results = [Self.sharedClip?.saveAgain(), Self.sharedEmo?.saveAgain(), Self.sharedShortcuts?.saveAgain()]
            if saveTries == 11, results.contains(false) { toast("剛剛改的還沒存進手機（空間可能不夠），先留著，等一下會再存") }
        }
    }

    /// 收起來才清救不了「正在打字時」到上限（系統紀錄 5 次裡有 4 次是使用中）：快到的時候先丟掉可以重做的，再拿掉照片
    private func easeMemory() {
        let left = CrashTrail.remainingMB()
        guard left > 0 else { return }
        CrashTrail.screens.remaining(left)
        restoreLook()
        // 三段：剩不到 60 先清可以重算的，不到 40 再拿掉照片，不到 25 關掉面板裡的圖。打字中絕不自己結束程式
        if left > 70 { easedMemory = false }
        if left > 35 { easedPanel = false }
        if left < 60, !easedMemory {
            easedMemory = true
            // 引擎正在背景查字時要等它查完才能清：也在背景清，不讓主畫面等
            let engines = [engine, pinyinEngineStore?.engine].compactMap { $0 }
            candidateQueue.async { engines.forEach { $0.trimCaches() } }
            KeyFonts.trim()
            URLCache.shared.removeAllCachedResponses()
            CrashTrail.giveBackFreed()
            CrashTrail.screens.note("使用中記憶體只剩 \(Int(left))MB，先清暫存（\(CrashTrail.breakdown())）")
            Self.noteMemoryDetail("使用中變少")
        }
        let now = CrashTrail.remainingMB()
        if now < 25, !easedPanel {
            easedPanel = true   // 一直在 25 上下跳的時候不要每次都重清一遍
            glide = nil
            (panelView as? EmojiPanelView)?.trimImages()
            KeyFonts.trim()
        }
        if now < 40, catView.walker != nil || catLoading { dropCat() }
        if now < 40, backgroundImage != nil || photoLoading {
            dropPhoto()
            updateGlass()
            CrashTrail.screens.note("使用中記憶體只剩 \(Int(CrashTrail.remainingMB()))MB，先拿掉背景照片")
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        CrashTrail.mark("顯示好了")
        offerPaste()
        if let ending = lastEnding {
            lastEnding = nil
            if ending.worthTelling {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.toast((ending == .error ? "鍵盤上次出錯了。" : "鍵盤上次沒有正常收起來。") + "可以到 ⚙「其他」按「複製當掉紀錄」貼給開發的人")
                }
            }
        }
        if let message = foxFellBack {
            foxFellBack = nil
            toast(message)
        }
        restoreMissingFont()
        clearFoxLaunchSoon()
        layoutDiagnostics.record("viewDidAppear.beforeExistingHeightReset", force: true)
        // 鍵盤剛載入時設的高度有時會被系統忽略：出現後重新套一次
        heightConstraint?.isActive = false
        heightConstraint = nil
        updateHeight()
        layoutDiagnostics.record("viewDidAppear.afterExistingHeightReset", force: true)
    }

    /// iOS 說記憶體快不夠了：先把可以重新讀的東西丟掉，免得鍵盤被系統強制關掉（閃退）
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        CrashTrail.mark("記憶體不夠警告（面板：\(panel?.rawValue ?? "無")）")
        trimEngines()
        glide = nil   // 滑行輸入的字表，下次打開鍵盤再讀
        KeyFonts.trim()
        // 以前這裡會直接關掉打開的面板：記憶體偏高時 iOS 常常發警告，顏文字滑到一半就被關掉跳回鍵盤。
        // 現在只放掉面板裡可以重讀的小圖（貼圖），面板留著
        (panelView as? EmojiPanelView)?.trimImages()
    }

    override func viewWillDisappear(_ animated: Bool) {
        dropPendingPaste()   // 開始收起來就不貼了，不要等到收完
        super.viewWillDisappear(animated)
        CrashTrail.finish(screenID)
        Boards.newSession()
        settings.foxLaunches = 0
        layoutDiagnostics.record("viewWillDisappear", force: true)
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        liveLookTimer?.invalidate()
        liveLookTimer = nil
        backupTimer?.invalidate()
        backupTimer = nil
        // 在鍵盤裡調過的大小也告訴 App
        if hasFullAccess {
            let look = currentLook
            let known = liveLookCount
            // App 剛改過的不要用舊的蓋掉
            Boards.ask("收起時回報 \(screenID)", { if LiveLook.changeCount == known { look.publish(from: "keyboard") } }, then: { _ in })
        }
        // 記住的字在背景存。請系統等它存完再暫停，主畫面不用停下來等（新的鍵盤畫面可能正要出現）
        let models = learningModels
        ProcessInfo.processInfo.performExpiringActivity(withReason: "nuonuo.save-words") { expired in
            if !expired { for model in models { model.flushPendingWrites() } }
        }
        finishHangul()
        finishPhotoAdjust()
    }

    /// 鍵盤收起來了：放掉這個畫面自己的大圖（背景照片、打開的面板），下次出現再讀。
    /// iOS 常常留著好幾個收起來的鍵盤畫面，不放掉的話每個都佔著一張照片，記憶體很快就不夠
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        viewIsShowing = false
        WaitTrace.part("收起鍵盤") { didHide() }
    }

    /// 測試用：假裝引擎正在查一個很久的字
    /// 等背景的候選查完（測試用）
    func waitForLookups() { candidateQueue.sync {} }
    func forgetLearnedForTest() { candidateQueue.sync { engine?.resetLearning() } }
    /// 記住了哪些（測試用）
    var learnedForTest: String { candidateQueue.sync { engine.map { let s = $0.userModel.summary(recent: 500); return "\(s.count) \(s.recent.sorted())" } ?? "" } }
    func keepEngineBusy(_ seconds: Double) { let e = engine; candidateQueue.async { e?.holdForTest(seconds) } }
    /// 放掉查過的暫存。引擎正在背景查字的話要等它查完，所以也在背景放，不讓主畫面等
    private func trimEngines(_ done: (() -> Void)? = nil) {
        let engines = [engine, pinyinEngineStore?.engine].compactMap { $0 }
        candidateQueue.async {
            engines.forEach { $0.trimCaches() }
            CrashTrail.giveBackFreed()
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    private func didHide() {
        let before = CrashTrail.footprintMB()
        CrashTrail.stage("收起，清之前")
        releaseHidden()
        // 選字的暫存、做好的字體：下次打開再做，收起來時不要一直佔著
        KeyFonts.trim()
        let id = screenID
        hiddenAt = CACurrentMediaTime()
        let high = Self.memoryIsHigh
        if high, !Self.screens.allObjects.contains(where: { $0.viewIsShowing }) { Self.releaseShared() }
        trimEngines {
            CrashTrail.screens.note("畫面\(id) 收好了：放掉前 \(Int(before))MB、放掉後 \(Int(CrashTrail.footprintMB()))MB，還剩 \(Int(CrashTrail.remainingMB()))MB")
            CrashTrail.stage("收起，背景清完")
            if high { Self.noteMemoryDetail("收起並放掉後") }
        }
        CrashTrail.mark("收起後放掉照片和按鍵（畫面 \(Self.alive) 個，本來 \(Int(before))MB；\(CrashTrail.breakdown())）")
        // 5 秒後看一次，20 秒後再看一次（剛收起來時 iOS 有時還在收尾）。
        // 已經偏高：1 秒後就看，下一次打開很可能撐不住。剛才清完還是不夠、一直用簡單的樣子：半秒就看，
        // 錄影看過收起來不到 1 秒又打開，來不及重新開始，就一直是簡單的樣子
        for delay in (Self.lowLoad ? [0.5] : []) + (high ? [1.0, 2.5] : []) + [5.0, 20.0] {
            let due = Date().addingTimeInterval(delay)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.restartIfHeavy(due: due)
            }
        }
        if high { Self.stayAwake(seconds: 6) }
    }
    private var hiddenAt: CFTimeInterval = 0

    /// 大家共用、可以重讀的圖。記憶體偏高而且全部都收起來了才放：平常留著，下次打開不用等
    private static func releaseShared() {
        FoxLetterWatercolor.trim()
        SpaceArt.trim()
        KeyboardSettings.trimThumbs()
        if GlassBackdrop.image != nil { GlassBackdrop.image = nil; GlassBackdrop.version += 1 }
    }

    private static let startedAt = Date()
    private static var opens = 0
    /// 我們自己數得到的：照片、鍵帽圖、空白鍵圖、畫面上的圖層（每個畫面、每張圖只算一次）
    private static func noteMemoryDetail(_ title: String) {
        var photos = 0.0, layers = 0, pixels = 0.0
        var seen = Set<ObjectIdentifier>()
        func add(_ layer: CALayer) {
            layers += 1
            if let c = layer.contents as AnyObject?, seen.insert(ObjectIdentifier(c)).inserted {
                if CFGetTypeID(c) == CGImage.typeID { let i = c as! CGImage; pixels += Double(i.bytesPerRow * i.height) }
                else { pixels += Double(layer.bounds.width * layer.bounds.height * layer.contentsScale * layer.contentsScale) * 4 }
            }
            layer.sublayers?.forEach(add)
        }
        for s in screens.allObjects {
            photos += s.backgroundImage?.megabytes ?? 0
            if let v = s.viewIfLoaded { add(v.layer) }
        }
        let f = { (x: Double) in String(format: "%.1f", x) }
        CrashTrail.detail(title, "第 \(opens) 次打開、程式開了 \(Int(Date().timeIntervalSince(startedAt) / 60)) 分、畫面 \(alive)、底板 \(aliveBoards)、照片 \(f(photos))、鍵帽圖 \(f(FoxLetterWatercolor.megabytes))、空白鍵圖 \(f(SpaceArt.megabytes))、圖層 \(layers) 個 \(f(pixels / 1_048_576))、字體 \(KeyFonts.count) 份")
    }

    /// 收起來後 iOS 常常馬上把鍵盤暫停，上面的 5 秒永遠走不完，記憶體就一直留著
    /// （紀錄看過收起來 12 次都 150MB 以上、一次都沒有重新開始，下次一打開就被關掉）。
    /// 請系統多給幾秒，讓「重新開始」真的做得到；系統說時間到就馬上放手
    private static func stayAwake(seconds: Double) {
        guard !awake else { return }
        awake = true
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.signal() }
        ProcessInfo.processInfo.performExpiringActivity(withReason: "nuonuo.release-memory") { expired in
            // 真機上系統到底給不給時間，只有紀錄看得出來
            CrashTrail.screens.note(expired ? "收起後系統不給時間了" : "收起後系統答應多等一下")
            if expired {
                done.signal()
            } else {
                _ = done.wait(timeout: .now() + seconds + 2)
            }
            DispatchQueue.main.async { awake = false }
        }
    }
    private static var awake = false
    /// 離被關掉剩不到這麼多：下次打開很可能撐不住
    static let urgentRemainingMB = 40.0

    /// 收起來 5 秒後記憶體還是很高（字體、字典、系統的暫存一天下來越積越多，紀錄看過 158MB）：
    /// 趁沒人在用的時候讓鍵盤自己重新開始，下次打開是乾淨的（大約 20MB），不要等到打字打到一半被系統關掉。
    /// 只在完全沒有畫面在顯示、也沒有在加貼圖時做
    private func restartIfHeavy(due: Date) {
        guard !viewIsShowing, Self.allowsRestart else { return }
        // 收起後鍵盤常常馬上被系統暫停，這個檢查就會拖到「下次打開的那一刻」才輪到，
        // 這時候結束，使用者看到的就是一打開就消失。晚到就不做，等下次收起來
        func late() -> Bool {
            let seconds = Date().timeIntervalSince(due)
            guard abs(seconds) > Self.restartLateness else { return false }
            CrashTrail.mark("重新開始的檢查晚了 \(Int(seconds)) 秒才輪到，這次不做")
            return true
        }
        guard !late() else { return }
        let mb = CrashTrail.footprintMB()
        // 以前只看「超過 100MB」：紀錄裡有支手機收起來一直 95～100MB 都沒重新開始，打開到 102MB 就被系統關掉。
        // 現在超過 70MB（剛開始大約 20～30MB），或是離被關掉剩不到 60MB，就趁收起來時重新開始
        guard Self.memoryIsHigh, !Self.checkingRestart else { return }
        if let reason = whyNotRestart() {
            CrashTrail.mark("記憶體 \(Int(mb))MB 偏高，但\(reason)，先不重新開始")
            return
        }
        // 記住的字先確定存好；存不進去（例如手機剛好鎖上）就不重新開始，不然會少掉剛選的字。
        // 在背景等：這時候使用者可能剛好又打開鍵盤，不能卡住
        Self.checkingRestart = true
        let models = Self.screens.allObjects.flatMap { $0.learningModels }
        DispatchQueue.global(qos: .utility).async {
            let saved = models.allSatisfy { $0.flushAndCheck() }
            DispatchQueue.main.async {
                Self.checkingRestart = false
                guard Self.allowsRestart, !late() else { return }
                // 等的時候可能又打開、又打了字：再看一次
                if let reason = saved ? self.whyNotRestart() : "選過的字還沒存好" {
                    CrashTrail.mark("記憶體 \(Int(mb))MB 偏高，但\(reason)，先不重新開始")
                    return
                }
                Self.restartNow(mb)
            }
        }
    }
    private static var checkingRestart = false
    static var restartLateness = 2.0

    private func whyNotRestart() -> String? {
        // 以前還多看「畫面還掛在視窗上」就不重新開始：但 iOS 收起來的畫面常常還掛著，
        // 紀錄裡收起來時一直 135～165MB 都沒重新開始，最後還是被系統關掉。現在只看有沒有畫面正在顯示
        var reason: String?
        if !Self.downloading.isEmpty { reason = "還在下載" }
        if CACurrentMediaTime() - Self.lastLoad < 3 { reason = "剛打開新畫面" }
        // 打字才是最確定「還在用」的證據，不管畫面自己怎麼說
        // （畫面說收起了，之後卻還有按鍵：其實還在用）。快滿的時候不能等 5 秒，系統常常不給那麼久
        let quiet = Self.lowLoad ? 0.4 : Self.memoryIsUrgent ? 0.8 : 5.0
        if Self.screens.allObjects.contains(where: { $0.lastKeyTime > $0.hiddenAt || CACurrentMediaTime() - $0.lastKeyTime < quiet }) { reason = "剛剛還在打字" }
        for s in Self.screens.allObjects {
            if s.viewIsShowing { reason = "有畫面正在顯示" }
            if s.stickerBatchRunning { reason = "正在加貼圖" }
        }
        if Self.backupSide?.isBusy == true { reason = "正在傳備份" }
        Self.dropOldParked()
        if !Self.parked.isEmpty || Self.screens.allObjects.contains(where: { $0.isComposing }) { reason = "還有沒送出的字" }
        // 已經知道不行就不用存檔
        if reason == nil, [Self.sharedClip?.saveAgain(), Self.sharedEmo?.saveAgain(), Self.sharedShortcuts?.saveAgain()].contains(false) { reason = "剪貼簿、表情或片語還沒存好" }
        return reason
    }

    private static func restartNow(_ mb: Double) {
        KeyboardSettings.shared.foxLaunches = 0
        CrashTrail.mark("收起來了，記憶體 \(Int(mb))MB 太高（還剩 \(Int(CrashTrail.remainingMB()))MB）：重新開始鍵盤")
        CrashTrail.remember("\(Int(mb))→重新開始")
        CrashTrail.screens.willExit("鍵盤自己重新開始（\(Int(mb))MB）")
        UserDefaults.standard.synchronize()   // 主題和設定
        if let onRestart { onRestart(); return }
        exit(0)
    }

    /// 系統說得出還剩多少，就看離上限多遠（每支手機不一樣，iPhone16,2 是 177MB）；說不出來才看用了多少。
    /// 以前超過 70MB 就重新開始：放照片和自訂字體平常就有 70MB，會一直重新開始
    private static var memoryIsHigh: Bool {
        if pretendHigh { return true }
        let left = CrashTrail.remainingMB()
        return left > 0 ? left < lowRemainingMB : CrashTrail.footprintMB() > heavyMB
    }
    private static var memoryIsUrgent: Bool { CrashTrail.remainingBelow(urgentRemainingMB) }
    /// 不知道還剩多少時，用了這麼多就算偏高（剛開始大約 20～30MB）
    static let heavyMB = 70.0
    /// 離系統把鍵盤關掉剩不到這麼多，就算偏高
    static let lowRemainingMB = 60.0

    /// 收起來的畫面：放掉照片、按鍵、面板、按鍵聲、滑行字表，只留設定，下次出現再做。
    /// iOS 常常同時留著好幾個收起來的鍵盤畫面（當掉紀錄看過 6 個、158MB）。回傳這次有沒有真的放掉東西
    @discardableResult
    private func releaseHidden() -> Bool {
        guard !isLight else { return false }
        isLight = true
        park()   // 還沒送出的先收好，下次打開（就算是別的畫面）找得回來
        dropPendingPaste()
        if panelView != nil { closePanel() }
        closeCandidatePanel()
        clipboardTransferIfUsed?.close()   // 還沒按「匯入」的內容（可能很大）不要留著；沒按就不會匯入
        finishPhotoAdjust()
        photoGeneration += 1   // 還在背景解開的照片不要了
        photoTicket.cancel()
        photoLoading = false
        backgroundImage = nil
        backgroundImageView.image = nil
        loadedPhoto = nil
        glassKey = ""
        foxPaperLayer.contents = nil
        glide = nil
        dropCat()
        for id in soundIDs.values { AudioServicesDisposeSystemSoundID(id) }
        soundIDs = [:]
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        liveLookTimer?.invalidate()
        liveLookTimer = nil
        grid?.releaseKeys()
        // 手寫板（筆畫、側邊按鍵）也拿掉，下次出現 rebuildKeys 會再做一個
        if let hw = handwritingView {
            hw.removeFromSuperview()
            handwritingView = nil
        }
        return true
    }

    // 液態玻璃：模糊過的背景照片（照片、淡化、主題沒變就不重做）
    private var glassKey = ""

    private func updateGlass() {
        guard style.finish == .liquid, !style.usesNativeGlassKeys, let img = backgroundImage else {
            glassKey = ""
            if GlassBackdrop.image != nil { GlassBackdrop.image = nil; GlassBackdrop.version += 1; grid.refreshGlass() }
            return
        }
        let key = "\(loadedPhoto ?? "")|\(settings.backgroundFade)|\(style.theme.id)"
        if key != glassKey {
            glassKey = key
            GlassBackdrop.image = Self.blurredGlass(img, tint: style.theme.backgroundTop.withAlphaComponent(settings.backgroundFade))
            GlassBackdrop.version += 1
        }
        let rect = backdropView.convert(backgroundImageView.frame, to: grid)
        if rect != GlassBackdrop.rect {
            GlassBackdrop.rect = rect
            GlassBackdrop.version += 1
        }
        grid.refreshGlass()
    }

    /// 照片縮到最長邊 360，蓋上淡化那層顏色，再模糊（只做一次，每顆鍵共用）
    private static func blurredGlass(_ image: UIImage, tint: UIColor) -> CGImage? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let s = min(1, 360 / longest)
        let size = CGSize(width: max(1, image.size.width * s), height: max(1, image.size.height * s))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // 先縮成很小（約 1/8）再放大回來，就是柔柔的模糊；不用 CoreImage（它在鍵盤裡會佔一大塊顯示記憶體）
        let tinySize = CGSize(width: max(1, (size.width / 8).rounded()), height: max(1, (size.height / 8).rounded()))
        let tiny = UIGraphicsImageRenderer(size: tinySize, format: format).image { ctx in
            ctx.cgContext.interpolationQuality = .medium
            image.draw(in: CGRect(origin: .zero, size: tinySize))
            tint.setFill()
            ctx.fill(CGRect(origin: .zero, size: tinySize))
        }
        let soft = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            ctx.cgContext.interpolationQuality = .high
            tiny.draw(in: CGRect(origin: .zero, size: size))
        }
        return soft.cgImage
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let b = view.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 背景範圍：平常等於鍵盤；開了「蓋灰邊」測試就往上多畫一段
        let over: CGFloat = settings.coverTopGap ? 24 : 0
        let back = CGRect(x: 0, y: 0, width: b.width, height: b.height + over)
        backdropView.frame = CGRect(x: 0, y: -over, width: b.width, height: back.height)
        gradientLayer.frame = back
        foxPaperLayer.frame = back
        CATransaction.commit()
        backgroundImageView.frame = backgroundFrame(in: back)
        photoAdjustView?.frame = b
        tintOverlay.frame = back
        applyTopOverdraw()
        folderNameBox.frame = CGRect(x: 10, y: 6, width: b.width - 20, height: max(0, folderBoxHeight - 10))
        let barH = CGFloat(settings.candidateBarHeight)
        topBar.candidateFontSize = CGFloat(CandidateBarMetrics.fontSize(barHeight: settings.candidateBarHeight))
        let lane = catLaneHeight
        let barY = folderBoxHeight + lane
        catView.frame = CGRect(x: 0, y: 0, width: b.width, height: lane)
        catView.isHidden = lane == 0
        topBar.frame = CGRect(x: 0, y: barY, width: b.width, height: barH)
        sizeBar?.frame = CGRect(x: 0, y: barY, width: b.width, height: barH)
        contentView.frame = CGRect(x: 0, y: barY + barH, width: b.width, height: max(0, b.height - barH - barY))
        grid.frame = contentView.bounds
        panelView?.frame = contentView.bounds
        candidatePanel?.frame = contentView.bounds
        handwritingView?.frame = contentView.bounds
        updateGlass()
        let toastW = min(b.width - 40, 300)
        toastLabel.frame = CGRect(x: (b.width - toastW) / 2, y: barY + barH + 8, width: toastW, height: 44)
        layoutDiagnostics.record("viewDidLayoutSubviews")
        if !laidOutSinceAppear {
            laidOutSinceAppear = true
            CrashTrail.mark("排好版了（\(Int(b.width))×\(Int(b.height))）")
        }
    }

    /// iOS 26 之後系統可能在鍵盤上方多留 17pt，鍵盤這邊量不到。測試開關打開時拿掉裁切，看背景能不能畫到那一段。
    private func applyTopOverdraw() {
        let on = settings.coverTopGap
        view.clipsToBounds = !on
        guard on else { return }
        var parent = view.superview
        while let current = parent {
            current.clipsToBounds = false
            parent = current.superview
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        layoutDiagnostics.record("viewSafeAreaInsetsDidChange", force: true)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.updateHeight() }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        // 使用者自己點到別的地方：韓文正在拼的字就算拼完了
        if !hangulShown.isEmpty && !(textDocumentProxy.documentContextBeforeInput ?? "").hasSuffix(hangulShown) {
            finishHangul()
        }
        if let pair = pendingPair, documentID != pair.document { cancelPendingPaste() }
        sameField(.told)
        let place = (fieldID, fieldTurn)
        if place != lastPlace { lastPlace = place; Boards.moved() }
        if composer.isComposing { zhuyin.noticed(textBefore(documentID, textDocumentProxy.documentContextBeforeInput ?? "")) }
        // 注音打到一半，App 自己改了字、或換了輸入框：選字要照新的前文重查，還在背景算的舊結果不要了
        if !composer.readings.isEmpty, pinyinBuffer.isEmpty, kanaBuffer.isEmpty,
           fieldID != askedDocument || !zhuyin.isFresh(after: candidateContext) {
            scheduleCandidateRefresh()
        }
        refreshReturnTitle()
        updateAutoShift()
        settleCatSoon()
    }

    // MARK: - 還沒送出就離開的字

    private struct Parked {
        let composer: ZhuyinComposer, pinyin: String, kana: String
        let mode: InputMode, document: UUID?, at: Date
        /// 沒有換欄，是要切鍵盤、開面板時送不出去才收的：切回原本的鍵盤才放回來，不要把人切走
        let staying: Bool
    }
    /// 所有畫面共用：iOS 常常下次就換一個新畫面。只在記憶體裡，五分鐘後不要；新的在最後面，最多五段
    private static var parked: [Parked] = []
    private static func dropOldParked() { parked.removeAll { Date().timeIntervalSince($0.at) >= 300 } }
    /// 現在組字區的字是在哪個輸入框開始打的
    private var composingDocument: UUID?
    private var composingTurn = 0
    /// 不知道是哪一欄時（App 不給編號、或每次問都不一樣），系統每說一次「輸入框有變」就加一：
    /// 沒有變過才敢當成同一欄
    private var fieldTurn = 0
    /// 剛剛自己送出去的字。系統接著說「有變」，而且游標前面就是這些字：是自己改的，不是換欄
    private var justSent: (text: String, at: CFTimeInterval, field: (before: String, after: String, kind: String)?)?
    private var lastPlace: (UUID?, Int) = (nil, 0)
    /// 現在是哪一欄；連問兩次不一樣的編號不能拿來分輸入框，當成不知道
    private var fieldID: UUID? { let a = documentID; return a == documentID ? a : nil }
    private var appearedAt: CFTimeInterval = 0
    static func forgetSharedEnginesForTest() { SharedEngines.forget() }
    static func forgetParked() { parked = [] }
    static var parkedCount: Int { parked.count }

    /// 密碼、驗證碼、卡號：不留底、不問、不放回去
    private var isPrivateField: Bool {
        let p = textDocumentProxy
        if p.isSecureTextEntry ?? false { return true }
        guard let kind = p.textContentType ?? nil else { return false }
        let name = kind.rawValue.lowercased()
        return ["password", "one-time", "onetime", "credit", "card"].contains { name.contains($0) }
    }

    /// 測試用：背景照片現在有沒有放著
    var holdsPhoto: Bool { backgroundImage != nil }
    func checkMemoryNow() { easeMemory() }

    private enum Field { case same, left, returned }
    private enum FieldNews { case none, told, appeared }

    /// 還是不是同一欄。打到一半換了輸入框：沒送出的字不能自己跑進新的那一欄，先收起來（left）；
    /// 回到原本那一欄才自動放回去（returned）。不確定是哪一欄就不放、也不問。
    /// 不是 same 的話，正在做的那一下（點字、送出、空白、標點）就到此為止
    @discardableResult
    private func sameField(_ news: FieldNews = .none) -> Field {
        guard editorText == nil else { return .same }
        let now = fieldID
        if now == nil, news == .appeared || news == .told && !isOwnEcho { fieldTurn += 1 }
        var result = Field.same
        if isComposing {
            guard now != composingDocument || now == nil && composingTurn != fieldTurn else { return .same }
            park()
            result = .left
        }
        Self.dropOldParked()
        guard let now, !isPrivateField, let i = Self.parked.lastIndex(where: { $0.document == now && (!$0.staying || $0.mode == mode) && settings.enabledModes.contains($0.mode) }) else { return result }
        restoreParked(i)
        return .returned
    }
    private var isOwnEcho: Bool {
        guard let sent = justSent, let field = sent.field, CACurrentMediaTime() - sent.at < 1 else { return false }
        // 別欄的最後也可能剛好是同一個字：前面、後面、是哪一種輸入框都要和送出時對得上
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        return before.hasSuffix(sent.text) && before.suffix(20) == field.before.suffix(20) && textAfter == field.after && fieldKind == field.kind
    }
    private var textAfter: String { String((textDocumentProxy.documentContextAfterInput ?? "").prefix(20)) }
    private var fieldKind: String {
        let p = textDocumentProxy
        return "\(p.keyboardType?.rawValue ?? -1) \(p.returnKeyType?.rawValue ?? -1) \(p.isSecureTextEntry ?? false) \((p.textContentType ?? nil)?.rawValue ?? "")"
    }

    private func park(staying: Bool = false) {
        guard isComposing, editorText == nil else { return }
        // 現在看到的可能已經是下一欄：只有確定還在原本那欄，才知道那一欄是不是密碼；打字時也記過一次
        if !composingPrivate, composingDocument == nil || composingDocument != fieldID || !isPrivateField {
            Self.dropOldParked()
            Self.parked.append(Parked(composer: composer, pinyin: pinyinBuffer, kana: kanaBuffer, mode: mode, document: composingDocument, at: Date(), staying: staying))
            if Self.parked.count > 5 { Self.parked.removeFirst() }
        }
        _ = nextCandidateGeneration()   // 還在背景查的不要了
        zhuyin.breakWord()
        composer.clear()
        pinyinBuffer = ""
        kanaBuffer = ""
        candidates = []
        candidateOriginals = []
        closeCandidatePanel()
        if viewIsShowing { refreshTopBar() }
    }
    /// 組字區的字是在密碼那類的欄位打的
    private var composingPrivate = false

    /// 每個鍵之前：組字區是空的就記下這串是在哪一欄開始打的
    private func noteField() -> Field {
        let field = isComposing || !Self.parked.isEmpty ? sameField() : .same
        guard !isComposing, editorText == nil else { return field }
        composingDocument = fieldID
        composingTurn = fieldTurn
        composingPrivate = isPrivateField
        return field
    }

    private func restoreParked(_ i: Int) {
        clearSuggestions(refresh: false)
        let p = Self.parked.remove(at: i)
        if mode != p.mode, settings.enabledModes.contains(p.mode) {
            mode = p.mode
            settings.lastMode = mode
            layer = .letters
            rebuildKeys()
        }
        composingDocument = fieldID
        composingTurn = fieldTurn
        composingPrivate = false
        composer = p.composer
        pinyinBuffer = p.pinyin
        kanaBuffer = p.kana
        if p.composer.isComposing { refreshTopBar(); scheduleCandidateRefresh() } else { updateCandidates() }
    }

    /// 選字看的前文
    private var candidateContext: String { settings.associations ? (editorText ?? WaitTrace.part("讀前文") { textDocumentProxy.documentContextBeforeInput } ?? "") : "" }
    private var askedDocument: UUID?
    /// 上一次送字是在哪個輸入框
    private var typedDocument: UUID?
    /// 送字之前：學習照現在的前文；換了輸入框的話，前一個框選過的字不能和這裡的接成一個詞
    /// 輸入框和前文只讀一次，大家共用（每讀一次都要等 App 回答）；回傳選字用的前文
    @discardableResult
    private func noteWhereTyping() -> String {
        let now = documentID
        let raw = editorText == nil ? WaitTrace.part("讀前文") { textDocumentProxy.documentContextBeforeInput } ?? "" : ""
        let context = settings.associations ? editorText ?? raw : ""
        // 不知道是哪個輸入框：不當成同一個
        zhuyin.contextMoved(to: context, elsewhere: now == nil || now != typedDocument, before: textBefore(now, raw))
        typedDocument = now
        return context
    }
    /// 在這個輸入框看過前文。有些 App 從來不給鍵盤看前文，空的不代表被清掉了
    private var readableDocument: UUID?
    /// 游標前面真正的字；看不到就是 nil
    private func textBefore(_ now: UUID?, _ raw: String) -> String? {
        if let t = editorText { return editorCursor.map { String(t.prefix($0)) } ?? t }
        guard let now = now else { return nil }
        if !raw.isEmpty { readableDocument = now }
        return now == readableDocument ? raw : nil
    }
    /// 測試用：這個詞是不是學起來了
    func hasLearned(_ readings: [String], _ text: String) -> Bool { engine?.wasPicked(readings: readings, text: text) == true }

    /// 現在是哪一個輸入框。沒有輸入框接著時系統會給空值，直接讀 documentIdentifier 會閃退，所以繞一下
    private var documentID: UUID? {
        Self.documentID(of: textDocumentProxy)
    }
    static func documentID(of p: NSObjectProtocol) -> UUID? {
        let s = #selector(getter: UITextDocumentProxy.documentIdentifier)
        guard p.responds(to: s) else { return nil }
        return p.perform(s)?.takeUnretainedValue() as? UUID
    }

    // MARK: - 接線

    private func wireCallbacks() {
        grid.onKey = { [weak self] spec in WaitTrace.part("按鍵") { self?.handle(spec) } }
        // 手指一按下去就震動、出聲（不用等放開）
        grid.onPress = { [weak self] big in self?.feedback(big: big) }
        grid.onRelease = { [weak self] big in self?.playReleaseSound(big: big) }
        grid.onGlobe = { [weak self] view, event in
            guard let event = event else { return }
            self?.handleInputModeList(from: view, with: event)
        }
        grid.onGlide = { [weak self] path, centers, kw in self?.glideTyped(path: path, centers: centers, keyWidth: kw) }
        grid.onDeleteWord = { [weak self] in self?.deleteWordBackward() }
        grid.onCursorMode = { [weak self] on in
            guard let self = self else { return }
            self.goalColumn = nil
            if on { self.cursorTick() }
        }
        grid.onCursorMove = { [weak self] steps in
            guard let self = self else { return }
            self.cursorTick()
            self.goalColumn = nil
            // 打注音打到一半：游標在注音裡移動，可以只改打錯的那一個（像 iPhone 內建注音）
            if self.mode == .zhuyin, self.pinyinBuffer.isEmpty, self.kanaBuffer.isEmpty, self.composer.isComposing {
                self.zhuyin.moveCursor(steps)
                self.refreshTopBar()
                // 還在查的是游標移動前的：作廢重查
                self.scheduleCandidateRefresh()
                return
            }
            guard !self.isComposing else { return }
            // 在編輯框裡（例如改剪貼簿）：移動編輯框自己的游標
            self.zhuyin.breakWord()
            if let c = self.editorCursor, let t = self.editorText {
                self.editorCursor = max(0, min(t.count, c + steps))
                self.refreshTopBar()
                return
            }
            self.finishHangul()
            self.textDocumentProxy.adjustTextPosition(byCharacterOffset: steps)
        }
        grid.onCursorLine = { [weak self] dir in
            guard let self = self, !self.isComposing, self.editorText == nil else { return }
            self.cursorTick()
            self.finishHangul()
            self.moveCursorLine(dir)
        }
        topBar.onScriptToggle = { [weak self] in
            guard let self = self, self.mode == .pinyin else { return }
            self.settings.pinyinSimplified.toggle()
            self.clearSuggestions(refresh: false)
            self.updateCandidates()
        }
        topBar.onPaste = { [weak self] in
            self?.feedback()
            self?.pasteHere()
        }
        topBar.onToolbar = { [weak self] item in WaitTrace.part("工具列") { self?.toolbarTapped(item) } }
        // 點選字也有按鍵聲和震動
        topBar.onCandidateDown = { [weak self] i in self?.pressed(i) }
        topBar.onCandidate = { [weak self] i, down in self?.tapCandidate(i, down) }
        topBar.onCandidateLongPress = { [weak self] i, down in self?.removeCandidate(at: i, down) }
        topBar.candidateFontSize = CGFloat(CandidateBarMetrics.fontSize(barHeight: settings.candidateBarHeight))
        topBar.onHeightDrag = { [weak self] dy in
            guard let self = self else { return }
            self.settings.candidateBarHeight += Double(dy)
            self.topBar.candidateFontSize = CGFloat(CandidateBarMetrics.fontSize(barHeight: self.settings.candidateBarHeight))
            self.updateHeight()
            self.view.setNeedsLayout()
        }
        topBar.onTrailing = { [weak self] trailing in
            guard let self = self else { return }
            switch trailing {
            case .expand:
                self.toggleCandidatePanel()
            case .close:
                if self.editorResult != nil {
                    self.endEditor()
                    return
                }
                // 搜尋剪貼簿：✕ 回到剪貼簿
                if self.searchingClip {
                    self.endEditor()
                    self.openPanel(.clipboard)
                    return
                }
                if self.searchingEmoji {
                    self.endEditor()
                    self.openPanel(.emoji)
                    return
                }
                self.clearSuggestions()
                if self.suggestionSource == .handwriting { self.handwritingView?.clear() }
            }
        }
        topBar.onEditor = { [weak self] confirm in
            guard let self = self else { return }
            if self.quick != nil {
                // 快速翻譯：「還原」放回原文；✕ 留著翻譯
                if confirm { self.restoreQuickTranslate() } else { self.quick = nil; self.refreshTopBar() }
                return
            }
            if confirm { self.confirmEditor() } else { self.endEditor() }
        }
        topBar.onEditorExtra = { [weak self] in
            guard let self = self else { return }
            if let q = self.quick {
                let targets = Translator.targets
                let i = targets.firstIndex { $0.code == self.settings.translateTarget } ?? 0
                self.settings.translateTarget = targets[(i + 1) % targets.count].code
                self.runQuickTranslate(q.original)
                return
            }
            self.editorExtraTapped()
        }
        topBar.onEditorSource = { [weak self] in
            guard let self = self else { return }
            if let q = self.quick {
                let codes = ["auto"] + Translator.targets.map { $0.code }
                let i = codes.firstIndex(of: self.settings.translateSource) ?? 0
                self.settings.translateSource = codes[(i + 1) % codes.count]
                self.runQuickTranslate(q.original)
                return
            }
            // 新增表符、符號、快捷片語：把剪貼簿的文字貼進編輯框
            if self.editorPurpose == .emoticon || self.editorPurpose == .symbol || self.editorPurpose == .shortcutPhrase {
                self.pasteIntoEditor()
                return
            }
            // 原文語言：自動 → 英文 → 日文 → … 輪流換
            let codes = ["auto"] + Translator.targets.map { $0.code }
            let i = codes.firstIndex(of: self.settings.translateSource) ?? 0
            self.settings.translateSource = codes[(i + 1) % codes.count]
            self.refreshTopBar()
        }
    }

    // MARK: - 按鍵

    private var keysSinceMark = 0

    private func handle(_ spec: KeySpec) {
        lastKeyTime = CACurrentMediaTime()
        cancelPendingPaste()
        keysSinceMark += 1
        if keysSinceMark >= 30 {
            keysSinceMark = 0
            CrashTrail.mark("打字中")
        }
        if quick != nil {
            quick = nil
            refreshTopBar()
        }
        let pendingAutocorrect = lastAutocorrect
        lastAutocorrect = nil
        if spec.action == .backspace, let ac = pendingAutocorrect, revertAutocorrect(ac) { return }
        if case .jamo = spec.action {} else if spec.action != .backspace && spec.action != .shift {
            finishHangul()
        }
        let before = mode, field = noteField()
        if field != .same {
            // 換了欄才按下去的：打字照樣算在新的這一欄，會送出或刪掉東西的這一下不算，先讓人看到現在這一欄
            switch spec.action {
            case .zhuyin, .pinyin, .romaji, .jamo: if mode != before { return }
            case .shift, .layer, .globe, .toggleWidth, .clearCanvas: break
            case .panel, .nextMode: if field == .returned { return }
            case .text, .space, .returnKey, .backspace:
                CrashTrail.mark("按鍵時已經換了欄，沒送出")
                refreshTopBar()
                return
            }
        }
        switch spec.action {
        case .text(let s):
            if let pair = KeySpec.pairs[s] { typePair(pair) } else { typeText(s) }
        case .zhuyin(let c): typeZhuyin(c)
        case .jamo(let c): typeJamo(c)
        case .romaji(let c): typeRomaji(c)
        case .pinyin(let c): typePinyin(c)
        case .backspace: backspace()
        case .space: space()
        case .returnKey: returnKey()
        case .shift: toggleShift()
        case .globe: break
        case .nextMode: switchMode()
        case .layer(let l):
            layer = l
            rebuildKeys()
        case .panel(let p): openPanel(p)
        case .clearCanvas:
            handwritingView?.clear()
            clearSuggestions()
        case .toggleWidth:
            settings.fullWidthSymbols.toggle()
            toast(settings.fullWidthSymbols ? "全形：（）：；？！" : "半形：():;?!")
            rebuildKeys()
        }
    }

    /// 成對的符號：打出一組，游標退回中間（「|」、```|```）
    private func typePair(_ pair: (open: String, close: String)) {
        guard commitAll() else { return }
        clearSuggestions()
        let proxy = textDocumentProxy
        var fresh: PairPaste?
        if editorText == nil, (proxy.selectedText ?? "").isEmpty, let document = documentID {
            fresh = PairPaste(open: pair.open, close: pair.close, document: document,
                              before: proxy.documentContextBeforeInput ?? "", after: proxy.documentContextAfterInput ?? "")
        }
        output(pair.open + pair.close)
        if editorText == nil {
            proxy.adjustTextPosition(byCharacterOffset: -pair.close.utf16.count)
            Self.lastPair = fresh
        }
        refreshTopBar()
    }

    private func typeText(_ s: String) {
        guard commitAll() else { return }
        clearSuggestions()
        // 英文打標點時，前一個字也順便修正
        if mode == .english, ".,!?;:".contains(s) { applyAutocorrect() }
        output(s)
        if shift == .on {
            shift = .off
            rebuildKeys()
        }
        updateSpelling()
    }

    // MARK: - 英文自動修正

    /// 游標前面正在打的英文字
    private var currentWord: String {
        guard editorText == nil, let before = textDocumentProxy.documentContextBeforeInput else { return "" }
        var word = ""
        for ch in before.reversed() {
            guard ch.isASCII && (ch.isLetter || ch == "'") else { break }
            word.insert(ch, at: word.startIndex)
        }
        return word
    }

    private func isMisspelled(_ word: String) -> Bool {
        let range = NSRange(location: 0, length: (word as NSString).length)
        let miss = textChecker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: "en_US")
        return miss.location != NSNotFound
    }

    private func guesses(_ word: String) -> [String] {
        let range = NSRange(location: 0, length: (word as NSString).length)
        return textChecker.guesses(forWordRange: range, in: word, language: "en_US") ?? []
    }

    /// 打字時在上面列出拼字建議：第一個是原本打的，後面是修正和補完
    private func updateSpelling() {
        guard mode == .english, settings.autocorrect else { return }
        let word = currentWord
        guard word.count >= 2 else {
            if suggestionSource == .spelling { clearSuggestions() }
            return
        }
        var list: [String] = []
        if isMisspelled(word) { list += guesses(word).prefix(3) }
        let range = NSRange(location: 0, length: (word as NSString).length)
        list += (textChecker.completions(forPartialWordRange: range, in: word, language: "en_US") ?? []).prefix(5)
        var seen: Set<String> = [word]
        let options = (shortcutStore.matching(word) + list.map { Spelling.matchCase($0, like: word) }).filter { seen.insert($0).inserted }
        suggestions = options.isEmpty ? [] : [word] + options
        suggestionSource = .spelling
        refreshTopBar()
    }

    private func autocorrection(for word: String) -> String? {
        guard word.count >= 2, word.uppercased() != word, isMisspelled(word),
              let guess = guesses(word).first, Spelling.isCloseEnough(word, guess) else { return nil }
        return Spelling.matchCase(guess, like: word)
    }

    /// 把游標前打錯的字換掉；有換就回傳 true
    @discardableResult
    private func applyAutocorrect() -> Bool {
        guard mode == .english, editorText == nil, settings.autocorrect else { return false }
        let word = currentWord
        guard let fix = autocorrection(for: word) else { return false }
        for _ in word { deleteDirectly() }
        insertDirectly(fix)
        lastAutocorrect = (word, fix)
        return true
    }

    private func revertAutocorrect(_ ac: (original: String, corrected: String)) -> Bool {
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        guard let last = before.last, !last.isLetter, before.dropLast().hasSuffix(ac.corrected) else { return false }
        for _ in 0...ac.corrected.count { deleteDirectly() }
        insertDirectly(last == " " ? ac.original : ac.original + String(last))
        UITextChecker.learnWord(ac.original)
        clearSuggestions()
        toast("已改回「\(ac.original)」，之後不會再改它")
        return true
    }

    private func typeZhuyin(_ c: Character) {
        clearSuggestions(refresh: false)
        if composer.validPrefixes == nil, let prefixes = engine?.syllablePrefixes(), !prefixes.isEmpty {
            composer.validPrefixes = prefixes
        }
        // 注音與聲調只進組字區。緩衝區很長時，前面那段先送出中文，這顆鍵仍留在後面。
        let committed = zhuyin.type(c)
        if !committed.isEmpty { output(committed) }
        refreshTopBar()
        scheduleCandidateRefresh()
    }

    private func typePinyin(_ c: Character) {
        clearSuggestions(refresh: false)
        if c == "'" && (pinyinBuffer.isEmpty || pinyinBuffer.hasSuffix("'")) { return }
        pinyinBuffer.append(c)
        if pinyinBuffer.count >= 60, let p = pinyinEngine { sendFront(\.pinyinBuffer, p.overflowLength(pinyinBuffer)) }
        updateCandidates()
    }

    /// 拼音模式要不要轉成簡體
    private func simplify(_ s: String) -> String {
        guard mode == .pinyin, settings.pinyinSimplified, let c = converter else { return s }
        return c.convert(s)
    }

    private func typeRomaji(_ c: Character) {
        clearSuggestions(refresh: false)
        kanaBuffer.append(c)
        if kanaBuffer.count >= 60 { sendFront(\.kanaBuffer, Romaji.overflowLength(kanaBuffer)) }
        updateCandidates()
    }

    /// 打太長：前面的先送出，最後一兩個音留著（下一個字母可能還會改到）。要照現在打的重查，不能用上一個字母時的候選
    private func sendFront(_ buffer: ReferenceWritableKeyPath<KeyboardViewController, String>, _ length: Int) {
        guard length > 0, sameField() == .same else { return }
        let whole = self[keyPath: buffer]
        self[keyPath: buffer] = String(whole.prefix(length))
        updateCandidates()
        let left = commitAll() ? String(whole.dropFirst(length)) : self[keyPath: buffer].isEmpty ? "" : whole
        self[keyPath: buffer] = left
        clearSuggestions(refresh: false)
    }

    private func typeJamo(_ c: Character) {
        clearSuggestions()
        if !hangulIsHere { finishHangul() }   // 已經換了一欄：上一欄那個字就到那裡，這一欄從頭拼
        let out = hangul.input(c)
        showHangul(out.commit + out.composing, composing: out.composing)
        if shift == .on {
            shift = .off
            rebuildKeys()
        }
    }

    /// 韓文：把上次放進去、還在拼的字刪掉，換成新的
    private func showHangul(_ text: String, composing: String) {
        for _ in hangulShown { deleteOutput() }
        output(text)
        hangulShown = composing
        hangulField = (fieldID, fieldTurn)
    }
    private var hangulField: (UUID?, Int) = (nil, 0)
    /// 正在拼的那個字還在游標前面、還是同一欄：才可以刪掉它換成新的
    private var hangulIsHere: Bool {
        guard !hangulShown.isEmpty, editorText == nil else { return true }
        let now = fieldID
        guard now == hangulField.0, now != nil || fieldTurn == hangulField.1 else { return false }
        return textDocumentProxy.documentContextBeforeInput?.hasSuffix(hangulShown) ?? true
    }

    private func finishHangul() {
        hangul.reset()
        hangulShown = ""
    }

    /// 長按刪除久了：注音還在組字就照常一個一個刪；沒有在組字就一次刪一段（英文一個字、中文最多四個字、連續的空白）
    private func deleteWordBackward() {
        guard !isComposing, editorText == nil else { backspace(); return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        guard !before.isEmpty else { backspace(); return }
        for _ in 0..<DeleteChunk.length(before) { deleteDirectly() }
    }

    private func backspace() {
        if !pinyinBuffer.isEmpty {
            pinyinBuffer.removeLast()
            updateCandidates()
            return
        }
        if !kanaBuffer.isEmpty {
            kanaBuffer.removeLast()
            updateCandidates()
            return
        }
        if zhuyin.backspace() {
            refreshCandidatesSoon()
            return
        }
        if !hangulShown.isEmpty && hangulIsHere && hangul.backspace() {
            showHangul(hangul.composing, composing: hangul.composing)
            return
        }
        finishHangul()
        clearSuggestions()
        deleteOutput()
        updateAutoShift()
        updateSpelling()
    }

    private func space() {
        if mode == .zhuyin && layer == .letters && composer.hasPendingSyllable {
            noteWhereTyping()
            _ = zhuyin.space()
            updateCandidatesNow()
            return
        }
        if mode == .zhuyin && layer == .letters && composer.isComposing {
            updateCandidatesNow()
            noteWhereTyping()
            switch zhuyin.space() {
            case .passthrough:
                break
            case .stay:
                if zhuyin.cursor != nil { updateCandidatesNow() } else { refreshTopBar() }
                if let sound = zhuyin.missing { toldMissing(sound) }
                return
            case .commit(let text):
                if !text.isEmpty { output(text) }
                showAssociations(after: text)
                refreshTopBar()
                refreshReturnTitle()
                return
            }
        }
        _ = composer.consumeStrayTone()
        if isComposing {
            updateCandidatesNow()
            if candidates.isEmpty { commitAll() } else { selectCandidate(at: 0, learn: false) }
            return
        }
        if suggestionSource == .handwriting && !suggestions.isEmpty {
            selectCandidate(at: 0, learn: false)
            return
        }
        clearSuggestions()
        // 英文：快速按兩下空白變成句號
        if mode == .english, editorText == nil, Date().timeIntervalSince(lastSpaceTime) < 0.4,
           let before = textDocumentProxy.documentContextBeforeInput, before.hasSuffix(" "),
           let prev = before.dropLast().last, prev.isLetter || prev.isNumber {
            deleteOutput()
            output(". ")
            lastSpaceTime = .distantPast
            updateAutoShift()
            return
        }
        // 中文：快速按兩下空白變成「。」（前面是字才換，標點、空白後面不換）
        if mode == .zhuyin || mode == .pinyin || mode == .handwriting, editorText == nil,
           Date().timeIntervalSince(lastSpaceTime) < 0.4,
           let before = textDocumentProxy.documentContextBeforeInput, before.hasSuffix(" "),
           let prev = before.dropLast().last, prev.isLetter || prev.isNumber {
            deleteOutput()
            output("。")
            lastSpaceTime = .distantPast
            clearSuggestions()
            return
        }
        applyAutocorrect()
        lastSpaceTime = Date()
        output(" ")
        updateAutoShift()
    }

    private func returnKey() {
        if isComposing {
            updateCandidatesNow()
            // 拼音打到一半按換行：送出打的英文字母（例如 apps），不是中文候選字
            commitAll(rawPinyin: true)
            return
        }
        if editorResult != nil {
            selectCandidate(at: 0, learn: false)
            return
        }
        if editorText != nil {
            confirmEditor()
            return
        }
        clearSuggestions()
        output("\n")
        updateAutoShift()
    }

    private func toggleShift() {
        let now = Date()
        let quick = now.timeIntervalSince(lastShiftTap) < 0.35
        switch shift {
        case .off: shift = .on
        case .on: shift = quick ? .locked : .off
        case .locked: shift = .off
        }
        lastShiftTap = now
        rebuildKeys()
    }

    private func updateAutoShift() {
        guard mode == .english, layer == .letters, shift != .locked, editorText == nil else { return }
        let type = textDocumentProxy.autocapitalizationType ?? .sentences
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        var want = false
        switch type {
        case .allCharacters:
            want = true
        case .words:
            want = before.isEmpty || before.hasSuffix(" ") || before.hasSuffix("\n")
        case .sentences:
            let trimmed = before.trimmingCharacters(in: .whitespaces)
            want = before.isEmpty || before.hasSuffix("\n")
                || (before.hasSuffix(" ") && (trimmed.last.map { ".!?".contains($0) } ?? false))
        default:
            want = false
        }
        let newShift: ShiftState = want ? .on : .off
        if newShift != shift {
            shift = newShift
            rebuildKeys()
        }
    }

    private func switchMode() {
        commitOrPark()
        finishHangul()
        clearSuggestions()
        let modes = settings.enabledModes
        if let i = modes.firstIndex(of: mode) {
            mode = modes[(i + 1) % modes.count]
        } else {
            mode = modes[0]
        }
        settings.lastMode = mode
        layer = .letters
        shift = .off
        rebuildKeys()
        updateAutoShift()
    }

    private var nextModeTitle: String {
        let modes = settings.enabledModes
        guard modes.count > 1 else { return mode.shortTitle }
        let i = modes.firstIndex(of: mode) ?? 0
        return modes[(i + 1) % modes.count].shortTitle
    }

    // MARK: - 輸出（用編輯框時打到編輯框，平常打到 App）

    /// 送進文章的字都走這裡：又打了別的東西，就不是「剛打完一組空的符號」了
    private func insertDirectly(_ s: String) {
        cancelPendingPaste()
        // 不知道是哪一欄的時候，才要記下送出後應該長什麼樣子
        let field: (before: String, after: String, kind: String)? = fieldID != nil ? nil
            : (before: (textDocumentProxy.documentContextBeforeInput ?? "") + s, after: textAfter, kind: fieldKind)
        WaitTrace.part("送字到輸入框") { textDocumentProxy.insertText(s) }
        if catView.walker != nil { catText += s }
        justSent = (text: s, at: CACurrentMediaTime(), field: field)
        Self.lastPair = nil
    }

    /// 刪文章的字都走這裡：刪過字，剛打的那組空符號就不算數了
    private func deleteDirectly() {
        cancelPendingPaste()
        zhuyin.breakWord()
        textDocumentProxy.deleteBackward()
        if !catText.isEmpty { catText.removeLast() }
        Self.lastPair = nil
    }

    private func output(_ s: String) {
        guard !s.isEmpty else { return }
        if editorText != nil && editorResult == nil {
            if let c = editorCursor, let t = editorText {
                let i = t.index(t.startIndex, offsetBy: min(c, t.count))
                editorText!.insert(contentsOf: s, at: i)
                editorCursor = min(c, t.count) + s.count
            } else {
                editorText! += s
            }
            refreshTopBar()
            return
        }
        insertDirectly(s)
        updateCatSoon()
    }

    private func deleteOutput() {
        if var t = editorText, editorResult == nil {
            zhuyin.breakWord()
            if let c = editorCursor {
                if c > 0, c <= t.count {
                    t.remove(at: t.index(t.startIndex, offsetBy: c - 1))
                    editorCursor = c - 1
                }
            } else if !t.isEmpty {
                t.removeLast()
            }
            editorText = t
            refreshTopBar()
            return
        }
        deleteDirectly()
        updateCatSoon()
    }

    // MARK: - 小貓

    /// 打開鍵盤、改設定時：該出現就把圖讀進來，關掉就放掉
    private func refreshCat() {
        let wanted = Self.lowLoad || CrashTrail.remainingBelow(Self.urgentRemainingMB) ? nil : settings.walker
        guard wanted != catWanted || wanted != nil && catView.walker == nil && !catLoading else { return settleCatSoon() }
        catWanted = wanted
        if catView.walker != nil { catView.setArt(nil) }
        guard let wanted else { return }
        // 圖在背景讀；讀好時已經收起來、或又換了別隻就不要了
        catLoading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let art = WalkerArt.load(wanted)
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.catWanted == wanted else { return }
                self.catLoading = false
                guard self.viewIsShowing, !self.isLight else { self.catWanted = nil; return }
                self.catView.setArt(art)
                self.settleCatSoon(animated: false)
            }
        }
    }
    private var catWanted: Walker?
    private var catLoading = false

    /// 記憶體不夠、收起來：圖放掉、計時停掉
    private func dropCat() {
        catWanted = nil
        catLoading = false
        catView.setArt(nil)
    }

    /// 我們自己送出、刪掉的字先記著來算步數，不用每按一鍵都去問 App 游標前面有什麼（App 忙的時候會等很久）
    private var catText = "" { didSet { if catText.count > 300 { catText = String(catText.suffix(200)) } } }
    private var catSettling = false
    /// 手停下來了才問一次真正的內容（App 送出後清空、游標移走都靠這個對回來）
    private func settleCatSoon(animated: Bool = true) {
        guard catView.walker != nil, !catSettling else { return }
        catSettling = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.catSettling = false
            guard self.viewIsShowing, self.catView.walker != nil else { return }
            guard CACurrentMediaTime() - self.lastKeyTime > 0.5 else { return self.settleCatSoon(animated: animated) }
            self.catText = self.textDocumentProxy.documentContextBeforeInput ?? ""
            self.updateCat(animated: animated)
        }
    }

    /// 同一次按鍵會改好幾次內容（收掉注音、送出字），等都改完再看一次字數
    private func updateCatSoon() {
        guard catView.walker != nil, !catUpdateQueued else { return }
        catUpdateQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self else { return }
            self.catUpdateQueued = false
            self.updateCat(animated: true)
        }
    }

    private func updateCat(animated: Bool) {
        guard catView.walker != nil, viewIsShowing else { return }
        let waiting: Int
        if !pinyinBuffer.isEmpty {
            waiting = compositionText.split(separator: " ").count
        } else if !kanaBuffer.isEmpty {
            waiting = compositionText.count
        } else {
            waiting = composer.readings.count
        }
        // 只數字數，內容不會存起來
        catView.update(context: editorText ?? catText, composing: waiting, animated: animated)
    }

    // MARK: - 選字（注音、日文）

    private let candidateQueue = DispatchQueue(label: "star.zhuyin.candidates", qos: .userInteractive)
    /// 背景算候選用的號碼牌：主執行緒換新一拍就作廢舊的；背景開始算之前先看一眼，過期的直接跳過（有鎖，跨執行緒安全）
    private let candidateTicket = CandidateTicket()

    /// 換新一拍：舊的背景計算全部作廢
    /// 在選字佇列上做完才回來（排在已經開始的查詢後面）
    private func onCandidateQueue<T>(_ body: () -> T) -> T {
        guard WaitTrace.on else { return candidateQueue.sync(execute: body) }
        let asked = WaitTrace.now()
        return candidateQueue.sync {
            let begun = WaitTrace.now()
            let out = body()
            let done = WaitTrace.now()
            WaitTrace.add { $0.queueWait += begun - asked; $0.queueWork += done - begun }
            return out
        }
    }

    private func nextCandidateGeneration() -> Int {
        candidateGeneration = candidateTicket.issue()
        return candidateGeneration
    }

    @objc private func protectedDataBack() {
        retryLearningLoad()
        retryStores()
    }

    /// 剪貼簿、表符貼圖、快捷片語：之前鎖定時讀不到的，解鎖後補讀
    private func retryStores() {
        Self.sharedClip?.reloadIfLocked()
        Self.sharedEmo?.reloadIfLocked()
        Self.sharedShortcuts?.reloadIfLocked()
    }

    /// 學習紀錄之前讀不到（手機鎖定中）：再讀一次，讀到就把這段時間學的補存。
    /// 在候選佇列上做：和查候選排隊，不卡主執行緒
    private func retryLearningLoad() {
        let engines = [engine, pinyinEngineStore?.engine].compactMap { $0 }
        guard !engines.isEmpty else { return }
        candidateQueue.async {
            for e in engines where e.learningLoadState == .unavailable {
                let ok = e.reloadLearningIfNeeded()
                DispatchQueue.main.async { CrashTrail.mark(ok ? "學習紀錄補讀成功" : "學習紀錄還是讀不到，先不存") }
            }
        }
    }

    /// 按鍵當下只更新組字區。選字在背景算，下一個鍵會取消還沒用上的結果。
    private func scheduleCandidateRefresh() {
        askedDocument = fieldID
        let generation = nextCandidateGeneration()
        let composer = self.composer, cursor = zhuyin.cursor
        let context = candidateContext
        let engine = self.engine
        let ticket = candidateTicket
        candidateQueue.async { [weak self] in
            // 已經有更新的一拍：這筆不用算了（快速打字時不會排一長串，按送出也不用等）
            guard ticket.isCurrent(generation) else { return }
            let found = engine.map { ZhuyinSession.lookup(composer, cursor: cursor, engine: $0, context: context) }
                ?? ZhuyinSession.Lookup(composer: composer, candidates: [], asked: composer.keys, cursor: cursor, context: context)   // 字典還沒載好：還是可以直接送注音
            DispatchQueue.main.async {
                // 號碼一樣：查的期間沒有再打字，結果才能放上去
                guard let self = self, generation == self.candidateGeneration else { return }
                self.applyZhuyinCandidates(found)
            }
        }
    }

    private func applyZhuyinCandidates(_ found: ZhuyinSession.Lookup) { WaitTrace.part("放上候選字") { putZhuyinCandidates(found) } }

    private func putZhuyinCandidates(_ found: ZhuyinSession.Lookup) {
        guard pinyinBuffer.isEmpty, kanaBuffer.isEmpty else {
            updateCandidates()
            return
        }
        if !composer.readings.isEmpty {
            // 查的期間組字區、前文或輸入框變了：照現在的重查
            guard askedDocument == fieldID, ZhuyinSession.tail(found.context) == ZhuyinSession.tail(candidateContext), zhuyin.apply(found) else {
                scheduleCandidateRefresh()
                return
            }
            candidates = withRawZhuyin(withShortcuts(zhuyin.candidates).filter { !PhoneticText.containsPhonetic($0.text) && !$0.text.isEmpty })
        } else {
            candidates = []
        }
        zhuyin.candidates = candidates
        if !isComposing { closeCandidatePanel() }
        candidatePanel?.setCandidates(candidates.map { $0.text })
        refreshTopBar()
        refreshReturnTitle()
    }

    /// 空白、退格、換行要馬上看見新的候選，不能用上一拍的結果。
    /// 注音在背景查（和打字一樣），主畫面不用等；其他輸入法照舊
    private func refreshCandidatesSoon() {
        guard pinyinBuffer.isEmpty, kanaBuffer.isEmpty, !composer.readings.isEmpty, engine != nil else { updateCandidatesNow(); return }
        refreshTopBar()
        scheduleCandidateRefresh()
    }

    private func updateCandidatesNow() {
        askedDocument = fieldID
        let generation = nextCandidateGeneration()
        guard pinyinBuffer.isEmpty, kanaBuffer.isEmpty, !composer.readings.isEmpty, let engine = engine else {
            updateCandidates()
            return
        }
        let composer = self.composer, cursor = zhuyin.cursor
        let context = candidateContext
        let found = onCandidateQueue { ZhuyinSession.lookup(composer, cursor: cursor, engine: engine, context: context) }
        guard generation == candidateGeneration else { return }
        applyZhuyinCandidates(found)
    }

    private func updateCandidates() {
        candidateOriginals = []
        if !pinyinBuffer.isEmpty {
            // 拼音：查到的是繁體，要的話轉成簡體；轉完一樣的只留一個
            let raw = pinyinEngine?.candidates(for: pinyinBuffer) ?? []
            var seen = Set<String>()
            var list: [Candidate] = []
            for c in raw {
                let shown = simplify(c.text)
                guard seen.insert(shown).inserted else { continue }
                list.append(Candidate(text: shown, span: c.span, kind: c.kind))
                candidateOriginals.append(c.text)
            }
            candidates = list
        } else if !kanaBuffer.isEmpty {
            let hiragana = Romaji.finalize(kanaBuffer)
            var texts = [hiragana, Romaji.katakana(hiragana), kanaBuffer]
            var seen = Set<String>()
            texts = texts.filter { seen.insert($0).inserted }
            candidates = texts.map { Candidate(text: $0, span: 0, kind: .phrase) }
        } else if composer.readings.isEmpty {
            candidates = []
        } else if engine != nil {
            let context = candidateContext
            zhuyin.refresh(context: context)
            candidates = zhuyin.candidates
        } else {
            candidates = []
            zhuyin.candidates = []
        }
        if !composer.readings.isEmpty && pinyinBuffer.isEmpty && kanaBuffer.isEmpty {
            candidates = withRawZhuyin(withShortcuts(candidates).filter { !PhoneticText.containsPhonetic($0.text) && !$0.text.isEmpty })
            zhuyin.candidates = candidates
        }
        if !isComposing { closeCandidatePanel() }
        candidatePanel?.setCandidates(candidates.map { $0.text })
        refreshTopBar()
        refreshReturnTitle()
    }

    /// 直接送出注音本身（例如 ㄓㄜㄧㄤㄇ）：放在第 4 個（前面是最常用的字詞）
    private func withRawZhuyin(_ list: [Candidate]) -> [Candidate] {
        let raw = String(composer.keys.filter { $0 != "ˉ" && $0 != ZhuyinComposer.openBreak && $0 != "*" && $0 != "~" && $0 != " " })
        guard !raw.isEmpty, !list.contains(where: { $0.text == raw }) else { return list }
        let at = min(3, list.count)
        return Array(list.prefix(at)) + [Candidate(text: raw, span: composer.readings.count, kind: .raw)] + Array(list.dropFirst(at))
    }

    /// 快捷片語：打的字（整句）或注音（例如 ㄉㄓ）和縮寫一樣，就把片語放在第二個
    private func withShortcuts(_ list: [Candidate]) -> [Candidate] {
        guard !shortcutStore.items.isEmpty else { return list }
        let typed = composer.readings.map { r in String(r.filter { !Bopomofo.tones.contains($0) && $0 != "*" && $0 != "~" }) }.joined()
        var seen = Set<String>()
        let phrases = ([list.first?.text, typed].compactMap { $0 }).flatMap { shortcutStore.matching($0) }.filter { seen.insert($0).inserted }
        guard !phrases.isEmpty else { return list }
        let extra = phrases.map { Candidate(text: $0, span: composer.readings.count, kind: .literal) }
        let at = min(1, list.count)
        return Array(list.prefix(at)) + extra + Array(list.dropFirst(at))
    }

    private var compositionText: String {
        if !pinyinBuffer.isEmpty {
            return pinyinEngine?.display(pinyinBuffer) ?? pinyinBuffer
        }
        if !kanaBuffer.isEmpty {
            let r = Romaji.convert(kanaBuffer)
            return r.kana + r.rest
        }
        // 上排顯示真正按過的注音，中文預覽留在下排候選字，方便找出按錯的音。
        return zhuyin.displayText
    }

    /// 長按候選字：這個詞不要了，之後不再出現（⚙ 可以找回來）
    /// text：手指按住的那個詞。按住的時候候選換了，就不能移除換上來的那個
    private func removeCandidate(at i: Int, _ down: AnyHashable?) {
        guard composer.isComposing, pinyinBuffer.isEmpty, kanaBuffer.isEmpty, editorResult == nil,
              sameField() == .same, let down = down as? Pressed, let i = find(down, near: i), let engine = engine else { return }
        let c = candidates[i]
        guard c.kind == .phrase else { return }
        guard c.text.count >= 2 else { toast("單字不能移除，只能移除詞"); return }
        _ = nextCandidateGeneration()
        onCandidateQueue {}
        engine.block(phrase: c.text)
        feedback()
        toast("已移除「\(c.text)」，之後不會再出現\n要找回來：⚙ › 其他 ›「找回移除的詞」")
        updateCandidates()
    }

    /// 剩下的音節比這個多，選完字就改在背景重算
    private static let longSentence = 12

    /// 手指按下去那一刻看到的：哪一欄、哪一種、什麼字、用掉哪幾個音。
    /// 只看第幾個、或只看字都不夠：換了欄、或同一個字用掉的音不一樣，送出去就是錯的
    private struct Pressed: Hashable {
        let field: UUID?, turn: Int, place: String, text: String, span: Int, sounds: [String]
    }
    private func pressed(_ i: Int) -> AnyHashable? { pressed(i, field: editorText == nil ? fieldID : nil) }
    private func pressed(_ i: Int, field: UUID?) -> Pressed? {
        func make(_ place: String, _ text: String?, span: Int = 0, sounds: [String] = []) -> Pressed? {
            text.map { Pressed(field: field, turn: fieldTurn, place: place, text: $0, span: span, sounds: sounds) }
        }
        func at<T>(_ list: [T]) -> T? { list.indices.contains(i) ? list[i] : nil }
        if let r = editorResult { return make("結果", at(r.items + ["修改"])) }
        if isComposing {
            guard let c = at(candidates) else { return nil }
            if !pinyinBuffer.isEmpty {
                let used = pinyinEngine?.consumedLength(pinyinBuffer, span: c.span) ?? pinyinBuffer.count
                return make("拼音", c.text, span: c.span, sounds: [String(pinyinBuffer.prefix(used))])
            }
            if !kanaBuffer.isEmpty { return make("假名", c.text, sounds: [kanaBuffer]) }
            return make("注音", c.text, span: c.span, sounds: zhuyin.sounds(i) + [c.reading ?? ""])
        }
        if searchingClip { return make("剪貼簿", at(clipResults)?.id.uuidString) }
        if searchingEmoji { return make("表情", at(emojiResults)) }
        return make("\(suggestionSource)", at(suggestions))
    }
    /// 按下時看到的那一個，現在在第幾個。只是重新排過順序，還是找得到
    private func find(_ down: Pressed, near i: Int) -> Int? {
        let field = editorText == nil ? fieldID : nil
        if pressed(i, field: field) == down { return i }
        let count = max(candidates.count, suggestions.count, clipResults.count, emojiResults.count)
        return (0..<count).first { pressed($0, field: field) == down }
    }

    /// 手指點了選字列、或展開的候選面板
    private func tapCandidate(_ i: Int, _ down: AnyHashable?) {
        feedback()
        // 換了欄：這一下是點上一欄的，不能算在這一欄。把畫面換成現在這一欄的，要送請再點一次
        guard sameField() == .same else {
            CrashTrail.mark("點候選時已經換了欄，沒送出")
            refreshTopBar()
            return
        }
        // 沒有按下時的編號（例如用旁白操作）：照現在的
        guard let want = (down as? Pressed) ?? (pressed(i) as? Pressed), let at = find(want, near: i) else {
            CrashTrail.mark("點到的候選已經不在了，沒送出")
            toast("選字更新中，再點一次")
            refreshTopBar()
            return
        }
        selectCandidate(at: at, learn: true)
    }

    private func selectCandidate(at i: Int, learn: Bool) { WaitTrace.part("選字") { choose(i, learn: learn) } }

    private func choose(_ i: Int, learn: Bool) {
        // 搜尋剪貼簿：點找到的那一筆就貼上
        if searchingClip && !isComposing {
            guard i < clipResults.count else { return }
            let text = clipResults[i].text
            endEditor()
            insertDirectly(text)
            return
        }
        // 搜尋表情：點了就打出去，搜尋框留著（可以連續點好幾個）
        if searchingEmoji && !isComposing {
            guard i < emojiResults.count else { return }
            let e = emojiResults[i]
            feedback()
            insertDirectly(e)
            emoStore.pushRecent(e, kind: EmojiPanelView.Kind.emoji.rawValue)
            return
        }
        if let r = editorResult {
            editorResult = nil
            if i < r.items.count {
                editorText = nil
                editorCursor = nil
                insertDirectly(r.items[i])
                rebuildKeys()
            }
            refreshTopBar()
            refreshReturnTitle()
            return
        }
        if isComposing { guard sameField() == .same else { refreshTopBar(); return } }   // 已經換了輸入框：這一列是上一個框的
        if !pinyinBuffer.isEmpty {
            guard i < candidates.count, !candidates[i].text.isEmpty else { return }
            let c = candidates[i]
            let original = i < candidateOriginals.count ? candidateOriginals[i] : c.text
            if let p = pinyinEngine {
                if learn && c.kind != .literal {
                    let readings = p.readings(for: p.segment(pinyinBuffer))
                    p.engine.learn(readings: Array(readings.prefix(c.span)), text: original)
                }
                let used = p.consumedLength(pinyinBuffer, span: c.span)
                pinyinBuffer = String(pinyinBuffer.dropFirst(used))
                while pinyinBuffer.hasPrefix("'") { pinyinBuffer.removeFirst() }
            } else {
                // 拼音字典突然沒有了：不知道這個字用掉幾個字母，都先留著
                dictionaryNotReady()
                return
            }
            output(c.text)
            if !pinyinBuffer.isEmpty {
                updateCandidates()
            } else {
                candidates = []
                candidateOriginals = []
                closeCandidatePanel()
                showAssociations(after: original)
                refreshReturnTitle()
            }
            return
        }
        if !kanaBuffer.isEmpty {
            guard i < candidates.count else { return }
            let text = candidates[i].text
            kanaBuffer = ""
            candidates = []
            closeCandidatePanel()
            output(text)
            refreshTopBar()
            refreshReturnTitle()
            return
        }
        if composer.isComposing {
            // 剛打了新的鍵、畫面上還是上一拍的候選：這個字用的注音已經變了就不送，換成新的候選讓人重選
            guard zhuyin.isCurrent(i) else {
                CrashTrail.mark("點到過期的候選，沒送出")
                toast("選字更新中，再點一次")
                scheduleCandidateRefresh()
                return
            }
            if let sound = zhuyin.soundWithoutCharacter(zhuyin.candidates[i]) { toldMissing(sound); return }
            _ = nextCandidateGeneration()
            onCandidateQueue {}
            // 點的就是看到的那個字，照送；前文或輸入框換了的話，學習要照現在的，不能和別的地方打的字接成一個詞
            noteWhereTyping()
            let text = WaitTrace.part("選字和學習") { zhuyin.pick(i, learn: learn) }
            if !text.isEmpty { output(text) }
            candidates = zhuyin.candidates
            if composer.readings.count > Self.longSentence {
                // 很長的句子後面那段要重算比較久：先把舊的候選收起來，在背景算好再放，畫面不會卡住
                candidates = []
                zhuyin.candidates = []
                candidatePanel?.setCandidates([])
                refreshTopBar()
                scheduleCandidateRefresh()
            } else if composer.isComposing {
                updateCandidates()
            } else {
                closeCandidatePanel()
                showAssociations(after: text)
                refreshReturnTitle()
            }
        } else if suggestionSource == .paste {
            // 剛複製的東西：點了才讀剪貼簿貼上
            pasteHere()
        } else if suggestionSource == .glide, i < suggestions.count {
            // 滑行輸入認錯了：換成點的那個字
            let choice = suggestions[i]
            if let last = lastGlide, choice != last, textDocumentProxy.documentContextBeforeInput?.hasSuffix(last) == true {
                for _ in last { deleteDirectly() }
                insertDirectly(choice)
                lastGlide = choice
            }
            clearSuggestions()
        } else if suggestionSource == .spelling, i < suggestions.count {
            // 換掉正在打的英文字，後面補一個空白
            let word = currentWord
            let choice = suggestions[i]
            if choice != word {
                for _ in word { deleteDirectly() }
                insertDirectly(choice)
            }
            insertDirectly(" ")
            clearSuggestions()
            updateAutoShift()
        } else if i < suggestions.count {
            let s = suggestions[i]
            output(s)
            if suggestionSource == .handwriting { handwritingView?.clear() }
            if PunctuationSuggestions.marks.contains(s) {
                clearSuggestions()   // 打完標點就收起來
            } else {
                showAssociations(after: s)
            }
        }
    }

    // MARK: - 英文滑行輸入

    private func loadGlideWords() {
        guard !Self.lowLoad, glide == nil, !glideLoading, let url = Self.resource("glide_words", "txt") else { return }
        glideLoading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let decoder = (try? String(contentsOf: url, encoding: .utf8)).map { GlideDecoder(text: $0) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.glideLoading = false
                // 載好時鍵盤已經收起來：不要塞回去，不然這個畫面會一直佔著字表，也不會再被清掉
                guard !self.isLight else { return }
                self.glide = decoder
            }
        }
    }

    private func glideTyped(path: [CGPoint], centers: [Character: CGPoint], keyWidth: CGFloat) {
        guard let decoder = glide else {
            loadGlideWords()
            toast("英文字表還在載入，等一下再試")
            return
        }
        let words = decoder.decode(path: path, centers: centers, keyWidth: keyWidth)
        guard !words.isEmpty else {
            toast("沒認出來，再滑一次看看")
            return
        }
        let shaped = words.map { w -> String in
            switch shift {
            case .locked: return w.uppercased()
            case .on: return w.prefix(1).uppercased() + w.dropFirst()
            case .off: return w
            }
        }
        // 前面是字的話先補一個空白
        let before = editorText ?? textDocumentProxy.documentContextBeforeInput ?? ""
        let needSpace = before.last.map { !$0.isWhitespace && !"([{\"'".contains($0) } ?? false
        output((needSpace ? " " : "") + shaped[0])
        if shift == .on {
            shift = .off
            rebuildKeys()
        }
        guard editorText == nil else { return }
        lastGlide = shaped[0]
        suggestions = shaped
        suggestionSource = .glide
        refreshTopBar()
    }

    /// rawPinyin：拼音照打的字母送出（拼音打到一半按換行鍵，像三星鍵盤）
    /// 回傳組字區是不是空了。字典還沒載好時什麼都不送、也不清，回傳 false
    @discardableResult
    private func commitAll(rawPinyin: Bool = false) -> Bool {
        guard isComposing else { return true }
        // 已經換了輸入框：上一欄的先收起來。這一下本來是要送上一欄的，到此為止，也不能送剛放回來的
        guard sameField() == .same else { refreshTopBar(); return false }
        let ready = pinyinBuffer.isEmpty ? engine != nil || !kanaBuffer.isEmpty : rawPinyin || pinyinEngine != nil
        if !ready {
            dictionaryNotReady()
            return false
        }
        var text = ""
        if !pinyinBuffer.isEmpty {
            // 拼音：送出整句；第一個候選沒蓋到的後面接著查，查不到、沒打完的照打的字母送出
            text = (rawPinyin ? nil : pinyinSentence()) ?? pinyinBuffer.replacingOccurrences(of: "'", with: "")
            pinyinBuffer = ""
            candidateOriginals = []
        } else if !kanaBuffer.isEmpty {
            text = Romaji.finalize(kanaBuffer)
            kanaBuffer = ""
        } else {
            _ = nextCandidateGeneration()
            onCandidateQueue {}
            text = zhuyin.commitAll(context: noteWhereTyping())
            if let sound = zhuyin.missing {
                candidates = zhuyin.candidates
                refreshTopBar()
                toldMissing(sound)
                return false
            }
            candidates = []
        }
        candidates = []
        closeCandidatePanel()
        output(text)
        refreshTopBar()
        refreshReturnTitle()
        return true
    }

    private func dictionaryNotReady() { toast("\(dictionaryFailures > 2 ? "字典打不開，還在試" : "字典還在準備")，打的先留著，等一下再按") }
    private func toldMissing(_ sound: String) { toast("「\(sound)」沒有這個字，改一下再送（打的都還在）") }

    private func pinyinSentence() -> String? {
        guard let p = pinyinEngine, let top = candidates.first else { return nil }
        return p.sentence(pinyinBuffer, first: top, convert: simplify)
    }

    /// 要先送出才能做別的事（換鍵盤、開面板）：送不出去就先收好，在同一欄切回這個鍵盤再打字時自己放回來
    private func commitOrPark() { if !commitAll() { park(staying: true) } }

    private func showAssociations(after text: String) {
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let context = before.hasSuffix(text) ? before : before + text
        if settings.associations, editorText == nil, mode == .zhuyin || mode == .handwriting, let engine = engine {
            suggestions = WaitTrace.part("算聯想") { engine.associations(after: context) }
        } else if settings.associations, editorText == nil, mode == .pinyin, let p = pinyinEngine {
            // 拼音：用繁體原文查，結果再轉簡體
            var seen = Set<String>()
            suggestions = p.engine.associations(after: text).map { simplify($0) }.filter { seen.insert($0).inserted }
        } else {
            suggestions = []
        }
        // 中文模式：選字那排最前面放標點，看起來是問句就把「？」排第一個
        if editorText == nil, mode == .zhuyin || mode == .handwriting || mode == .pinyin {
            let punctuation = PunctuationSuggestions.after(context)
            // 先露出兩個聯想詞，再放其餘標點，避免四個符號擋住所有詞。
            let emoji = WaitTrace.part("找表情") { emojiSearch?.suggest(after: context) ?? EmojiSuggestions.after(context) }
            suggestions = Array(punctuation.prefix(1)) + Array(suggestions.prefix(2)) + emoji +
                Array(punctuation.dropFirst()) + Array(suggestions.dropFirst(2))
        }
        suggestionSource = .association
        refreshTopBar()
    }

    private func clearSuggestions(refresh: Bool = true) {
        guard !suggestions.isEmpty else { return }
        suggestions = []
        if refresh { refreshTopBar() }
    }

    private func refreshTopBar() {
        guard topBar != nil else { return }
        WaitTrace.part("更新選字列") { updateTopBar() }
    }

    private func updateTopBar() {
        updateCatSoon()
        folderNameBox.isHidden = !(namingFolder || editingClipBox || searchingClip || searchingEmoji)
        if searchingClip {
            clipResults = searchClipboard(editorText ?? "")
            folderNameBox.updateSearch(text: editorText ?? "", composing: isComposing ? compositionText : "", style: style)
        }
        if searchingEmoji {
            emojiResults = emojiSearch?.search(editorText ?? "") ?? []
            folderNameBox.updateSearch(text: editorText ?? "", composing: isComposing ? compositionText : "", style: style,
                                       title: "🔍 搜尋表情 · 找到的會列在下面，點一下打出去",
                                       placeholder: "打中文，例如：蛋糕、愛心、下雨 ▏", label: "搜尋表情符號，用下方鍵盤輸入")
        }
        if namingFolder {
            folderNameBox.update(name: editorText ?? "", renaming: renamingCategory != nil, style: style)
        } else if editingClipBox {
            folderNameBox.updateClip(text: editorText ?? "", cursor: editorCursor,
                                     composing: isComposing ? compositionText : "", style: style)
        }
        topBar.pasteKey = pasteKey
        topBar.scriptTitle = mode == .pinyin && editorResult == nil ? (settings.pinyinSimplified ? "簡" : "繁") : nil
        if let q = quick {
            let name = Translator.targets.first { $0.code == settings.translateTarget }?.name ?? "英文"
            let from = Translator.targets.first { $0.code == settings.translateSource }?.name ?? "自動"
            topBar.show(.editor(prompt: translating ? "翻譯中…" : "已翻成\(name)・原文：", text: q.original, extra: "→\(name)",
                                confirm: "還原", source: "從：\(from)"))
        } else if let r = editorResult {
            topBar.show(.candidates(composition: r.title, items: r.items + ["✏️ 修改"], trailing: .close))
        } else if isComposing {
            // 用編輯框時，前面也顯示已經打好的字
            let prefix = editingClipBox ? "" : (editorText.map { editorLabel(editorPurpose) + editorDisplay($0) + " ｜ " } ?? "")
            topBar.show(.candidates(composition: prefix + compositionText, items: candidates.map { $0.text },
                                    trailing: .expand))
        } else if namingFolder && suggestions.isEmpty {
            topBar.show(.candidates(composition: "用下方鍵盤輸入名稱，再按建立", items: [], trailing: .expand))
        } else if searchingEmoji {
            let q = editorText ?? ""
            let title = emojiSearch == nil ? "表情資料還在載入，等一下再試" :
                (q.isEmpty ? "打想找的東西，例如：貓、生日、好累" : (emojiResults.isEmpty ? "找不到，換個說法試試" : "找到 " + String(emojiResults.count) + " 個，點一下打出去"))
            topBar.show(.candidates(composition: title, items: emojiResults, trailing: .close))
        } else if searchingClip {
            let q = editorText ?? ""
            let title = q.isEmpty ? "打關鍵字就會開始找（最近的在前面）" : (clipResults.isEmpty ? "找不到，換個字試試" : "找到 " + String(clipResults.count) + " 筆，點一下貼上")
            topBar.show(.candidates(composition: title, items: clipResults.map { clipPreview($0.text) }, trailing: .close))
        } else if editingClipBox && suggestions.isEmpty {
            topBar.show(.candidates(composition: "用下方鍵盤修改，改好按上面的「儲存」", items: [], trailing: .expand))
        } else if let text = editorText, suggestions.isEmpty || suggestionSource == .association {
            switch editorPurpose {
            case .emoticon:
                topBar.show(.editor(prompt: "新增表符：", text: text, extra: "(•ᴗ•)", confirm: "儲存", source: "📋 貼上"))
            case .symbol:
                topBar.show(.editor(prompt: "新增符號：", text: text, extra: "※", confirm: "儲存", source: "📋 貼上"))
            case .shortcutPhrase:
                // 很長的地址、自我介紹：先在別的地方複製，再按「📋 貼上」
                topBar.show(.editor(prompt: editorLabel(editorPurpose), text: editorDisplay(text), extra: "", confirm: editorConfirmTitle(editorPurpose), source: "📋 貼上"))
            case .translate:
                let name = Translator.targets.first { $0.code == settings.translateTarget }?.name ?? "英文"
                let from = Translator.targets.first { $0.code == settings.translateSource }?.name ?? "自動"
                topBar.show(.editor(prompt: translating ? "翻譯中…" : "翻譯：", text: text, extra: "→\(name)",
                                    confirm: "翻譯", source: "從：\(from)"))
            default:
                topBar.show(.editor(prompt: editorLabel(editorPurpose), text: editorDisplay(text), extra: "", confirm: editorConfirmTitle(editorPurpose)))
            }
        } else if !suggestions.isEmpty {
            topBar.show(.candidates(composition: "", items: suggestions, trailing: .close))
        } else {
            topBar.show(.toolbar)
        }
    }

    private func toggleCandidatePanel() {
        if candidatePanel != nil {
            closeCandidatePanel()
            return
        }
        let p = CandidatePanelView(style: style)
        p.onPress = { [weak self] i in self?.pressed(i) }
        p.onSelect = { [weak self] i, down in
            self?.tapCandidate(i, down)
        }
        p.onBack = { [weak self] in self?.closeCandidatePanel() }
        p.onBackspace = { [weak self] in self?.backspace() }
        p.radicalOf = { [weak self] c in self?.radicals[c] }
        p.setCandidates(candidates.map { $0.text })
        p.frame = contentView.bounds
        // 不透明的底，而且先把後面的按鍵藏起來，候選字才不會跟按鍵疊在一起看不清楚
        contentView.addSubview(p)
        candidatePanel = p
        grid.isHidden = true
        handwritingView?.isHidden = true
    }

    private func closeCandidatePanel() {
        guard let p = candidatePanel else { return }
        p.removeFromSuperview()
        candidatePanel = nil
        // 按鍵恢復（有開別的面板就維持藏著）
        let showHandwriting = mode == .handwriting && layer == .letters
        if panelView == nil {
            grid.isHidden = showHandwriting
            handwritingView?.isHidden = !showHandwriting
        }
    }

    // MARK: - 工具列與面板

    private func toolbarTapped(_ item: ToolbarItem) {
        feedback()
        finishHangul()
        switch item {
        case .clipboard: togglePanel(.clipboard)
        case .emoji: togglePanel(.emoji)
        case .kaomoji: togglePanel(.kaomoji)
        case .stickers: togglePanel(.stickers)
        case .symbols: togglePanel(.symbols)
        case .voice:
            // 鍵盤裡不能跳系統的提示框（會閃退），改成畫在鍵盤上的說明卡
            showNotice(title: "語音輸入", message: "直接說話輸入：點鍵盤右下方的系統 🎙。若沒有麥克風，請到 iPhone 設定 → 一般 → 鍵盤 → 啟用聽寫；必要時長按 🌐 切到 Apple 鍵盤。\n\n也可打開桌面的「糯糯鍵盤」App → 語音轉文字，辨識後檢查並複製回來貼上。iPhone 不允許第三方鍵盤直接錄音。")
        case .settings: togglePanel(.settings)
        case .translate:
            if let text = fieldText(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isComposing {
                startQuickTranslate(text)
            } else {
                beginEditor(.translate)
            }
        case .fancy: beginEditor(.fancy)
        case .handwriting:
            closePanel()
            if mode == .handwriting {
                switchMode()
            } else {
                if !settings.enabledModes.contains(.handwriting) {
                    settings.enabledModes = settings.enabledModes + [.handwriting]
                }
                commitOrPark()
                mode = .handwriting
                settings.lastMode = mode
                layer = .letters
                rebuildKeys()
            }
        case .dismiss:
            commitAll()
            dismissKeyboard()
        }
    }

    private func togglePanel(_ kind: PanelKind) {
        if panel == kind { closePanel() } else { openPanel(kind) }
    }

    private func openPanel(_ kind: PanelKind) { WaitTrace.part("開面板 \(kind.rawValue)") { showPanel(kind) } }

    private func showPanel(_ kind: PanelKind) {
        CrashTrail.mark("打開面板 \(kind.rawValue)")
        commitOrPark()
        finishHangul()
        closePanel()
        panel = kind
        let v: UIView
        switch kind {
        case .emoji, .kaomoji, .symbols, .stickers:
            let panelKind: EmojiPanelView.Kind = kind == .emoji ? .emoji : kind == .kaomoji ? .kaomoji : kind == .stickers ? .stickers : .symbols
            let p = EmojiPanelView(kind: panelKind, store: emoStore, style: style)
            p.onInsert = { [weak self] s in
                self?.feedback()
                self?.output(s)
            }
            p.onCopySticker = { [weak self] url, size in self?.copySticker(url, size: size) }
            p.onAdd = { [weak self, weak p] option in
                self?.stickerFolderForAdd = p?.currentFolder
                self?.addEmoticon(option)
            }
            p.onMessage = { [weak self] text in self?.toast(text) }
            p.onSearch = { [weak self] in self?.beginEditor(.emojiSearch) }
            p.onEditFolder = { [weak self] name in
                guard let self = self else { return }
                self.renamingCategory = name
                self.beginEditor(.clipboardCategory)
                self.namingStickerFolder = true
                self.editorText = name ?? ""
                self.refreshTopBar()
            }
            p.onBack = { [weak self] in self?.closePanel() }
            p.onBackspace = { [weak self] in self?.deleteOutput() }
            v = p
        case .clipboard:
            captureClipboard()
            let p = ClipboardPanelView(store: clipStore, hasFullAccess: hasFullAccess, style: style)
            p.onInsert = { [weak self] s in
                self?.feedback()
                self?.output(s)
            }
            p.onTransfer = { [weak self] in
                guard let self = self else { return }
                guard self.hasFullAccess else { self.toast("請先開啟允許完整取用，再使用剪貼簿搬家"); return }
                self.clipboardTransfer.show()
            }
            p.onError = { [weak self] message in self?.toast(message) }
            p.autoRecord = settings.clipboardHistoryEnabled
            p.onToggleAuto = { [weak self, weak p] on in
                guard let self = self else { return }
                guard self.hasFullAccess || !on else {
                    p?.autoRecord = false
                    self.toast("要先開啟「允許完整取用」")
                    return
                }
                self.settings.clipboardHistoryEnabled = on
                // 打開時把現在剪貼簿的那則當成已看過，只記之後複製的
                if on { self.settings.lastPasteboardChange = UIPasteboard.general.changeCount }
                self.toast(on ? "自動記錄已開：之後複製的文字會自己存進來" : "自動記錄已關")
            }
            p.onEditCategory = { [weak self] name in
                guard let self = self else { return }
                self.renamingCategory = name
                self.beginEditor(.clipboardCategory)
                self.namingStickerFolder = false
                self.editorText = name ?? ""
                self.refreshTopBar()
            }
            p.onEdit = { [weak self] item in
                guard let self = self else { return }
                self.editingClipID = item.id
                self.beginEditor(.clipboardItem)
                self.editorText = item.text
                self.editorCursor = item.text.count   // 游標先放最後，按住空白鍵左右滑可以移動
                self.toast("按住空白鍵左右滑，移到要改的地方")
                self.refreshTopBar()
            }
            p.onAddCurrent = { [weak self] in self?.addCurrentClipboard() }
            p.onSearch = { [weak self] in self?.beginEditor(.clipboardSearch) }
            p.onBack = { [weak self] in self?.closePanel() }
            p.onBackspace = { [weak self] in self?.deleteOutput() }
            v = p
        case .settings:
            shortcutStore.load()
            let p = SettingsPanelView(settings: settings, hasFullAccess: hasFullAccess, style: style, shortcuts: shortcutStore)
            p.onAddShortcut = { [weak self] in self?.beginEditor(.shortcutPhrase) }
            p.onChange = { [weak self] in self?.settingsChanged() }
            p.onPasteBackground = { [weak self] in self?.pasteBackground() }
            p.onClearBackground = { [weak self] in self?.clearBackground() }
            p.onAdjustPhoto = { [weak self] in self?.startPhotoAdjust() }
            p.onLiveSize = { [weak self] in self?.startSizeAdjust() }
            p.onPasteFont = { [weak self] in self?.pasteFont() }
            p.onDownloadFont = { [weak self] id in self?.downloadFont(id) }
            p.onDownloadTheme = { [weak self] id in self?.downloadTheme(id) }
            p.onPasteSpaceImage = { [weak self] in self?.pasteSpaceImage() }
            p.onPasteSpaceEmoji = { [weak self] in self?.pasteSpaceEmoji() }
            p.onCopyTypingLog = { [weak self] in
                guard let self = self else { return }
                guard self.hasFullAccess else { self.toast("要先開啟「允許完整取用」才能複製"); return }
                let head = "糯糯鍵盤 v\(ReleaseChecker.currentVersion) iPhone 打字紀錄\n"
                UIPasteboard.general.string = head + self.zhuyin.log.joined(separator: "\n")
                self.toast("已複製 \(self.zhuyin.log.count) 筆紀錄，貼給開發的人")
            }
            p.onStartLayoutDiagnostics = { [weak self] in
                guard let self = self else { return }
                self.layoutDiagnostics.start { [weak self] in self?.layoutDiagnosticSnapshot() ?? "controller released" }
                self.closePanel()
                self.toast("版面診斷已開始，請切換 App 重現問題")
            }
            p.onCopyLayoutDiagnostics = { [weak self] in
                guard let self = self else { return }
                guard self.hasFullAccess else { self.toast("要先開啟「允許完整取用」才能複製"); return }
                guard let report = self.layoutDiagnostics.report() else {
                    self.toast("請先開始版面診斷，再重現問題")
                    return
                }
                UIPasteboard.general.setItems([["public.utf8-plain-text": report]],
                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
                self.settings.lastPasteboardChange = UIPasteboard.general.changeCount
                self.toast("已複製版面紀錄，請在 5 分鐘內貼出")
            }
            p.onStopLayoutDiagnostics = { [weak self] in
                self?.layoutDiagnostics.stop()
                self?.toast("版面診斷已停止，仍可複製本次紀錄")
            }
            p.onShowLearning = { [weak self] in
                guard let self = self else { return }
                guard let model = self.engine?.userModel else { self.toast("字典還在載入，等一下再看"); return }
                let s = model.summary()
                if let problem = s.problem {
                    self.toast("⚠️ 選字記憶存不進去：\(problem)")
                } else if s.count == 0 {
                    self.toast("還沒記住任何字：選過的字詞會記在這支手機上")
                } else {
                    self.toast("已記住 \(s.count) 個字詞\n最近：\(s.recent.joined(separator: "、"))")
                }
            }
            p.onCopyCrashReport = { [weak self] in
                guard let self = self else { return }
                guard self.hasFullAccess else { self.toast("要先開啟「允許完整取用」才能複製"); return }
                guard let report = CrashTrail.lastReport else { self.toast("還沒有當掉紀錄"); return }
                UIPasteboard.general.string = "糯糯鍵盤 v\(ReleaseChecker.currentVersion) iPhone 當掉紀錄\n" + report
                self.settings.lastPasteboardChange = UIPasteboard.general.changeCount
                self.toast("已複製當掉紀錄，貼給開發的人")
            }
            p.onRestoreBlocked = { [weak self] in
                guard let self = self else { return }
                guard let engine = self.engine else { self.toast("字典還在載入，等一下再試"); return }
                let list = engine.blockedPhrases
                guard !list.isEmpty else { self.toast("沒有移除過的詞（長按候選字可以移除不要的詞）"); return }
                for word in list { engine.unblock(phrase: word) }
                self.toast("已找回 \(list.count) 個詞：\(list.prefix(8).joined(separator: "、"))")
            }
            p.onResetLearning = { [weak self] in
                self?.engine?.resetLearning()
                self?.toast("已清除選字學習紀錄")
            }
            p.onBack = { [weak self] in self?.closePanel() }
            v = p
        }
        // 面板墊一層半透明的底，放背景照片時字和按鈕才看得清楚（設定的字多，墊厚一點）
        let strong: CGFloat = kind == .settings ? 0.82 : 0.6
        v.backgroundColor = style.theme.isDark ? UIColor.black.withAlphaComponent(strong - 0.2) : UIColor.white.withAlphaComponent(strong)
        v.frame = contentView.bounds
        contentView.addSubview(v)
        panelView = v
        grid.isHidden = true
        handwritingView?.isHidden = true
    }

    private func closePanel() {
        panelView?.removeFromSuperview()
        panelView = nil
        panel = nil
        let showHandwriting = mode == .handwriting && layer == .letters
        grid.isHidden = showHandwriting
        handwritingView?.isHidden = !showHandwriting
    }

    private func settingsChanged() {
        loadBackground()   // 可能在設定裡換了照片
        prepareKeySound()
        // 換了按鍵音：播一下讓你聽聽看
        if settings.keySoundStyle != lastSoundStyle {
            lastSoundStyle = settings.keySoundStyle
            prepareKeySound()
            if settings.keySound && hasFullAccess { playKeySound() }
        }
        engine?.fuzzy = fuzzyOptions
        refreshCat()
        topBar.candidateFontSize = CGFloat(CandidateBarMetrics.fontSize(barHeight: settings.candidateBarHeight))
        clipStore.limit = settings.clipLimit
        updateHeight()
        view.setNeedsLayout()
        let modes = settings.enabledModes
        if !modes.contains(mode) {
            mode = modes[0]
            settings.lastMode = mode
            layer = .letters
        }
        applyStyle()
        rebuildKeys()
    }

    // MARK: - 剪貼簿

    /// 剛複製了文字：選字列先放一個「📋 貼上」，點了才真的讀剪貼簿（只看有沒有文字、不先讀內容，不會跳「已貼上」提示）
    private func offerPaste() {
        guard hasFullAccess, editorText == nil, !isComposing, suggestions.isEmpty else { return }
        let key = "pasteOfferedCount"
        let known = UserDefaults.standard.integer(forKey: key)
        Boards.ask("剛複製的 \(screenID)", shared: true, { () -> Int? in
            let pb = UIPasteboard.general, count = pb.changeCount
            return count != known && pb.hasStrings && ClipboardPrivacy.mayRecord(types: pb.types) ? count : nil
        }) { [weak self] count in
            // 等回答的時候可能已經開始打字了
            guard let self = self, let count, self.viewIsShowing, self.editorText == nil, !self.isComposing, self.suggestions.isEmpty else { return }
            UserDefaults.standard.set(count, forKey: key)
            self.suggestions = ["📋 貼上剛複製的"]
            self.suggestionSource = .paste
            self.refreshTopBar()
        }
    }

    /// 剪貼簿現在有沒有文字、是什麼時候複製的。只在剪貼簿換了內容時才問一次，不會每打一個字都去問
    private var pasteChange = -1
    private var pasteHasText = false
    /// 複製或上次貼上之後十分鐘內，打字時也看得到；再久就只留在工具列，不佔候選字的位置
    private static let pasteFreshFor: TimeInterval = 600

    private func checkPasteKey() {
        guard hasFullAccess, settings.showPasteKey else { return }
        let known = pasteChange
        Boards.ask("貼上鍵 \(screenID)", shared: true, { () -> (count: Int, hasText: Bool)? in
            let count = UIPasteboard.general.changeCount
            return count == known ? nil : (count, UIPasteboard.general.hasStrings)
        }) { [weak self] now in
            guard let self = self, let now else { return }
            self.pasteChange = now.count
            self.pasteHasText = now.hasText
            let d = UserDefaults.standard
            if d.integer(forKey: "pasteSeenCount") != now.count {
                d.set(now.count, forKey: "pasteSeenCount")
                d.set(Date(), forKey: "pasteSeenAt")
            }
            if self.viewIsShowing { self.refreshTopBar() }
        }
    }

    /// 鍵盤剛打出來、還沒放東西進去的那組符號。換畫面（切 App 再回來）也要記得，所以放在 static。
    /// 連同輸入框的編號和前後 20 個字一起比對，只放在記憶體、10 分鐘後就不用
    private static var lastPair: PairPaste?
    /// 正在確認位置、還沒貼出去的那一次
    private var pastePending: Int?
    private var pendingPair: PairPaste?
    private var pasteCount = 0

    /// 取消時連那組符號的紀錄也清掉：游標可能已經移進去、只是系統還沒說，再按一次不能又移一次
    @discardableResult
    private func dropPendingPaste() -> Bool {
        guard pastePending != nil else { return false }
        pastePending = nil
        // 紀錄是所有畫面共用的：只清自己這次要貼的那組，不要動到別的畫面剛打的
        if Self.lastPair == pendingPair { Self.lastPair = nil }
        pendingPair = nil
        return true
    }

    /// 貼上還在確認位置，又按了別的鍵、從工具列送了字、換了輸入框：以新的為準，這次不貼
    private func cancelPendingPaste() {
        guard dropPendingPaste() else { return }
        toast("剛才還沒貼上，要貼請再按一次")
    }

    private var pasteKey: TopBarView.PasteKey {
        // 已經放了「📋 貼上剛複製的」、或正在看翻譯結果：不用再多一顆
        guard hasFullAccess, settings.showPasteKey, pasteHasText, editorResult == nil,
              suggestions.isEmpty || suggestionSource != .paste else { return .none }
        let at = UserDefaults.standard.object(forKey: "pasteSeenAt") as? Date ?? .distantPast
        return abs(at.timeIntervalSinceNow) < Self.pasteFreshFor ? .always : .toolbarOnly
    }

    /// 把剪貼簿的文字貼在游標的位置。還沒選的字先送出，貼上的才會接在後面
    private func pasteHere() {
        guard pastePending == nil else { return }   // 上一次還在確認位置（最多 0.25 秒）：連按兩下只貼一次
        guard let s = UIPasteboard.general.string, !s.isEmpty else {
            pasteHasText = false
            clearSuggestions()
            toast("剪貼簿裡沒有文字")
            return
        }
        // 正在組的字先送出（送出後就不是空的符號了）
        guard commitAll() else { return }
        finishHangul()
        lastAutocorrect = nil
        clearSuggestions(refresh: false)
        let proxy = textDocumentProxy
        if editorText == nil, let pair = Self.lastPair, let document = documentID {
            // 剛打的空符號，游標滑到外面了：退回裡面再貼。只移游標、不刪字，最壞也只是貼在外面
            let back = pair.stepsBack(document: document, before: proxy.documentContextBeforeInput ?? "",
                                      after: proxy.documentContextAfterInput ?? "", selected: proxy.selectedText)
            if back > 0 {
                proxy.adjustTextPosition(byCharacterOffset: -back)
                pasteCount += 1
                pastePending = pasteCount
                pendingPair = pair
                pasteInside(pair, s, token: pasteCount, tries: 8)
                return
            }
        }
        finishPaste(s)
    }

    private func finishPaste(_ s: String) {
        output(s)
        UserDefaults.standard.set(Date(), forKey: "pasteSeenAt")
        refreshTopBar()
    }

    /// 游標已經往符號裡面移了一次：系統晚一點才會回報新的位置，確認真的在裡面才貼（最多等約 0.25 秒）。
    /// 一直確認不了就不貼也不再移，請人再按一次；那時就照游標的位置貼
    private func pasteInside(_ pair: PairPaste, _ s: String, token: Int, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            // 取消了、或已經是下一次的貼上：這筆不能再動任何東西
            guard let self = self, self.pastePending == token else { return }
            guard self.viewIsShowing else { self.dropPendingPaste(); return }
            guard let document = self.documentID else { self.cancelPendingPaste(); return }   // 不知道是哪個輸入框：不貼
            let proxy = self.textDocumentProxy
            let untouched = self.editorText == nil && Self.lastPair == pair   // 等的時候沒有再打字
            if untouched, pair.isInside(document: document, before: proxy.documentContextBeforeInput,
                             after: proxy.documentContextAfterInput, selected: proxy.selectedText) {
                self.pastePending = nil
                self.pendingPair = nil
                self.finishPaste(s)
            } else if untouched, tries > 1, document == pair.document {
                self.pasteInside(pair, s, token: token, tries: tries - 1)
            } else {
                self.dropPendingPaste()
                CrashTrail.mark("貼上：確認不了游標位置")
                self.toast("不確定游標的位置，還沒貼\n再按一次就貼在游標這裡")
            }
        }
    }

    private func captureClipboard() {
        guard hasFullAccess, settings.clipboardHistoryEnabled else { return }
        let known = settings.lastPasteboardChange, place = Boards.place
        // 等回答的時候，使用者可能關掉了紀錄、收回權限、換了一欄，或是鍵盤自己剛寫了東西進去：都不算
        let stillWanted = { [weak self] () -> Bool in
            guard let self = self else { return false }
            return self.viewIsShowing && self.hasFullAccess && self.settings.clipboardHistoryEnabled
                && self.settings.lastPasteboardChange == known && Boards.place == place
        }
        // 先只問有沒有新的、可不可以記；回到主執行緒確認過，才去讀內容
        Boards.ask("剪貼簿紀錄 \(screenID)", shared: true, { () -> (count: Int, readable: Bool)? in
            let pb = UIPasteboard.general, count = pb.changeCount
            guard count != known, KeyboardSettings.shared.clipboardHistoryEnabled else { return nil }
            let readable = ClipboardPrivacy.mayRecord(types: pb.types) && pb.hasStrings
            return pb.changeCount == count ? (count, readable) : nil
        }) { [weak self] found in
            guard let self = self, let found, stillWanted() else { return }
            guard found.readable else { self.settings.lastPasteboardChange = found.count; return }
            Boards.ask("剪貼簿內容 \(self.screenID)", shared: true, { () -> (text: String?, same: Bool) in
                let pb = UIPasteboard.general
                // 每問一次系統都可能等很久：真的要讀內容的前一刻，再確認鍵盤還開著、同一欄、沒關掉紀錄、還是同一份
                Boards.beforeReading?()
                guard Boards.stillOpen, Boards.place == place, KeyboardSettings.shared.clipboardHistoryEnabled, pb.changeCount == found.count else { return (nil, false) }
                let text = pb.string
                if text != nil { DispatchQueue.main.async { Boards.contentReads += 1 } }
                // 讀到一半換了內容：這份可能和剛剛檢查的不是同一個，不要（下一秒會再看）
                return (text, pb.changeCount == found.count)
            }) { [weak self] read in
                guard let self = self, read.same, stillWanted() else { return }
                self.settings.lastPasteboardChange = found.count
                if let text = read.text, self.clipStore.add(text) { (self.panelView as? ClipboardPanelView)?.reload() }
            }
        }
    }

    private func addCurrentClipboard() {
        guard hasFullAccess else {
            toast("要先開啟「允許完整取用」")
            return
        }
        let pb = UIPasteboard.general, count = pb.changeCount
        guard ClipboardPrivacy.mayRecord(types: pb.types) else {
            toast("已略過標示為敏感或暫存的剪貼簿內容")
            return
        }
        // 檢查完才換了內容的話，那份沒檢查過，不存
        guard pb.changeCount == count, let s = pb.string, pb.changeCount == count, clipStore.add(s) else {
            toast("剪貼簿裡沒有文字")
            return
        }
        (panelView as? ClipboardPanelView)?.reload()
    }

    // MARK: - 編輯框（新增表符、翻譯）

    private func beginEditor(_ purpose: EditorPurpose) {
        commitOrPark()
        finishHangul()
        clearSuggestions(refresh: false)
        editorReturnPanel = purpose == .emoticon || purpose == .symbol || purpose == .shortcutPhrase || purpose == .clipboardCategory ? panel : nil
        closePanel()
        if purpose != .translate && mode == .handwriting {
            mode = settings.enabledModes.first { $0 != .handwriting } ?? .zhuyin
        }
        layer = .letters
        editorPurpose = purpose
        editorText = ""
        editorResult = nil
        rebuildKeys()
        refreshTopBar()
        switch purpose {
        case .emoticon: toast("用鍵盤打字，或按 (•ᴗ•) 挑顏文字零件")
        case .symbol: toast("打想加的符號，空白隔開可以一次加好幾個")
        case .translate: toast("先打要翻譯的話，按「→語言」換目標語言")
        case .fancy: toast("打想變花樣的字（英文樣式最多），再按「變花樣」")
        case .shortcutPhrase: toast("打常用的整段話，或先複製好再按「📋 貼上」")
        case .shortcutCode: toast("再打縮寫")
        case .clipboardCategory: break
        case .clipboardItem: toast("改完按儲存。按取消會留下原本的文字")
        case .clipboardSearch, .emojiSearch: break
        }
    }

    private func editorExtraTapped() {
        switch editorPurpose {
        case .emoticon:
            togglePanel(.kaomoji)
        case .symbol:
            togglePanel(.symbols)
        case .translate:
            let targets = Translator.targets
            let i = targets.firstIndex { $0.code == settings.translateTarget } ?? 0
            settings.translateTarget = targets[(i + 1) % targets.count].code
            refreshTopBar()
        default:
            break
        }
    }

    private func confirmEditor() {
        guard commitAll() else { return }
        guard let text = editorText else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch editorPurpose {
        case .clipboardCategory where namingStickerFolder:
            do {
                let isNew = renamingCategory == nil
                let name = try renamingCategory.map { try emoStore.renameStickerFolder($0, to: trimmed) } ?? emoStore.addStickerFolder(trimmed)
                endEditor(); openPanel(.stickers)
                (panelView as? EmojiPanelView)?.selectFolder(name)
                toast(isNew ? "已新增分類「\(name)」：按住貼圖再點一下，就能放進來" : "已改名為「\(name)」")
            } catch { toast(error.localizedDescription) }
        case .clipboardCategory:
            do {
                if let old = renamingCategory { try clipStore.renameCategory(old, to: trimmed) }
                else { try clipStore.addCategory(trimmed) }
                endEditor(); openPanel(.clipboard)
                (panelView as? ClipboardPanelView)?.selectCategory(trimmed)
            } catch { toast(error.localizedDescription) }
        case .clipboardSearch:
            endEditor()
            openPanel(.clipboard)
        case .emojiSearch:
            endEditor()
            openPanel(.emoji)
        case .clipboardItem:
            if let id = editingClipID, !trimmed.isEmpty {
                clipStore.updateText(id, text)
            }
            endEditor()
        case .emoticon:
            if !trimmed.isEmpty {
                // 貼了好幾行：每一行各自變成一個表符
                let n = addEmoticonLines(text)
                toast(n > 1 ? "已加入 \(n) 個表符" : "已加入我的表符")
            }
            let back = editorReturnPanel
            endEditor()
            if let p = back { openPanel(p) }
        case .symbol:
            let n = emoStore.addSymbols(trimmed)
            if n > 0 { toast("已加入 \(n) 個符號到「我的」") }
            let back = editorReturnPanel
            endEditor()
            if let p = back { openPanel(p) }
        case .fancy:
            guard !trimmed.isEmpty else {
                toast("先打想變花樣的字")
                return
            }
            editorResult = ("點一個樣式送出（可以左右滑）", FancyText.variants(trimmed))
            refreshTopBar()
            refreshReturnTitle()
        case .shortcutPhrase:
            guard !trimmed.isEmpty else {
                toast("先打片語內容")
                return
            }
            pendingPhrase = text
            editorPurpose = .shortcutCode
            editorText = ""
            refreshTopBar()
            refreshReturnTitle()
            toast("再打縮寫，例如「地址」或「addr」")
        case .shortcutCode:
            guard !trimmed.isEmpty else {
                toast("先打縮寫")
                return
            }
            shortcutStore.add(code: trimmed, phrase: pendingPhrase)
            pendingPhrase = ""
            toast("好了！打「\(trimmed)」就會出現這段話")
            let back = editorReturnPanel
            endEditor()
            if let p = back { openPanel(p) }
        case .translate:
            guard !trimmed.isEmpty else {
                toast("先打要翻譯的話")
                return
            }
            guard !translating else { return }
            translating = true
            refreshTopBar()
            Translator.translate(trimmed, from: settings.translateSource, to: settings.translateTarget, allowOnline: settings.allowOnlineTranslation) { [weak self] result in
                guard let self = self, self.editorText != nil else { return }
                self.translating = false
                switch result {
                case .success(let translated):
                    self.editorResult = ("點翻譯結果送出 ・ 原文：\(trimmed)", [translated])
                case .failure(.message(let message)):
                    self.toast(message)
                }
                self.refreshTopBar()
                self.refreshReturnTitle()
            }
        }
    }

    // MARK: - 快速翻譯

    /// 輸入框裡全部的字（系統只給游標前後一段，很長的文章可能不完整）
    private func fieldText() -> String? {
        guard editorText == nil else { return nil }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        let after = textDocumentProxy.documentContextAfterInput ?? ""
        let all = before + after
        return all.isEmpty ? nil : all
    }

    /// 把輸入框的字整段換掉：游標移到最後，刪掉全部，再打上新的
    private func replaceField(with text: String) {
        let after = textDocumentProxy.documentContextAfterInput ?? ""
        if !after.isEmpty { textDocumentProxy.adjustTextPosition(byCharacterOffset: after.count) }
        var guardCount = 0
        while let before = textDocumentProxy.documentContextBeforeInput, !before.isEmpty, guardCount < 5000 {
            for _ in 0..<before.count { deleteDirectly() }
            guardCount += before.count
        }
        insertDirectly(text)
    }

    private func startQuickTranslate(_ text: String) {
        closePanel()
        quick = (text, text)
        runQuickTranslate(text)
    }

    private func runQuickTranslate(_ original: String) {
        guard !translating else { return }
        translating = true
        refreshTopBar()
        Translator.translate(original, from: settings.translateSource, to: settings.translateTarget, allowOnline: settings.allowOnlineTranslation) { [weak self] result in
            guard let self = self else { return }
            self.translating = false
            guard self.quick?.original == original else { self.refreshTopBar(); return }
            switch result {
            case .success(let translated):
                self.replaceField(with: translated)
                self.quick = (original, translated)
            case .failure(.message(let message)):
                self.toast(message)
                self.quick = nil
            }
            self.refreshTopBar()
        }
    }

    private func restoreQuickTranslate() {
        guard let q = quick else { return }
        replaceField(with: q.original)
        quick = nil
        refreshTopBar()
    }

    private func endEditor() {
        let reopenClipboard = editorPurpose == .clipboardItem
        closeCandidatePanel()
        composer.clear()
        kanaBuffer = ""
        pinyinBuffer = ""
        candidates = []
        editingClipID = nil
        namingStickerFolder = false
        editorText = nil
        editorCursor = nil
        editorReturnPanel = nil
        editorResult = nil
        translating = false
        refreshTopBar()
        rebuildKeys()
        if reopenClipboard { openPanel(.clipboard) }
    }

    // MARK: - 我的表符、貼圖

    private func addEmoticon(_ option: EmojiPanelView.AddOption) {
        let forSymbols = (panelView as? EmojiPanelView)?.kind == .symbols
        switch option {
        case .type:
            beginEditor(forSymbols ? .symbol : .emoticon)
        case .clipboardText:
            guard hasFullAccess else {
                toast("要先開啟「允許完整取用」")
                return
            }
            guard let s = UIPasteboard.general.string, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                toast("剪貼簿裡沒有文字")
                return
            }
            if forSymbols {
                let n = emoStore.addSymbols(s)
                (panelView as? EmojiPanelView)?.reload()
                toast("已加入 \(n) 個符號到「我的」")
                return
            }
            let n = addEmoticonLines(s)
            (panelView as? EmojiPanelView)?.reload()
            toast(n > 1 ? "已加入 \(n) 個表符（一行一個）" : "已加入我的表符")
        case .clipboardImage, .clipboardImageCutout:
            guard hasFullAccess else {
                toast("要先開啟「允許完整取用」")
                return
            }
            let cutout = option == .clipboardImageCutout
            // 相簿一次選好幾張「拷貝」：剪貼簿裡有好幾張，一張一張在背景做，全部加進來
            if StickerTools.pasteboardItemCount > 1 {
                addStickerBatch(cutout: cutout)
            } else if let img = StickerTools.pasteboardImage(maxSide: StickerTools.storedSide) {
                saveSticker(img, cutout: cutout)
            } else if let url = StickerTools.pasteboardImageURL() {
                // 只複製到圖片網址：鍵盤自己下載
                toast("正在下載圖片…")
                StickerTools.download(url, maxSide: StickerTools.storedSide) { [weak self] img in
                    guard let self = self else { return }
                    if let img { self.saveSticker(img, cutout: cutout) } else { self.toast("這個網址不是圖片，或下載失敗") }
                }
            } else {
                toast("剪貼簿裡沒有圖片：在網頁、相簿或聊天裡長按圖片「拷貝」，再回來按")
            }
        }
    }

    /// 正在一次加好幾張貼圖（不要同時跑兩批）
    private var stickerBatchRunning = false

    private func addStickerBatch(cutout: Bool) {
        guard !stickerBatchRunning else { toast("還在加上一批貼圖，等一下"); return }
        let total = min(StickerTools.pasteboardItemCount, StickerTools.batchLimit)
        let more = StickerTools.pasteboardItemCount > total
        stickerBatchRunning = true
        toast("正在加入 \(total) 張貼圖…")
        CrashTrail.mark("一次加貼圖 \(total) 張")
        let folder = stickerFolderForAdd
        var added = 0, cleaned = 0, unsaved = 0
        func step(_ i: Int) {
            guard i < total else {
                stickerBatchRunning = false
                (panelView as? EmojiPanelView)?.reload()
                if added == 0 { toast(unsaved > 0 ? "現在存不進去（空間不夠或手機剛鎖上），貼圖沒有加進去" : "剪貼簿裡的東西讀不出圖片"); return }
                var note = "已加入 \(added) 張貼圖"
                if cutout { note += cleaned == added ? "（都去背了）" : "（\(cleaned) 張去背；背景不是單色的照原圖）" }
                if unsaved > 0 { note += "\n有 \(unsaved) 張存不進去，空間可能不夠" }
                if more { note += "\n一次最多 \(StickerTools.batchLimit) 張，其他的再拷貝一次" }
                toast(note)
                return
            }
            // 只在主執行緒讀這一張的資料；縮小、去背、轉 PNG 在背景做
            guard let data = StickerTools.pasteboardImageData(item: i) else { step(i + 1); return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let made = StickerTools.stickerPNG(from: data, cutout: cutout)
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if let made {
                        if self.emoStore.addSticker(pngData: made.png, folder: folder) != nil {
                            added += 1
                            if made.cleaned { cleaned += 1 }
                        } else { unsaved += 1 }
                    }
                    step(i + 1)
                }
            }
        }
        step(0)
    }

    /// 存成貼圖（可以先把純色背景去掉）
    private func saveSticker(_ image: UIImage, cutout: Bool) {
        var img = image
        var note = "已做成貼圖，點一下就能複製"
        if cutout {
            if let clean = StickerTools.removeSolidBackground(image) {
                img = clean
                note = "已去背做成貼圖，點一下就能複製"
            } else {
                note = "背景不是單一顏色，沒辦法自動去背，先照原圖做成貼圖"
            }
        }
        guard let data = img.pngData() else { toast("這張圖片讀不出來"); return }
        guard emoStore.addSticker(pngData: data, folder: stickerFolderForAdd) != nil else {
            toast("現在存不進去（空間不夠或手機剛鎖上），貼圖沒有加進去")
            return
        }
        (panelView as? EmojiPanelView)?.reload()
        toast(note)
    }

    /// 找剪貼簿：每個關鍵字都要出現（不分大小寫），最多 40 筆，最近的在前面
    private func searchClipboard(_ query: String) -> [ClipItem] {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let all = clipStore.ordered
        guard !words.isEmpty else { return Array(all.prefix(40)) }
        var out: [ClipItem] = []
        for item in all {
            let t = item.text.lowercased()
            if words.allSatisfy({ t.contains($0) }) {
                out.append(item)
                if out.count >= 40 { break }
            }
        }
        return out
    }

    /// 候選列放不下整段：只顯示第一行前 16 個字
    private func clipPreview(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > 16 ? String(line.prefix(16)) + "…" : line
    }

    /// 一行一個表符加進「我的」，回傳加了幾個
    @discardableResult
    private func addEmoticonLines(_ text: String) -> Int {
        emoStore.addCustomBatch(EmoticonStore.splitEmoticons(text))
    }

    /// 新增表符、符號的編輯框：把剪貼簿的文字貼在游標的位置
    private func pasteIntoEditor() {
        guard hasFullAccess else {
            toast("要先開啟「允許完整取用」才能貼上")
            return
        }
        guard let s = UIPasteboard.general.string, !s.isEmpty else {
            toast("剪貼簿裡沒有文字，先到別的地方「拷貝」")
            return
        }
        guard commitAll() else { return }
        output(s)
        refreshTopBar()
    }

    private func copySticker(_ url: URL, size: Int? = nil) {
        guard hasFullAccess else {
            toast("要先開啟「允許完整取用」")
            return
        }
        // 照設定的大小重新縮一次（以前直接拿格子裡的小縮圖，貼出去會糊），用 PNG 保留透明背景
        let pick = min(max(size ?? settings.stickerSize, 0), StickerTools.sizes.count - 1)
        let side = StickerTools.sizes[pick].side
        // Discord 用：複製成 GIF（只放 GIF，App 才不會挑到 PNG 又壓成白底 JPG）；GIF 做不出來就照常用 PNG
        if settings.stickerGif, let gif = StickerTools.gifForSending(url: url, side: side) {
            UIPasteboard.general.setItems([["com.compuserve.gif": gif]])
        } else {
            guard let png = StickerTools.pngForSending(url: url, side: side) else {
                toast("這張貼圖讀不出來")
                return
            }
            UIPasteboard.general.setItems([["public.png": png]])
        }
        settings.lastPasteboardChange = UIPasteboard.general.changeCount
        toast(size == nil ? "已複製貼圖！在輸入框長按「貼上」" : "已複製\(StickerTools.sizes[pick].title)張貼圖！在輸入框長按「貼上」")
    }

    // MARK: - 主題與背景

    /// 照片放大到蓋滿鍵盤，對準的點（例如臉）盡量放在中間，超出的部分裁掉
    private func backgroundFrame(in b: CGRect) -> CGRect {
        guard let img = backgroundImage, img.size.width > 0, img.size.height > 0 else { return b }
        let s = max(b.width / img.size.width, b.height / img.size.height) * CGFloat(settings.backgroundZoom)
        let w = img.size.width * s
        let h = img.size.height * s
        let x = min(0, max(b.width - w, b.width / 2 - CGFloat(settings.backgroundFocusX) * w))
        let y = min(0, max(b.height - h, b.height / 2 - CGFloat(settings.backgroundFocusY) * h))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// 照片裡最大那張臉的中心（0～1，左上是 0,0）；找不到回傳 nil（畫的人物可能找不到）
    private func faceCenter(in image: UIImage) -> CGPoint? {
        guard let cg = image.cgImage else { return nil }
        let request = VNDetectFaceRectanglesRequest()
        let orientation: CGImagePropertyOrientation
        switch image.imageOrientation {
        case .down: orientation = .down
        case .left: orientation = .left
        case .right: orientation = .right
        case .upMirrored: orientation = .upMirrored
        case .downMirrored: orientation = .downMirrored
        case .leftMirrored: orientation = .leftMirrored
        case .rightMirrored: orientation = .rightMirrored
        default: orientation = .up
        }
        try? VNImageRequestHandler(cgImage: cg, orientation: orientation, options: [:]).perform([request])
        let faces = request.results ?? []
        guard let face = faces.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) else { return nil }
        // Vision 的座標原點在左下角
        let box = face.boundingBox
        return CGPoint(x: box.midX, y: 1 - box.midY)
    }

    // MARK: - 調整背景照片（直接在鍵盤上拖拉、縮放，看到的就是實際的樣子）

    // MARK: - 邊看鍵盤邊調大小：選字列換成滑桿，下面的鍵盤照常顯示、可以直接試打

    private func startSizeAdjust() {
        guard sizeBar == nil else { return }
        closePanel()
        let bar = SizeAdjustBar(style: style, settings: settings)
        bar.onChange = { [weak self] in self?.settingsChanged() }
        bar.onDone = { [weak self] in self?.finishSizeAdjust() }
        view.addSubview(bar)
        sizeBar = bar
        topBar.isHidden = true
        updateHeight()
        view.setNeedsLayout()
        toast("拖滑桿調整，下面的鍵盤可以直接試打")
    }

    private func finishSizeAdjust() {
        guard let bar = sizeBar else { return }
        bar.removeFromSuperview()
        sizeBar = nil
        topBar.isHidden = false
        updateHeight()
        view.setNeedsLayout()
        toast("大小存好了")
    }

    private func startPhotoAdjust() {
        guard !style.isIllustrated || settings.themePhoto else {
            toast("先打開主題下面的「這個主題也放背景照片」")
            return
        }
        guard backgroundImage != nil else {
            toast("先貼上一張照片")
            return
        }
        guard photoAdjustView == nil else { return }
        commitOrPark()
        closePanel()
        topBar.isPhotoAdjusting = true
        grid.previewOpacity = 0.35
        let v = PhotoAdjustView(style: style)
        v.onPan = { [weak self] d in self?.panPhoto(by: d) }
        v.onPinch = { [weak self] f in
            guard let self = self else { return }
            self.settings.backgroundZoom *= Double(f)
            self.panPhoto(by: .zero)
        }
        v.onReset = { [weak self] in
            guard let self = self else { return }
            self.settings.backgroundZoom = 1
            self.settings.backgroundFocusX = 0.5
            self.settings.backgroundFocusY = 0.3
            self.panPhoto(by: .zero)
        }
        v.onDone = { [weak self] in self?.finishPhotoAdjust() }
        v.frame = view.bounds
        view.addSubview(v)
        photoAdjustView = v
    }

    private func finishPhotoAdjust() {
        guard let v = photoAdjustView else { return }
        v.removeFromSuperview()
        photoAdjustView = nil
        topBar.isPhotoAdjusting = false
        grid.previewOpacity = 1
        toast("照片位置存好了")
    }

    /// 手指拖了 d 點：照片跟著手指走（對準點不能太靠邊，不然拖了沒反應）
    private func panPhoto(by d: CGPoint) {
        guard let img = backgroundImage, img.size.width > 0, img.size.height > 0 else { return }
        let b = view.bounds
        guard b.width > 0, b.height > 0 else { return }
        let s = max(b.width / img.size.width, b.height / img.size.height) * CGFloat(settings.backgroundZoom)
        let w = img.size.width * s
        let h = img.size.height * s
        func clamp(_ f: CGFloat, visible: CGFloat) -> Double {
            let half = visible / 2
            return half >= 0.5 ? 0.5 : Double(min(max(f, half), 1 - half))
        }
        settings.backgroundFocusX = clamp(CGFloat(settings.backgroundFocusX) - d.x / w, visible: b.width / w)
        settings.backgroundFocusY = clamp(CGFloat(settings.backgroundFocusY) - d.y / h, visible: b.height / h)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundImageView.frame = backgroundFrame(in: backdropView.bounds)
        CATransaction.commit()
    }

    /// 目前載入的是哪一張（沒換就不用重新讀檔）
    private var loadedPhoto: String?

    private var loadedMaxSide: CGFloat = 0

    /// 背景照片正在解開的是第幾次（換照片時舊的結果就不要了）
    private var photoGeneration = 0
    /// 這次讀照片還要不要；背景執行緒在真的解開之前會看
    private final class PhotoTicket {
        private let lock = NSLock()
        private var gone = false
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return gone }
        func cancel() { lock.lock(); gone = true; lock.unlock() }
    }
    private var photoTicket = PhotoTicket()
    private static let photoQueue = DispatchQueue(label: "star.photo", qos: .userInitiated)

    /// inBackground：在背景解開照片，好了再放上去（鍵盤打開時用，不卡住畫面）
    private static let photoNeedsMB = 35.0
    private var skippedPhoto = false

    private func loadBackground(inBackground: Bool = false) { WaitTrace.part("讀背景照片") { startBackground(inBackground) } }

    private func startBackground(_ inBackground: Bool) {
        let url = settings.hasBackground && (!style.isIllustrated || settings.themePhoto) ? settings.currentPhotoURL : nil
        let need = url.map { backgroundMaxSide(url: $0) } ?? 0
        // 記憶體快滿了：解開照片會突然多用十幾 MB，鍵盤會馬上被系統關掉。這次先不放照片，能打字比較重要；
        // 收起來後鍵盤會重新開始，下次打開照片就回來
        if url != nil, backgroundImage == nil, Self.lowLoad || CrashTrail.remainingBelow(Self.photoNeedsMB) {
            if !skippedPhoto { CrashTrail.mark("記憶體快滿了，這次先不放背景照片") }
            skippedPhoto = true
            return
        }
        skippedPhoto = false
        // 同一張照片：放大後需要更清楚才重讀
        guard url?.path != loadedPhoto || (url != nil && backgroundImage == nil && !photoLoading) || need > loadedMaxSide * 1.15 else { return }
        loadedPhoto = url?.path
        loadedMaxSide = need
        photoGeneration += 1
        photoTicket.cancel()
        backgroundImage = nil   // 先放掉舊的，不要兩張同時在記憶體裡
        backgroundImageView.image = nil
        guard let url = url else { photoLoading = false; return }
        guard inBackground else {
            photoLoading = false
            backgroundImage = UIImage.downsampled(url: url, maxSide: need)
            CrashTrail.mark("照片讀好了（\(Int(need))）")
            return
        }
        photoLoading = true
        let generation = photoGeneration
        let ticket = PhotoTicket()
        photoTicket = ticket
        Self.photoQueue.async { [weak self] in
            // 排隊的時候記憶體可能又變少了：真的要解開之前再看一次
            let tight = CrashTrail.remainingBelow(Self.photoNeedsMB)
            // 排隊時鍵盤已經收起來、或換了別張：不要再解開（每張要十幾 MB）
            let stale = ticket.cancelled
            if stale { return }
            if !tight { CrashTrail.stage("解開照片前") }
            let image = tight ? nil : autoreleasepool { UIImage.downsampled(url: url, maxSide: need) }
            DispatchQueue.main.async { Self.photoDecodes.all += 1; if stale { Self.photoDecodes.stale += 1 } }
            DispatchQueue.main.async {
                guard let self = self, generation == self.photoGeneration else { return }
                self.photoLoading = false
                // 解開的這段時間記憶體變少了：也不要放上去
                if tight || CrashTrail.remainingBelow(40) {
                    self.loadedPhoto = nil   // 下次打開鍵盤會再試
                    self.skippedPhoto = true
                    CrashTrail.mark("記憶體快滿了，這次先不放背景照片")
                    return
                }
                self.backgroundImage = image
                CrashTrail.mark("照片讀好了（\(Int(need))）")
                CrashTrail.stage("照片讀好後")
                // 鍵盤已經收起來就不放上去（收起來時會放掉照片）
                if self.viewIsShowing { self.showBackgroundImage() } else { self.backgroundImage = nil; self.loadedPhoto = nil }
            }
        }
    }

    private var photoLoading = false
    /// viewWillAppear 到 viewDidDisappear 之間
    private var viewIsShowing = false

    /// 背景照片要讀多大：剛好蓋滿鍵盤（含放大倍數），照螢幕真正的解析度（一樣清楚），最多 1600。
    /// 蓋滿鍵盤用不到那麼大時（例如橫的照片）就讀小一點，省記憶體
    private func backgroundMaxSide(url: URL) -> CGFloat {
        let b = view.bounds.size
        let w = b.width > 0 ? b.width : UIScreen.main.bounds.width
        let h = b.height > 0 ? b.height : 300
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let iw = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let ih = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, iw > 0, ih > 0 else { return 1000 }
        // 照片轉向（直拍）時寬高要對調
        let rotated = ((p[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        let pw = CGFloat(rotated ? ih : iw), ph = CGFloat(rotated ? iw : ih)
        let s = max(w / pw, h / ph) * CGFloat(max(1, settings.backgroundZoom))
        let longSide = max(pw, ph) * s * max(2, UIScreen.main.scale)
        return min(1600, max(640, longSide.rounded()))
    }

    private func pasteBackground() {
        guard hasFullAccess else {
            toast("要先開啟「允許完整取用」")
            return
        }
        // 背景照片留到 1600（放大對準臉比較不糊；再大鍵盤的記憶體會不夠）
        // App 一次挑好幾張時，剪貼簿裡會有好幾張，全部一起加進來
        let images = UIPasteboard.general.downsampledImages(maxSide: 1600)
        guard !images.isEmpty else {
            toast("剪貼簿裡沒有圖片，先到相簿「拷貝」一張")
            return
        }
        var added = 0
        for small in images {
            autoreleasepool {
                guard let data = small.jpegData(compressionQuality: 0.85) else { return }
                // 對準臉；找不到臉就偏上面一點（人像的頭通常在上面）
                let face = faceCenter(in: small)
                if (try? settings.addPhoto(data, fx: Double(face?.x ?? 0.5), fy: Double(face?.y ?? 0.3))) != nil { added += 1 }
            }
        }
        guard added > 0 else {
            toast("存檔失敗")
            return
        }
        loadBackground()
        applyStyle()
        if added == 1 {
            // 貼上後直接在鍵盤上拖拉、縮放照片
            startPhotoAdjust()
        } else {
            toast("加好 \(added) 張背景照片了！點縮圖可以換，選好再按「調整照片位置」")
            (panelView as? SettingsPanelView)?.rebuild()
        }
    }

    /// 游標換行：有換行字元就跳到上／下一行的同一欄；同一段太長（畫面上自動折行）就照一行大約幾個字跳
    private func moveCursorLine(_ dir: Int) {
        zhuyin.breakWord()
        let perLine = max(8, Int(view.bounds.width / 19))
        let before = Array(textDocumentProxy.documentContextBeforeInput ?? "")
        let after = Array(textDocumentProxy.documentContextAfterInput ?? "")
        // 現在在這一行的第幾個字；連續上下滑時用一開始的位置（經過短的行也能回到原本的直排）
        let currentCol = before.count - ((before.lastIndex(of: "\n") ?? -1) + 1)
        let col = goalColumn ?? (currentCol % perLine)
        goalColumn = col
        if dir < 0 {
            guard !before.isEmpty else { return }
            var offset = -min(perLine, before.count)
            if let nl = before.lastIndex(of: "\n"), currentCol <= perLine {
                let start = before[..<nl].lastIndex(of: "\n").map { $0 + 1 } ?? 0
                offset = start + min(col, nl - start) - before.count
            }
            textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
        } else {
            guard !after.isEmpty else { return }
            var offset = min(perLine, after.count)
            if let nl = after.firstIndex(of: "\n"), nl <= perLine {
                let nextEnd = after[(nl + 1)...].firstIndex(of: "\n") ?? after.count
                offset = min(nl + 1 + col, nextEnd)
            }
            textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
        }
    }

    private func cursorTick() {
        guard hasFullAccess, settings.haptics else { return }
        tick.selectionChanged()
        tick.prepare()
    }

    /// 空白鍵的圖：剪貼簿裡的 GIF（保持會動）或圖片
    private func pasteSpaceImage() {
        guard hasFullAccess else { toast("要先開啟「允許完整取用」"); return }
        let pb = UIPasteboard.general
        do {
            if let gif = pb.data(forPasteboardType: "com.compuserve.gif") {
                guard gif.count <= SpaceArt.maxBytes else { toast("這個 GIF 太大了（超過 3MB），換小一點的"); return }
                try SpaceArt.save(gifData: gif)
            } else if let img = pb.downsampledImage(maxSide: 200) {
                try SpaceArt.save(image: img)
            } else {
                toast("剪貼簿裡沒有圖片，先「拷貝」一張圖片或 GIF")
                return
            }
            settings.spaceStyle = "image"
            settingsChanged()
            toast("空白鍵換好了")
        } catch {
            toast("存檔失敗")
        }
    }

    /// 空白鍵的表符：剪貼簿裡剛複製的表情或顏文字（太長的只留前面）
    private func pasteSpaceEmoji() {
        guard hasFullAccess else { toast("要先開啟「允許完整取用」"); return }
        guard let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            toast("先複製一個表情符號或顏文字")
            return
        }
        settings.spaceEmoji = String(s.prefix(12))
        settings.spaceStyle = "emoji"
        settingsChanged()
        toast("空白鍵換好了")
    }

    /// 下載字體包裡的字體，好了就換成它
    private func downloadTheme(_ id: String) {
        guard hasFullAccess else {
            toast("要先開啟「允許完整取用」才能下載")
            return
        }
        let name = KeyboardTheme.named(id).name
        guard !Self.downloading.contains(id) else { toast("「\(name)」還在下載…"); return }
        Self.downloading.insert(id)
        toast("正在下載「\(name)」…")
        ThemePacks.download(id) { [weak self] ok in
            Self.downloading.remove(id)
            // App 後來又選了別的：這個下載好了也不要換過去
            if let pending = Self.pendingTheme, pending != id { return }
            if ok {
                Self.pendingTheme = nil
                Self.useTheme(id)
            }
            // 這個畫面已經收起來或不在了：設定已經存好，下次打開就是新主題
            guard let self = self else { return }
            if ok {
                self.settingsChanged()
                self.toast("「\(name)」下載好了")
            } else {
                self.toast("下載失敗，檢查一下網路再試")
            }
        }
    }

    /// 選了要下載的字體、但檔案不在（例如粉圓以前內建、現在改成要用再下載）：自動在背景補下載一次
    private var triedRestoringFont = false
    private func restoreMissingFont() {
        let id = settings.fontID
        guard !triedRestoringFont, hasFullAccess, let f = KeyFont(rawValue: id), !f.bundled,
              !FontPacks.isReady(id) else { return }
        triedRestoringFont = true
        FontPacks.download(id) { [weak self] ok in
            guard ok, let self = self else { return }
            self.settingsChanged()
            self.toast("「\(f.title)」字體下載好了")
        }
    }

    private func downloadFont(_ id: String) {
        guard hasFullAccess else {
            toast("要先開啟「允許完整取用」才能下載")
            return
        }
        let name = KeyFont(rawValue: id)?.title ?? "字體"
        guard !Self.downloading.contains(id) else { toast("「\(name)」還在下載…"); return }
        Self.downloading.insert(id)
        toast("正在下載「\(name)」…")
        FontPacks.download(id) { [weak self] ok in
            Self.downloading.remove(id)
            if let pending = Self.pendingFont, pending != id { return }
            if ok {
                Self.pendingFont = nil
                KeyboardSettings.shared.fontID = id
            }
            guard let self = self else { return }
            if ok {
                self.settingsChanged()
                self.toast("「\(name)」下載好了")
            } else {
                self.toast("下載失敗，檢查一下網路再試")
            }
        }
    }

    /// 從剪貼簿收字體：App 放的（tw.nuonuo.font）或「檔案」App 拷貝的字體檔
    private func pasteFont() {
        guard hasFullAccess else {
            toast("要先開啟「允許完整取用」")
            return
        }
        let pb = UIPasteboard.general
        let known = ["tw.nuonuo.font", "public.truetype-ttf-font", "public.opentype-font", "public.font", "public.truetype-font"]
        let types = pb.types
        guard let type = known.first(where: { types.contains($0) })
                ?? types.first(where: { $0.lowercased().contains("font") || $0.hasSuffix("ttf") || $0.hasSuffix("otf") }),
              let data = pb.data(forPasteboardType: type) else {
            toast("剪貼簿裡沒有字體，先到 App 按「匯入我的字體」")
            return
        }
        let name = (pb.value(forPasteboardType: "tw.nuonuo.fontname") as? String)
            ?? (pb.data(forPasteboardType: "tw.nuonuo.fontname")).flatMap { String(data: $0, encoding: .utf8) }
        do {
            let item = try UserFonts.add(data, name: name)
            settings.fontID = item.id
            settingsChanged()
            toast("已加入字體「\(item.name)」")
        } catch UserFonts.ImportError.tooBig {
            toast("字體檔太大（超過 40MB），鍵盤裝不下")
        } catch {
            toast("讀不到這個字體，請用 .ttf 或 .otf 檔")
        }
    }

    private func clearBackground() {
        settings.clearPhotos()
        loadedPhoto = nil
        backgroundImage = nil
        applyStyle()
    }

    private func placeBackgroundImage(_ s: KeyboardStyle) {
        if let img = backgroundImage {
            backgroundImageView.image = img
            view.setNeedsLayout()
            backgroundImageView.isHidden = false
            tintOverlay.isHidden = false
            tintOverlay.backgroundColor = s.theme.backgroundTop.withAlphaComponent(settings.backgroundFade)
        } else {
            backgroundImageView.isHidden = true
            tintOverlay.isHidden = true
        }
    }

    /// 背景解開的照片好了：只換照片和玻璃，不用整個主題重套
    private func showBackgroundImage() {
        placeBackgroundImage(style)
        updateGlass()
    }

    private func applyStyle() { WaitTrace.part("套用主題") { putStyle() } }

    private func putStyle() {
        let s = style
        FoxLetterWatercolor.finish = s.isIllustrated ? settings.artFinish : .flat
        if s.isFoxLetter {
            foxPaperLayer.contents = FoxLetterWatercolor.backdrop
            foxPaperLayer.isHidden = false
        } else {
            foxPaperLayer.contents = nil
            foxPaperLayer.isHidden = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.colors = [s.theme.backgroundTop.cgColor, s.theme.backgroundBottom.cgColor]
        CATransaction.commit()
        placeBackgroundImage(s)
        topBar.style = s
        topBar.hiddenTools = settings.hiddenToolbarItems
        grid.style = s
        updateGlass()
        handwritingView?.style = s
        candidatePanel?.style = s
        if let p = panelView as? EmojiPanelView { p.style = s }
        if let p = panelView as? ClipboardPanelView { p.style = s }
        if let p = panelView as? SettingsPanelView { p.style = s }
        if let p = panelView, let kind = panel {
            let strong: CGFloat = kind == .settings ? 0.82 : 0.6
            p.backgroundColor = s.theme.isDark ? UIColor.black.withAlphaComponent(strong - 0.2) : UIColor.white.withAlphaComponent(strong)
        }
        toastLabel.backgroundColor = s.theme.accent.withAlphaComponent(0.95)
        toastLabel.textColor = s.theme.accentText
    }

    // MARK: - 版面

    private var returnTitle: String {
        if isComposing { return "確認" }
        if editorResult != nil { return "送出" }
        if editorText != nil { return editorConfirmTitle(editorPurpose) }
        switch textDocumentProxy.returnKeyType ?? .default {
        case .go: return "前往"
        case .google, .yahoo, .search: return "搜尋"
        case .join: return "加入"
        case .next: return "下一項"
        case .route: return "路線"
        case .send: return "傳送"
        case .done: return "完成"
        case .continue: return "繼續"
        default: return "換行"
        }
    }

    private var spaceTitle: String {
        switch settings.spaceStyle {
        // 圖片：按鍵自己畫圖，這裡的字只用來讓換圖時按鍵重畫（看不到）
        case "image" where SpaceArt.hasImage && !Self.lowLoad: return KeySpec.spaceArtMark + SpaceArt.version
        case "emoji": return settings.spaceEmoji
        case "text": return mode.title
        default:
            let deco = style.theme.decoration
            return deco.isEmpty ? mode.title : "\(deco) \(mode.title)"
        }
    }

    private func refreshReturnTitle() {
        let title = WaitTrace.part("讀換行鍵") { returnTitle }
        if title != lastReturnTitle { WaitTrace.part("重排按鍵") { rebuildKeys() } }
    }

    private func rebuildKeys() { WaitTrace.part("排按鍵") { buildKeys() } }

    private func buildKeys() {
        guard grid != nil else { return }
        lastReturnTitle = returnTitle
        let context = KeyLayouts.Context(mode: mode, layer: layer, shift: shift, needsGlobe: needsInputModeSwitchKey,
                                         returnTitle: returnTitle, spaceTitle: spaceTitle, nextModeTitle: nextModeTitle,
                                         fullWidthSymbols: settings.fullWidthSymbols, zhuyinTenColumns: settings.zhuyinLayout == "ten",
                                         zhuyinAligned: settings.zhuyinLayout == "aligned", zhuyinIPhone: settings.zhuyinLayout == "iphone",
                                         showEmojiKey: settings.showEmojiKey)
        grid.setLayout(KeyLayouts.layout(context))
        grid.glideEnabled = mode == .english && layer == .letters && settings.glideTyping

        let showHandwriting = mode == .handwriting && layer == .letters
        if showHandwriting {
            let hw: HandwritingView
            if let existing = handwritingView {
                hw = existing
            } else {
                hw = HandwritingView(style: style)
                hw.sideGrid.onKey = { [weak self] spec in self?.handle(spec) }
                hw.onResult = { [weak self] results in
                    guard let self = self else { return }
                    self.suggestions = results
                    self.suggestionSource = .handwriting
                    self.refreshTopBar()
                }
                hw.onFailure = { [weak self] message in
                    guard let self = self else { return }
                    self.zhuyin.note("手寫：\(message)")
                    self.toast(message)
                }
                hw.onAutoCommit = { [weak self] in
                    guard let self = self, self.suggestionSource == .handwriting, let first = self.suggestions.first else { return }
                    self.output(first)
                    self.showAssociations(after: first)
                }
                hw.frame = contentView.bounds
                contentView.addSubview(hw)
                handwritingView = hw
            }
            hw.sideGrid.setLayout(KeyLayouts.handwritingSide(returnTitle: returnTitle, nextModeTitle: nextModeTitle))
        } else if let hw = handwritingView {
            hw.removeFromSuperview()
            handwritingView = nil
            if suggestionSource == .handwriting { clearSuggestions() }
        }
        grid.isHidden = showHandwriting || panelView != nil || candidatePanel != nil
        handwritingView?.isHidden = !showHandwriting || panelView != nil || candidatePanel != nil
        if let p = candidatePanel { contentView.bringSubviewToFront(p) }
        updateHeight()
    }

    private var isLandscape: Bool {
        let screen = UIScreen.main.bounds
        return screen.width > screen.height
    }

    /// 不呼叫 layoutIfNeeded／systemLayoutSizeFitting，避免量測本身觸發重新排版。
    private func layoutDiagnosticSnapshot() -> String {
        guard isViewLoaded else { return "view not loaded" }
        var lines = ["controller=\(ObjectIdentifier(self)) attached=\(view.window != nil) landscape=\(isLandscape)",
                     "mode=\(mode.rawValue) fox=\(style.isFoxLetter) panel=\(panel != nil)",
                     "folderHeight=\(folderBoxHeight) barHeight=\(settings.candidateBarHeight) coverTopGap=\(settings.coverTopGap)"]
        if let constraint = heightConstraint {
            lines.append("height requested=\(constraint.constant) actual=\(view.bounds.height) delta=\(view.bounds.height - constraint.constant) active=\(constraint.isActive) priority=\(constraint.priority.rawValue)")
        } else {
            lines.append("height constraint=nil")
        }
        lines.append("allowsSelfSizing=\((view as? UIInputView)?.allowsSelfSizing == true) ambiguous=\(view.hasAmbiguousLayout)")
        lines.append(KeyboardLayoutDiagnostics.geometry("inputView", view))
        lines.append(KeyboardLayoutDiagnostics.geometry("heightRuler", heightRuler))
        lines.append(KeyboardLayoutDiagnostics.geometry("backdrop", backdropView))
        lines.append(KeyboardLayoutDiagnostics.geometry("topBar", topBar))
        lines.append(KeyboardLayoutDiagnostics.geometry("content", contentView))
        var parent = view.superview
        for index in 0..<8 {
            guard let current = parent else { break }
            lines.append(KeyboardLayoutDiagnostics.geometry("ancestor[\(index)]", current))
            parent = current.superview
        }
        if let window = view.window {
            lines.append("window=\(ObjectIdentifier(window)) screenBounds=\(KeyboardLayoutDiagnostics.rect(window.screen.bounds))")
            if let scene = window.windowScene {
                lines.append("sceneState=\(scene.activationState.rawValue) orientation=\(scene.interfaceOrientation.rawValue)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func updateHeight() { WaitTrace.part("調整高度") { putHeight() } }

    private func putHeight() {
        let fiveRows = (mode == .zhuyin || mode == .pinyin) && layer == .letters || layer == .numbers
        let content: CGFloat
        if isLandscape {
            content = fiveRows ? 196 : 164
        } else {
            content = fiveRows ? 252 : 216
        }
        // 使用者自己調的高度；橫放時螢幕矮，最多只放大到 1.1 倍
        let scale = isLandscape ? min(settings.heightScale, 1.1) : settings.heightScale
        let h = folderBoxHeight + catLaneHeight + CGFloat(settings.candidateBarHeight) + (content * scale).rounded()
        if let c = heightConstraint {
            if c.constant != h { c.constant = h }
        } else {
            let c = heightRuler.heightAnchor.constraint(equalToConstant: h)
            c.priority = UILayoutPriority(999)
            c.isActive = true
            heightConstraint = c
        }
    }

    // MARK: - 新版提醒

    /// 每 6 小時最多問一次 GitHub；有新版就提醒一次
    private func checkForUpdate() {
        guard hasFullAccess else { return }
        let now = Date().timeIntervalSince1970
        guard now - settings.lastUpdateCheck > 6 * 3600 else {
            showUpdateNoticeIfNeeded()
            return
        }
        settings.lastUpdateCheck = now
        ReleaseChecker.fetchLatest { [weak self] info in
            guard let self = self, let info = info else { return }
            self.settings.latestBuild = info.build
            self.showUpdateNoticeIfNeeded()
        }
    }

    private func showUpdateNoticeIfNeeded() {
        let latest = settings.latestBuild
        guard latest > ReleaseChecker.currentBuild, latest > settings.notifiedBuild else { return }
        settings.notifiedBuild = latest
        toast("有新版！打開糯糯鍵盤 App 看更新內容")
    }

    // MARK: - 回饋

    // 可愛按鍵音、機械軸聲音：選到哪一種才載入那一種
    private var soundIDs: [String: SystemSoundID] = [:]
    private lazy var lastSoundStyle = settings.keySoundStyle
    private var lastSoundVariant = -1

    private func soundURL(_ name: String) -> URL? {
        SoundPacks.url(name) ?? Bundle.main.url(forResource: name, withExtension: "wav")
            ?? Bundle.main.url(forResource: name, withExtension: "wav", subdirectory: "Sounds")
    }

    private func prepareKeySound() {
        guard !Self.lowLoad, hasFullAccess, settings.keySound,
              let sound = KeySound(rawValue: settings.keySoundStyle) else { return }
        if !SoundPacks.isReady(sound) {
            downloadSound(sound)
            return
        }
        // 一個聲音一個檔案，機械軸有十幾個：在背景準備，不要卡住鍵盤打開
        let todo = sound.allFiles.filter { soundIDs[$0] == nil && !soundsPreparing.contains($0) }
        guard !todo.isEmpty else { return }
        soundsPreparing.formUnion(todo)
        let files = todo.compactMap { name in soundURL(name).map { (name, $0) } }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var made: [(String, SystemSoundID)] = []
            for (name, url) in files {
                var id: SystemSoundID = 0
                if AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr { made.append((name, id)) }
            }
            DispatchQueue.main.async {
                guard let self = self else {
                    for (_, id) in made { AudioServicesDisposeSystemSoundID(id) }
                    return
                }
                self.soundsPreparing.subtract(todo)
                // 準備好時鍵盤已經收起來了：不留著（下次出現再做）
                if self.isLight {
                    for (_, id) in made { AudioServicesDisposeSystemSoundID(id) }
                    return
                }
                for (name, id) in made {
                    if self.soundIDs[name] == nil { self.soundIDs[name] = id } else { AudioServicesDisposeSystemSoundID(id) }
                }
            }
        }
    }

    private var soundsPreparing: Set<String> = []

    /// 機械軸的聲音包還沒下載：在背景下載，好了播一聲給你聽（同一個軸只試一次，下次打開鍵盤再試）
    private var soundDownloads: Set<KeySound> = []
    private func downloadSound(_ sound: KeySound) {
        guard !soundDownloads.contains(sound) else { return }
        soundDownloads.insert(sound)
        toast("正在下載「\(sound.title)」的聲音…")
        SoundPacks.download(sound) { [weak self] ok in
            guard let self = self else { return }
            guard ok else {
                self.soundDownloads.remove(sound)
                self.toast("「\(sound.title)」下載失敗，檢查一下網路再試")
                return
            }
            self.prepareKeySound()
            if self.settings.keySoundStyle == sound.rawValue && self.settings.keySound { self.playKeySound() }
            self.toast("「\(sound.title)」下載好了")
        }
    }

    private func playKeySound(big: Bool = false) {
        guard let sound = KeySound(rawValue: settings.keySoundStyle), sound != .system else {
            // 使用公開的鍵盤音效 API，跟隨系統鍵盤聲音設定。
            UIDevice.current.playInputClick()
            return
        }
        let name: String
        if big, let b = sound.bigFile {
            name = b
        } else {
            // 機械軸有好幾個版本：每次換一個，連打才不會一模一樣
            let files = sound.normalFiles
            guard !files.isEmpty else { return }
            var i = Int.random(in: 0..<files.count)
            if files.count > 1 && i == lastSoundVariant { i = (i + 1) % files.count }
            lastSoundVariant = i
            name = files[i]
        }
        if let id = soundIDs[name] {
            AudioServicesPlaySystemSound(id)
        } else {
            UIDevice.current.playInputClick()
        }
    }

    /// 放開按鍵：機械軸再播一聲小小的彈回聲（不震動）
    private func playReleaseSound(big: Bool) {
        guard hasFullAccess, settings.keySound,
              let name = KeySound(rawValue: settings.keySoundStyle)?.releaseFile(big: big),
              let id = soundIDs[name] else { return }
        AudioServicesPlaySystemSound(id)
    }

    /// big：空白、換行、刪除這類大鍵，機械軸會用比較低沉的聲音
    private func feedback(big: Bool = false) {
        WaitTrace.part("聲音震動") { playFeedback(big: big) }
    }

    private func playFeedback(big: Bool) {
        guard hasFullAccess else { return }
        if settings.keySound { playKeySound(big: big) }
        if settings.haptics {
            haptic.impactOccurred()
            haptic.prepare()   // 先暖機，下一次按才不會慢半拍
        }
    }

    /// 蓋在鍵盤上的說明卡（鍵盤裡不能用 UIAlertController），按「知道了」或點外面關掉
    private func showNotice(title: String, message: String) {
        closeNotice()
        let t = style.theme
        let dim = UIControl(frame: view.bounds)
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        dim.addAction(UIAction { [weak self] _ in self?.closeNotice() }, for: .touchUpInside)
        let card = UIView()
        card.backgroundColor = t.isDark ? UIColor(white: 0.16, alpha: 1) : .white
        card.layer.cornerRadius = 18
        card.translatesAutoresizingMaskIntoConstraints = false
        dim.addSubview(card)
        let fg: UIColor = t.isDark ? .white : UIColor(white: 0.15, alpha: 1)
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .rounded(17, .bold)
        titleLabel.textColor = fg
        let body = UILabel()
        body.text = message
        body.numberOfLines = 0
        body.font = .rounded(14, .medium)
        body.textColor = fg
        body.adjustsFontSizeToFitWidth = true
        body.minimumScaleFactor = 0.6
        let ok = UIButton(type: .system)
        ok.setTitle("知道了", for: .normal)
        ok.titleLabel?.font = .rounded(16, .bold)
        ok.tintColor = t.accent
        ok.addAction(UIAction { [weak self] _ in self?.closeNotice() }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [titleLabel, body, ok])
        stack.axis = .vertical
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: dim.leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(equalTo: dim.trailingAnchor, constant: -12),
            card.topAnchor.constraint(equalTo: dim.topAnchor, constant: 8),
            card.bottomAnchor.constraint(lessThanOrEqualTo: dim.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6),
        ])
        view.addSubview(dim)
        noticeView = dim
    }

    private var noticeView: UIView?

    private func closeNotice() {
        noticeView?.removeFromSuperview()
        noticeView = nil
    }

    private func toast(_ text: String) {
        toastToken += 1
        let token = toastToken
        toastLabel.text = text
        view.bringSubviewToFront(toastLabel)
        UIView.animate(withDuration: 0.15) { self.toastLabel.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self = self, self.toastToken == token else { return }
            UIView.animate(withDuration: 0.3) { self.toastLabel.alpha = 0 }
        }
    }
}

/// 長按刪除時，一次要刪多少字
enum DeleteChunk {
    static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return (0x3100...0x312F).contains(v) || (0x3400...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0x20000...0x2FFFF).contains(v)
    }

    static func length(_ text: String) -> Int {
        let chars = Array(text)
        var i = chars.count
        var n = 0
        while i > 0 && chars[i - 1].isWhitespace { i -= 1; n += 1 }
        guard i > 0 else { return max(n, 1) }
        let last = chars[i - 1]
        if isCJK(last) {
            var k = 0
            while i > 0 && isCJK(chars[i - 1]) && k < 4 { i -= 1; n += 1; k += 1 }
        } else if last.isLetter || last.isNumber {
            while i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber) && !isCJK(chars[i - 1]) { i -= 1; n += 1 }
        } else {
            n += 1
        }
        return max(n, 1)
    }
}

/// App 要備份、還原時做事的人
extension KeyboardViewController: BackupHost {
    func makeBackup(to url: URL, clipboard: Bool, done: @escaping (Result<[String: Int], Error>) -> Void) {
        toast("正在整理備份，先不要離開")
        whenEnginesReady { zhuyin, pinyin in
            guard let zhuyin, let pinyin else { done(.failure(BackupFailure.message("鍵盤的字典還沒載入好，請再試一次。"))); return }
            let contents: BackupContents
            do { contents = try self.collectBackup(zhuyin, pinyin, clipboard: clipboard) } catch { done(.failure(error)); return }
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { () -> [String: Int] in
                    try BackupArchive.write(contents.items, summary: contents.summary, app: ReleaseChecker.currentVersion, to: url)
                    return contents.summary
                }
                DispatchQueue.main.async { done(result) }
            }
        }
    }

    func applyBackup(_ url: URL, done: @escaping (Result<[String: Int], Error>) -> Void) {
        toast("正在還原備份，先不要離開")
        let dir = Self.backupDirectory.appendingPathComponent("contents", isDirectory: true)
        whenEnginesReady { zhuyin, pinyin in
            guard let zhuyin, let pinyin else { done(.failure(BackupFailure.message("鍵盤的字典還沒載入好，請再試一次。"))); return }
            DispatchQueue.global(qos: .userInitiated).async {
                try? FileManager.default.removeItem(at: dir)
                // 整份檢查過、全部拿出來了，才開始動現在的資料
                let ready = Result {
                    let reader = try BackupArchive.Reader(url)
                    try reader.checkEverything()
                    try reader.extractAll(to: dir)
                }
                DispatchQueue.main.async {
                    let result = Result { () -> [String: Int] in
                        try ready.get()
                        return try self.mergeBackup(dir, zhuyin, pinyin)
                    }
                    try? FileManager.default.removeItem(at: dir)
                    if case .success = result { self.toast("備份還原好了") }
                    CrashTrail.mark("還原備份")
                    done(result)
                }
            }
        }
    }
}

/// 字典、選字引擎和選字記憶：整個鍵盤程式只載入一份。
/// iOS 常常同時留著好幾個鍵盤畫面（當掉紀錄看過「畫面 5 個」），以前每個畫面各載一份，
/// 記憶體多好幾倍（容易被系統關掉），每份選字記憶各自存檔還會互相蓋掉（記不住選過的詞）。
private final class SharedEngines {
    let zhuyin: ZhuyinEngine
    let pinyin: PinyinEngine
    let converter: ChineseConverter
    let radicals: [Character: String]
    let prefixes: Set<String>
    let fullSyllables: Set<String>
    let learning: [UserPhraseModel]
    /// 用中文找表情符號（emoji_zh.txt）
    let emoji: EmojiSearch?

    private init(zhuyin: ZhuyinEngine, pinyin: PinyinEngine, converter: ChineseConverter, radicals: [Character: String],
                 prefixes: Set<String>, fullSyllables: Set<String>, learning: [UserPhraseModel], emoji: EmojiSearch?) {
        self.zhuyin = zhuyin; self.pinyin = pinyin; self.converter = converter; self.radicals = radicals
        self.prefixes = prefixes; self.fullSyllables = fullSyllables; self.learning = learning; self.emoji = emoji
    }

    private static var loaded: SharedEngines?
    static func forget() { loaded = nil }
    private static var loading = false
    private static var waiting: [(SharedEngines?) -> Void] = []

    /// 在主執行緒呼叫；載好了（或已經有了）就在主執行緒回報。打不開回報 nil，可以再叫一次
    static func get(_ done: @escaping (SharedEngines?) -> Void) {
        if let loaded { done(loaded); return }
        waiting.append(done)
        guard !loading else { return }
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            guard let path = KeyboardViewController.resource("zhuyin", "sqlite")?.path,
                  let db = SQLiteDB(path: path) else {
                DispatchQueue.main.async {
                    loading = false
                    let callbacks = waiting
                    waiting = []
                    callbacks.forEach { $0(nil) }
                }
                return
            }
            CrashTrail.stage("讀字典前")
            let index = PhraseIndex.load(from: db)
            let zhuyinUser = UserPhraseModel(fileURL: Storage.url("learned.json"), asynchronousWrites: true)
            let zhuyin = ZhuyinEngine(db: db, userModel: zhuyinUser, sharedIndex: index)
            let pinyinUser = UserPhraseModel(fileURL: Storage.url("learned-pinyin.json"), asynchronousWrites: true)
            let pinyinCore = ZhuyinEngine(db: db, userModel: pinyinUser, column: "plain", sharedIndex: index)
            let pinyin = PinyinEngine(engine: pinyinCore, table: PinyinEngine.loadTable(from: db))
            let shared = SharedEngines(zhuyin: zhuyin, pinyin: pinyin, converter: ChineseConverter(db: db),
                                       radicals: Radicals.load(from: db), prefixes: zhuyin.syllablePrefixes(),
                                       fullSyllables: zhuyin.completeSyllables(), learning: [zhuyinUser, pinyinUser],
                                       emoji: KeyboardViewController.resource("emoji_zh", "txt").flatMap { EmojiSearch(url: $0) })
            CrashTrail.stage("讀字典後")
            DispatchQueue.main.async {
                loaded = shared
                loading = false
                let callbacks = waiting
                waiting = []
                callbacks.forEach { $0(shared) }
            }
            // 系統第一次畫表情要讀表情字型，可能很久：先在背景讀好，不要等到第一次選字才卡在畫面上
            DispatchQueue.global(qos: .utility).async {
                WaitTrace.mark("預讀表情開始")
                _ = ("😊，" as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 24, weight: .semibold)])
                WaitTrace.mark("預讀表情結束")
            }
        }
    }
}
