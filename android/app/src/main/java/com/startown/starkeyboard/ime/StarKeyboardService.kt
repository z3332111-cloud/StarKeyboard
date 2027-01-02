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
import com.startown.starkeyboard.core.EngineQueue
import com.startown.starkeyboard.core.Obsolete
import com.startown.starkeyboard.core.SavedFile
import com.startown.starkeyboard.core.FancyText
import com.startown.starkeyboard.core.GlideDecoder
import com.startown.starkeyboard.core.Pt
import com.startown.starkeyboard.core.ShortcutStore
import com.startown.starkeyboard.core.HangulComposer
import com.startown.starkeyboard.core.PickMemory
import com.startown.starkeyboard.core.PinyinEngine
import com.startown.starkeyboard.core.Romaji
import com.startown.starkeyboard.core.Spelling
import com.startown.starkeyboard.core.UserPhraseModel
import com.startown.starkeyboard.core.ZhuyinComposer
import com.startown.starkeyboard.core.ZhuyinEngine
import java.io.File
import java.util.Locale

/** 按了送出，候選還在查：畫面最多等這麼久（毫秒）。還沒好就留著字，背景繼續查，再按一次就有 */
private const val SEND_WAIT = 300L
/** 按了送出、字典還沒查好：最多幫忙等這麼久，再久就請人再按一次 */
private const val HOLD_LIMIT = 3000L
/** 一直沒送出：超過這麼多個音就先把前面的送出去 */
private const val LONG_INPUT = 180

class StarKeyboardService : InputMethodService(), SpellCheckerSession.SpellCheckerSessionListener {
    private enum class SuggestionSource { ASSOCIATION, HANDWRITING, SPELLING, GLIDE, PASTE, DRAFT }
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
    @Volatile private var engine: ZhuyinEngine? = null
    @Volatile private var pinyinEngine: PinyinEngine? = null
    @Volatile private var converter: ChineseConverter? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    /** 字典、選字學習只在這裡面用 */
    private val queue = EngineQueue { e -> CrashLog.record(this, e) }
    @Volatile private var candidateGeneration = 0
    /** 字典還在載、打不開，都不能當成「沒有字」：打的東西全部留著 */
    @Volatile private var dictionaryFailed = false
    @Volatile private var dictionaryLoading = true
    private class NotLoaded : RuntimeException()

    // 狀態
    private var mode = InputMode.ZHUYIN
    private var layer = KeyboardLayer.LETTERS
    private var shift = ShiftState.OFF
    private var lastShiftTap = 0L
    private var lastSpaceTime = 0L
    private val composer = ZhuyinComposer()
    private var kanaBuffer = ""
    private var pinyinBuffer = ""                          // 拼音：還沒送出的字母
    private val hangul = HangulComposer()
    private var hangulComposing = false
    /** 一排候選是照什麼查出來的。和現在打的不一樣就是舊的，不能自動送出 */
    private sealed class Source {
        object None : Source()
        data class Zhuyin(val readings: List<String>) : Source()
        data class Pinyin(val buffer: String, val simplified: Boolean) : Source()
        data class Kana(val buffer: String) : Source()
    }
    /** 查好的一排候選，不會再變。originals：拼音候選轉簡體前的原文。session：在哪一個輸入框 */
    private class Shown(val list: List<Candidate>, val originals: List<String>, val source: Source, val session: Int, val failed: Boolean = false,
        /** 候選裡沒有完整整句時，從頭開始湊得出來的那段（注音） */ val front: ZhuyinEngine.Front? = null,
        /** 拼音整句送出的樣子 */ val sentence: String? = null)
    private class Found(val list: List<Candidate>, val originals: List<String>, val front: ZhuyinEngine.Front? = null, val sentence: String? = null)
    /** 正在背景查的那一批。要送出時如果就是現在打的這串，等它就好，不用重查 */
    private class Looking(val source: Source, val session: Int, val generation: Int, val done: java.util.concurrent.CountDownLatch, val use: () -> Unit)
    private var looking: Looking? = null
    private var shown = Shown(emptyList(), emptyList(), Source.None, 0)
    private var session = 0
    private val candidates get() = shown.list
    private val candidatesAreOld get() = isComposing && (shown.source != source || shown.session != session)
    private fun clearShown() {
        candidateGeneration++
        shown = Shown(emptyList(), emptyList(), Source.None, session)
        closeCandidatePanel()
    }
    private var suggestions: List<String> = emptyList()
        set(value) { field = value; suggestionTurn++ }
    /** 聯想在背景查；查好時如果已經換了別的，就不要了 */
    private var suggestionTurn = 0
    private var suggestionSource = SuggestionSource.ASSOCIATION
    private var panel: PanelKind? = null
    private var editorText: String? = null
    /** 選字時要學什麼（一個一個選的字合成詞）。只在 queue 裡用 */
    private val memory = PickMemory { engine }
    /** 剛送出一段字，想知道 App 收到了沒（分開打的字能不能接成一個詞） */
    private var watchSent = false
    /** 現在放在輸入框裡、底下有底線的字 */
    private var composingShown = ""
    /** 那段字是哪幾個音查出來的。null：還是注音、字母 */
    private var composingWords: List<String>? = null
    /** App 回報過有組字區。有的 App 從來不回報，不能當成游標被移走 */
    private var composingSeen = false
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
        SavedFile.onProblem = tellProblem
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
            loadDictionary()
        }.start()
        (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).addPrimaryClipChangedListener(clipListener)
        runCatching {
            val tsm = getSystemService(Context.TEXT_SERVICES_MANAGER_SERVICE) as TextServicesManager
            spellSession = tsm.newSpellCheckerSession(null, Locale.ENGLISH, this, true)
        }
    }

    /** 在背景叫。打不開（檔案壞了、空間滿了）就記下來，下次打開鍵盤再試 */
    /** 在背景載字典。只載還沒有的那一份；一份壞了不影響另一份 */
    private fun loadDictionary() {
        var trouble: Throwable? = null
        fun load(missing: Boolean, body: () -> Unit) {
            if (!missing) return
            // 打不開、讀到一半出錯都一樣：記下原因，鍵盤照樣能打英文和符號
            try { body() } catch (e: Exception) { trouble = trouble ?: e } catch (e: OutOfMemoryError) { trouble = trouble ?: e }
        }
        load(engine == null) {
            val source = SQLitePhraseSource.open(this)
            val (syllables, prefixes, learned) = source.closedOnError {
                val all = source.syllables().toSet()
                Triple(all, Bopomofo.prefixes(all.toList()).takeIf { it.isNotEmpty() }, UserPhraseModel(File(filesDir, "learned.txt")))
            }
            handOver(source) {
                if (destroyed) { source.close(); return@handOver }   // 還在載字典，鍵盤就被系統收掉了
                zhuyinSource = source
                engine = ZhuyinEngine(source, learned).also { it.fuzzy = fuzzyOptions() }
                composer.validPrefixes = prefixes
                composer.validSyllables = syllables
                if (isComposing) updateCandidates()   // 字典載好之前就開始打了
            }
        }
        load(pinyinEngine == null) {
            val plain = SQLitePhraseSource.open(this, "plain")
            val (table, learned) = plain.closedOnError { plain.pinyinTable() to UserPhraseModel(File(filesDir, "learned-pinyin.txt")) }
            handOver(plain) {
                if (destroyed) { plain.close(); return@handOver }
                pinyinSource = plain
                pinyinEngine = PinyinEngine(ZhuyinEngine(plain, learned, toneless = true), table)
                converter = ChineseConverter { plain.simplified(it) }
                if (isComposing) updateCandidates()
            }
        }
        val why = trouble
        if (why != null) CrashLog.record(this, why)
        mainHandler.post {
            if (destroyed) return@post
            dictionaryLoading = false
            dictionaryFailed = why != null
            dictionaryBroken = why is SQLitePhraseSource.Companion.Broken
            dictionaryTriedAt = android.os.SystemClock.uptimeMillis()
            if (why != null && isComposing) updateCandidates()
        }
    }

    /** 載好了、主畫面還沒接手的字典。這段時間鍵盤被關掉也要記得關檔 */
    private val waiting = HashSet<SQLitePhraseSource>()
    private fun handOver(s: SQLitePhraseSource, take: () -> Unit) {
        synchronized(waiting) { if (destroyed) { s.close(); return }; waiting += s }
        mainHandler.post { synchronized(waiting) { if (!waiting.remove(s)) return@post }; take() }
    }
    private var zhuyinSource: SQLitePhraseSource? = null
    private var pinyinSource: SQLitePhraseSource? = null
    /** 檔案本身壞了：重開鍵盤再讀幾次都一樣，不要一直重來 */
    private var dictionaryBroken = false
    private var dictionaryTriedAt = 0L

    private fun retryDictionary() {
        if (!dictionaryFailed || dictionaryLoading || dictionaryBroken) return
        if (android.os.SystemClock.uptimeMillis() - dictionaryTriedAt < 10_000) return
        dictionaryLoading = true
        Thread { loadDictionary() }.start()
    }

    @Volatile private var destroyed = false
    private val tellProblem: (String) -> Unit = { why -> mainHandler.post { if (!destroyed) toast("⚠️ 剪貼簿、表情或片語存不進去：$why") } }
    override fun onDestroy() {
        synchronized(waiting) { destroyed = true; waiting.forEach { it.close() }; waiting.clear() }
        candidateGeneration++
        if (SavedFile.onProblem === tellProblem) SavedFile.onProblem = null
        mainHandler.removeCallbacksAndMessages(null)
        getSharedPreferences("keyboard", Context.MODE_PRIVATE).unregisterOnSharedPreferenceChangeListener(liveListener)
        soundPool?.release()
        soundPool = null
        (getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager).removePrimaryClipChangedListener(clipListener)
        spellSession?.close()
        ink.close()
        val open = listOfNotNull(zhuyinSource, pinyinSource)
        queue.job { open.forEach { it.close() } }   // 最後才關字典檔
        queue.close()   // 排著的學習會做完、存好，不用在這裡等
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
            if (t != null && editorPurpose == EditorPurpose.CLIPBOARD_ITEM) inOrder({ isComposing }, typing = false) {
                if (editorText != null && commitAll()) {
                    editorCursor = i.coerceIn(0, (editorText ?: t).length)
                    refreshTopBar()
                }
            }
        }
        folderNameBox.visibility = View.GONE
        column.addView(folderNameBox, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, (84 * dp).toInt()))
        walkerView = WalkerView(this).apply { visibility = View.GONE }
        column.addView(walkerView, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, (WalkerView.HEIGHT * dp).toInt()))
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
        walkerView?.cleared()
        walkerView?.show(settings.walker)
        refreshWalker()
        here = info   // 系統沒說是哪一欄，就當作不知道（不留底、不問）
        clearLeftover()
        offerDraft(here)
        offerPaste()
        retryDictionary()
        // 剛在 App 挑了照片：直接進入調整照片（等版面排好才知道鍵盤多大）
        if (settings.adjustPhotoPending && settings.hasBackground) {
            settings.adjustPhotoPending = false
            root?.post { startPhotoAdjust() }
        }
    }

    /** App 換了輸入框但鍵盤沒收起來時，只會叫這兩個 */
    override fun onFinishInput() {
        leaveField()
        val finish = !leftover   // 系統預設會在這裡結束組字
        resetComposition()
        if (finish) super.onFinishInput()
    }

    override fun onStartInput(info: EditorInfo?, restarting: Boolean) {
        super.onStartInput(info, restarting)
        if ((isComposing || hangulComposing) && !restarting) {
            keepHangul()   // 這時候已經是新的那一欄了，不能再寫
            forgetHangul()
            resetComposition()
        }
        here = info
        // 留著的底線留到 onStartInputView 重設完才清：同一欄再打開時，中間結束組字會把刪掉的字變成真的
    }

    private var here: EditorInfo? = null
    /** 輸入框不收、還沒送出的字：只記在記憶體裡五分鐘。欄位編號可能重複，不確定是不是同一格，所以問過才放 */
    private class Draft(val app: String, /** 在哪一欄。null：不知道，不會自己問，要到 ⚙ 裡放回來 */ val field: String?, val mode: InputMode, val keys: List<Char>, val pinyin: String, val kana: String, val at: Long,
        /** 已經拼好、App 沒收的韓文：原封不動放回去 */ val text: String = "")
    /** 新的在最後面，最多五段 */
    private val drafts = ArrayDeque<Draft>()
    private fun dropOldDrafts() { val now = android.os.SystemClock.uptimeMillis(); drafts.removeAll { now - it.at > 300_000 } }
    /** 輸入框沒把刪掉的、舊的字拿掉：不能結束組字，不然會變成真的打進去 */
    private var leftover = false
    /** 留在輸入框裡、該拿掉的是哪幾個字 */
    private var leftoverText = ""
    /** 是在哪一條連線、哪一欄留下的。對不上就不能碰：別欄可能剛好有一樣的字 */
    private var leftoverAt: Pair<android.view.inputmethod.InputConnection?, String?>? = null
    private fun leave(text: String, info: EditorInfo? = here) {
        leftover = true
        leftoverText = text
        leftoverAt = currentInputConnection to fieldKey(info)
    }

    /** 分得出來的輸入框才有名字。很多 App 不給編號，那就是不知道 */
    private fun fieldKey(info: EditorInfo?): String? {
        if (info?.packageName == null || info.fieldId == 0 || info.fieldId == View.NO_ID) return null
        return "${info.packageName} ${info.fieldId} ${info.fieldName} ${info.inputType}"
    }

    /** 又打開了：還留著組字底線的那段現在拿掉；還是不收就記著，下一次刪除先處理它 */
    private fun clearLeftover() {
        val text = leftoverText
        val ic = currentInputConnection
        val at = leftoverAt
        leftover = false
        leftoverText = ""
        leftoverAt = null
        // 不是原本那條連線、那一欄就不碰；選取範圍讀不到、或有選取文字（會被空字串取代）也不碰。
        // 已經變成一般文字的不會被刪到：只動組字中的那段
        if (text.isEmpty() || ic == null || at == null || at.first !== ic || at.second != fieldKey(here)) return
        val now = ic.getExtractedText(android.view.inputmethod.ExtractedTextRequest(), 0) ?: return
        if (now.selectionStart < 0 || now.selectionStart != now.selectionEnd || ic.getTextBeforeCursor(text.length, 0)?.toString() != text) return
        composingShown = text
        clearComposing(ic)
    }

    /** 只有一般打文字的欄位才留底：密碼、App 說不要記的、數字、電話、日期、不知道是什麼的都不留、不問、不放 */
    private fun isPrivate(info: EditorInfo?): Boolean {
        val type = info?.inputType ?: return true
        if (type and EditorInfo.TYPE_MASK_CLASS != EditorInfo.TYPE_CLASS_TEXT || info.imeOptions and EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING != 0) return true
        return type and EditorInfo.TYPE_MASK_VARIATION in listOf(EditorInfo.TYPE_TEXT_VARIATION_PASSWORD, EditorInfo.TYPE_TEXT_VARIATION_WEB_PASSWORD, EditorInfo.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD)
    }

    /**
     * 要離開這一欄了（換欄、收鍵盤、游標被移走）：輸入框裡可能還是上一拍的字，把完整的放進去再走。
     * 最多等 0.3 秒；來不及查的，接在後面照打的留著。回傳放好的文字，null：輸入框不收
     */
    private fun leaveField(wait: Boolean = true, keep: Boolean = true, start: Int? = null): String? {
        if (wait) finishHeld()
        if (editorText != null) return ""
        val ic = currentInputConnection   // 等的時候可能已經換了一欄
        val info = here
        if (!isComposing) {
            if (composingShown.isEmpty() || ic != null && (if (start != null) replaceShown(ic, start, "") else clearComposing(ic))) return ""
            leave(composingShown)
            return null
        }
        zyCursor = null   // ▏ 不能留在文章裡
        if (wait) waitToLeave()
        val ready = pinyinBuffer.isNotEmpty() || kanaBuffer.isNotEmpty() || !candidatesAreOld && !shown.failed
        if (!ready && !isPrivate(info)) fieldKey(info)?.let {
            // 還沒查好：注音不能變成正文。已經是字的留在原地，後面的收起來，回到這一欄再問要不要放回
            val tail = tailKeys()
            if (tail != null) { keepDraft(info, tail); return composingShown }
            if (composingShown.isEmpty() || ic != null && replaceShown(ic, start, "")) { keepDraft(info); return "" }
        }
        val text = if (ready) compositionText else {
            // 收起來也找不回來（不知道是哪一欄、不能留底的欄位）、或 App 不收：照打的留在原地，至少看得到、不會不見
            val now = composer.readings
            val words = composingWords
            if (words != null && words == now.take(words.size)) composingShown + now.drop(words.size).joinToString("") { ZhuyinEngine.display(it) }
            else ZhuyinComposer.display(composer.keys)
        }
        // 輸入框裡已經是這樣就不用再寫。App 自己先把那段定下來的話，再寫一次會變成兩份
        if (text == composingShown) return text
        // 要換成完整的：確定原本那段還在才換
        if (ic != null && (if (composingShown.isEmpty()) ic.setComposingText(text, 1) else replaceShown(ic, start, text))) return text
        if (composingShown.isNotEmpty() && composingShown != text) leave(composingShown, info)
        if (keep) keepDraft(info)
        return null
    }

    /**
     * 把輸入框裡正在組的那段換掉。start：那段從第幾個字開始（不知道就是游標前面）。
     * 位置和字都對得上才動，而且先把那段重新圈起來：App 可能已經自己取消了底線，直接寫會插在游標那裡、變成兩份
     */
    private fun replaceShown(ic: android.view.inputmethod.InputConnection, start: Int?, text: String): Boolean {
        val old = composingShown
        val now = ic.getExtractedText(android.view.inputmethod.ExtractedTextRequest(), 0) ?: return false
        val all = now.text?.toString() ?: return false
        if (start == null && (now.selectionStart < 0 || now.selectionStart != now.selectionEnd)) return false
        val at = if (start != null) start - now.startOffset else now.selectionStart - old.length
        if (at < 0 || at + old.length > all.length || !all.startsWith(old, at)) return false
        return ic.setComposingRegion(now.startOffset + at, now.startOffset + at + old.length) && ic.setComposingText(text, 1)
    }

    /** 輸入框裡已經是字的那段之後，還沒放進去的鍵。null：那段不是字、或前面的音改過，分不開 */
    private fun tailKeys(): List<Char>? {
        val words = composingWords ?: return null
        val now = composer.readings
        if (words.size >= now.size || words != now.take(words.size)) return null
        val keys = composer.keys.toList()
        fun sounds(k: List<Char>) = ZhuyinComposer().also { it.validPrefixes = composer.validPrefixes; it.validSyllables = composer.validSyllables; it.replay(k) }.readings.toList()
        val n = (1 until keys.size).lastOrNull { sounds(keys.take(it)) == words } ?: return null
        return keys.drop(n).takeIf { sounds(it) == now.drop(words.size) }
    }

    /** App 還沒收下的韓文：收起來，不含已經在輸入框裡的那段 */
    private fun keepHangul() {
        val whole = hangulUnsent + hangul.composing
        if (editorText != null || whole.isEmpty() || whole == hangulShown) return
        keepDraft(keys = emptyList(), text = if (whole.startsWith(hangulShown)) whole.drop(hangulShown.length) else whole)
    }

    private fun keepDraft(info: EditorInfo? = here, keys: List<Char> = composer.keys.toList(), text: String = "") {
        val app = info?.packageName ?: return
        if (isPrivate(info)) return
        dropOldDrafts()
        drafts.addLast(Draft(app, fieldKey(info), mode, keys, if (text.isEmpty()) pinyinBuffer else "", if (text.isEmpty()) kanaBuffer else "", android.os.SystemClock.uptimeMillis(), text))
        if (drafts.size > 5) drafts.removeFirst()
    }
    /** 選字列上那個「放回」說的是哪一段 */
    private var offeredDraft: Draft? = null

    /** 剛剛沒送出的字：回到同一欄才在選字列問，點了才放進來。只說有，不顯示內容 */
    private fun offerDraft(info: EditorInfo?) {
        dropOldDrafts()
        val field = fieldKey(info) ?: return
        if (isPrivate(info) || isComposing || editorText != null) return
        offeredDraft = drafts.lastOrNull { it.field == field && it.mode in settings.enabledModes } ?: return
        suggestions = listOf("↩︎ 放回剛剛沒送出的字")
        suggestionSource = SuggestionSource.DRAFT
        refreshTopBar()
    }

    /** ⚙ 裡按「放回沒送出的字」：使用者自己要的，同一個 App 就可以 */
    private fun restoreLastDraft() {
        dropOldDrafts()
        val d = drafts.lastOrNull { it.app == here?.packageName && it.mode in settings.enabledModes }
        if (d == null || isPrivate(here)) { toast("沒有沒送出的字（只留五分鐘，而且只在同一個 App 裡）"); return }
        closePanel()
        restoreDraft(d)
    }

    private fun restoreDraft(wanted: Draft) {
        clearSuggestions()
        dropOldDrafts()   // 放著沒點、過了很久才點的也不算
        if (isComposing || isPrivate(here)) return
        val d = drafts.firstOrNull { it === wanted && it.app == here?.packageName && it.mode in settings.enabledModes } ?: return
        if (d.text.isNotEmpty()) {
            finishHangul()
            if (currentInputConnection?.commitText(d.text, 1) == true) drafts.remove(d)
            return
        }
        drafts.remove(d)
        if (mode != d.mode) {
            mode = d.mode
            settings.lastMode = mode
            layer = KeyboardLayer.LETTERS
            rebuildKeys()
        }
        when {
            d.pinyin.isNotEmpty() -> pinyinBuffer = d.pinyin
            d.kana.isNotEmpty() -> kanaBuffer = d.kana
            else -> composer.replay(d.keys)
        }
        updateCandidates()
    }

    private var walkerView: WalkerView? = null

    /** 走道要不要出現。橫的、搜尋、調大小、畫面太小時整條收起來；不改選字列和按鍵的高度 */
    private fun refreshWalker() {
        val v = walkerView ?: return
        val on = settings.walkerOn
        val screen = resources.configuration
        val room = !isLandscape && screen.screenWidthDp >= 240 && screen.screenHeightDp >= 400   // 分割畫面、太小：不要擠
        val lane = if (on && room && folderNameBox.visibility == View.GONE && sizeBar == null) View.VISIBLE else View.GONE
        if (v.visibility != lane) v.visibility = lane
        if (!on) { v.show(null); return }
        if (lane == View.VISIBLE) v.update(isComposing || hangulComposing)
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        // 先停住、放掉圖；走道留著，打字中鍵盤不會突然變矮。下次打開再讀
        if (level >= android.content.ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) walkerView?.drop()
    }

    override fun onFinishInputView(finishingInput: Boolean) {
        walkerView?.drop()
        finishPhotoAdjust()
        leaveField()
        queue.job { engine?.userModel?.keepSafe(); pinyinEngine?.engine?.userModel?.keepSafe() }
        val finish = !leftover
        resetComposition()
        if (finish) super.onFinishInputView(finishingInput)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (root != null) rebuildKeys()
    }

    private fun resetComposition() {
        candidateGeneration++   // 還在背景算的是上一個輸入框的，不要了
        stopHolding()
        session++
        composition++
        composer.clear()
        queue.job { memory.breakWord() }   // 前後兩段不接成一個詞
        zyCursor = null
        kanaBuffer = ""
        pinyinBuffer = ""
        if (editorText == null && !finishHangul()) {
            val whole = hangulUnsent + hangul.composing
            keepHangul()
            // 輸入框裡的是前半段、是對的：就留著。刪過或改過的才是多出來、要拿掉的
            if (hangulShown.isNotEmpty() && (whole.isEmpty() || !whole.startsWith(hangulShown))) leave(hangulShown)
        }
        forgetHangul()
        clearShown()
        suggestions = emptyList()
        composingShown = ""
        composingWords = null
        composingSeen = false
        if (!leftover) currentInputConnection?.finishComposingText()
    }

    private fun wire() {
        keyboard.onKey = { handle(it) }
        // 手指一按下去就震動、出聲（不用等放開）
        keyboard.onPress = { big -> feedback(big) }
        keyboard.onRelease = { big -> if (settings.keySound) playReleaseSound(big) }
        keyboard.onLongPress = { showImePicker() }
        keyboard.onCursorMove = { steps -> inOrder(typing = false) { moveCursor(steps) }; cursorTick() }   // 注音中間、編輯框的游標都在 moveCursor 裡處理
        keyboard.onCursorMode = { on -> if (on) cursorTick() }
        keyboard.onCursorLine = { dir -> cursorTick(); inOrder(typing = false) {
            if (!isComposing) queue.job { memory.breakWord() }
            // 文字框自己會照畫面上的行換到上一行／下一行
            if (!isComposing && editorText == null) {
                currentInputConnection?.let { ic ->
                    finishHangul()
                    val code = if (dir > 0) KeyEvent.KEYCODE_DPAD_DOWN else KeyEvent.KEYCODE_DPAD_UP
                    ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
                    ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
                }
            }
        } }
        keyboard.onGlide = { path, centers, kw -> inOrder { glideTyped(path, centers, kw) } }
        keyboard.onDeleteWord = { inOrder { deleteWordBackward() } }
        // 鍵盤大小變了，液態玻璃透出來的照片位置要跟著重算
        keyboard.addOnLayoutChangeListener { _, l, t, r, b, ol, ot, or, ob -> if (r - l != or - ol || b - t != ob - ot) updateGlass() }
        topBar.onScriptToggle = {
            if (mode == InputMode.PINYIN) {
                settings.pinyinSimplified = !settings.pinyinSimplified
                clearSuggestions()
                updateCandidates()
            }
        }
        topBar.onToolbar = { item -> inOrder({ isComposing }, typing = false) { toolbarTapped(item) } }
        // 點選字也有按鍵聲和震動
        topBar.onCandidate = { i, token -> inOrder({ token is Shown && !sameSounds(i, token) }) { tapped(i, token) } }
        topBar.onCandidateLongPress = { i, token -> (token as? Shown)?.let { inOrder(typing = false) { removeCandidate(i, it) } } }
        topBar.onTrailing = { trailing -> inOrder(typing = false) {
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
        } }
        topBar.onEditor = { confirm -> inOrder({ confirm && isComposing }, typing = false) {
            if (quick != null) {
                // 快速翻譯：「還原」放回原文；✕ 留著翻譯
                if (confirm) restoreQuickTranslate() else { quick = null; refreshTopBar() }
            } else if (confirm) confirmEditor() else endEditor()
        } }
        topBar.onEditorExtra = { inOrder({ isComposing }, typing = false, run = ::editorExtra) }
        topBar.onEditorSource = { inOrder({ isComposing }, typing = false, run = ::editorSource) }
    }

        private fun editorExtra() {
            val q = quick
            if (q != null) {
                val targets = Translator.targets
                val i = maxOf(0, targets.indexOfFirst { it.code == settings.translateTarget })
                settings.translateTarget = targets[(i + 1) % targets.size].code
                runQuickTranslate(q.first)
                return
            }
            editorExtraTapped()
        }
        private fun editorSource() {
            quick?.let { q ->
                val codes = listOf("auto") + Translator.targets.map { it.code }
                val i = maxOf(0, codes.indexOf(settings.translateSource))
                settings.translateSource = codes[(i + 1) % codes.size]
                runQuickTranslate(q.first)
                return
            }
            // 新增表符、符號、快捷片語：把剪貼簿的文字貼進編輯框
            if (editorPurpose == EditorPurpose.EMOTICON || editorPurpose == EditorPurpose.SYMBOL || editorPurpose == EditorPurpose.SHORTCUT_PHRASE) {
                pasteIntoEditor()
                return
            }
            // 原文語言：自動 → 英文 → 日文 → … 輪流換
            val codes = listOf("auto") + Translator.targets.map { it.code }
            val i = maxOf(0, codes.indexOf(settings.translateSource))
            settings.translateSource = codes[(i + 1) % codes.size]
            refreshTopBar()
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
        queue.job { memory.breakWord() }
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

    /**
     * 按了要送出的鍵、字典還沒查好：這一個先排著，畫面照常反應；後面按的都接著排，不會超車。
     * 查好了就照順序做完。needs：這一個做之前要不要先有查好的字。typing：打字的動作，要離開這一欄時也得做完
     */
    private class Held(val needs: () -> Boolean, val typing: Boolean, /** 只是改正在打的那串、不會碰到輸入框的才有：現在做的話還是不是這樣 */ val quiet: (() -> Boolean)?, val run: () -> Unit)
    private val held = ArrayDeque<Held>()
    private var holding = false
    private var draining = false
    /** false：正在做排隊的動作，不能停下來等 */
    private var patient = true
    /** 排隊的動作做到一半，發現還要等新的結果 */
    private var again = false
    private val giveUp = Runnable { if (holding) { notYet(); held.removeFirstOrNull(); drain(skipWait = false) } }

    private fun inOrder(needs: () -> Boolean = { false }, typing: Boolean = true, quiet: (() -> Boolean)? = null, run: () -> Unit) {
        if (!holding) {
            if (!needs() || !mustWait()) { run(); return }
            holding = true
            startTimer()
        }
        held.addLast(Held(needs, typing, quiet, run))
    }
    private fun startTimer() { mainHandler.removeCallbacks(giveUp); mainHandler.postDelayed(giveUp, HOLD_LIMIT) }

    /** 現在打的這串是不是正在背景查。還沒在查就開始查。字典沒載好的不用等，直接跟使用者說 */
    private fun mustWait(): Boolean {
        if (!isComposing || !candidatesAreOld && !shown.failed) return false
        if ((if (pinyinBuffer.isNotEmpty()) pinyinEngine == null else engine == null)) return false
        val now = looking
        if (now == null || now.generation != candidateGeneration || now.session != session || now.source != source) updateCandidates()
        return true
    }

    /** 查好了：照順序把排著的做完，做到又要等的那一個為止 */
    private fun drain(skipWait: Boolean = true) {
        if (!holding || draining) return
        draining = true
        try {
            var first = skipWait
            var tries = 0
            while (held.isNotEmpty()) {
                val h = held.first()
                if (!first && h.needs() && mustWait()) { startTimer(); return }
                first = false
                again = false
                patient = false
                try { h.run() } finally { patient = true }
                if (again && ++tries < 20 && mustWait()) { startTimer(); return }   // 這一個還沒做完，留在最前面
                held.removeFirstOrNull()
            }
            stopHolding()
        } finally { draining = false; again = false }
    }
    private fun stopHolding() { holding = false; held.clear(); mainHandler.removeCallbacks(giveUp) }

    /** 使用者已經點到別的地方：排著的送出、標點不能在新的位置做，只把還在打的注音接上去，好收起來 */
    private fun dropHeld() {
        if (!holding) return
        val rest = held.toList()
        stopHolding()
        for (h in rest) if (h.quiet?.invoke() == true) {
            patient = false
            leaving = true   // 只改正在打的那串，不寫輸入框：游標已經在別的地方，寫了會蓋掉使用者剛選的字
            try { h.run() } finally { patient = true; again = false; leaving = false }
        }
        if (rest.any { it.quiet == null }) toast("剛剛點了別的地方，還沒送出的先收著")
    }

    /** 要離開這一欄了：排著的打字動作馬上做完，總共最多等 0.3 秒；開面板那些不做了 */
    private fun finishHeld() {
        if (!holding) return
        val rest = held.filter { it.typing }
        stopHolding()
        val end = System.nanoTime() + 300_000_000L
        for (h in rest) {
            if (h.needs()) candidatesReady(maxOf(1, (end - System.nanoTime()) / 1_000_000))
            patient = false
            try { h.run() } finally { patient = true; again = false }
        }
    }

    private fun needsWords(action: KeyAction): Boolean = isComposing && when (action) {
        KeyAction.Space -> !(mode == InputMode.ZHUYIN && layer == KeyboardLayer.LETTERS && (zyCursor != null || composer.hasPendingSyllable))
        KeyAction.Return -> pinyinBuffer.isEmpty()
        is KeyAction.Text, is KeyAction.Panel, KeyAction.NextMode -> true
        else -> false
    }

    private fun handle(spec: KeySpec) {
        val at = System.currentTimeMillis()
        val quiet: (() -> Boolean)? = when (spec.action) {
            is KeyAction.Zhuyin, is KeyAction.Pinyin -> { { true } }
            KeyAction.Backspace -> { { isComposing } }
            else -> null
        }
        inOrder({ needsWords(spec.action) }, spec.action !is KeyAction.Panel && spec.action != KeyAction.NextMode, quiet) { keyTime = at; try { press(spec) } finally { keyTime = 0 } }
    }
    /** 這個鍵是什麼時候按的：排隊的晚一點才做，連按兩下空白要看按的時候，不是做的時候 */
    private var keyTime = 0L

    private fun press(spec: KeySpec) {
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
        if (!commitAll()) return
        clearSuggestions()
        if (editorText != null && editorResult == null) {
            output(open + close)
            return
        }
        val ic = currentInputConnection ?: return
        ic.beginBatchEdit()
        // 一次送完，不會只送出一半；再把游標移到中間
        if (ic.commitText(open + close, 1)) {
            val at = ic.getExtractedText(android.view.inputmethod.ExtractedTextRequest(), 0)?.let { it.startOffset + it.selectionStart }
            if (at == null || at < close.length || !ic.setSelection(at - close.length, at - close.length))
                repeat(close.length) { sendDownUpKeyEvents(KeyEvent.KEYCODE_DPAD_LEFT) }
        } else refused()
        ic.endBatchEdit()
    }

    private fun typeText(s: String) {
        if (!commitAll()) return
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
            updateCandidates()
            return
        }
        // 新的一串開始：記下游標前面已經打好的字，整句選字從那裡接下去
        if (composer.syllables.isEmpty()) {
            val before = editorText ?: currentInputConnection?.getTextBeforeCursor(8, 0)?.toString().orEmpty()
            val context = if (settings.associations) before else ""
            queue.job { memory.start(); engine?.setContext(context) }
        }
        if (composer.syllables.size >= LONG_INPUT * 2) { toast("打太長了，先送出再繼續"); return }   // 前面一直送不出去
        composer.input(c, android.os.SystemClock.uptimeMillis() / 1000.0)
        sendFront()
        refreshTopBar()
        updateCandidates()
    }

    private fun typePinyin(c: Char) {
        suggestions = emptyList()
        if (c == '\'' &&(pinyinBuffer.isEmpty() || pinyinBuffer.endsWith("'"))) return
        if (pinyinBuffer.length >= 200) { toast("打太長了，先送出再繼續"); return }   // 前面一直送不出去
        pinyinBuffer += c
        sendFrontLetters()
        updateCandidates()
    }

    /** 拼音模式要不要轉成簡體 */
    private fun simplify(s: String): String {
        val c = converter
        return if (mode == InputMode.PINYIN && settings.pinyinSimplified && c != null) c.convert(s) else s
    }

    private fun typeRomaji(c: Char) {
        suggestions = emptyList()
        if (kanaBuffer.length >= 200) { toast("打太長了，先送出再繼續"); return }
        kanaBuffer += c
        if (kanaBuffer.length >= 60) {
            val n = Romaji.overflowLength(kanaBuffer)
            if (output(Romaji.finalize(kanaBuffer.take(n)))) { composition++; kanaBuffer = kanaBuffer.drop(n) }
        }
        updateCandidates()
    }

    /** 拼好了、但 App 還沒收的韓文：接在下一次一起送 */
    private var hangulUnsent = ""
    /** 輸入框裡現在真的有的、還在拼的那段 */
    private var hangulShown = ""

    private fun typeJamo(c: Char) {
        clearSuggestions()
        val out = hangul.input(c)
        if (editorText != null) {
            // 編輯框裡：只把拼完的字放進去，正在拼的顯示在後面
            editorInsert(out.commit)
            refreshTopBar()
        } else {
            val ic = currentInputConnection
            hangulUnsent += out.commit
            if (hangulUnsent.isNotEmpty() && ic?.commitText(hangulUnsent, 1) == true) { hangulUnsent = ""; hangulShown = "" }
            showHangul(ic)
        }
        hangulComposing = out.composing.isNotEmpty() || hangulUnsent.isNotEmpty()
        if (shift == ShiftState.ON) {
            shift = ShiftState.OFF
            rebuildKeys()
        }
    }

    private fun showHangul(ic: android.view.inputmethod.InputConnection?): Boolean {
        val want = hangulUnsent + hangul.composing
        if (want == hangulShown) return true
        if (ic?.setComposingText(want, 1) != true) return false
        hangulShown = want
        return true
    }

    /** 拼到一半的韓文定下來。App 不收就留著，回傳 false */
    private fun finishHangul(): Boolean {
        if (!hangulComposing) return true
        if (editorText != null) {
            editorInsert(hangul.composing)
            refreshTopBar()
        } else if (showHangul(currentInputConnection)) {
            currentInputConnection?.finishComposingText()
        } else return false
        forgetHangul()
        return true
    }

    private fun forgetHangul() {
        hangul.reset()
        hangulComposing = false
        hangulUnsent = ""
        hangulShown = ""
    }

    private fun deleteWordBackward() {
        val ic = currentInputConnection
        // 還有正在組的、或 App 剛剛沒收刪除而留著的：先處理那段，不能刪到前面原本就有的字
        if (isComposing || hangulComposing || composingShown.isNotEmpty() || editorText != null || ic == null) { backspace(); return }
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
            val shown = editorText != null || showHangul(currentInputConnection)
            hangulComposing = hangul.composing.isNotEmpty() || hangulUnsent.isNotEmpty()
            if (!hangulComposing && editorText == null) {
                // 刪光了但 App 沒收：記成「還留在輸入框裡」，下次先拿掉它，不能變成真的
                if (shown) currentInputConnection?.finishComposingText() else composingShown = hangulShown
                hangulShown = ""
            }
            return
        }
        finishHangul()
        clearSuggestions()
        // 刪光的那段還留在輸入框裡（剛剛 App 沒收）：這一下是要拿掉它，不能刪到前面原本就有的字
        if (editorText == null && composingShown.isNotEmpty()) { currentInputConnection?.let { clearComposing(it) }; return }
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
            // 打很快時背景可能還沒算完最後一個鍵：先照現在的注音算好再決定送什麼
            if (!candidatesReady()) { notYet(); return }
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
            if (!candidatesReady()) { notYet(); return }
            if (candidates.isEmpty()) commitAll() else selectCandidate(0, false)
            return
        }
        if (suggestionSource == SuggestionSource.HANDWRITING && suggestions.isNotEmpty()) {
            selectCandidate(0, false)
            return
        }
        clearSuggestions()
        val now = if (keyTime > 0) keyTime else System.currentTimeMillis()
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
        if (!commitAll()) return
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

    /** 送出去了沒：輸入框已經不在了會是 false */
    private fun output(s: String): Boolean {
        if (s.isEmpty()) return true
        if (editorText != null && editorResult == null) {
            editorInsert(s)
            refreshTopBar()
            return true
        }
        if (!finishHangul()) return false   // 前面那段還沒進去，不能先送後面的
        val sent = currentInputConnection?.commitText(s, 1) == true
        if (sent) { composingShown = ""; composingSeen = false; walkerView?.typed(s); refreshWalker() }   // 送出的字會取代底下有底線的那段
        return sent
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
        queue.job { memory.breakWord() }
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
            else -> if (ic.deleteSurroundingTextInCodePoints(1, 0)) walkerView?.deleted()
        }
        refreshWalker()
    }

    /** 游標前面真正的字，不算還在組的那一段；看不到就是 null */
    private fun textBeforeComposition(): String? {
        editorText?.let { t -> return editorCursor?.let { t.take(it) } ?: t }
        val before = currentInputConnection?.getTextBeforeCursor(64, 0)?.toString() ?: return null
        if (!composer.isComposing) return before
        // 組字區應該就在游標前面；對不上（App 還沒更新、或不給看）就當作看不到
        val typing = composingShown
        return if (before.endsWith(typing)) before.dropLast(typing.length) else null
    }

    /** 注音、日文組字時，把正在打的字顯示在輸入框裡（底下有底線） */
    /** 要離開這一欄了：等到的結果先不要放進輸入框，確定原本那段還在才由 leaveField 一次放好 */
    private var leaving = false
    private fun waitToLeave() { leaving = true; try { candidatesReady(300) } finally { leaving = false } }
    private fun syncComposing() {
        if (editorText != null) return
        val ic = currentInputConnection ?: return
        if (leaving) return
        // composingShown 記的是輸入框裡真的有的：這一下不收，就還是上一次的
        if (!isComposing) clearComposing(ic) else compositionText.let { if (ic.setComposingText(it, 1)) { composingShown = it; composingWords = shownWords()?.second } }
    }

    /** 全部刪掉了：輸入框裡組到一半的字也要拿掉。App 這一下不收的話先別結束組字，不然刪掉的字會變成真的打進去；下次再拿掉 */
    private fun clearComposing(ic: android.view.inputmethod.InputConnection): Boolean {
        if (composingShown.isNotEmpty() && !ic.setComposingText("", 1)) return false
        composingShown = ""
        ic.finishComposingText()
        return true
    }

    // ===== 選字（注音、日文） =====

    /** 現在組字區裡的東西要怎麼查 */
    private val source: Source get() = when {
        pinyinBuffer.isNotEmpty() -> Source.Pinyin(pinyinBuffer, settings.pinyinSimplified)
        kanaBuffer.isNotEmpty() -> Source.Kana(kanaBuffer)
        composer.isComposing -> Source.Zhuyin(composer.readings.toList())
        else -> Source.None
    }

    /** 在 queue 裡查。拼音查到的是繁體，要的話轉成簡體；轉完一樣的只留一個 */
    private fun lookUp(from: Source, stop: () -> Boolean): Found {
        if (from is Source.Zhuyin) {
            val e = engine ?: throw NotLoaded()
            e.stop = stop
            try {
                val list = e.candidates(from.readings).mapNotNull {
                    val text = ZhuyinEngine.commit(it.text)
                    if (text.isEmpty()) null else it.copy(text = text)
                }
                val whole = list.firstOrNull()?.let { !it.gaps && it.span == from.readings.size } == true
                return Found(list, emptyList(), if (whole || from.readings.isEmpty()) null else e.front(from.readings))
            } finally { e.stop = { false } }
        }
        val p = pinyinEngine
        if (p == null) throw NotLoaded()
        if (from !is Source.Pinyin) return Found(emptyList(), emptyList())
        p.engine.stop = stop
        try {
            val seen = HashSet<String>()
            val list = ArrayList<Candidate>()
            val originals = ArrayList<String>()
            for (c in p.candidates(from.buffer)) {
                val text = if (from.simplified) converter?.convert(c.text) ?: c.text else c.text
                if (!seen.add(text)) continue
                list.add(c.copy(text = text))
                originals.add(c.text)
            }
            return Found(list, originals, sentence = pinyinSentence(p, from, list.firstOrNull()))
        } finally { p.engine.stop = { false } }
    }

    /**
     * 照現在打的重新查。在背景查，好了才換上去；wait：畫面最多等這麼久（毫秒），來得及就不會閃一下。
     */
    private fun updateCandidates(wait: Long = 0) {
        if (wait != SEND_WAIT) warned = null   // 打了別的鍵、刪過：之前提醒的不算
        val generation = ++candidateGeneration
        when (val from = source) {
            is Source.None -> {
                shown = Shown(emptyList(), emptyList(), from, session)
                if (!leaving) currentInputConnection?.setComposingText("", 1)
                closeCandidatePanel()
                showNew()
            }
            is Source.Kana -> {
                val hira = Romaji.finalize(from.buffer)
                shown = Shown(listOf(hira, Romaji.katakana(hira), from.buffer).distinct().map { Candidate(it, 0, Candidate.Kind.PHRASE) }, emptyList(), from, session)
                showNew()
            }
            else -> {
                var found: Found? = null
                var failed = false
                val done = java.util.concurrent.CountDownLatch(1)
                fun use() {
                    val f = found ?: return
                    val list = f.list
                    if (generation != candidateGeneration || destroyed) return
                    candidateGeneration++   // 只換一次
                    shown = Shown(if (from is Source.Zhuyin) withRawZhuyin(withShortcuts(list)) else list, f.originals, from, session, failed, f.front, f.sentence)
                    showNew()
                    if (holding) drain()
                }
                looking = Looking(from, session, generation, done, ::use)
                queue.latest {
                    try {
                        if (generation != candidateGeneration) throw Obsolete()
                        found = lookUp(from) { generation != candidateGeneration }
                    } catch (e: Exception) {
                        if (e is Obsolete) throw e
                        // 選字出錯不要讓整個鍵盤當掉：記下原因，這次就當成查不到
                        if (e !is NotLoaded) CrashLog.record(this, e)
                        failed = true
                        found = Found(emptyList(), emptyList())
                    } finally { done.countDown() }
                    mainHandler.post { use() }
                }
                if (wait > 0 && queue.wait(done, wait)) use()
            }
        }
    }

    private fun showNew() {
        syncComposing()
        candidatePanel?.setCandidates(candidates.map { it.text }, shown)
        refreshTopBar()
        refreshReturnTitle()
    }

    /**
     * 要送出了：畫面上的候選如果是照之前打的查的，等新的。等不到回傳 false：不能送上一拍的字，也不能送注音，
     * 打的東西留著讓使用者再按一次。正在查的就是這一串時直接等它，不重查
     */
    private fun candidatesReady(ms: Long = SEND_WAIT): Boolean {
        if (!candidatesAreOld && !shown.failed) return true
        if (!patient) {   // 排隊的動作：不在這裡等，查好再從頭做這一個
            if (!shown.failed || candidatesAreOld) again = true
            return false
        }
        val now = looking
        if (now != null && now.generation == candidateGeneration && now.session == session && now.source == source) {
            if (queue.wait(now.done, ms)) now.use()
        } else updateCandidates(ms)
        return !candidatesAreOld && !shown.failed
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
            return shownWords()?.first ?: ZhuyinComposer.display(composer.keys)
        }

    /** 現在該顯示成哪些字、是哪幾個音查出來的。null：先顯示注音 */
    private fun shownWords(): Pair<String, List<String>?>? {
        if (pinyinBuffer.isNotEmpty() || kanaBuffer.isNotEmpty() || (zyCursor ?: Int.MAX_VALUE) < composer.keys.size) return null
        // 新的還沒查好：接著往後打就先留著剛剛的字；選掉前面、刪掉的就先顯示注音
        val from = (shown.source as? Source.Zhuyin)?.readings
        if (shown.session != session || from == null || from != composer.readings && (from.size > composer.readings.size || from.dropLast(1) != composer.readings.take(from.size - 1))) return null
        val top = candidates.firstOrNull()?.takeIf { it.kind != Candidate.Kind.RAW }
        val text = (top?.typed ?: ZhuyinEngine.commit(top?.text ?: "")).ifEmpty { return null }
        // 只有蓋到全部的音、而且沒有缺字的才算「都是字」
        return text to if (top != null && top.span == from.size && !top.gaps) from else null
    }

    /** 長按候選字：這個詞不要了，之後不再出現（⚙ 可以找回來） */
    private fun removeCandidate(i: Int, from: Shown) {
        if (from.session != session || !composer.isComposing || pinyinBuffer.isNotEmpty() || kanaBuffer.isNotEmpty()) return
        val c = from.list.getOrNull(i) ?: return   // 按下去那時候看到的詞
        val e = engine ?: return
        if (c.kind != Candidate.Kind.PHRASE) return
        if (c.text.length < 2) { toast("單字不能移除，只能移除詞"); return }
        queue.job { e.block(c.text) }
        feedback()
        toast("已移除「${c.text}」，之後不會再出現\n要找回來：⚙ › 其他 ›「找回移除的詞」")
        updateCandidates()
    }

    /** 點了選字列或候選面板。token 是畫面上那一排：點的是眼睛看到的字，不是「現在第幾個」 */
    private fun tapped(i: Int, token: Any?) {
        feedback()
        when {
            token is Draft -> if (token.field != null && token.field == fieldKey(here)) restoreDraft(token)   // 按住的時候換到別欄：不放
            token is Shown -> if (isComposing && token.session == session) selectCandidate(i, true, token)
            // 聯想、搜尋結果：那一排已經換掉、或已經開始打新的字，就不算
            isComposing -> {}
            token == null || token == barToken -> selectCandidate(i, true)
        }
    }
    private var barToken: Any? = null

    /** 點的那個字現在還能不能送。前面的注音一樣就照送；注音變了，新的候選裡還有同一個字也可以 */
    private fun sameSounds(i: Int, from: Shown): Boolean {
        val c = from.list.getOrNull(i) ?: return true
        if (from.source is Source.Pinyin) return from.source.buffer == pinyinBuffer
        val then = (from.source as? Source.Zhuyin)?.readings ?: return true
        return composer.readings.size >= c.span && composer.readings.take(c.span) == then.take(c.span)
    }

    private fun picked(i: Int, from: Shown): Candidate? {
        val c = from.list.getOrNull(i) ?: return null
        val then = (from.source as? Source.Zhuyin)?.readings ?: return null
        if (composer.readings.size >= c.span && composer.readings.take(c.span) == then.take(c.span)) return c
        if (!candidatesReady()) return null
        // 注音改過了：現在打的音照字面查得到同一個字才算，猜按錯鍵猜出來的不算
        if (c.kind != Candidate.Kind.PHRASE) return null
        return candidates.firstOrNull { it.text == c.text && it.kind == c.kind && it.span == c.span && !it.guessed }
    }

    /** 拼音：候選、轉簡體前的原文、照哪一串字母算的 */
    private fun pickedPinyin(i: Int, from: Shown, p: PinyinEngine): Triple<Candidate, String, String>? {
        val c = from.list.getOrNull(i) ?: return null
        val then = (from.source as? Source.Pinyin)?.buffer ?: return null
        val original = from.originals.getOrElse(i) { c.text }
        if (then == pinyinBuffer) return Triple(c, original, then)
        if (!candidatesReady()) return null
        // 字母改過了：繁體原文、長度都一樣，而且不是猜的才算
        val at = candidates.indices.firstOrNull { k -> candidates[k].let { it.text == c.text && it.kind == c.kind && it.span == c.span && !it.guessed } && shown.originals.getOrNull(k) == original }
        return if (at == null) null else Triple(candidates[at], original, pinyinBuffer)
    }

    private fun selectCandidate(i: Int, learn: Boolean, from: Shown = shown) {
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
            val p = pinyinEngine ?: return
            val (c, original, buffer) = pickedPinyin(i, from, p) ?: return
            val before = pinyinBuffer
            pinyinBuffer = pinyinBuffer.drop(p.consumedLength(buffer, c.span)).trimStart('\'')
            if (!output(c.text)) { pinyinBuffer = before; return }
            if (learn && c.kind != Candidate.Kind.LITERAL) queue.job { p.engine.learn(p.readings(p.segment(buffer)).take(c.span), original) }
            if (pinyinBuffer.isNotEmpty()) {
                updateCandidates(wait = 30)
            } else {
                clearShown()
                showAssociations(original)
                refreshReturnTitle()
            }
            return
        }
        if (kanaBuffer.isNotEmpty()) {
            val text = from.list.getOrNull(i)?.text ?: return
            if (from.source != source || !output(text)) return
            kanaBuffer = ""
            clearShown()
            refreshTopBar()
            refreshReturnTitle()
            return
        }
        if (composer.isComposing) {
            val c = picked(i, from) ?: return
            if (c.gaps) { commitAll(rawPinyin = false, allowRaw = false); return }   // 整句裡有音沒有字：只送有字的，其他留著
            mainHandler.post { zyNote("選「${c.text}」") }
            // 只有「直接送出注音」那一個候選會留下注音符號，其他一律拿掉
            val text = if (c.kind == Candidate.Kind.RAW) c.text else ZhuyinEngine.commit(c.text)
            val before = textBeforeComposition()
            if (text.isNotEmpty() && !output(text)) return   // 輸入框不在了：沒送出去就不學
            val readings = composer.readings.toList()
            queue.job {
                memory.beforePick(before)
                memory.pick(i, c, readings, text, learn, rest = readings.size > c.span, before = before)
            }
            watchSent = true
            composition++
            composer.removeFirst(c.span)
            zyCursor = null
            if (composer.isComposing) {
                updateCandidates(wait = 30)
            } else {
                clearShown()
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

    /**
     * 把組字區送出去。確定送到了才清掉；還沒查好、或輸入框不收，就全部留著並回傳 false，
     * 接在後面要打的東西也先不要打（不然會跑到這些字前面）。
     * rawPinyin：拼音照打的字母送出（拼音打到一半按換行鍵，像三星鍵盤）
     */
    private fun commitAll(rawPinyin: Boolean = false) = commitAll(rawPinyin, allowRaw = true)

    private fun commitAll(rawPinyin: Boolean, allowRaw: Boolean): Boolean {
        if (!isComposing) return true
        val text: String
        var learnSent: (() -> Unit)? = null
        if (pinyinBuffer.isNotEmpty()) {
            // 拼音：送出整句。查不到的、還沒打完的尾巴照打的字母接在後面，不會不見
            text = if (rawPinyin) pinyinBuffer.replace("'", "") else {
                if (!candidatesReady()) return notYet()
                shown.sentence ?: return notYet()
            }
        } else if (kanaBuffer.isNotEmpty()) {
            text = Romaji.finalize(kanaBuffer)
        } else {
            if (!candidatesReady()) return notYet()
            val readings = composer.readings.toList()
            val top = candidates.firstOrNull()
            text = if (top != null && !top.gaps && top.span == readings.size && ZhuyinEngine.commit(top.text) == top.text) {
                top.text
            } else {
                // 候選裡沒有完整的整句：另外湊。出錯和等不到都先留著
                val front = shown.front ?: (if (patient) queue.ask(SEND_WAIT) { safely { engine?.front(readings) } } else null) ?: return notYet()
                if (front.count < readings.size && front.unknown < readings.size) return sendKnownPart(readings, front, allowRaw)
                front.text.ifEmpty { ZhuyinComposer.display(composer.keys) }   // 整串都沒有字：照打的注音送出
            }
            val before = textBeforeComposition()
            learnSent = { memory.beforePick(before); if (ZhuyinEngine.commit(text) == text) memory.commit(readings, text) }
        }
        if (!output(text)) return refused()
        pinyinBuffer = ""
        kanaBuffer = ""
        composer.clear()
        composition++
        zyCursor = null
        clearShown()
        learnSent?.let { queue.job(it) }
        watchSent = true
        refreshTopBar()
        refreshReturnTitle()
        return true
    }

    /** 每送出一段、每重新開始打一串就換一個號碼：晚到的結果不會用在後來又打的同一串上 */
    private var composition = 0
    /** 已經提醒過「這個音沒有字」的那一串。再按一次才照打的送出 */
    private var warned: Triple<Int, Int, List<String>>? = null

    /** 中間有的音查不到字：只送前面有字的，從那個音開始都留著，讓使用者改 */
    private fun sendKnownPart(readings: List<String>, front: ZhuyinEngine.Front, allowRaw: Boolean): Boolean {
        val raw = front.count == 0
        if (front.count !in 0 until readings.size || raw && front.unknown !in 1..readings.size) return notYet()   // 結果不完整：當成失敗，不要一直重來
        val now = Triple(session, composition, readings)
        if (raw && (warned != now || !allowRaw)) {   // 點候選字不會送出注音
            warned = now
            toast("「${ZhuyinEngine.display(readings[0])}」沒有這個字，改一下；再按一次就照打的送出")
            return false
        }
        val count = if (raw) front.unknown else front.count
        val text = if (raw) readings.take(count).joinToString("") { ZhuyinEngine.display(it) } else front.text
        val before = textBeforeComposition()
        if (!output(text)) return refused()
        queue.job {
            memory.beforePick(before)
            if (raw) memory.breakWord() else memory.commit(readings.take(count), text)
            engine?.setContext(if (raw) "" else text)
        }
        watchSent = true
        composition++
        composer.removeFirst(count)
        zyCursor = null
        updateCandidates()
        if (raw) return commitAll()   // 沒有字的已經照打的送了，後面的接著送
        val rest = composer.readings.toList()
        warned = Triple(session, composition, rest)
        toast("「${ZhuyinEngine.display(rest[0])}」沒有這個字，改一下；再按一次就照打的送出")
        return false
    }

    /** 拼音整句：有字的換成字，其他照打的字母。在 queue 裡算 */
    private fun pinyinSentence(p: PinyinEngine, from: Source.Pinyin, top: Candidate?): String {
        val buffer = from.buffer
        val readings = p.readings(p.segment(buffer))
        if (readings.isEmpty()) return buffer.replace("'", "")
        val whole = top != null && !top.gaps && top.span == readings.size
        val front = if (whole) null else p.engine.front(readings)
        val count = if (whole) readings.size else front!!.count
        val words = if (whole) top!!.text else front!!.text.let { if (from.simplified) converter?.convert(it) ?: it else it }
        return words + if (count == 0) buffer.replace("'", "") else buffer.drop(p.consumedLength(buffer, count)).replace("'", "")
    }

    private fun refused(): Boolean {
        toast("這個輸入框現在不收字，你打的還留著")
        return false
    }

    private fun notYet(): Boolean {
        if (!patient && again) return false   // 等一下會再做一次，還不用說
        val missing = if (pinyinBuffer.isNotEmpty()) pinyinEngine == null else engine == null
        toast(if (missing && dictionaryFailed) (if (dictionaryBroken) "字典檔壞了，你打的還留著。直接再安裝一次新版就會好（不用先移除）" else "字典打不開，你打的還留著。清出一點空間，再重新打開鍵盤") else if (missing) "字典還在載入，等一下再按一次" else if (shown.failed) "查字典出錯了，你打的還留著，再按一次試試" else "還在找字，再按一次")
        return false
    }

    /** 一直沒送出、越打越長：在背景把前面的算好再送，只留最後幾個音。送不出去就留著，下一個鍵再試 */
    private var sendingFront = -1
    private fun sendFront() {
        if (sendingFront == composition || composer.syllables.size <= LONG_INPUT || zyCursor != null) return
        val which = composition
        sendingFront = which
        val long = composer.readings.take(composer.syllables.size - 8)
        queue.job {
            val front = safely { engine?.front(long) }
            mainHandler.post {
                if (sendingFront == which) sendingFront = -1
                // 這段時間送出過、改了前面、換了輸入框，就不算
                if (front == null || front.count == 0 || destroyed || which != composition || zyCursor != null) return@post
                if (composer.readings.take(front.count) != long.take(front.count) || !output(front.text)) return@post
                composition++
                composer.removeFirst(front.count)
                queue.job { engine?.setContext(front.text) }
                updateCandidates()
            }
        }
    }

    /** 拼音也一樣：滿 60 個字母就在背景把前面的算好再送。不能把一個音切成兩半（zhon｜g） */
    private fun sendFrontLetters() {
        val p = pinyinEngine
        if (sendingFront == composition || pinyinBuffer.length < 60 || p == null) return
        val which = composition
        sendingFront = which
        val typed = pinyinBuffer
        val simplified = settings.pinyinSimplified
        queue.job {
            val n = p.overflowLength(typed)
            val from = Source.Pinyin(typed.take(n), simplified)
            val text = safely { lookUp(from) { false }.sentence }
            mainHandler.post {
                if (sendingFront == which) sendingFront = -1
                if (text.isNullOrEmpty() || destroyed || which != composition || !pinyinBuffer.startsWith(from.buffer) || !output(text)) return@post
                composition++
                pinyinBuffer = pinyinBuffer.drop(n)
                updateCandidates()
            }
        }
    }

    private fun showAssociations(text: String) {
        suggestions = emptyList()
        suggestionSource = SuggestionSource.ASSOCIATION
        val turn = suggestionTurn
        val chinese = mode == InputMode.ZHUYIN || mode == InputMode.HANDWRITING
        val words = settings.associations && editorText == null
        val simplified = settings.pinyinSimplified
        val context = if (editorText == null && (chinese || mode == InputMode.PINYIN)) {
            val before = currentInputConnection?.getTextBeforeCursor(40, 0)?.toString() ?: ""
            if (before.endsWith(text)) before else before + text
        } else null
        val pinyin = mode == InputMode.PINYIN
        queue.job {
            val found = when {
                words && chinese -> engine?.associations(text)
                // 拼音：用繁體原文查，結果再轉簡體
                words && pinyin -> pinyinEngine?.engine?.associations(text)?.map { if (simplified) converter?.convert(it) ?: it else it }?.distinct()
                else -> null
            } ?: emptyList()
            mainHandler.post {
                if (turn != suggestionTurn || isComposing || destroyed) return@post
                // 中文模式：選字那排最前面放標點（和 iPhone 一樣），看起來是問句就把「？」排第一個
                suggestions = if (context != null) {
                    val marks = PunctuationSuggestions.after(context)
                    // 先露出兩個聯想詞和表情（打「開心」推 😊），再放其餘標點，避免標點擋住所有詞
                    marks.take(1) + found.take(2) + (emojiSearch?.suggest(context) ?: EmojiSuggestions.after(context)) + marks.drop(1) + found.drop(2)
                } else found
                refreshTopBar()
            }
        }
    }

    /** App 回報游標或文字變了：看一下剛送出去的字到了沒 */
    override fun onUpdateSelection(oldSelStart: Int, oldSelEnd: Int, newSelStart: Int, newSelEnd: Int, candidatesStart: Int, candidatesEnd: Int) {
        super.onUpdateSelection(oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd)
        if (editorText != null) return
        // App 送出後把輸入框清空：小動物回到起點
        if (newSelStart == 0 && newSelEnd == 0 && !isComposing) { walkerView?.cleared(); refreshWalker() }
        if (isComposing && candidatesStart >= 0 && newSelStart == candidatesEnd) composingSeen = true
        if (isComposing) { cursorMoved(newSelStart, newSelEnd, candidatesStart, candidatesEnd); return }
        if (!watchSent) return
        val before = currentInputConnection?.getTextBeforeCursor(12, 0)?.toString()
        queue.job { memory.noticed(before) }
    }

    /**
     * 打到一半，使用者在 App 裡點了別的地方：打好的字留在原來的位置，從新的地方重新開始。
     * 自己打字也會收到回報，而且可能晚到：游標在組字區最後面、或前面的字就是正在組的字，都不算
     */
    private fun cursorMoved(start: Int, end: Int, from: Int, to: Int) {
        if (from >= 0 && start == to) return   // 後面多選了一段：有的 App 會自己接上建議的字
        val typing = composingShown
        if (typing.isEmpty()) return
        val ic = currentInputConnection ?: return
        if (from < 0) {
            // 底線不見了：可能是剛送出前一段、晚到的回報
            val before = ic.getTextBeforeCursor(typing.length, 0)?.toString() ?: return
            if (before == typing || !composingSeen) return
            dropHeld()
            // 底線沒了、游標也不在那裡：已經放進去的留在原地，還沒放進去的不能跟著不見
            if (isComposing && (candidatesAreOld || compositionText != typing)) {
                keepDraft(keys = tailKeys() ?: composer.keys.toList())
                if (fieldKey(here) == null) toast("剛剛最後幾個字沒放進去：⚙ › 其他 ›「放回沒送出的字」")
            }
        } else {
            dropHeld()
            // 輸入框裡可能還是上一拍的字：補成完整的，再把游標放回使用者點的地方
            // 等字典的時候使用者可能又點了別的地方：以等完那時的為準（放字進去會移動游標，要在那之前看）
            waitToLeave()
            val now = ic.getExtractedText(android.view.inputmethod.ExtractedTextRequest(), 0)
            val first = now?.let { it.startOffset + it.selectionStart } ?: start
            val last = now?.let { it.startOffset + it.selectionEnd } ?: end
            // 原本那段還在原來的地方才改它；不在了（App 改過內容）就不寫，不然會插到使用者點的地方
            val at = from - (now?.startOffset ?: 0)
            val all = now?.text
            if (all == null || at < 0 || at + typing.length > all.length || all.substring(at, at + typing.length) != typing) {
                if (isComposing && (candidatesAreOld || compositionText != typing)) keepDraft()
                resetComposition()
                offerDraft(here)
                refreshTopBar()
                refreshReturnTitle()
                return
            }
            ic.beginBatchEdit()
            val text = leaveField(wait = false, keep = false, start = from)
            if (text == null) {
                // 這一下不收：先照舊留著打的字，不要把舊的字變成真的
                leftover = false
                ic.endBatchEdit()
                return
            }
            ic.finishComposingText()
            fun move(i: Int) = if (i >= to) i + text.length - (to - from) else if (i > from) minOf(i, from + text.length) else i
            ic.setSelection(move(first), move(last))
            ic.endBatchEdit()
        }
        resetComposition()
        offerDraft(here)
        refreshTopBar()
        refreshReturnTitle()
    }

    private fun clearSuggestions() {
        suggestionTurn++   // 還在背景查的聯想也不要了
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
        refreshWalker()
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
            tr != null -> bar(tr.title, tr.items + "✏️ 修改", Trailing.CLOSE)
            isComposing -> {
                val prefix = if (ed != null && !editingClip) editorLabel(editorPurpose) + editorDisplay(ed) + " ｜ " else ""
                topBar.showCandidates(if (ed != null) prefix + compositionText else "", candidates.map { it.text }, Trailing.EXPAND, shown)
            }
            namingFolder && suggestions.isEmpty() -> topBar.showCandidates("用下方鍵盤輸入名稱，再按建立", emptyList(), Trailing.EXPAND)
            searchingEmoji && !isComposing -> {
                val q = ed ?: ""
                val title = if (emojiSearch == null) "表情資料還在載入，等一下再試"
                    else if (q.isEmpty()) "打想找的東西，例如：貓、生日、好累"
                    else if (emojiResults.isEmpty()) "找不到，換個說法試試" else "找到 ${emojiResults.size} 個，點一下打出去"
                bar(title, emojiResults, Trailing.CLOSE)
            }
            searchingClip && !isComposing -> {
                val q = ed ?: ""
                val title = if (q.isEmpty()) "打關鍵字就會開始找（最近的在前面）" else if (clipResults.isEmpty()) "找不到，換個字試試" else "找到 ${clipResults.size} 筆，點一下貼上"
                bar(title, clipResults.map { clipPreview(it.text) }, Trailing.CLOSE)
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
            suggestions.isNotEmpty() -> bar("", suggestions, Trailing.CLOSE)
            else -> topBar.showToolbar()
        }
    }

    /** 聯想、搜尋結果這些：記住現在這一排，點的時候要是同一排才算 */
    private fun bar(title: String, items: List<String>, trailing: Trailing) {
        val token: Any? = if (suggestionSource == SuggestionSource.DRAFT && items === suggestions) offeredDraft else items
        barToken = token
        topBar.showCandidates(title, items, trailing, token)
    }

    private fun toggleCandidatePanel() {
        if (candidatePanel != null) {
            closeCandidatePanel()
            return
        }
        val rad = radicals ?: SQLitePhraseSource.radicals(this).also { radicals = it }
        val p = CandidatePanel(this, style, { i, token -> inOrder({ token is Shown && !sameSounds(i, token) }) { tapped(i, token) } }, { closeCandidatePanel() }, { inOrder { backspace() } }, { rad[it] })
        p.setCandidates(candidates.map { it.text }, shown)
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
                if (!commitAll()) return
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
                    if (!commitAll()) return
                    mode = InputMode.HANDWRITING
                    settings.lastMode = mode
                    layer = KeyboardLayer.LETTERS
                    rebuildKeys()
                }
            }
            ToolbarItem.DISMISS -> {
                if (!commitAll()) return   // 沒送出去就先不收，不然打的字會不見
                requestHideSelf(0)
            }
        }
    }

    private fun togglePanel(kind: PanelKind) {
        if (panel == kind) closePanel() else openPanel(kind)
    }

    private fun openPanel(kind: PanelKind) {
        if (!commitAll()) return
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
                onResetLearning = { queue.job {
                    val problem = engine?.resetLearning()
                    mainHandler.post { toast(if (problem == null) "已清除選字學習紀錄" else "沒有清除：$problem") }
                } },
                onRestoreDraft = { restoreLastDraft() },
                onRestoreBlocked = {
                    val e = engine
                    if (e == null) toast("字典還在載入，等一下再試")
                    else {
                        queue.job {
                            val list = e.userModel.blockedPhrases
                            list.forEach { e.unblock(it) }
                            mainHandler.post { toast(if (list.isEmpty()) "沒有移除過的詞（長按候選字可以移除不要的詞）" else "已找回 ${list.size} 個詞：${list.take(8).joinToString("、")}") }
                        }
                    }
                },
                onShowLearning = {
                    val model = engine?.userModel
                    if (model == null) toast("字典還在載入，等一下再看")
                    else queue.job {
                        val (count, recent) = model.summary()
                        val problem = model.saveProblem
                        mainHandler.post { toast(when {
                            problem != null -> "⚠️ 選字記憶存不進去：$problem"
                            count == 0 -> "還沒記住任何字：選過的字詞會記在這支手機上"
                            else -> "已記住 $count 個字詞\n最近：${recent.joinToString("、")}"
                        }) }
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
        refreshWalker()
        toast("拖滑桿調整，下面的鍵盤可以直接試打")
    }

    private fun finishSizeAdjust() {
        val bar = sizeBar ?: return
        column.removeView(bar)
        sizeBar = null
        topBar.visibility = View.VISIBLE
        refreshWalker()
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
        if (photoAdjust != null || !commitAll()) return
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
        val fuzzy = fuzzyOptions()
        queue.job { engine?.let { if (it.fuzzy != fuzzy) it.fuzzy = fuzzy } }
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
        if (!commitAll()) return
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
        if (!commitAll()) return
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
        candidateGeneration++
        composer.clear()
        session++
        composition++
        queue.job { memory.breakWord() }
        zyCursor = null
        kanaBuffer = ""
        pinyinBuffer = ""
        forgetHangul()
        clearShown()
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
        if (!commitAll()) return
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
        if (isInputViewShown) walkerView?.show(settings.walker)
        refreshWalker()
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
