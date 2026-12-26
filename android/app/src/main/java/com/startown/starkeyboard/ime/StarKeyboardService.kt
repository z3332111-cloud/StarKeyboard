package com.startown.starkeyboard.ime

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.RectF
import android.graphics.drawable.GradientDrawable
import android.inputmethodservice.InputMethodService
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.view.textservice.SentenceSuggestionsInfo
import android.view.textservice.SpellCheckerSession
import android.view.textservice.SuggestionsInfo
import android.view.textservice.TextInfo
import android.view.textservice.TextServicesManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.content.FileProvider
import androidx.core.view.inputmethod.EditorInfoCompat
import androidx.core.view.inputmethod.InputConnectionCompat
import androidx.core.view.inputmethod.InputContentInfoCompat
import com.startown.starkeyboard.MainActivity
import com.startown.starkeyboard.CrashLog
import com.startown.starkeyboard.core.Bopomofo
import com.startown.starkeyboard.core.BopomofoKind
import com.startown.starkeyboard.core.ChineseConverter
import com.startown.starkeyboard.core.Candidate
import com.startown.starkeyboard.core.ClipItem
import com.startown.starkeyboard.core.ClipboardStore
import com.startown.starkeyboard.core.splitEmoticons
import com.startown.starkeyboard.core.EmoticonStore
import com.startown.starkeyboard.core.FancyText
import com.startown.starkeyboard.core.GlideDecoder
import com.startown.starkeyboard.core.Pt
import com.startown.starkeyboard.core.ShortcutStore
import com.startown.starkeyboard.core.HangulComposer
import com.startown.starkeyboard.core.PinyinEngine
import com.startown.starkeyboard.core.Romaji
import com.startown.starkeyboard.core.Spelling
import com.startown.starkeyboard.core.UserPhraseModel
import com.startown.starkeyboard.core.ZhuyinComposer
import com.startown.starkeyboard.core.ZhuyinEngine
import java.io.File
import java.util.Locale

class StarKeyboardService : InputMethodService(), SpellCheckerSession.SpellCheckerSessionListener {
    private enum class SuggestionSource { ASSOCIATION, HANDWRITING, SPELLING, GLIDE, PASTE }
    /** 選字列「📋 貼上」那一格要貼的字 */
    private var pasteText: String? = null
    private enum class EditorPurpose { EMOTICON, SYMBOL, CLIPBOARD_SEARCH, TRANSLATE, FANCY, SHORTCUT_PHRASE, SHORTCUT_CODE, CLIPBOARD_CATEGORY, CLIPBOARD_ITEM, EMOJI_SEARCH }
    private var renamingCategory: String? = null
    private var editingClipId: String? = null
    private lateinit var folderNameBox: FolderNameBox

    private fun editorLabel(p: EditorPurpose) = when (p) {
        EditorPurpose.EMOTICON -> "表符："
        EditorPurpose.SYMBOL -> "新增符號："
        EditorPurpose.TRANSLATE -> "翻譯："
        EditorPurpose.FANCY -> "花式文字："
        EditorPurpose.SHORTCUT_PHRASE -> "片語內容："
        EditorPurpose.SHORTCUT_CODE -> "縮寫："
        EditorPurpose.CLIPBOARD_CATEGORY -> "分類名稱："
        EditorPurpose.CLIPBOARD_ITEM -> "編輯剪貼簿："
        EditorPurpose.CLIPBOARD_SEARCH -> "搜尋剪貼簿："
        EditorPurpose.EMOJI_SEARCH -> "搜尋表情："
    }

    private fun editorConfirmTitle(p: EditorPurpose) = when (p) {
        EditorPurpose.TRANSLATE -> "翻譯"
        EditorPurpose.FANCY -> "變花樣"
        EditorPurpose.SHORTCUT_PHRASE -> "下一步"
        else -> "儲存"
    }

    private lateinit var settings: KeyboardSettings
    private lateinit var clipStore: ClipboardStore
    private lateinit var emoStore: EmoticonStore
    private lateinit var shortcuts: ShortcutStore
    private var glide: GlideDecoder? = null
    private var lastGlide: String? = null
    private var engine: ZhuyinEngine? = null
    private var pinyinEngine: PinyinEngine? = null
    private var converter: ChineseConverter? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val candidateThread = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val dictLock = Any()
    private var candidateGeneration = 0

    // 狀態
    private var mode = InputMode.ZHUYIN
    private var layer = KeyboardLayer.LETTERS
    private var shift = ShiftState.OFF
    private var lastShiftTap = 0L
    private var lastSpaceTime = 0L
    private val composer = ZhuyinComposer()
    private var kanaBuffer = ""
    private var pinyinBuffer = ""                          // 拼音：還沒送出的字母
    private var candidateOriginals: List<String> = emptyList()   // 拼音候選轉簡體前的原文
    private val hangul = HangulComposer()
    private var hangulComposing = false
    private var candidates: List<Candidate> = emptyList()
    private var suggestions: List<String> = emptyList()
    private var suggestionSource = SuggestionSource.ASSOCIATION
    private var panel: PanelKind? = null
    private var editorText: String? = null
    /** 這一串注音裡一個一個選過的字（讀音、字），整串打完把整個詞記起來 */
    private val zhPicks = ArrayList<Pair<List<String>, String>>()
    /** 這次組字有沒有點過不是第一個的候選（自己挑的字）、是不是每個字都是用點的 */
    private var zhOffTop = false
    private var zhExplicit = true
    /** 上一次用點的選完的字：下一個字緊接著打又是自己挑的，就合成一個詞記住（分開打「夏」「夏」→ 學會「夏夏」） */
    private var zhLastWord: Pair<List<String>, String>? = null
    private var zhLastOffTop = false
    // 編輯框裡的游標位置（字串索引）；null = 永遠在最後面
    private var editorCursor: Int? = null
    // 打注音打到一半，游標在注音中間時是第幾個鍵的前面；null = 在最後面（平常的打法）
    private var zyCursor: Int? = null
    /** 每個字的部首（候選字面板用部首篩選），第一次打開面板時才讀 */
    private var radicals: Map<Char, String>? = null
    // 搜尋剪貼簿找到的（候選列的順序）
    private var clipResults: List<ClipItem> = emptyList()
    /** 用中文找表情符號（res/raw/emoji_zh.txt），背景載入 */
    @Volatile private var emojiSearch: EmojiSearch? = null
    private var emojiResults: List<String> = emptyList()
    private var editorPurpose = EditorPurpose.EMOTICON
    private var editorReturnPanel: PanelKind? = null
    /** 編輯框打完後的結果（翻譯、花式文字）：點一個送出，最後一個「✏️ 修改」回去改 */
    private data class EditorResult(val title: String, val items: List<String>)
    private var editorResult: EditorResult? = null
    /** 新增快捷片語：先打片語內容，再打縮寫 */
    private var pendingPhrase = ""
    private var translating = false
    /** 快速翻譯：直接把輸入框裡的字換成翻譯（first 原文、second 現在輸入框裡的字） */
    private var quick: Pair<String, String>? = null
    private var lastAutocorrect: Pair<String, String>? = null
    private var styleKey = ""

    // 英文拼字檢查（系統的拼字檢查服務）
    private var spellSession: SpellCheckerSession? = null
    private val spellCache = HashMap<String, List<String>>()   // 打錯的字 → 建議；拼對的字 → 空清單
    private var spellPending: String? = null

    // 畫面
    private var root: FrameLayout? = null
    private lateinit var bgImage: Backdrop
    private lateinit var tint: Backdrop
    private lateinit var column: LinearLayout
    private var photoAdjust: PhotoAdjustOverlay? = null
    private var backgroundStamp = ""
    private lateinit var topBar: TopBar
    private lateinit var content: FrameLayout
    private lateinit var keyboard: KeyboardView
    private var panelView: View? = null
    private var candidatePanel: CandidatePanel? = null
    private var handwriting: HandwritingPanel? = null
    private lateinit var toastView: TextView
    private val ink by lazy { InkRecognizer { toast(it) } }

    private val style get() = settings.style
    private val isComposing get() = composer.isComposing || kanaBuffer.isNotEmpty() || pinyinBuffer.isNotEmpty()
    private val dp get() = resources.displayMetrics.density

    private val clipListener = ClipboardManager.OnPrimaryClipChangedListener { captureClipboard() }

    // ===== 生命週期 =====

    // App 裡拖大小、透明度的滑桿時，鍵盤馬上跟著變（App 和鍵盤共用同一份設定）
    // App 的分頁改了這些（主題、按鍵、字體、字色），鍵盤開著也馬上跟著變
    private val liveKeys = setOf("heightScale", "fontScale", "gapScale", "shapeScale", "keyAlpha", "backgroundFade",
        "themeId", "shape", "keyFinish", "artFinish", "keyMotion", "keyEffect", "fontId", "keyTextColor")
    private var livePending = false
    private val liveListener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key in liveKeys && root != null && !livePending) {
            // 拖滑桿一秒會改很多次：合併成一次重畫
            livePending = true
            mainHandler.postDelayed({ livePending = false; if (root != null) settingsChanged() }, 60)
        }
    }

    override fun onCreate() {
        super.onCreate()
        settings = KeyboardSettings(this)
        // 圖被移除了，或是舊版留下的小狐狸設定（現在要下載）：先換回去，到 ⚙ 再下載
        if (!ThemePacks.isReady(this, settings.themeId)) settings.themeId = settings.themeBeforeFox
        getSharedPreferences("keyboard", Context.MODE_PRIVATE).registerOnSharedPreferenceChangeListener(liveListener)
        clipStore = ClipboardStore(File(filesDir, "clipboard.json"), settings.clipLimit)
        emoStore = EmoticonStore(filesDir)
        shortcuts = ShortcutStore(File(filesDir, "shortcuts.json"))
        lastSoundStyle = settings.keySoundStyle
        mode = settings.lastMode.takeIf { it in settings.enabledModes } ?: settings.enabledModes.first()
        Thread {
            // 英文滑行輸入的字表
            val words = runCatching {
                assets.open("glide_words.txt").bufferedReader().readLines().mapNotNull { line ->
                    val parts = line.split(' ')
                    parts.getOrNull(1)?.toIntOrNull()?.let { parts[0] to it }
                }
            }.getOrNull()
            if (words != null) {
                val decoder = GlideDecoder(words)
                mainHandler.post { glide = decoder }
            }
            val emoji = runCatching {
                resources.openRawResource(com.startown.starkeyboard.R.raw.emoji_zh).bufferedReader().use { EmojiSearch(it.readText()) }
            }.getOrNull()
            mainHandler.post { emojiSearch = emoji }
            val source = SQLitePhraseSource.open(this)
            val plain = SQLitePhraseSource.open(this, "plain")
            val prefixes = source?.let { Bopomofo.prefixes(it.syllables()) }?.takeIf { it.isNotEmpty() }
            mainHandler.post {
                if (source != null) {
                    engine = ZhuyinEngine(source, UserPhraseModel(File(filesDir, "learned.txt"))).also { it.fuzzy = fuzzyOptions() }
                    composer.validPrefixes = prefixes
                    composer.validSyllables = source.syllables().toSet()
                }
                if (plain != null) {
                    pinyinEngine = PinyinEngine(ZhuyinEngine(plain, UserPhraseModel(File(filesDir, "learned-pinyin.txt")), toneless = true), plain.pinyinTable())
                    converter = ChineseConverter { plain.simplified(it) }
                }
            }
        }.start()
        (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).addPrimaryClipChangedListener(clipListener)
        runCatching {
            val tsm = getSystemService(Context.TEXT_SERVICES_MANAGER_SERVICE) as TextServicesManager
            spellSession = tsm.newSpellCheckerSession(null, Locale.ENGLISH, this, true)
        }
    }

    override fun onDestroy() {
        getSharedPreferences("keyboard", Context.MODE_PRIVATE).unregisterOnSharedPreferenceChangeListener(liveListener)
        soundPool?.release()
        soundPool = null
        (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).removePrimaryClipChangedListener(clipListener)
        spellSession?.close()
        ink.close()
        super.onDestroy()
    }

    private fun fuzzyOptions() = ZhuyinEngine.FuzzyOptions(settings.fuzzyKeys, settings.fuzzyTones, settings.fuzzyPhonetic)

    override fun onEvaluateFullscreenMode() = false

    override fun onCreateInputView(): View {
        sizeBar = null
        val r = FrameLayout(this)
        bgImage = Backdrop(this)
        tint = Backdrop(this)
        r.addView(bgImage, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
        r.addView(tint, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
        column = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; clipChildren = false }
        topBar = TopBar(this, style)
        content = FrameLayout(this).apply { clipChildren = false }
        keyboard = KeyboardView(this, style)
        content.addView(keyboard, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
        folderNameBox = FolderNameBox(this, onSave = { confirmEditor() }, onCancel = {
            // 改剪貼簿的 endEditor 自己會打開剪貼簿
            val wasClip = editorPurpose == EditorPurpose.CLIPBOARD_ITEM
            val wasEmoji = editorPurpose == EditorPurpose.EMOJI_SEARCH
            endEditor()
            if (wasEmoji) openPanel(PanelKind.EMOJI) else if (!wasClip) openPanel(PanelKind.CLIPBOARD)
        })
        // 改剪貼簿：點文字就把游標移過去（按住空白鍵滑也可以）
        folderNameBox.onTapIndex = { i ->
            val t = editorText
            if (t != null && editorPurpose == EditorPurpose.CLIPBOARD_ITEM) {
                if (isComposing) commitAll()
                editorCursor = i.coerceIn(0, (editorText ?: t).length)
                refreshTopBar()
            }
        }
        folderNameBox.visibility = View.GONE
        column.addView(folderNameBox, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, (84 * dp).toInt()))
        column.addView(topBar, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, (settings.candidateBarHeight * dp).toInt()))
        topBar.candidateFontSp = 23f * settings.candidateBarHeight / 50f
        column.addView(content, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, contentHeight()))
        r.addView(column, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT))
        toastView = TextView(this).apply {
            textSize = 13f
            gravity = Gravity.CENTER
            setPadding((14 * dp).toInt(), (8 * dp).toInt(), (14 * dp).toInt(), (8 * dp).toInt())
            alpha = 0f
            maxLines = 2
        }
        r.addView(toastView, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL or Gravity.TOP).apply {
            topMargin = (54 * dp).toInt()
        })
        root = r
        wire()
        applyStyle()
        rebuildKeys()
        refreshTopBar()
        return r
    }

    override fun onStartInputView(info: EditorInfo?, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        emoStore.load()
        shortcuts.load()
        clipStore.load()
        if (mode !in settings.enabledModes) mode = settings.enabledModes.first()
        resetComposition()
        // 背景照片輪播（剛挑好照片要調整時不換）
        if (!settings.adjustPhotoPending) settings.rotatePhoto()
        applyStyle()
        captureClipboard()
        checkForUpdate()
        rebuildKeys()
        updateAutoShift()
        refreshTopBar()
        offerPaste()
        // 剛在 App 挑了照片：直接進入調整照片（等版面排好才知道鍵盤多大）
        if (settings.adjustPhotoPending && settings.hasBackground) {
            settings.adjustPhotoPending = false
            root?.post { startPhotoAdjust() }
        }
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        finishPhotoAdjust()
        resetComposition()
        super.onFinishInputView(finishingInput)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (root != null) rebuildKeys()
    }

    private fun resetComposition() {
        composer.clear()
        zyCursor = null
        kanaBuffer = ""
        pinyinBuffer = ""
        hangul.reset()
        hangulComposing = false
        candidates = emptyList()
        suggestions = emptyList()
        currentInputConnection?.finishComposingText()
    }

    private fun wire() {
        keyboard.onKey = { handle(it) }
        // 手指一按下去就震動、出聲（不用等放開）
        keyboard.onPress = { big -> feedback(big) }
        keyboard.onRelease = { big -> if (settings.keySound) playReleaseSound(big) }
        keyboard.onLongPress = { showImePicker() }
        keyboard.onCursorMove = { steps -> moveCursor(steps); cursorTick() }   // 注音中間、編輯框的游標都在 moveCursor 裡處理
        keyboard.onCursorMode = { on -> if (on) cursorTick() }
        keyboard.onCursorLine = { dir ->
            cursorTick()
            // 文字框自己會照畫面上的行換到上一行／下一行
            if (!isComposing && editorText == null) {
                currentInputConnection?.let { ic ->
                    finishHangul()
                    val code = if (dir > 0) KeyEvent.KEYCODE_DPAD_DOWN else KeyEvent.KEYCODE_DPAD_UP
                    ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
                    ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
                }
            }
        }
        keyboard.onGlide = { path, centers, kw -> glideTyped(path, centers, kw) }
        keyboard.onDeleteWord = { deleteWordBackward() }
        // 鍵盤大小變了，液態玻璃透出來的照片位置要跟著重算
        keyboard.addOnLayoutChangeListener { _, l, t, r, b, ol, ot, or, ob -> if (r - l != or - ol || b - t != ob - ot) updateGlass() }
        topBar.onScriptToggle = {
            if (mode == InputMode.PINYIN) {
                settings.pinyinSimplified = !settings.pinyinSimplified
                clearSuggestions()
                updateCandidates()
            }
        }
        topBar.onToolbar = { toolbarTapped(it) }
        // 點選字也有按鍵聲和震動
        topBar.onCandidate = { feedback(); selectCandidate(it, true) }
        topBar.onCandidateLongPress = { removeCandidate(it) }
        topBar.onTrailing = { trailing ->
            when (trailing) {
                Trailing.EXPAND -> toggleCandidatePanel()
                Trailing.CLOSE -> {
                    // 搜尋剪貼簿：✕ 回到剪貼簿
                    if (editorResult == null && editorText != null && editorPurpose == EditorPurpose.CLIPBOARD_SEARCH) {
                        endEditor(); openPanel(PanelKind.CLIPBOARD)
                    } else if (editorResult == null && editorText != null && editorPurpose == EditorPurpose.EMOJI_SEARCH) {
                        endEditor(); openPanel(PanelKind.EMOJI)
                    } else if (editorResult != null) endEditor() else {
                        if (suggestionSource == SuggestionSource.HANDWRITING) handwriting?.clear()
                        clearSuggestions()
                    }
                }
            }
        }
        topBar.onEditor = onEditor@{ confirm ->
            if (quick != null) {
                // 快速翻譯：「還原」放回原文；✕ 留著翻譯
                if (confirm) restoreQuickTranslate() else { quick = null; refreshTopBar() }
                return@onEditor
            }
            if (confirm) confirmEditor() else endEditor()
        }
        topBar.onEditorExtra = onExtra@{
            val q = quick
            if (q != null) {
                val targets = Translator.targets
                val i = maxOf(0, targets.indexOfFirst { it.code == settings.translateTarget })
                settings.translateTarget = targets[(i + 1) % targets.size].code
                runQuickTranslate(q.first)
                return@onExtra
            }
            editorExtraTapped()
        }
        topBar.onEditorSource = onEditorSource@{
            quick?.let { q ->
                val codes = listOf("auto") + Translator.targets.map { it.code }
                val i = maxOf(0, codes.indexOf(settings.translateSource))
                settings.translateSource = codes[(i + 1) % codes.size]
                runQuickTranslate(q.first)
                return@onEditorSource
            }
            // 新增表符、符號、快捷片語：把剪貼簿的文字貼進編輯框
            if (editorPurpose == EditorPurpose.EMOTICON || editorPurpose == EditorPurpose.SYMBOL || editorPurpose == EditorPurpose.SHORTCUT_PHRASE) {
                pasteIntoEditor()
                return@onEditorSource
            }
            // 原文語言：自動 → 英文 → 日文 → … 輪流換
            val codes = listOf("auto") + Translator.targets.map { it.code }
            val i = maxOf(0, codes.indexOf(settings.translateSource))
            settings.translateSource = codes[(i + 1) % codes.size]
            refreshTopBar()
        }
    }

    private fun showImePicker() {
        (getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).showInputMethodPicker()
    }

    private fun placeZyCursor(c: Int) {
        val n = composer.keys.size
        zyCursor = if (c >= n) null else maxOf(0, c)
    }

    private fun moveCursor(steps: Int) {
        // 打注音打到一半：游標在注音裡移動，可以只改打錯的那一個（像 iPhone 內建注音）
        if (mode == InputMode.ZHUYIN && pinyinBuffer.isEmpty() && kanaBuffer.isEmpty() && composer.isComposing) {
            val n = composer.keys.size
            val c = ((zyCursor ?: n) + steps).coerceIn(0, n)
            zyCursor = if (c == n) null else c
            refreshTopBar()
            return
        }
        if (isComposing) return
        // 在編輯框裡（例如改剪貼簿）：移動編輯框自己的游標
        val ec = editorCursor
        val et = editorText
        if (ec != null && et != null) {
            var i = ec.coerceIn(0, et.length)
            repeat(kotlin.math.abs(steps)) {
                if (steps < 0 && i > 0) i = et.offsetByCodePoints(i, -1)
                if (steps > 0 && i < et.length) i = et.offsetByCodePoints(i, 1)
            }
            editorCursor = i
            refreshTopBar()
            return
        }
        val ic = currentInputConnection ?: return
        finishHangul()
        val code = if (steps > 0) KeyEvent.KEYCODE_DPAD_RIGHT else KeyEvent.KEYCODE_DPAD_LEFT
        repeat(kotlin.math.abs(steps)) {
            ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
            ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
        }
    }

    // ===== 按鍵 =====

    private fun handle(spec: KeySpec) {
        if (quick != null) {
            quick = null
            refreshTopBar()
        }
        val pending = lastAutocorrect
        lastAutocorrect = null
        val action = spec.action
        if (action == KeyAction.Backspace && pending != null && revertAutocorrect(pending)) return
        if (action !is KeyAction.Jamo && action != KeyAction.Backspace && action != KeyAction.Shift) finishHangul()
        when (action) {
            is KeyAction.Text -> KeySpec.PAIRS[action.s]?.let { typePair(it.first, it.second) } ?: typeText(action.s)
            is KeyAction.Zhuyin -> typeZhuyin(action.c)
            is KeyAction.Jamo -> typeJamo(action.c)
            is KeyAction.Romaji -> typeRomaji(action.c)
            is KeyAction.Pinyin -> typePinyin(action.c)
            is KeyAction.Layer -> { layer = action.layer; rebuildKeys() }
            is KeyAction.Panel -> openPanel(action.kind)
            KeyAction.Backspace -> backspace()
            KeyAction.Space -> space()
            KeyAction.Return -> returnKey()
            KeyAction.Shift -> toggleShift()
            KeyAction.NextMode -> switchMode()
            KeyAction.ClearCanvas -> { handwriting?.clear(); clearSuggestions() }
            KeyAction.ToggleWidth -> {
                settings.fullWidthSymbols = !settings.fullWidthSymbols
                toast(if (settings.fullWidthSymbols) "全形：（）：；？！" else "半形：():;?!")
                rebuildKeys()
            }
        }
    }

    /** 成對的符號：打出一組，游標停在中間（「|」、```|```） */
    private fun typePair(open: String, close: String) {
        if (isComposing) commitAll()
        clearSuggestions()
        if (editorText != null && editorResult == null) {
            output(open + close)
            return
        }
        val ic = currentInputConnection ?: return
        ic.beginBatchEdit()
        ic.commitText(open, 1)
        ic.commitText(close, 0)   // 0＝游標放在剛打的字前面，也就是一組的中間
        ic.endBatchEdit()
    }

    private fun typeText(s: String) {
        if (isComposing) commitAll()
        clearSuggestions()
        if (mode == InputMode.ENGLISH && s in listOf(".", ",", "!", "?", ";", ":")) applyAutocorrect()
        output(s)
        if (shift == ShiftState.ON) {
            shift = ShiftState.OFF
            rebuildKeys()
        }
        updateSpelling()
    }

    /** 最近的按鍵紀錄（注音被拆開時，使用者可以複製給開發的人看）：時間差、按了什麼、之後組字區長怎樣 */
    private val zyLog = ArrayDeque<String>()
    private var zyLogTime = 0L

    private fun zyNote(what: String) {
        val now = android.os.SystemClock.uptimeMillis()
        val gap = if (zyLogTime == 0L) 0 else now - zyLogTime
        zyLogTime = now
        zyLog.addLast("+${gap}ms $what → [${composer.readings.joinToString(" ")}]")
        while (zyLog.size > 80) zyLog.removeFirst()
    }

    private fun copyTypingLog() {
        val text = "糯糯鍵盤 v${BuildInfo.current(this)} Android 打字紀錄\n" + zyLog.joinToString("\n")
        (getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager)
            .setPrimaryClip(android.content.ClipData.newPlainText("打字紀錄", text))
        toast("已複製 ${zyLog.size} 筆紀錄，貼給開發的人")
    }

    private fun typeZhuyin(c: Char) {
        suggestions = emptyList()
        if (Bopomofo.kind(c) != null) mainHandler.post { zyNote(c.toString()) }
        if (Bopomofo.kind(c) == null) {
            refreshTopBar()
            return
        }
        zyCursor?.let { i ->
            val keys = composer.keys.toMutableList()
            val at = minOf(i, keys.size)
            keys.add(at, c)
            composer.replay(keys)
            placeZyCursor(at + 1)
            refreshTopBar()
            scheduleCandidates()
            return
        }
        // 新的一串開始：記下游標前面已經打好的字，整句選字從那裡接下去
        if (composer.syllables.isEmpty()) {
            zhPicks.clear()
            zhOffTop = false
            zhExplicit = true
            val before = editorText ?: currentInputConnection?.getTextBeforeCursor(8, 0)?.toString().orEmpty()
            engine?.setContext(if (settings.associations) before else "")
        }
        composer.input(c, android.os.SystemClock.uptimeMillis() / 1000.0)
        if (composer.syllables.size > 180) {
            val count = composer.syllables.size - 8
            val text = ZhuyinEngine.commit(synchronized(dictLock) { engine?.bestSegments(composer.readings.take(count)) }?.joinToString("") { it.text } ?: "")
            composer.removeFirst(count)
            zyCursor = null
            if (text.isNotEmpty()) output(text)
        }
        refreshTopBar()
        scheduleCandidates()
    }

    /** 選字在背景算。空白和換行仍用 updateCandidates，因為那時候就要用結果決定送不送出。 */
    private fun scheduleCandidates() {
        val generation = ++candidateGeneration
        val readings = composer.readings.toList()
        val eng = engine
        candidateThread.execute {
            val list = if (readings.isEmpty() || eng == null) emptyList() else synchronized(dictLock) { eng.candidates(readings) }.mapNotNull {
                val text = ZhuyinEngine.commit(it.text)
                if (text.isEmpty()) null else Candidate(text, it.span, it.kind)
            }
            mainHandler.post {
                if (generation != candidateGeneration) return@post
                if (pinyinBuffer.isNotEmpty() || kanaBuffer.isNotEmpty()) return@post
                candidates = withRawZhuyin(withShortcuts(list).filter { it.text.isNotEmpty() && ZhuyinEngine.commit(it.text) == it.text })
                candidatePanel?.setCandidates(candidates.map { it.text })
                refreshTopBar()
                refreshReturnTitle()
            }
        }
    }

    private fun typePinyin(c: Char) {
        suggestions = emptyList()
        if (c == '\'' &&(pinyinBuffer.isEmpty() || pinyinBuffer.endsWith("'"))) return
        pinyinBuffer += c
        if (pinyinBuffer.length >= 60) {
            commitAll()
            return
        }
        updateCandidates()
    }

    /** 拼音模式要不要轉成簡體 */
    private fun simplify(s: String): String {
        val c = converter
        return if (mode == InputMode.PINYIN && settings.pinyinSimplified && c != null) c.convert(s) else s
    }

    private fun typeRomaji(c: Char) {
        suggestions = emptyList()
        kanaBuffer += c
        if (kanaBuffer.length >= 60) {
            commitAll()
            return
        }
        updateCandidates()
    }

    private fun typeJamo(c: Char) {
        clearSuggestions()
        val out = hangul.input(c)
        if (editorText != null) {
            // 編輯框裡：只把拼完的字放進去，正在拼的顯示在後面
            editorInsert(out.commit)
            refreshTopBar()
        } else {
            val ic = currentInputConnection
            if (out.commit.isNotEmpty()) ic?.commitText(out.commit, 1)
            if (out.composing.isNotEmpty()) ic?.setComposingText(out.composing, 1)
        }
        hangulComposing = out.composing.isNotEmpty()
        if (shift == ShiftState.ON) {
            shift = ShiftState.OFF
            rebuildKeys()
        }
    }

    private fun finishHangul() {
        if (!hangulComposing) return
        if (editorText != null) {
            editorInsert(hangul.composing)
            refreshTopBar()
        } else {
            currentInputConnection?.finishComposingText()
        }
        hangul.reset()
        hangulComposing = false
    }

    /** 長按刪除久了：注音還在組字就照常一個一個刪；沒有在組字就一次刪一段（英文一個字、中文最多四個字、連續的空白） */
    private fun deleteWordBackward() {
        val ic = currentInputConnection
        if (isComposing || editorText != null || ic == null) { backspace(); return }
        val before = ic.getTextBeforeCursor(64, 0)?.toString().orEmpty()
        if (before.isEmpty()) { backspace(); return }
        val n = DeleteChunk.length(before)
        ic.deleteSurroundingText(n, 0)
    }

    private fun backspace() {
        if (composer.isComposing) mainHandler.post { zyNote("刪除") }
        if (pinyinBuffer.isNotEmpty()) {
            pinyinBuffer = pinyinBuffer.dropLast(1)
            updateCandidates()
            return
        }
        if (kanaBuffer.isNotEmpty()) {
            kanaBuffer = kanaBuffer.dropLast(1)
            updateCandidates()
            return
        }
        if (composer.isComposing) {
            zyCursor?.let { i ->
                if (i > 0) {
                    val keys = composer.keys.toMutableList()
                    keys.removeAt(i - 1)
                    composer.replay(keys)
                    placeZyCursor(i - 1)
                }
                updateCandidates()
                return
            }
            composer.backspace()
            updateCandidates()
            return
        }
        if (composer.consumeStrayTone()) {
            updateCandidates()
            return
        }
        if (hangulComposing && hangul.backspace()) {
            val c = hangul.composing
            if (editorText == null) currentInputConnection?.setComposingText(c, 1)
            hangulComposing = c.isNotEmpty()
            if (!hangulComposing) currentInputConnection?.finishComposingText()
            return
        }
        finishHangul()
        clearSuggestions()
        deleteOutput()
        updateAutoShift()
        updateSpelling()
    }

    private fun space() {
        if (composer.isComposing) mainHandler.post { zyNote("空白") }
        if (mode == InputMode.ZHUYIN && layer == KeyboardLayer.LETTERS && composer.isComposing && zyCursor != null) {
            // 游標在注音中間：空白鍵打一聲
            val i = zyCursor!!
            val keys = composer.keys.toMutableList()
            keys.add(minOf(i, keys.size), ZhuyinComposer.FIRST_TONE)
            composer.replay(keys)
            placeZyCursor(i + 1)
            updateCandidates()
            return
        }
        if (mode == InputMode.ZHUYIN && layer == KeyboardLayer.LETTERS && composer.hasPendingSyllable) {
            // 空白鍵＝一聲。沒打完的音節留在組字區，不直接送出預選的字。
            composer.confirmSyllable(android.os.SystemClock.uptimeMillis() / 1000.0)
            updateCandidates()
            return
        }
        if (mode == InputMode.ZHUYIN && layer == KeyboardLayer.LETTERS && composer.isComposing) {
            val unfinished = composer.syllables.any { it.open }
            val top = candidates.firstOrNull()
            val coversAll = top != null && top.span == composer.readings.size && top.kind != Candidate.Kind.LITERAL
            if (unfinished || !coversAll) {
                updateCandidates()
                return
            }
            selectCandidate(0, false)
            return
        }
        composer.consumeStrayTone()
        if (isComposing) {
            if (candidates.isEmpty()) commitAll() else selectCandidate(0, false)
            return
        }
        if (suggestionSource == SuggestionSource.HANDWRITING && suggestions.isNotEmpty()) {
            selectCandidate(0, false)
            return
        }
        clearSuggestions()
        val now = System.currentTimeMillis()
        // 英文：快速按兩下空白變成句號
        if (mode == InputMode.ENGLISH && editorText == null && now - lastSpaceTime < 400) {
            val before = currentInputConnection?.getTextBeforeCursor(2, 0)?.toString() ?: ""
            if (before.length == 2 && before[1] == ' ' && before[0].isLetterOrDigit()) {
                deleteOutput()
                output(". ")
                lastSpaceTime = 0
                updateAutoShift()
                return
            }
        }
        // 中文：快速按兩下空白變成「。」（前面是字才換）
        if ((mode == InputMode.ZHUYIN || mode == InputMode.PINYIN || mode == InputMode.HANDWRITING) && editorText == null && now - lastSpaceTime < 400) {
            val before = currentInputConnection?.getTextBeforeCursor(2, 0)?.toString() ?: ""
            if (before.length == 2 && before[1] == ' ' && before[0].isLetterOrDigit()) {
                deleteOutput()
                output("。")
                lastSpaceTime = 0
                clearSuggestions()
                return
            }
        }
        applyAutocorrect()
        lastSpaceTime = now
        output(" ")
        updateAutoShift()
    }

    private fun returnKey() {
        if (isComposing) {
            // 拼音打到一半按換行：送出打的英文字母（例如 apps），不是中文候選字
            commitAll(rawPinyin = true)
            return
        }
        if (editorResult != null) {
            selectCandidate(0, false)
            return
        }
        if (editorText != null) {
            confirmEditor()
            return
        }
        clearSuggestions()
        val info = currentInputEditorInfo
        val action = (info?.imeOptions ?: 0) and EditorInfo.IME_MASK_ACTION
        val noEnterAction = ((info?.imeOptions ?: 0) and EditorInfo.IME_FLAG_NO_ENTER_ACTION) != 0
        if (!noEnterAction && action != EditorInfo.IME_ACTION_NONE && action != EditorInfo.IME_ACTION_UNSPECIFIED) {
            currentInputConnection?.performEditorAction(action)
        } else {
            sendDownUpKeyEvents(KeyEvent.KEYCODE_ENTER)
        }
        updateAutoShift()
    }

    private fun toggleShift() {
        val now = System.currentTimeMillis()
        val quick = now - lastShiftTap < 350
        shift = when (shift) {
            ShiftState.OFF -> ShiftState.ON
            ShiftState.ON -> if (quick) ShiftState.LOCKED else ShiftState.OFF
            ShiftState.LOCKED -> ShiftState.OFF
        }
        lastShiftTap = now
        rebuildKeys()
    }

    private fun updateAutoShift() {
        if (mode != InputMode.ENGLISH || layer != KeyboardLayer.LETTERS || shift == ShiftState.LOCKED || editorText != null) return
        val info = currentInputEditorInfo ?: return
        val caps = currentInputConnection?.getCursorCapsMode(info.inputType) ?: 0
        val want = if (caps != 0) ShiftState.ON else ShiftState.OFF
        if (want != shift) {
            shift = want
            rebuildKeys()
        }
    }

    private fun switchMode() {
        commitAll()
        finishHangul()
        clearSuggestions()
        val modes = settings.enabledModes
        val i = modes.indexOf(mode)
        mode = if (i >= 0) modes[(i + 1) % modes.size] else modes.first()
        settings.lastMode = mode
        layer = KeyboardLayer.LETTERS
        shift = ShiftState.OFF
        rebuildKeys()
        updateAutoShift()
    }

    private val nextModeTitle: String
        get() {
            val modes = settings.enabledModes
            if (modes.size <= 1) return mode.short
            val i = maxOf(0, modes.indexOf(mode))
            return modes[(i + 1) % modes.size].short
        }

    // ===== 輸出（用編輯框時打到編輯框，平常打到 App） =====

    private fun output(s: String) {
        if (s.isEmpty()) return
        if (editorText != null && editorResult == null) {
            editorInsert(s)
            refreshTopBar()
            return
        }
        currentInputConnection?.commitText(s, 1)
    }

    /// 把字放進編輯框（有游標就插在游標的位置）
    private fun editorInsert(s: String) {
        val t = editorText ?: ""
        val c = editorCursor
        if (c == null) { editorText = t + s; return }
        val i = c.coerceIn(0, t.length)
        editorText = t.substring(0, i) + s + t.substring(i)
        editorCursor = i + s.length
    }

    /// 編輯框顯示的字：有游標時只顯示游標附近，正在拼的字和 ▏ 放在游標的位置
    private fun editorDisplay(t: String, pending: String = ""): String {
        val c = editorCursor ?: return t + pending
        val i = c.coerceIn(0, t.length)
        val before = t.substring(0, i)
        val after = t.substring(i)
        val b = if (before.codePointCount(0, before.length) > 14) "…" + before.substring(before.offsetByCodePoints(before.length, -14)) else before
        val a = if (after.codePointCount(0, after.length) > 10) after.substring(0, after.offsetByCodePoints(0, 10)) + "…" else after
        return b + pending + "▏" + a
    }

    private fun deleteOutput() {
        val t = editorText
        if (t != null && editorResult == null) {
            val c = editorCursor
            if (c != null) {
                if (c > 0 && c <= t.length) {
                    val start = t.offsetByCodePoints(c, -1)
                    editorText = t.removeRange(start, c)
                    editorCursor = start
                }
            } else if (t.isNotEmpty()) editorText = t.substring(0, t.offsetByCodePoints(t.length, -1))
            refreshTopBar()
            return
        }
        val ic = currentInputConnection ?: return
        val selected = ic.getSelectedText(0)
        when {
            !selected.isNullOrEmpty() -> ic.commitText("", 1)
            ic.getTextBeforeCursor(1, 0).isNullOrEmpty() -> sendDownUpKeyEvents(KeyEvent.KEYCODE_DEL)
            else -> ic.deleteSurroundingTextInCodePoints(1, 0)
        }
    }

    /** 注音、日文組字時，把正在打的字顯示在輸入框裡（底下有底線） */
    private fun syncComposing() {
        if (editorText != null) return
        val ic = currentInputConnection ?: return
        if (isComposing) ic.setComposingText(compositionText, 1) else ic.finishComposingText()
    }

    // ===== 選字（注音、日文） =====

    private fun updateCandidates() {
        candidateGeneration++
        candidateOriginals = emptyList()
        candidates = when {
            pinyinBuffer.isNotEmpty() -> {
                // 拼音：查到的是繁體，要的話轉成簡體；轉完一樣的只留一個
                val seen = HashSet<String>()
                val list = ArrayList<Candidate>()
                val originals = ArrayList<String>()
                for (c in pinyinEngine?.candidates(pinyinBuffer) ?: emptyList()) {
                    val shown = simplify(c.text)
                    if (!seen.add(shown)) continue
                    list.add(c.copy(text = shown))
                    originals.add(c.text)
                }
                candidateOriginals = originals
                list
            }
            kanaBuffer.isNotEmpty() -> {
                val hira = Romaji.finalize(kanaBuffer)
                listOf(hira, Romaji.katakana(hira), kanaBuffer).distinct().map { Candidate(it, 0, Candidate.Kind.PHRASE) }
            }
            composer.readings.isEmpty() -> emptyList()
            else -> safely { synchronized(dictLock) { engine?.candidates(composer.readings) } }?.mapNotNull {
                val text = ZhuyinEngine.commit(it.text)
                if (text.isEmpty()) null else Candidate(text, it.span, it.kind)
            } ?: emptyList()
        }
        if (composer.readings.isNotEmpty() && pinyinBuffer.isEmpty() && kanaBuffer.isEmpty()) {
            candidates = withRawZhuyin(withShortcuts(candidates))
        }
        if (!isComposing) {
            currentInputConnection?.setComposingText("", 1)
            closeCandidatePanel()
        }
        syncComposing()
        candidatePanel?.setCandidates(candidates.map { it.text })
        refreshTopBar()
        refreshReturnTitle()
    }

    // ===== 英文滑行輸入 =====

    private fun glideTyped(path: List<Pt>, centers: Map<Char, Pt>, keyWidth: Float) {
        val decoder = glide
        if (decoder == null) {
            toast("英文字表還在載入，等一下再試")
            return
        }
        val words = safely { decoder.decode(path, centers, keyWidth) } ?: emptyList()
        if (words.isEmpty()) {
            toast("沒認出來，再滑一次看看")
            return
        }
        val shaped = words.map { w ->
            when (shift) {
                ShiftState.LOCKED -> w.uppercase()
                ShiftState.ON -> w.replaceFirstChar { it.uppercase() }
                else -> w
            }
        }
        // 前面是字的話先補一個空白
        val before = if (editorText != null) editorText!!.takeLast(1) else currentInputConnection?.getTextBeforeCursor(1, 0)?.toString() ?: ""
        val prefix = if (before.isNotEmpty() && !before.last().isWhitespace() && before.last() !in "([{\"'") " " else ""
        output(prefix + shaped[0])
        if (shift == ShiftState.ON) {
            shift = ShiftState.OFF
            rebuildKeys()
        }
        if (editorText != null) return
        lastGlide = shaped[0]
        suggestions = shaped
        suggestionSource = SuggestionSource.GLIDE
        refreshTopBar()
    }

    /** 選字出錯時不要讓整個鍵盤當掉：記下原因，這次就當成查不到 */
    private fun <T> safely(block: () -> T?): T? = try {
        block()
    } catch (e: Exception) {
        CrashLog.record(this, e)
        null
    }

    /** 直接送出注音本身（例如 ㄓㄜㄧㄤㄇ）：放在第 4 個（前面是最常用的字詞） */
    private fun withRawZhuyin(list: List<Candidate>): List<Candidate> {
        val raw = composer.keys.filter { it != 'ˉ' && it != '*' && it != '~' && it != ' ' }.joinToString("")
        if (raw.isEmpty() || list.any { it.text == raw }) return list
        val at = minOf(3, list.size)
        return list.take(at) + Candidate(raw, composer.readings.size, Candidate.Kind.RAW) + list.drop(at)
    }

    /** 快捷片語：打的字（整句）或注音（例如 ㄉㄓ）和縮寫一樣，就把片語放在第二個 */
    private fun withShortcuts(list: List<Candidate>): List<Candidate> {
        if (shortcuts.items.isEmpty()) return list
        val typed = composer.readings.joinToString("") { r -> r.filter { Bopomofo.TONES.indexOf(it) < 0 && it != '*' } }
        val phrases = listOfNotNull(list.firstOrNull()?.text, typed).flatMap { shortcuts.matching(it) }.distinct()
        if (phrases.isEmpty()) return list
        val extra = phrases.map { Candidate(it, composer.readings.size, Candidate.Kind.LITERAL) }
        val at = minOf(1, list.size)
        return list.take(at) + extra + list.drop(at)
    }

    private val compositionText: String
        get() {
            if (pinyinBuffer.isNotEmpty()) return pinyinEngine?.display(pinyinBuffer) ?: pinyinBuffer
            if (kanaBuffer.isNotEmpty()) {
                val (kana, rest) = Romaji.convert(kanaBuffer)
                return kana + rest
            }
            // 游標在注音中間：改顯示注音，用 ▏ 標出游標
            zyCursor?.let { c ->
                val k = composer.keys
                if (c < k.size) return ZhuyinComposer.display(k.subList(0, c)) + "▏" + ZhuyinComposer.display(k.subList(c, k.size))
            }
            // 正在打的字也先預覽成中文（還沒打聲調、只打開頭都可以）
            if (composer.readings.isEmpty()) return ""
            return ZhuyinEngine.commit(candidates.firstOrNull()?.text ?: "")
        }

    /** 長按候選字：這個詞不要了，之後不再出現（⚙ 可以找回來） */
    private fun removeCandidate(i: Int) {
        if (!composer.isComposing || pinyinBuffer.isNotEmpty() || kanaBuffer.isNotEmpty()) return
        val c = candidates.getOrNull(i) ?: return
        val e = engine ?: return
        if (c.kind != Candidate.Kind.PHRASE) return
        if (c.text.length < 2) { toast("單字不能移除，只能移除詞"); return }
        synchronized(dictLock) { e.block(c.text) }
        feedback()
        toast("已移除「${c.text}」，之後不會再出現\n要找回來：⚙ › 其他 ›「找回移除的詞」")
        updateCandidates()
    }

    private fun selectCandidate(i: Int, learn: Boolean) {
        // 搜尋剪貼簿：點找到的那一筆就貼上
        if (editorText != null && editorResult == null && editorPurpose == EditorPurpose.CLIPBOARD_SEARCH && !isComposing) {
            val item = clipResults.getOrNull(i) ?: return
            endEditor()
            currentInputConnection?.commitText(item.text, 1)
            return
        }
        // 搜尋表情：點了就打出去，搜尋框留著（可以連續點好幾個）
        if (editorText != null && editorResult == null && editorPurpose == EditorPurpose.EMOJI_SEARCH && !isComposing) {
            val e = emojiResults.getOrNull(i) ?: return
            currentInputConnection?.commitText(e, 1)
            emoStore.pushRecent(e, PanelKind.EMOJI.name)
            return
        }
        editorResult?.let { r ->
            val chosen = r.items.getOrNull(i)
            editorResult = null
            if (chosen != null) {
                editorText = null
                editorCursor = null
                currentInputConnection?.commitText(chosen, 1)
                rebuildKeys()
            }
            refreshTopBar()
            refreshReturnTitle()
            return
        }
        if (pinyinBuffer.isNotEmpty()) {
            val c = candidates.getOrNull(i) ?: return
            val original = candidateOriginals.getOrNull(i) ?: c.text
            val p = pinyinEngine
            if (p != null) {
                if (learn && c.kind != Candidate.Kind.LITERAL) {
                    p.engine.learn(p.readings(p.segment(pinyinBuffer)).take(c.span), original)
                }
                pinyinBuffer = pinyinBuffer.drop(p.consumedLength(pinyinBuffer, c.span)).trimStart('\'')
            } else {
                pinyinBuffer = ""
            }
            output(c.text)
            if (pinyinBuffer.isNotEmpty()) {
                updateCandidates()
            } else {
                candidates = emptyList()
                candidateOriginals = emptyList()
                closeCandidatePanel()
                showAssociations(original)
                refreshReturnTitle()
            }
            return
        }
        if (kanaBuffer.isNotEmpty()) {
            val text = candidates.getOrNull(i)?.text ?: return
            kanaBuffer = ""
            candidates = emptyList()
            closeCandidatePanel()
            output(text)
            refreshTopBar()
            refreshReturnTitle()
            return
        }
        if (composer.isComposing) {
            val c = candidates.getOrNull(i) ?: return
            mainHandler.post { zyNote("選「${c.text}」") }
            // 只有「直接送出注音」那一個候選會留下注音符號，其他一律拿掉
            val text = if (c.kind == Candidate.Kind.RAW) c.text else ZhuyinEngine.commit(c.text)
            val used = composer.readings.take(c.span)
            val sentenceOk = c.kind == Candidate.Kind.SENTENCE &&
                synchronized(dictLock) { engine?.learnableSentence(used, text) } == true
            // 自己挑的字：不是第一個候選，或是以前就自己選過（已經學會排到第一個了）
            if (i > 0 || (learn && c.kind == Candidate.Kind.PHRASE &&
                    synchronized(dictLock) { engine?.userModel?.pickCount(used.joinToString("-"), text) ?: 0 } > 0)) zhOffTop = true
            if (!learn) zhExplicit = false
            if (c.kind != Candidate.Kind.LITERAL && c.kind != Candidate.Kind.RAW && text.isNotEmpty()) {
                if (learn || c.kind == Candidate.Kind.PHRASE || sentenceOk) synchronized(dictLock) { engine?.learn(used, text) }
                // 一個一個字選出來的詞：先記著，整串打完再把整個詞記起來（下次直接出現）
                zhPicks.add(used to text)
            } else {
                zhPicks.clear()
                zhExplicit = false
            }
            if (text.isNotEmpty()) output(text)
            composer.removeFirst(c.span)
            zyCursor = null
            if (composer.isComposing) {
                updateCandidates()
            } else {
                learnPicks(emptyList(), "")
                joinWithPrevious()
                zhPicks.clear()
                candidates = emptyList()
                closeCandidatePanel()
                showAssociations(text)
                refreshReturnTitle()
            }
            return
        }
        if (suggestionSource == SuggestionSource.PASTE) {
            // 剛複製的東西：點一下貼上
            pasteText?.let { output(it) }
            pasteText = null
            clearSuggestions()
            return
        }
        if (suggestionSource == SuggestionSource.GLIDE) {
            // 滑行輸入認錯了：換成點的那個字
            val choice = suggestions.getOrNull(i) ?: return
            val last = lastGlide
            val ic = currentInputConnection
            if (last != null && choice != last && ic?.getTextBeforeCursor(last.length, 0)?.toString() == last) {
                ic.deleteSurroundingText(last.length, 0)
                ic.commitText(choice, 1)
                lastGlide = choice
            }
            clearSuggestions()
            return
        }
        if (suggestionSource == SuggestionSource.SPELLING) {
            val choice = suggestions.getOrNull(i) ?: return
            val word = currentWord
            val ic = currentInputConnection
            if (choice != word) {
                ic?.deleteSurroundingText(word.length, 0)
                ic?.commitText(choice, 1)
            }
            ic?.commitText(" ", 1)
            clearSuggestions()
            updateAutoShift()
            return
        }
        val s = suggestions.getOrNull(i) ?: return
        output(s)
        if (suggestionSource == SuggestionSource.HANDWRITING) handwriting?.clear()
        // 打完標點就收起來
        if (s in PunctuationSuggestions.marks) clearSuggestions() else showAssociations(s)
    }

    /** rawPinyin：拼音照打的字母送出（拼音打到一半按換行鍵，像三星鍵盤） */
    /** 一個一個選出來的字合成一個詞記起來（再加上最後按空白送出的 rest）；字數和讀音數要對得上 */
    /** 一個字一個字分開打、每次都自己挑字：和前一個字合成一個詞記住（最多三個字，其中一段是單字） */
    private fun joinWithPrevious() {
        val r = zhPicks.flatMap { it.first }
        val t = zhPicks.joinToString("") { it.second }
        if (!zhExplicit || zhPicks.isEmpty() || r.size != t.length) { zhLastWord = null; return }
        val prev = zhLastWord
        val before = editorText ?: currentInputConnection?.getTextBeforeCursor(8, 0)?.toString().orEmpty()
        if (prev != null && (zhLastOffTop || zhOffTop) && prev.second.length + t.length <= 3 &&
            minOf(prev.second.length, t.length) == 1 && before.endsWith(prev.second + t)) {
            synchronized(dictLock) { engine?.learn(prev.first + r, prev.second + t) }
            zhLastWord = (prev.first + r) to (prev.second + t)
            zhLastOffTop = true
        } else {
            zhLastWord = r to t
            zhLastOffTop = zhOffTop
        }
    }

    private fun learnPicks(restReadings: List<String>, rest: String) {
        if (zhPicks.isEmpty()) return
        val r = zhPicks.flatMap { it.first }
        val t = zhPicks.joinToString("") { it.second }
        if (r.size != t.length) return
        synchronized(dictLock) {
            if (zhPicks.size > 1) engine?.learn(r, t)
            if (rest.isNotEmpty()) engine?.learn(r + restReadings, t + rest)
        }
    }

    private fun commitAll(rawPinyin: Boolean = false) {
        if (!isComposing) return
        val text: String
        if (pinyinBuffer.isNotEmpty()) {
            // 拼音：送出整句（第一個候選）；完全查不到就照打的字母送出
            text = (if (rawPinyin) null else candidates.firstOrNull()?.text) ?: pinyinBuffer.replace("'", "")
            pinyinBuffer = ""
            candidateOriginals = emptyList()
        } else if (kanaBuffer.isNotEmpty()) {
            text = Romaji.finalize(kanaBuffer)
            kanaBuffer = ""
        } else {
            val readings = composer.readings.toList()
            val top = candidates.firstOrNull()
            text = if (top != null && top.span == readings.size && ZhuyinEngine.commit(top.text) == top.text) {
                top.text
            } else {
                ZhuyinEngine.commit(safely { synchronized(dictLock) { engine?.bestSegments(readings) }?.joinToString("") { it.text } } ?: "")
            }
            if (text.isNotEmpty()) synchronized(dictLock) { engine?.learnCommitted(readings, text) }
            // 前面一個一個選過字、最後按空白送出剩下的：前面選的加上剩下的，整個詞記起來
            if (text.isNotEmpty() && readings.size == text.length) learnPicks(readings, text)
            zhPicks.clear()
            zhLastWord = null
            composer.clear()
            zyCursor = null
        }
        candidates = emptyList()
        closeCandidatePanel()
        if (editorText != null) output(text) else currentInputConnection?.commitText(text, 1)
        refreshTopBar()
        refreshReturnTitle()
    }

    private fun showAssociations(text: String) {
        val words = if (settings.associations && editorText == null && (mode == InputMode.ZHUYIN || mode == InputMode.HANDWRITING)) {
            engine?.associations(text) ?: emptyList()
        } else if (settings.associations && editorText == null && mode == InputMode.PINYIN) {
            // 拼音：用繁體原文查，結果再轉簡體
            (pinyinEngine?.engine?.associations(text) ?: emptyList()).map { simplify(it) }.distinct()
        } else emptyList()
        // 中文模式：選字那排最前面放標點（和 iPhone 一樣），看起來是問句就把「？」排第一個
        suggestions = if (editorText == null && (mode == InputMode.ZHUYIN || mode == InputMode.HANDWRITING || mode == InputMode.PINYIN)) {
            val before = currentInputConnection?.getTextBeforeCursor(40, 0)?.toString() ?: ""
            val context = if (before.endsWith(text)) before else before + text
            val marks = PunctuationSuggestions.after(context)
            // 先露出兩個聯想詞和表情（打「開心」推 😊），再放其餘標點，避免標點擋住所有詞
            marks.take(1) + words.take(2) + (emojiSearch?.suggest(context) ?: EmojiSuggestions.after(context)) + marks.drop(1) + words.drop(2)
        } else words
        suggestionSource = SuggestionSource.ASSOCIATION
        refreshTopBar()
    }

    private fun clearSuggestions() {
        if (suggestions.isEmpty()) return
        suggestions = emptyList()
        refreshTopBar()
    }

    private fun refreshTopBar() {
        if (root == null) return
        topBar.scriptTitle = if (mode == InputMode.PINYIN && editorResult == null) (if (settings.pinyinSimplified) "簡" else "繁") else null
        val tr = editorResult
        val ed = editorText
        val namingFolder = ed != null && editorPurpose == EditorPurpose.CLIPBOARD_CATEGORY
        // 改剪貼簿：用和新增資料夾一樣的小對話框
        val editingClip = ed != null && tr == null && editorPurpose == EditorPurpose.CLIPBOARD_ITEM
        // 搜尋剪貼簿：小框打關鍵字，候選列列出找到的
        val searchingClip = ed != null && tr == null && editorPurpose == EditorPurpose.CLIPBOARD_SEARCH
        // 搜尋表情：小框打中文，候選列列出找到的表情
        val searchingEmoji = ed != null && tr == null && editorPurpose == EditorPurpose.EMOJI_SEARCH
        folderNameBox.visibility = if (namingFolder || editingClip || searchingClip || searchingEmoji) View.VISIBLE else View.GONE
        if (searchingClip) {
            clipResults = searchClipboard(ed ?: "")
            folderNameBox.updateSearch(ed ?: "", if (isComposing) compositionText else "", style)
        }
        if (searchingEmoji) {
            emojiResults = emojiSearch?.search(ed ?: "") ?: emptyList()
            folderNameBox.updateSearch(ed ?: "", if (isComposing) compositionText else "", style,
                title = "🔍 搜尋表情 · 找到的會列在下面，點一下打出去",
                placeholder = "打中文，例如：蛋糕、愛心、下雨 ▏", label = "搜尋表情符號：")
        }
        (toastView.layoutParams as? FrameLayout.LayoutParams)?.let { params ->
            val margin = ((if (namingFolder) 138 else if (editingClip) 190 else 54) * dp).toInt()
            if (params.topMargin != margin) { params.topMargin = margin; toastView.layoutParams = params }
        }
        if (namingFolder) folderNameBox.update(ed ?: "", renamingCategory != null, style)
        if (editingClip) folderNameBox.updateClip(ed ?: "", editorCursor, if (isComposing) compositionText else "", style)
        val q = quick
        when {
            q != null -> {
                val name = Translator.targets.firstOrNull { it.code == settings.translateTarget }?.name ?: "英文"
                val from = Translator.targets.firstOrNull { it.code == settings.translateSource }?.name ?: "自動"
                topBar.showEditor(if (translating) "翻譯中…" else "已翻成$name・原文：", q.first, "→$name", "還原", "從：$from")
            }
            tr != null -> topBar.showCandidates(tr.title, tr.items + "✏️ 修改", Trailing.CLOSE)
            isComposing -> {
                val prefix = if (ed != null && !editingClip) editorLabel(editorPurpose) + editorDisplay(ed) + " ｜ " else ""
                topBar.showCandidates(if (ed != null) prefix + compositionText else "", candidates.map { it.text }, Trailing.EXPAND)
            }
            namingFolder && suggestions.isEmpty() -> topBar.showCandidates("用下方鍵盤輸入名稱，再按建立", emptyList(), Trailing.EXPAND)
            searchingEmoji && !isComposing -> {
                val q = ed ?: ""
                val title = if (emojiSearch == null) "表情資料還在載入，等一下再試"
                    else if (q.isEmpty()) "打想找的東西，例如：貓、生日、好累"
                    else if (emojiResults.isEmpty()) "找不到，換個說法試試" else "找到 ${emojiResults.size} 個，點一下打出去"
                topBar.showCandidates(title, emojiResults, Trailing.CLOSE)
            }
            searchingClip && !isComposing -> {
                val q = ed ?: ""
                val title = if (q.isEmpty()) "打關鍵字就會開始找（最近的在前面）" else if (clipResults.isEmpty()) "找不到，換個字試試" else "找到 ${clipResults.size} 筆，點一下貼上"
                topBar.showCandidates(title, clipResults.map { clipPreview(it.text) }, Trailing.CLOSE)
            }
            editingClip && suggestions.isEmpty() -> topBar.showCandidates("用下方鍵盤修改，改好按上面的「儲存」", emptyList(), Trailing.EXPAND)
            ed != null && (suggestions.isEmpty() || suggestionSource == SuggestionSource.ASSOCIATION) -> {
                val pending = if (hangulComposing) hangul.composing else ""
                when (editorPurpose) {
                    EditorPurpose.EMOTICON -> topBar.showEditor("新增表符：", ed + pending, "(•ᴗ•)", "儲存", "📋 貼上")
                    EditorPurpose.SYMBOL -> topBar.showEditor("新增符號：", ed + pending, "※", "儲存", "📋 貼上")
                    // 很長的地址、自我介紹：先在別的地方複製，再按「📋 貼上」
                    EditorPurpose.SHORTCUT_PHRASE -> topBar.showEditor(editorLabel(editorPurpose), editorDisplay(ed, pending), "", editorConfirmTitle(editorPurpose), "📋 貼上")
                    EditorPurpose.TRANSLATE -> {
                        val name = Translator.targets.firstOrNull { it.code == settings.translateTarget }?.name ?: "英文"
                        val from = Translator.targets.firstOrNull { it.code == settings.translateSource }?.name ?: "自動"
                        topBar.showEditor(if (translating) "翻譯中…" else "翻譯：", ed + pending, "→$name", "翻譯", "從：$from")
                    }
                    else -> topBar.showEditor(editorLabel(editorPurpose), editorDisplay(ed, pending), "", editorConfirmTitle(editorPurpose))
                }
            }
            suggestions.isNotEmpty() -> topBar.showCandidates("", suggestions, Trailing.CLOSE)
            else -> topBar.showToolbar()
        }
    }

    private fun toggleCandidatePanel() {
        if (candidatePanel != null) {
            closeCandidatePanel()
            return
        }
        val rad = radicals ?: SQLitePhraseSource.radicals(this).also { radicals = it }
        val p = CandidatePanel(this, style, { feedback(); selectCandidate(it, true) }, { closeCandidatePanel() }, { backspace() }, { rad[it] })
        p.setCandidates(candidates.map { it.text })
        // 墊一層半透明的底，而且先把後面的按鍵藏起來，候選字才不會跟按鍵疊在一起看不清楚
        p.setBackgroundColor(if (style.theme.dark) android.graphics.Color.BLACK.withAlpha(0.4f) else android.graphics.Color.WHITE.withAlpha(0.6f))
        p.isClickable = true
        content.addView(p, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
        candidatePanel = p
        keyboard.visibility = View.GONE
        handwriting?.visibility = View.GONE
    }

    private fun closeCandidatePanel() {
        val p = candidatePanel ?: return
        content.removeView(p)
        candidatePanel = null
        // 按鍵恢復（有開別的面板就維持藏著）
        if (panelView == null) {
            val showHandwriting = mode == InputMode.HANDWRITING && layer == KeyboardLayer.LETTERS
            keyboard.visibility = if (showHandwriting) View.GONE else View.VISIBLE
            handwriting?.visibility = if (showHandwriting) View.VISIBLE else View.GONE
        }
    }

    // ===== 英文自動修正 =====

    /** 游標前面正在打的英文字 */
    private val currentWord: String
        get() {
            if (editorText != null) return ""
            val before = currentInputConnection?.getTextBeforeCursor(40, 0)?.toString() ?: return ""
            return before.takeLastWhile { (it.isLetter() && it.code < 128) || it == '\'' }
        }

    private fun updateSpelling() {
        if (mode != InputMode.ENGLISH || !settings.autocorrect) return
        val word = currentWord
        if (word.length < 2) {
            if (suggestionSource == SuggestionSource.SPELLING) clearSuggestions()
            return
        }
        val cached = spellCache[word]
        if (cached != null) {
            showSpelling(word, cached)
        } else {
            spellPending = word
            spellSession?.getSentenceSuggestions(arrayOf(TextInfo(word)), 5)
        }
    }

    private fun showSpelling(word: String, fixes: List<String>) {
        if (word != currentWord) return
        val options = (shortcuts.matching(word) + fixes.map { Spelling.matchCase(it, word) }).filter { it != word }.distinct()
        if (options.isEmpty()) {
            if (suggestionSource == SuggestionSource.SPELLING) clearSuggestions()
            return
        }
        suggestions = listOf(word) + options.take(5)
        suggestionSource = SuggestionSource.SPELLING
        refreshTopBar()
    }

    override fun onGetSentenceSuggestions(results: Array<out SentenceSuggestionsInfo>?) {
        val word = spellPending ?: return
        val fixes = ArrayList<String>()
        var typo = false
        results?.forEach { s ->
            for (i in 0 until s.suggestionsCount) {
                val info = s.getSuggestionsInfoAt(i) ?: continue
                val attrs = info.suggestionsAttributes
                if (attrs and (SuggestionsInfo.RESULT_ATTR_LOOKS_LIKE_TYPO or SuggestionsInfo.RESULT_ATTR_HAS_RECOMMENDED_SUGGESTIONS) != 0 &&
                    attrs and SuggestionsInfo.RESULT_ATTR_IN_THE_DICTIONARY == 0) {
                    typo = true
                }
                for (j in 0 until info.suggestionsCount) info.getSuggestionAt(j)?.let { fixes.add(it) }
            }
        }
        val list = if (typo) fixes else emptyList()
        spellCache[word] = list
        mainHandler.post { showSpelling(word, list) }
    }

    override fun onGetSuggestions(results: Array<out SuggestionsInfo>?) {}

    private fun applyAutocorrect(): Boolean {
        if (mode != InputMode.ENGLISH || editorText != null || !settings.autocorrect) return false
        val word = currentWord
        if (word.length < 2 || word.uppercase() == word) return false
        val fix = spellCache[word]?.firstOrNull() ?: return false
        if (!Spelling.isCloseEnough(word, fix)) return false
        val fixed = Spelling.matchCase(fix, word)
        val ic = currentInputConnection ?: return false
        ic.deleteSurroundingText(word.length, 0)
        ic.commitText(fixed, 1)
        lastAutocorrect = word to fixed
        return true
    }

    private fun revertAutocorrect(ac: Pair<String, String>): Boolean {
        val ic = currentInputConnection ?: return false
        val (original, corrected) = ac
        val before = ic.getTextBeforeCursor(corrected.length + 1, 0)?.toString() ?: return false
        if (before.length != corrected.length + 1 || !before.startsWith(corrected) || before.last().isLetter()) return false
        val last = before.last()
        ic.deleteSurroundingText(corrected.length + 1, 0)
        ic.commitText(if (last == ' ') original else original + last, 1)
        spellCache[original] = emptyList()
        clearSuggestions()
        toast("已改回「$original」，之後不會再改它")
        return true
    }

    // ===== 工具列與面板 =====

    private fun toolbarTapped(item: ToolbarItem) {
        feedback()
        finishHangul()
        when (item) {
            ToolbarItem.CLIPBOARD -> togglePanel(PanelKind.CLIPBOARD)
            ToolbarItem.EMOJI -> togglePanel(PanelKind.EMOJI)
            ToolbarItem.KAOMOJI -> togglePanel(PanelKind.KAOMOJI)
            ToolbarItem.SYMBOLS -> togglePanel(PanelKind.SYMBOLS)
            ToolbarItem.VOICE -> {
                commitAll()
                startActivity(Intent(this, com.startown.starkeyboard.VoiceInputActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            }
            ToolbarItem.SETTINGS -> togglePanel(PanelKind.SETTINGS)
            ToolbarItem.TRANSLATE -> {
                // 輸入框有字就直接翻（像三星鍵盤），沒有字才開翻譯框
                val text = fieldText()
                if (!text.isNullOrBlank() && !isComposing) startQuickTranslate(text) else beginEditor(EditorPurpose.TRANSLATE)
            }
            ToolbarItem.FANCY -> beginEditor(EditorPurpose.FANCY)
            ToolbarItem.HANDWRITING -> {
                closePanel()
                if (mode == InputMode.HANDWRITING) {
                    switchMode()
                } else {
                    if (InputMode.HANDWRITING !in settings.enabledModes) settings.enabledModes = settings.enabledModes + InputMode.HANDWRITING
                    commitAll()
                    mode = InputMode.HANDWRITING
                    settings.lastMode = mode
                    layer = KeyboardLayer.LETTERS
                    rebuildKeys()
                }
            }
            ToolbarItem.DISMISS -> {
                commitAll()
                requestHideSelf(0)
            }
        }
    }

    private fun togglePanel(kind: PanelKind) {
        if (panel == kind) closePanel() else openPanel(kind)
    }

    private fun openPanel(kind: PanelKind) {
        commitAll()
        finishHangul()
        closePanel()
        panel = kind
        val v: View = when (kind) {
            PanelKind.EMOJI, PanelKind.KAOMOJI, PanelKind.SYMBOLS -> EmojiPanel(this, kind, emoStore, style,
                onInsert = { feedback(); output(it) },
                onSticker = { sendSticker(it) },
                onAdd = { addEmoticon(it) },
                onBack = { closePanel() },
                onBackspace = { deleteOutput() },
                onSearch = { beginEditor(EditorPurpose.EMOJI_SEARCH) })
            PanelKind.CLIPBOARD -> {
                captureClipboard()
                ClipboardPanel(this, clipStore, style,
                    onInsert = { feedback(); output(it) },
                    onAddCurrent = { addCurrentClipboard() },
                    onSearch = { beginEditor(EditorPurpose.CLIPBOARD_SEARCH) },
                    onEdit = { item ->
                        editingClipId = item.id
                        beginEditor(EditorPurpose.CLIPBOARD_ITEM)
                        editorText = item.text
                        editorCursor = item.text.length   // 游標先放最後，按住空白鍵左右滑可以移動
                        toast("按住空白鍵左右滑，移到要改的地方")
                        refreshTopBar()
                    },
                    onEditCategory = { name ->
                        renamingCategory = name
                        beginEditor(EditorPurpose.CLIPBOARD_CATEGORY)
                        editorText = name ?: ""
                        refreshTopBar()
                    },
                    onTransfer = {
                        startActivity(Intent(this, com.startown.starkeyboard.ClipboardTransferActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    },
                    autoRecord = settings.clipboardHistoryEnabled,
                    onToggleAuto = { on ->
                        settings.clipboardHistoryEnabled = on
                        toast(if (on) "自動記錄已開：之後複製的文字都會自己存進來" else "自動記錄已關")
                    },
                    onBack = { closePanel() },
                    onBackspace = { deleteOutput() })
            }
            PanelKind.SETTINGS -> SettingsPanel(this, settings, style,
                onChange = { settingsChanged() },
                onOpenApp = { openApp() },
                onAdjustPhoto = { startPhotoAdjust() },
                onLiveSize = { startSizeAdjust() },
                onDownloadTheme = { id -> downloadTheme(id) },
                shortcuts = shortcuts,
                onAddShortcut = { beginEditor(EditorPurpose.SHORTCUT_PHRASE) },
                onResetLearning = { engine?.resetLearning(); toast("已清除選字學習紀錄") },
                onRestoreBlocked = {
                    val e = engine
                    if (e == null) toast("字典還在載入，等一下再試")
                    else {
                        val list = synchronized(dictLock) { e.userModel.blockedPhrases }
                        if (list.isEmpty()) toast("沒有移除過的詞（長按候選字可以移除不要的詞）")
                        else {
                            synchronized(dictLock) { list.forEach { e.unblock(it) } }
                            toast("已找回 ${list.size} 個詞：${list.take(8).joinToString("、")}")
                        }
                    }
                },
                onShowLearning = {
                    val model = engine?.userModel
                    if (model == null) toast("字典還在載入，等一下再看")
                    else {
                        val (count, recent) = model.summary()
                        val problem = model.saveProblem
                        toast(when {
                            problem != null -> "⚠️ 選字記憶存不進去：$problem"
                            count == 0 -> "還沒記住任何字：選過的字詞會記在這支手機上"
                            else -> "已記住 $count 個字詞\n最近：${recent.joinToString("、")}"
                        })
                    }
                },
                onDownloadFont = { id -> downloadFont(id) },
                onPickSpaceImage = {
                    startActivity(Intent(this, MainActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        .putExtra(MainActivity.EXTRA_PICK, MainActivity.PICK_SPACE))
                },
                onPasteSpaceEmoji = { pasteSpaceEmoji() },
                onCopyTypingLog = { copyTypingLog() },
                onImportFont = {
                    startActivity(Intent(this, MainActivity::class.java)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        .putExtra(MainActivity.EXTRA_PICK, MainActivity.PICK_FONT))
                },
                onBack = { closePanel() })
        }
        // 面板墊一層半透明的底，放背景照片時字和按鈕才看得清楚（設定的字多，墊厚一點）
        val strong = if (kind == PanelKind.SETTINGS) 0.82f else 0.6f
        v.setBackgroundColor(if (style.theme.dark) android.graphics.Color.BLACK.withAlpha(strong - 0.2f) else android.graphics.Color.WHITE.withAlpha(strong))
        content.addView(v, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
        panelView = v
        keyboard.visibility = View.GONE
        handwriting?.visibility = View.GONE
    }

    // ===== 邊看鍵盤邊調大小：選字列換成滑桿，下面的鍵盤照常顯示、可以直接試打 =====

    private var sizeBar: SizeAdjustBar? = null

    private fun startSizeAdjust() {
        if (sizeBar != null) return
        closePanel()
        val bar = SizeAdjustBar(this, style, settings, onChange = { settingsChanged() }, onDone = { finishSizeAdjust() })
        bar.setBackgroundColor(if (style.theme.dark) android.graphics.Color.BLACK.withAlpha(0.35f) else android.graphics.Color.WHITE.withAlpha(0.55f))
        column.addView(bar, column.indexOfChild(topBar), LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, maxOf((44 * dp).toInt(), topBar.layoutParams.height)))
        topBar.visibility = View.GONE
        sizeBar = bar
        toast("拖滑桿調整，下面的鍵盤可以直接試打")
    }

    private fun finishSizeAdjust() {
        val bar = sizeBar ?: return
        column.removeView(bar)
        sizeBar = null
        topBar.visibility = View.VISIBLE
        toast("大小存好了")
    }

    // ===== 調整背景照片（直接在鍵盤上拖拉、縮放，看到的就是實際的樣子） =====

    private fun startPhotoAdjust() {
        val r = root ?: return
        if (style.isIllustrated && !settings.themePhoto) {
            toast("先打開主題下面的「這個主題也放背景照片」")
            return
        }
        if (!settings.hasBackground) {
            toast("先到糯糯鍵盤 App 挑一張照片")
            return
        }
        if (photoAdjust != null) return
        commitAll()
        closePanel()
        column.alpha = 0.35f
        val overlay = PhotoAdjustOverlay(this, style,
            onPan = { dx, dy -> bgImage.pan(dx, dy) },
            onScale = { f -> bgImage.zoomBy(f) },
            onReset = { bgImage.zoom = 1f; bgImage.focusX = 0.5f; bgImage.focusY = 0.3f; bgImage.pan(0f, 0f) },
            onDone = { finishPhotoAdjust() })
        r.addView(overlay, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
        photoAdjust = overlay
    }

    private fun finishPhotoAdjust() {
        val overlay = photoAdjust ?: return
        root?.removeView(overlay)
        photoAdjust = null
        column.alpha = 1f
        settings.backgroundZoom = bgImage.zoom
        settings.backgroundFocusX = bgImage.focusX
        settings.backgroundFocusY = bgImage.focusY
        updateGlass()
        toast("照片位置存好了")
    }

    private fun closePanel() {
        panelView?.let { content.removeView(it) }
        panelView = null
        panel = null
        val showHandwriting = mode == InputMode.HANDWRITING && layer == KeyboardLayer.LETTERS
        val hideKeys = showHandwriting || candidatePanel != null
        keyboard.visibility = if (hideKeys) View.GONE else View.VISIBLE
        handwriting?.visibility = if (showHandwriting && candidatePanel == null) View.VISIBLE else View.GONE
    }

    private fun settingsChanged() {
        clipStore.limit = settings.clipLimit
        // 換了按鍵音：播一下讓你聽聽看
        if (settings.keySoundStyle != lastSoundStyle) {
            lastSoundStyle = settings.keySoundStyle
            if (settings.keySound) playKeySound()
        }
        engine?.fuzzy = fuzzyOptions()
        if (mode !in settings.enabledModes) {
            mode = settings.enabledModes.first()
            settings.lastMode = mode
            layer = KeyboardLayer.LETTERS
        }
        applyBarHeight()
        val oldKey = styleKey
        applyStyle()
        rebuildKeys()
        // 換了主題或造型才重建設定面板（拖滑桿時不重建，不然滑桿會被拿掉）
        if (panel == PanelKind.SETTINGS && oldKey != styleKey) {
            openPanel(PanelKind.SETTINGS)
        }
        refreshTopBar()
    }

    /** 空白鍵的表符：剪貼簿裡剛複製的表情或顏文字（太長的只留前面） */
    private fun pasteSpaceEmoji() {
        val cm = getSystemService(CLIPBOARD_SERVICE) as android.content.ClipboardManager
        val s = cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()?.trim()
        if (s.isNullOrEmpty()) { toast("先複製一個表情符號或顏文字"); return }
        settings.spaceEmoji = s.take(12)
        settings.spaceStyle = "emoji"
        settingsChanged()
        toast("空白鍵換好了")
    }

    /** 下載字體包裡的字體，好了就換成它 */
    private fun downloadTheme(id: String) {
        val name = KeyboardTheme.named(id).name
        toast("正在下載「$name」…")
        ThemePacks.download(this, id) { ok ->
            if (ok) {
                if (ThemeLooks.named(settings.themeId) == null && settings.themeId != FoxLetter.ID) settings.themeBeforeFox = settings.themeId
                settings.themeId = id
                settingsChanged()
                toast("「$name」下載好了")
            } else toast("下載失敗，檢查一下網路再試")
        }
    }

    private fun downloadFont(id: String) {
        val name = KeyFont.values().firstOrNull { it.id == id }?.title ?: "字體"
        toast("正在下載「$name」…")
        FontPacks.download(this, id) { ok ->
            if (ok) {
                settings.fontId = id
                settingsChanged()
                toast("「$name」下載好了")
            } else toast("下載失敗，檢查一下網路再試")
        }
    }

    private fun openApp() {
        startActivity(Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    // ===== 剪貼簿 =====

    /** 剛複製了文字（3 分鐘內）：選字列先放一格「📋 貼上：開頭幾個字」，點一下就貼上 */
    private fun offerPaste() {
        if (editorText != null || isComposing || suggestions.isNotEmpty()) return
        if (android.os.Build.VERSION.SDK_INT < 26) return
        runCatching {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            val desc = cm.primaryClipDescription ?: return
            if (desc.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true) return
            if (!desc.hasMimeType("text/*")) return
            val stamp = desc.timestamp
            if (System.currentTimeMillis() - stamp > 3 * 60 * 1000) return
            val prefs = getSharedPreferences("keyboard", Context.MODE_PRIVATE)
            if (prefs.getLong("pasteOffered", 0L) == stamp) return
            prefs.edit().putLong("pasteOffered", stamp).apply()
            val text = cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString() ?: return
            if (text.isBlank()) return
            val firstLine = text.trim().lineSequence().first()
            pasteText = text
            suggestions = listOf("📋 " + (if (firstLine.length > 12) firstLine.take(12) + "…" else firstLine))
            suggestionSource = SuggestionSource.PASTE
            refreshTopBar()
        }
    }

    private fun captureClipboard() {
        if (!settings.clipboardHistoryEnabled) return
        runCatching {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            if (cm.primaryClipDescription?.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true) return
            val clip = cm.primaryClip ?: return
            if (clip.description.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true) return
            if (clip.itemCount == 0) return
            val text = clip.getItemAt(0).coerceToText(this)?.toString() ?: return
            if (clipStore.add(text)) (panelView as? ClipboardPanel)?.reload()
        }
    }

    private fun addCurrentClipboard() {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = cm.primaryClip
        if (clip?.description?.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true) {
            toast("已略過標示為敏感的剪貼簿內容")
            return
        }
        val text = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
        if (text.isNullOrBlank() || !clipStore.add(text)) {
            toast("剪貼簿裡沒有文字")
            return
        }
        (panelView as? ClipboardPanel)?.reload()
    }

    // ===== 編輯框（新增表符、翻譯） =====

    private fun beginEditor(purpose: EditorPurpose) {
        commitAll()
        finishHangul()
        suggestions = emptyList()
        editorReturnPanel = if (purpose == EditorPurpose.EMOTICON || purpose == EditorPurpose.SYMBOL || purpose == EditorPurpose.SHORTCUT_PHRASE || purpose == EditorPurpose.CLIPBOARD_CATEGORY) panel else null
        closePanel()
        if (purpose != EditorPurpose.TRANSLATE && mode == InputMode.HANDWRITING) {
            mode = settings.enabledModes.firstOrNull { it != InputMode.HANDWRITING } ?: InputMode.ZHUYIN
        }
        layer = KeyboardLayer.LETTERS
        editorPurpose = purpose
        editorText = ""
        editorResult = null
        rebuildKeys()
        refreshTopBar()
        if (purpose == EditorPurpose.CLIPBOARD_CATEGORY) return
        toast(when (purpose) {
            EditorPurpose.EMOTICON -> "用鍵盤打字，或按 (•ᴗ•) 挑顏文字零件"
            EditorPurpose.SYMBOL -> "打想加的符號，空白隔開可以一次加好幾個"
            EditorPurpose.TRANSLATE -> "先打要翻譯的話，按「→語言」換目標語言"
            EditorPurpose.FANCY -> "打想變花樣的字（英文樣式最多），再按「變花樣」"
            EditorPurpose.SHORTCUT_PHRASE -> "打常用的整段話，或先複製好再按「📋 貼上」"
            EditorPurpose.SHORTCUT_CODE -> "再打縮寫"
            EditorPurpose.CLIPBOARD_CATEGORY -> "輸入名稱後按建立；取消不會新增資料夾"
            EditorPurpose.CLIPBOARD_ITEM -> "改完按儲存。按取消會留下原本的文字"
            EditorPurpose.CLIPBOARD_SEARCH -> "打關鍵字，找到的會列在上面"
            EditorPurpose.EMOJI_SEARCH -> "打中文找表情，例如：蛋糕、下雨"
        })
    }

    private fun editorExtraTapped() {
        if (editorPurpose == EditorPurpose.EMOTICON) {
            togglePanel(PanelKind.KAOMOJI)
        } else if (editorPurpose == EditorPurpose.SYMBOL) {
            togglePanel(PanelKind.SYMBOLS)
        } else if (editorPurpose == EditorPurpose.TRANSLATE) {
            val targets = Translator.targets
            val i = maxOf(0, targets.indexOfFirst { it.code == settings.translateTarget })
            settings.translateTarget = targets[(i + 1) % targets.size].code
            refreshTopBar()
        }
    }

    private fun confirmEditor() {
        commitAll()
        finishHangul()
        val text = editorText?.trim() ?: return
        if (editorPurpose == EditorPurpose.SYMBOL) {
            val n = emoStore.addSymbols(text)
            if (n > 0) toast("已加入 $n 個符號到「我的」")
            val back = editorReturnPanel
            endEditor()
            back?.let { openPanel(it) }
            return
        }
        if (editorPurpose == EditorPurpose.EMOTICON) {
            if (text.isNotEmpty()) {
                // 貼了好幾行：每一行各自變成一個表符
                val n = addEmoticonLines(text)
                toast(if (n > 1) "已加入 $n 個表符" else "已加入我的表符")
            }
            val back = editorReturnPanel
            endEditor()
            back?.let { openPanel(it) }
            return
        }
        when (editorPurpose) {
            EditorPurpose.CLIPBOARD_CATEGORY -> {
                try {
                    val old = renamingCategory
                    if (old == null) clipStore.addCategory(text) else clipStore.renameCategory(old, text)
                    endEditor(); openPanel(PanelKind.CLIPBOARD)
                    (panelView as? ClipboardPanel)?.selectCategory(text)
                } catch (e: Exception) { toast(e.message ?: "無法儲存分類") }
                return
            }
            EditorPurpose.CLIPBOARD_SEARCH -> {
                endEditor()
                openPanel(PanelKind.CLIPBOARD)
                return
            }
            EditorPurpose.EMOJI_SEARCH -> {
                endEditor()
                openPanel(PanelKind.EMOJI)
                return
            }
            EditorPurpose.CLIPBOARD_ITEM -> {
                val id = editingClipId
                if (id != null && text.isNotEmpty()) clipStore.updateText(id, editorText ?: text)
                endEditor()
                return
            }
            EditorPurpose.FANCY -> {
                if (text.isEmpty()) { toast("先打想變花樣的字"); return }
                editorResult = EditorResult("點一個樣式送出（可以左右滑）", FancyText.variants(text))
                refreshTopBar()
                refreshReturnTitle()
                return
            }
            EditorPurpose.SHORTCUT_PHRASE -> {
                if (text.isEmpty()) { toast("先打片語內容"); return }
                pendingPhrase = editorText ?: text
                editorPurpose = EditorPurpose.SHORTCUT_CODE
                editorText = ""
                refreshTopBar()
                refreshReturnTitle()
                toast("再打縮寫，例如「地址」或「addr」")
                return
            }
            EditorPurpose.SHORTCUT_CODE -> {
                if (text.isEmpty()) { toast("先打縮寫"); return }
                shortcuts.add(text, pendingPhrase)
                pendingPhrase = ""
                toast("好了！打「$text」就會出現這段話")
                val back = editorReturnPanel
                endEditor()
                back?.let { openPanel(it) }
                return
            }
            else -> {}
        }
        if (text.isEmpty()) {
            toast("先打要翻譯的話")
            return
        }
        if (translating) return
        translating = true
        refreshTopBar()
        Translator.translate(text, settings.translateSource, settings.translateTarget, settings.allowOnlineTranslation, status = { toast(it) }) { result ->
            translating = false
            if (editorText == null) return@translate
            result.onSuccess { editorResult = EditorResult("點翻譯結果送出 ・ 原文：$text", listOf(it)) }.onFailure { toast(it.message ?: "翻譯失敗") }
            refreshTopBar()
            refreshReturnTitle()
        }
    }

    // ===== 快速翻譯 =====

    /** 輸入框裡全部的字 */
    private fun fieldText(): String? {
        if (editorText != null) return null
        val ic = currentInputConnection ?: return null
        return ic.getExtractedText(android.view.inputmethod.ExtractedTextRequest(), 0)?.text?.toString()
    }

    /** 把輸入框的字整段換掉 */
    private fun replaceField(text: String) {
        val ic = currentInputConnection ?: return
        val length = ic.getExtractedText(android.view.inputmethod.ExtractedTextRequest(), 0)?.text?.length ?: return
        ic.beginBatchEdit()
        ic.finishComposingText()
        ic.setSelection(0, length)
        ic.commitText(text, 1)
        ic.endBatchEdit()
    }

    private fun startQuickTranslate(text: String) {
        closePanel()
        quick = text to text
        runQuickTranslate(text)
    }

    private fun runQuickTranslate(original: String) {
        if (translating) return
        translating = true
        refreshTopBar()
        Translator.translate(original, settings.translateSource, settings.translateTarget, settings.allowOnlineTranslation, status = { toast(it) }) { result ->
            translating = false
            if (quick?.first != original) { refreshTopBar(); return@translate }
            result.onSuccess {
                replaceField(it)
                quick = original to it
            }.onFailure {
                toast(it.message ?: "翻譯失敗")
                quick = null
            }
            refreshTopBar()
        }
    }

    private fun restoreQuickTranslate() {
        val q = quick ?: return
        replaceField(q.first)
        quick = null
        refreshTopBar()
    }

    private fun endEditor() {
        val reopenClipboard = editorPurpose == EditorPurpose.CLIPBOARD_ITEM
        editingClipId = null
        editorCursor = null
        composer.clear()
        zyCursor = null
        kanaBuffer = ""
        pinyinBuffer = ""
        hangul.reset()
        hangulComposing = false
        candidates = emptyList()
        editorText = null
        editorReturnPanel = null
        editorResult = null
        translating = false
        refreshTopBar()
        rebuildKeys()
        if (reopenClipboard) openPanel(PanelKind.CLIPBOARD)
    }

    // ===== 我的表符、貼圖 =====

    private fun addEmoticon(option: EmojiPanel.AddOption) {
        when (option) {
            EmojiPanel.AddOption.TYPE -> beginEditor(if ((panelView as? EmojiPanel)?.kind == PanelKind.SYMBOLS) EditorPurpose.SYMBOL else EditorPurpose.EMOTICON)
            EmojiPanel.AddOption.CLIPBOARD_TEXT -> {
                val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                val clip = cm.primaryClip
        if (clip?.description?.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true) {
            toast("已略過標示為敏感的剪貼簿內容")
            return
        }
        val text = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
                if (text.isNullOrBlank()) {
                    toast("剪貼簿裡沒有文字")
                    return
                }
                if ((panelView as? EmojiPanel)?.kind == PanelKind.SYMBOLS) {
                    val n = emoStore.addSymbols(text)
                    (panelView as? EmojiPanel)?.reload()
                    toast("已加入 $n 個符號到「我的」")
                    return
                }
                val n = addEmoticonLines(text)
                (panelView as? EmojiPanel)?.reload()
                toast(if (n > 1) "已加入 $n 個表符（一行一個）" else "已加入我的表符")
            }
            EmojiPanel.AddOption.PICK_IMAGE -> {
                startActivity(Intent(this, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    .putExtra(MainActivity.EXTRA_PICK, MainActivity.PICK_STICKER))
            }
        }
    }

    /** 貼圖：App 支援的話直接送出圖片，不支援就複製到剪貼簿 */
    /** 找剪貼簿：每個關鍵字都要出現（不分大小寫），最多 40 筆，最近的在前面 */
    private fun searchClipboard(query: String): List<ClipItem> {
        val words = query.lowercase().split(Regex("\\s+")).filter { it.isNotEmpty() }
        val all = clipStore.ordered
        if (words.isEmpty()) return all.take(40)
        return all.asSequence().filter { item -> val t = item.text.lowercase(); words.all { t.contains(it) } }.take(40).toList()
    }

    /** 候選列放不下整段：只顯示第一行前 16 個字 */
    private fun clipPreview(text: String): String {
        val line = text.lineSequence().firstOrNull() ?: text
        return if (line.length > 16) line.take(16) + "…" else line
    }

    /** 一行一個表符加進「我的」，回傳加了幾個 */
    private fun addEmoticonLines(text: String): Int = emoStore.addCustomBatch(splitEmoticons(text))

    /** 新增表符、符號的編輯框：把剪貼簿的文字貼在游標的位置 */
    private fun pasteIntoEditor() {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val text = cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
        if (text.isNullOrEmpty()) { toast("剪貼簿裡沒有文字，先到別的地方「複製」"); return }
        commitAll()
        output(text)
        refreshTopBar()
    }

    private fun sendSticker(name: String) {
        val file = emoStore.stickerFile(name) ?: return
        val uri = runCatching { FileProvider.getUriForFile(this, "$packageName.files", file) }.getOrNull() ?: return
        val info = currentInputEditorInfo
        val ic = currentInputConnection
        val types = if (info != null) EditorInfoCompat.getContentMimeTypes(info) else emptyArray()
        val supports = types.any { ClipDescription.compareMimeTypes("image/png", it) }
        if (supports && ic != null && info != null) {
            val content = InputContentInfoCompat(uri, ClipDescription("貼圖", arrayOf("image/png")), null)
            if (InputConnectionCompat.commitContent(ic, info, content, InputConnectionCompat.INPUT_CONTENT_GRANT_READ_URI_PERMISSION, null)) return
        }
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        cm.setPrimaryClip(ClipData.newUri(contentResolver, "貼圖", uri))
        toast("這個 App 不能直接送圖，已複製貼圖，長按輸入框「貼上」")
    }

    // ===== 主題與版面 =====

    private fun applyStyle() {
        val r = root ?: return
        val s = style
        styleKey = s.theme.id + s.shape.name + s.fontId
        FoxLetter.finish = if (s.isIllustrated) settings.artFinish else KeyFinish.FLAT
        val foxPaper = if (s.isFoxLetter) FoxLetter.backdrop(this) else null
        r.background = if (foxPaper != null) FoxPaperDrawable(foxPaper)
            else GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM, intArrayOf(s.theme.top, s.theme.bottom))
        // 角色主題有自己的底；要不要放照片由「這個主題也放背景照片」決定，照片一直留著
        if (settings.hasBackground && (!s.isIllustrated || settings.themePhoto)) {
            // 拖滑桿時也會跑這裡：照片沒換就不用重新讀檔
            val file = settings.backgroundFile
            val stamp = file.path + ":" + file.lastModified()
            if (stamp != backgroundStamp || bgImage.drawable == null) {
                // 照片可以放大來對準臉，所以留到大約兩倍螢幕寬才不會糊（太大才縮，免得吃光記憶體）
                val screen = maxOf(resources.displayMetrics.widthPixels, resources.displayMetrics.heightPixels)
                bgImage.setImageBitmap(decodeSmall(file.path, (screen * 2).coerceIn(2000, 3200)))
                backgroundStamp = stamp
            }
            if (photoAdjust == null) {
                bgImage.zoom = settings.backgroundZoom
                bgImage.focusX = settings.backgroundFocusX
                bgImage.focusY = settings.backgroundFocusY
            }
            bgImage.visibility = View.VISIBLE
            tint.setBackgroundColor(s.theme.top.withAlpha(settings.backgroundFade))
            tint.visibility = View.VISIBLE
        } else {
            bgImage.setImageDrawable(null)
            backgroundStamp = ""
            bgImage.visibility = View.GONE
            tint.visibility = View.GONE
        }
        topBar.hiddenTools = settings.hiddenTools
        topBar.style = s
        keyboard.style = s
        updateGlass()
        handwriting?.style = s
        toastView.background = roundRect(s.theme.accent.withAlpha(0.95f), 14 * dp)
        toastView.setTextColor(s.theme.accentText)
        refreshTopBar()
    }

    // 液態玻璃：把背景照片縮小模糊一份給按鍵透出來（照片、位置、淡化沒變就不重做）
    private var glassStamp = ""

    private fun updateGlass() {
        if (style.finish != KeyFinish.LIQUID || !settings.hasBackground) {
            glassStamp = ""
            keyboard.setGlass(null, null)
            return
        }
        keyboard.post {
            val r = root ?: return@post
            if (r.width == 0 || r.height == 0 || keyboard.width == 0) return@post
            val loc = IntArray(2); val rootLoc = IntArray(2)
            keyboard.getLocationInWindow(loc); r.getLocationInWindow(rootLoc)
            val rect = RectF((rootLoc[0] - loc[0]).toFloat(), (rootLoc[1] - loc[1]).toFloat(),
                (rootLoc[0] - loc[0] + r.width).toFloat(), (rootLoc[1] - loc[1] + r.height).toFloat())
            val stamp = "$backgroundStamp|${bgImage.zoom}|${bgImage.focusX}|${bgImage.focusY}|${settings.backgroundFade}|${r.width}x${r.height}|${style.theme.id}"
            if (stamp == glassStamp) { keyboard.setGlass(glassImageCache, rect); return@post }
            runCatching {
                // 縮成 1/8 畫一次（照片＋淡化那層），再縮一半放大回來，就是柔柔的模糊
                val w = maxOf(1, r.width / 8); val h = maxOf(1, r.height / 8)
                val small = android.graphics.Bitmap.createBitmap(w, h, android.graphics.Bitmap.Config.ARGB_8888)
                val c = android.graphics.Canvas(small)
                c.scale(w.toFloat() / r.width, h.toFloat() / r.height)
                bgImage.draw(c)
                tint.draw(c)
                val tiny = android.graphics.Bitmap.createScaledBitmap(small, maxOf(1, w / 2), maxOf(1, h / 2), true)
                val soft = android.graphics.Bitmap.createScaledBitmap(tiny, w, h, true)
                small.recycle(); tiny.recycle()
                glassImageCache = soft
                glassStamp = stamp
                keyboard.setGlass(soft, rect)
            }
        }
    }

    private var glassImageCache: android.graphics.Bitmap? = null

    private var lastReturnTitle = ""

    private val returnTitle: String
        get() {
            if (isComposing) return "確認"
            if (editorResult != null) return "送出"
            if (editorText != null) return editorConfirmTitle(editorPurpose)
            val info = currentInputEditorInfo ?: return "換行"
            if (info.imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0) return "換行"
            return when (info.imeOptions and EditorInfo.IME_MASK_ACTION) {
                EditorInfo.IME_ACTION_GO -> "前往"
                EditorInfo.IME_ACTION_SEARCH -> "搜尋"
                EditorInfo.IME_ACTION_SEND -> "傳送"
                EditorInfo.IME_ACTION_NEXT -> "下一項"
                EditorInfo.IME_ACTION_DONE -> "完成"
                else -> "換行"
            }
        }

    private val spaceTitle: String get() = when (settings.spaceStyle) {
        // 圖片：按鍵自己畫圖，這裡的字只用來讓換圖時按鍵重畫（看不到）
        "image" -> if (SpaceArt.hasImage(this)) SpaceArt.MARK + SpaceArt.version(this) else mode.title
        "emoji" -> settings.spaceEmoji
        "text" -> mode.title
        else -> style.theme.decoration.let { if (it.isEmpty()) mode.title else "$it ${mode.title}" }
    }

    private fun refreshReturnTitle() {
        if (returnTitle != lastReturnTitle) rebuildKeys()
    }

    private val isLandscape get() = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE

    private fun applyBarHeight() {
        if (!::topBar.isInitialized || !::column.isInitialized) return
        val px = (settings.candidateBarHeight * dp).toInt()
        (topBar.layoutParams as? LinearLayout.LayoutParams)?.height = px
        topBar.candidateFontSp = 23f * settings.candidateBarHeight / 50f
        topBar.requestLayout()
    }

    private fun contentHeight(): Int {
        val fiveRows = (mode == InputMode.ZHUYIN || mode == InputMode.PINYIN) && layer == KeyboardLayer.LETTERS || layer == KeyboardLayer.NUMBERS
        val base = if (isLandscape) (if (fiveRows) 196f else 164f) else (if (fiveRows) 252f else 216f)
        val scale = if (isLandscape) minOf(settings.heightScale, 1.1f) else settings.heightScale
        return (base * scale * dp).toInt()
    }

    private fun rebuildKeys() {
        if (root == null) return
        lastReturnTitle = returnTitle
        val ctx = KeyLayouts.Context(mode, layer, shift, returnTitle, spaceTitle, nextModeTitle, settings.fullWidthSymbols,
            settings.zhuyinLayout == "ten", settings.zhuyinLayout == "aligned", settings.showEmojiKey)
        keyboard.setLayout(KeyLayouts.layout(ctx))
        keyboard.glideEnabled = mode == InputMode.ENGLISH && layer == KeyboardLayer.LETTERS && settings.glideTyping
        val showHandwriting = mode == InputMode.HANDWRITING && layer == KeyboardLayer.LETTERS
        if (showHandwriting) {
            val hw = handwriting ?: HandwritingPanel(this, style, ink).also { hw ->
                hw.side.onKey = { handle(it) }
                hw.side.onLongPress = { showImePicker() }
                hw.onResult = { results ->
                    suggestions = results
                    suggestionSource = SuggestionSource.HANDWRITING
                    refreshTopBar()
                }
                hw.onAutoCommit = {
                    if (suggestionSource == SuggestionSource.HANDWRITING) {
                        suggestions.firstOrNull()?.let { output(it) }
                        suggestions = emptyList()
                        refreshTopBar()
                    }
                }
                content.addView(hw, 0, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
                handwriting = hw
            }
            hw.side.setLayout(KeyLayouts.handwritingSide(returnTitle, nextModeTitle))
        } else {
            handwriting?.let { content.removeView(it) }
            handwriting = null
            if (suggestionSource == SuggestionSource.HANDWRITING) clearSuggestions()
        }
        if (panelView == null && candidatePanel == null) {
            keyboard.visibility = if (showHandwriting) View.GONE else View.VISIBLE
        } else {
            if (candidatePanel != null) keyboard.visibility = View.GONE
            handwriting?.visibility = View.GONE
        }
        candidatePanel?.bringToFront()
        content.layoutParams = content.layoutParams.apply { height = contentHeight() }
    }

    // ===== 回饋、提醒 =====

    // 可愛按鍵音、機械軸聲音：選到哪一種才載入那一種
    private var soundPool: android.media.SoundPool? = null
    private val soundIds = HashMap<String, Int>()
    private var lastSoundStyle = ""
    private var lastSoundVariant = -1
    private var pendingSample = -1

    private fun playKeySound(big: Boolean = false) {
        val style = KeySound.from(settings.keySoundStyle)
        if (style == KeySound.SYSTEM) {
            (getSystemService(Context.AUDIO_SERVICE) as AudioManager).playSoundEffect(AudioManager.FX_KEYPRESS_STANDARD, -1f)
            return
        }
        val pool = soundPool ?: android.media.SoundPool.Builder().setMaxStreams(6).setAudioAttributes(
            android.media.AudioAttributes.Builder()
                .setUsage(android.media.AudioAttributes.USAGE_ASSISTANCE_SONIFICATION)
                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_SONIFICATION).build(),
        ).build().also { p ->
            soundPool = p
            // 剛換音效時檔案還在載入：載好再補播那一聲，換的時候才聽得到
            p.setOnLoadCompleteListener { sp, sample, status ->
                if (status == 0 && sample == pendingSample) sp.play(sample, 0.6f, 0.6f, 1, 0, 1f)
                if (sample == pendingSample) pendingSample = -1
            }
        }
        // 機械軸的聲音包還沒下載：先下載，好了再播
        if (!SoundPacks.isReady(this, style)) {
            downloadSound(style)
            return
        }
        var justLoaded = false
        for (name in style.allFiles) {
            if (name in soundIds) continue
            val f = SoundPacks.file(this, name)
            if (style.mechanical && f.exists()) { soundIds[name] = pool.load(f.path, 1); justLoaded = true; continue }
            val res = resources.getIdentifier(name, "raw", packageName)
            if (res != 0) { soundIds[name] = pool.load(this, res, 1); justLoaded = true }
        }
        val name = (if (big) style.bigFile else null) ?: run {
            val files = style.normalFiles
            if (files.isEmpty()) return
            var i = (Math.random() * files.size).toInt().coerceIn(0, files.size - 1)
            if (files.size > 1 && i == lastSoundVariant) i = (i + 1) % files.size
            lastSoundVariant = i
            files[i]
        }
        val id = soundIds[name] ?: return
        if (justLoaded) { pendingSample = id; return }
        // 可愛音效每次音高差一點點；機械軸本來就有好幾個版本，只差一點點就好
        val rate = if (style.mechanical) 0.98f + Math.random().toFloat() * 0.04f else 0.94f + Math.random().toFloat() * 0.12f
        // 機械軸的錄音本身已經調好音量，照原本大小播；可愛音效維持小聲一點
        val vol = if (style.mechanical) 1f else 0.6f
        pool.play(id, vol, vol, 1, 0, rate)
    }

    /** 同一個軸只下載一次（失敗了下次再試） */
    private val soundDownloads = HashSet<KeySound>()
    private fun downloadSound(sound: KeySound) {
        if (!soundDownloads.add(sound)) return
        toast("正在下載「${sound.title}」的聲音…")
        SoundPacks.download(this, sound) { ok ->
            if (!ok) {
                soundDownloads.remove(sound)
                toast("「${sound.title}」下載失敗，檢查一下網路再試")
                return@download
            }
            toast("「${sound.title}」下載好了")
            if (settings.keySound && settings.keySoundStyle == sound.id) playKeySound()
        }
    }

    /** 放開按鍵：機械軸再播一聲小小的彈回聲（檔案在按下去時已經一起載入） */
    private fun playReleaseSound(big: Boolean) {
        val name = KeySound.from(settings.keySoundStyle).releaseFile(big) ?: return
        val id = soundIds[name] ?: return
        soundPool?.play(id, 1f, 1f, 1, 0, 0.98f + Math.random().toFloat() * 0.04f)
    }

    /** big：空白、換行、刪除這類大鍵，機械軸會用比較低沉的聲音 */
    private fun feedback(big: Boolean = false) {
        if (settings.keySound) playKeySound(big)
        if (settings.haptics) buzz()
    }

    private val vibrator: android.os.Vibrator? by lazy {
        if (android.os.Build.VERSION.SDK_INT >= 31) getSystemService(android.os.VibratorManager::class.java)?.defaultVibrator
        else @Suppress("DEPRECATION") getSystemService(android.os.Vibrator::class.java)
    }

    /** 直接叫手機震一下：三星等手機把系統「觸控回饋」關掉時，舊的做法完全不會震 */
    /** 移動游標時每動一格輕輕「喀」一下（跟著震動開關） */
    private fun cursorTick() {
        if (!settings.haptics) return
        val v = vibrator
        try {
            if (v != null && v.hasVibrator() && android.os.Build.VERSION.SDK_INT >= 29) v.vibrate(android.os.VibrationEffect.createPredefined(android.os.VibrationEffect.EFFECT_TICK))
            else keyboard.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK, HapticFeedbackConstants.FLAG_IGNORE_VIEW_SETTING)
        } catch (e: Exception) { }
    }

    private fun buzz() {
        val v = vibrator
        if (v == null || !v.hasVibrator()) {
            root?.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP, HapticFeedbackConstants.FLAG_IGNORE_VIEW_SETTING)
            return
        }
        try {
            if (android.os.Build.VERSION.SDK_INT >= 29) v.vibrate(android.os.VibrationEffect.createPredefined(android.os.VibrationEffect.EFFECT_CLICK))
            else v.vibrate(android.os.VibrationEffect.createOneShot(15, android.os.VibrationEffect.DEFAULT_AMPLITUDE))
        } catch (e: Exception) {
            root?.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP, HapticFeedbackConstants.FLAG_IGNORE_VIEW_SETTING)
        }
    }

    private var toastToken = 0

    private fun toast(text: String) {
        if (root == null) return
        val token = ++toastToken
        toastView.text = text
        toastView.bringToFront()
        toastView.animate().alpha(1f).setDuration(150).start()
        mainHandler.postDelayed({
            if (toastToken == token) toastView.animate().alpha(0f).setDuration(300).start()
        }, 1800)
    }

    /** 每 6 小時最多問一次 GitHub；有新版就提醒一次 */
    private fun checkForUpdate() {
        val now = System.currentTimeMillis()
        if (now - settings.lastUpdateCheck < 6 * 3600 * 1000L) {
            showUpdateNotice()
            return
        }
        settings.lastUpdateCheck = now
        UpdateFetcher.fetch { info ->
            if (info != null) {
                settings.latestBuild = info.build
                showUpdateNotice()
            }
        }
    }

    private fun showUpdateNotice() {
        val latest = settings.latestBuild
        if (latest <= BuildInfo.current(this) || latest <= settings.notifiedBuild) return
        settings.notifiedBuild = latest
        toast("有新版！打開糯糯鍵盤 App 就能更新")
    }
}

/** 長按刪除時，一次要刪多少個 UTF-16 字元（給 deleteSurroundingText 用） */
object DeleteChunk {
    private fun isCJK(cp: Int) = cp in 0x3100..0x312F || cp in 0x3400..0x9FFF || cp in 0xF900..0xFAFF || cp in 0x20000..0x2FFFF

    fun length(text: String): Int {
        val cps = text.codePoints().toArray()
        var i = cps.size
        var units = 0
        fun take() { i--; units += Character.charCount(cps[i]) }
        while (i > 0 && Character.isWhitespace(cps[i - 1])) take()
        if (i == 0) return maxOf(units, 1)
        val last = cps[i - 1]
        when {
            isCJK(last) -> { var k = 0; while (i > 0 && isCJK(cps[i - 1]) && k < 4) { take(); k++ } }
            Character.isLetterOrDigit(last) -> while (i > 0 && Character.isLetterOrDigit(cps[i - 1]) && !isCJK(cps[i - 1])) take()
            else -> take()
        }
        return maxOf(units, 1)
    }
}
