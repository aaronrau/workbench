package dev.opensourceglasses.even_g2_r1_poc

import android.app.Activity
import android.app.ActivityManager
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors
import org.json.JSONObject

class MainActivity : FlutterActivity() {
    companion object {
        private const val BACKGROUND_CHANNEL =
            "dev.opensourceglasses/background_connection"
        private const val BLUETOOTH_BOND_CHANNEL =
            "dev.opensourceglasses/r1_bond"
        private const val LC3_CHANNEL =
            "dev.opensourceglasses/workbench_lc3"
        private const val RUNTIME_CHANNEL =
            "dev.opensourceglasses/workbench_runtime"
        private const val STORAGE_CHANNEL =
            "dev.opensourceglasses/workbench_storage"
        private const val GEMMA_CHANNEL =
            "dev.opensourceglasses/workbench_gemma"
        private const val DEBUG_GESTURE_CHANNEL =
            "dev.opensourceglasses/workbench_debug_gesture"
        private const val DEBUG_GESTURE_ACTION =
            "dev.opensourceglasses.even_g2_r1_poc.SIMULATE_R1_GESTURE"
        private const val DEBUG_GESTURE_TYPE = "gesture_type"
        private const val DEBUG_SELECTOR_ACTION =
            "dev.opensourceglasses.even_g2_r1_poc.SHOW_AGENT_SELECTOR_FIXTURE"
        private const val DEBUG_SELECTOR_FIXTURE = "selector_fixture"
        private const val DEBUG_SENDING_ACTION =
            "dev.opensourceglasses.even_g2_r1_poc.SHOW_AGENT_SENDING_FIXTURE"
        private const val STORAGE_PREFERENCES = "workbench_storage"
        private const val STORAGE_DIRECTORY_URI = "shared_audio_directory_uri"
        private const val HISTORY_SNAPSHOT_MIME_TYPE = "application/vnd.sqlite3"
        private const val MAX_HISTORY_SNAPSHOT_BYTES = 128L * 1024L * 1024L
        private val HISTORY_SNAPSHOT_FILE_NAMES =
            listOf(
                "workbench-history-cache-a.sqlite3",
                "workbench-history-cache-b.sqlite3",
            )
        private const val MAX_CORRECTION_PROMPT_CHARACTERS = 10_000
        private const val AGENT_SERVER_SETTINGS_FILE_NAME =
            "workbench-agent-servers.json"
        private const val MAX_AGENT_SERVER_SETTINGS_CHARACTERS = 65_536
        private const val SPEAKER_SIGNATURE_RECOVERY_FILE_NAME =
            "workbench-speaker-signatures.wbprofiles"
        private const val MAX_SPEAKER_SIGNATURE_RECOVERY_BYTES =
            2 * 1024 * 1024
        private const val MEMO_SUBDIRECTORY_NAME = "_Memo"
        private const val MEMO_SUBDIRECTORY_INDEX_KEY = "_Memo/"
        private const val CHOOSE_DIRECTORY_REQUEST = 4201
    }

    private var pendingDirectoryResult: MethodChannel.Result? = null
    private val storageExecutor = Executors.newSingleThreadExecutor()
    private val historyExecutor = Executors.newSingleThreadExecutor()
    private val historySnapshotHandler = Handler(Looper.getMainLooper())
    private val historySnapshotLock = Any()
    private val documentIndex get() = (application as WorkBenchApplication).documentIndex
    @Volatile private var storageClosing = false
    private var historySnapshotQueued = false
    private var requestedHistorySnapshot: Pair<Uri, String>? = null
    private val exitReportHandler = Handler(Looper.getMainLooper())
    private val microphoneExecutor = Executors.newSingleThreadExecutor()
    private var microphoneReadPending = false
    private val sharedHistoryCache by lazy {
        SharedHistoryCache(applicationContext)
    }
    private lateinit var storageChannel: MethodChannel
    private var sharedAudioPlayer: MediaPlayer? = null
    private var sharedAudioFileName: String? = null
    private lateinit var gemmaBridge: GemmaCorrectionBridge
    private lateinit var mossBridge: MossBridge
    private lateinit var debugGestureChannel: MethodChannel

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "dev.opensourceglasses/workbench_microphone",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    if (MicrophoneCaptureService.pendingStart != null ||
                        MicrophoneCaptureService.instance?.capture != null) {
                        result.error("microphone_busy", "Microphone is already active", null)
                    } else if (isFinishing || isDestroyed || !hasWindowFocus()) {
                        result.error("microphone_foreground", "Open Work Bench to start the microphone", null)
                    } else {
                        MicrophoneCaptureService.pendingStart = { error ->
                            if (error == null) result.success(null)
                            else result.error("microphone_start", error, null)
                        }
                        try {
                            ContextCompat.startForegroundService(applicationContext,
                                Intent(applicationContext, MicrophoneCaptureService::class.java))
                        } catch (_: Exception) {
                            MicrophoneCaptureService.pendingStart = null
                            result.error("microphone_start", "Microphone permission or service unavailable", null)
                        }
                    }
                }
                "read", "stop", "release" -> {
                    if (call.method == "read" && microphoneReadPending) {
                        result.error("microphone_busy", "A microphone read is already pending", null)
                        return@setMethodCallHandler
                    }
                    if (call.method == "read") microphoneReadPending = true
                    val service = MicrophoneCaptureService.instance
                    microphoneExecutor.execute {
                        try {
                            val bytes = when (call.method) {
                                "read" -> service?.capture?.read()
                                "stop" -> { service?.capture?.stop(); null }
                                else -> { service?.releaseCapture(); null }
                            }
                            runOnUiThread {
                                if (call.method == "read") microphoneReadPending = false
                                if (call.method == "release") {
                                    MicrophoneCaptureService.pendingStart?.invoke("Microphone start cancelled")
                                    MicrophoneCaptureService.pendingStart = null
                                    stopService(Intent(applicationContext, MicrophoneCaptureService::class.java))
                                }
                                result.success(bytes)
                            }
                        } catch (_: Exception) {
                            runOnUiThread {
                                if (call.method == "read") microphoneReadPending = false
                                result.error("microphone_capture", "Microphone capture stopped; check input and permissions", null)
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        debugGestureChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DEBUG_GESTURE_CHANNEL,
        )
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            BACKGROUND_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "sdkInt" -> result.success(Build.VERSION.SDK_INT)
                "start" -> {
                    if (!BleConnectionService.isRunning) {
                        ContextCompat.startForegroundService(
                            applicationContext,
                            Intent(applicationContext, BleConnectionService::class.java),
                        )
                    }
                    result.success(null)
                }
                "stop" -> {
                    applicationContext.stopService(
                        Intent(applicationContext, BleConnectionService::class.java),
                    )
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            BLUETOOTH_BOND_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "bondState" -> {
                    val address = call.argument<String>("address")
                    if (address == null) {
                        result.error("missing_address", "R1 address is required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val manager = getSystemService(BluetoothManager::class.java)
                        val adapter = manager.adapter
                        result.success(adapter?.getRemoteDevice(address)?.bondState)
                    } catch (error: Exception) {
                        result.error("bond_state", error.message, null)
                    }
                }
                "createBond" -> {
                    val address = call.argument<String>("address")
                    if (address == null) {
                        result.error("missing_address", "Bluetooth address is required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val manager = getSystemService(BluetoothManager::class.java)
                        val device = manager.adapter?.getRemoteDevice(address)
                        result.success(
                            device != null &&
                                (device.bondState == android.bluetooth.BluetoothDevice.BOND_BONDED ||
                                    device.createBond()),
                        )
                    } catch (error: Exception) {
                        result.error("create_bond", error.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            LC3_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "initialize" -> {
                    try {
                        result.success(WorkBenchLc3.initialize())
                    } catch (error: Throwable) {
                        result.error("lc3_initialize", error.message, null)
                    }
                }
                "decode" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val frameSize = call.argument<Int>("frameSize") ?: 40
                    if (bytes == null) {
                        result.error("lc3_input", "LC3 bytes are required", null)
                        return@setMethodCallHandler
                    }
                    try {
                        result.success(WorkBenchLc3.decode(bytes, frameSize))
                    } catch (error: Throwable) {
                        result.error("lc3_decode", error.message, null)
                    }
                }
                "dispose" -> {
                    WorkBenchLc3.dispose()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            RUNTIME_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "inferenceCapabilities" -> {
                    val activityManager =
                        getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                    val glesVersion =
                        activityManager.deviceConfigurationInfo.reqGlEsVersion
                    val hasNeuralNetworks =
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1
                    result.success(
                        mapOf(
                            "glesVersion" to glesVersion,
                            "hasGpu" to (glesVersion >= 0x00030000),
                            "hasNeuralNetworks" to hasNeuralNetworks,
                            "sdkInt" to Build.VERSION.SDK_INT,
                        ),
                    )
                }
                else -> result.notImplemented()
            }
        }
        storageChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            STORAGE_CHANNEL,
        )
        storageChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "currentDirectory" -> storageExecutor.execute {
                    try {
                        val directory = currentDirectory()
                        runOnUiThread { result.success(directory) }
                    } catch (_: Exception) {
                        runOnUiThread {
                            result.error("directory_access", "Could not load the selected folder.", null)
                        }
                    }
                }
                "chooseDirectory" -> chooseDirectory(result)
                "clearDirectory" -> {
                    clearDirectory()
                    result.success(null)
                }
                "exportFiles" -> {
                    val paths = call.argument<List<String>>("paths")
                    if (paths == null) {
                        result.error(
                            "missing_paths",
                            "Audio or transcript files are required.",
                            null,
                        )
                        return@setMethodCallHandler
                    }
                    exportFiles(paths, result)
                }
                "ensureMemoDirectory" -> ensureMemoDirectory(result)
                "readCorrectionInstructions" ->
                    readCorrectionInstructions(result)
                "writeCorrectionInstructions" -> {
                    val instructions = call.argument<String>("instructions")
                    if (instructions == null) {
                        result.error(
                            "missing_instructions",
                            "Correction instructions are required.",
                            null,
                        )
                        return@setMethodCallHandler
                    }
                    writeCorrectionInstructions(instructions, result)
                }
                "readAgentServerSettings" ->
                    readAgentServerSettings(result)
                "writeAgentServerSettings" -> {
                    val settings = call.argument<String>("settings")
                    if (settings == null) {
                        result.error(
                            "missing_server_settings",
                            "Agent server settings are required.",
                            null,
                        )
                        return@setMethodCallHandler
                    }
                    writeAgentServerSettings(settings, result)
                }
                "readSpeakerSignatureRecovery" ->
                    readSpeakerSignatureRecovery(result)
                "writeSpeakerSignatureRecovery" -> {
                    val recovery = call.argument<ByteArray>("recovery")
                    if (recovery == null) {
                        result.error(
                            "missing_speaker_recovery",
                            "Speaker signature recovery data is required.",
                            null,
                        )
                        return@setMethodCallHandler
                    }
                    writeSpeakerSignatureRecovery(recovery, result)
                }
                "suggestAgentNames" -> {
                    historyExecutor.execute {
                        val names =
                            try {
                                sharedHistoryCache.suggestAgentNamesFromMessages()
                            } catch (_: Exception) {
                                emptyList()
                            }
                        runOnUiThread { result.success(names) }
                    }
                }
                "listTranscriptions" ->
                    listTranscriptions(
                        result,
                        reconcileShared =
                            call.argument<Boolean>("reconcileShared") == true,
                    )
                "listMessages" ->
                    listMessages(
                        result,
                        reconcileShared =
                            call.argument<Boolean>("reconcileShared") == true,
                    )
                "indexConversation" -> {
                    val turns =
                        call.argument<List<Map<String, Any?>>>("turns")
                    if (turns == null) {
                        result.error(
                            "missing_conversation",
                            "Conversation turns are required.",
                            null,
                        )
                        return@setMethodCallHandler
                    }
                    indexConversation(turns, result)
                }
                "listConversations" -> listConversations(result)
                "playAudio" -> {
                    val fileName = call.argument<String>("fileName")
                    if (fileName == null) {
                        result.error(
                            "missing_audio",
                            "A saved WAV file is required.",
                            null,
                        )
                        return@setMethodCallHandler
                    }
                    playAudio(fileName, result)
                }
                "stopAudio" -> {
                    stopSharedAudio()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        gemmaBridge = GemmaCorrectionBridge(
            applicationContext,
            requestExitReport = ::scheduleProcessExitReport,
        )
        mossBridge = MossBridge(applicationContext, ::scheduleProcessExitReport)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger,
            "dev.opensourceglasses/workbench_moss").setMethodCallHandler(mossBridge::handle)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            GEMMA_CHANNEL,
        ).setMethodCallHandler(gemmaBridge::handle)
    }

    override fun onResume() {
        super.onResume()
        scheduleProcessExitReport()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        dispatchDebugCommand(intent)
    }

    private fun dispatchDebugCommand(intent: Intent) {
        val isDebuggable =
            applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0
        if (!isDebuggable ||
            (intent.action != DEBUG_GESTURE_ACTION &&
                intent.action != DEBUG_SELECTOR_ACTION &&
                intent.action != DEBUG_SENDING_ACTION)
        ) {
            return
        }
        if (!::debugGestureChannel.isInitialized) {
            Log.e(
                "WorkBench",
                "[WorkBench][DebugGesture] state=rejected reason=channel_unavailable",
            )
            return
        }
        when (intent.action) {
            DEBUG_GESTURE_ACTION -> {
                val type = intent.getIntExtra(DEBUG_GESTURE_TYPE, -1)
                if (type !in 0..3) {
                    Log.e(
                        "WorkBench",
                        "[WorkBench][DebugGesture] state=rejected reason=invalid_type",
                    )
                    return
                }
                debugGestureChannel.invokeMethod(
                    "simulateR1Gesture",
                    mapOf("type" to type),
                )
                Log.i(
                    "WorkBench",
                    "[WorkBench][DebugGesture] state=dispatched type=$type",
                )
            }
            DEBUG_SELECTOR_ACTION -> {
                val fixture = intent.getIntExtra(DEBUG_SELECTOR_FIXTURE, -1)
                if (fixture !in 0..3) {
                    Log.e(
                        "WorkBench",
                        "[WorkBench][DebugSelector] state=rejected reason=invalid_fixture",
                    )
                    return
                }
                debugGestureChannel.invokeMethod(
                    "showAgentSelectorFixture",
                    mapOf("fixture" to fixture),
                )
                Log.i(
                    "WorkBench",
                    "[WorkBench][DebugSelector] state=dispatched fixture=$fixture",
                )
            }
            DEBUG_SENDING_ACTION -> {
                debugGestureChannel.invokeMethod(
                    "showAgentSendingFixture",
                    emptyMap<String, Int>(),
                )
                Log.i(
                    "WorkBench",
                    "[WorkBench][DebugSending] state=dispatched",
                )
            }
        }
    }

    private fun scheduleProcessExitReport() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || isDestroyed) {
            return
        }
        // Android may publish the exit after the binder disconnect. Coalesce
        // notifications and retry without delaying correction or its recovery.
        exitReportHandler.removeCallbacksAndMessages(null)
        for (delayMs in longArrayOf(0, 1_000, 5_000)) {
            exitReportHandler.postDelayed({ reportPreviousProcessExits() }, delayMs)
        }
    }

    private fun reportPreviousProcessExits() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return
        }
        historyExecutor.execute {
            runCatching {
                // Persist before logging so a silenced or cleared logcat loses no signal.
                val exits = ProcessExitJournal(applicationContext).capture()
                for (exit in exits) {
                    Log.i(
                        "WorkBench",
                        "[WorkBench][Runtime] state=previous_exit " +
                            "process=${exit.process} reason=${exit.reason} " +
                            "timestamp_ms=${exit.timestampMs} pid=${exit.pid} " +
                            "status=${exit.status} signal=${exit.signalName ?: "unreported"} " +
                            "importance=${exit.importance} " +
                            "pss_kb=${exit.lastSamplePssKb} rss_kb=${exit.lastSampleRssKb}",
                    )
                }
            }.onFailure {
                Log.i(
                    "WorkBench",
                    "[WorkBench][Runtime] state=previous_exit_unavailable",
                )
            }
        }
    }

    private fun chooseDirectory(result: MethodChannel.Result) {
        if (pendingDirectoryResult != null) {
            result.error(
                "directory_picker_active",
                "The folder picker is already open.",
                null,
            )
            return
        }
        pendingDirectoryResult = result
        val intent =
            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                        Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
                )
            }
        startActivityForResult(intent, CHOOSE_DIRECTORY_REQUEST)
    }

    override fun onActivityResult(
        requestCode: Int,
        resultCode: Int,
        data: Intent?,
    ) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != CHOOSE_DIRECTORY_REQUEST) {
            return
        }
        val result = pendingDirectoryResult ?: return
        pendingDirectoryResult = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        try {
            val flags =
                data.flags and
                    (Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            contentResolver.takePersistableUriPermission(uri, flags)
            val preferences =
                getSharedPreferences(STORAGE_PREFERENCES, Context.MODE_PRIVATE)
            val directoryChanged =
                preferences.getString(STORAGE_DIRECTORY_URI, null) != uri.toString()
            if (directoryChanged) {
                preferences.edit().remove(SharedDocumentIndex.LEGACY_KEY).apply()
                documentIndex.reset()
            }
            releaseStoredDirectory(except = uri)
            preferences.edit()
                .putString(STORAGE_DIRECTORY_URI, uri.toString())
                .apply()
            val directoryMessage = directoryMessage(uri)
            storageExecutor.execute {
                try {
                    if (directoryChanged) {
                        sharedHistoryCache.reset()
                        restoreSharedHistorySnapshot(uri)
                    }
                } catch (_: Exception) {
                    Log.w(
                        "WorkBench",
                        "[WorkBench][SharedStorage] " +
                            "state=history_snapshot_restore_failed " +
                            "fallback=durable_files",
                    )
                }
                runOnUiThread { result.success(directoryMessage) }
            }
        } catch (_: Exception) {
            result.error(
                "directory_access",
                "Could not retain access to that folder.",
                null,
            )
        }
    }

    private fun currentDirectory(): Map<String, String>? {
        val uri = storedDirectoryUri() ?: return null
        val preferences = getSharedPreferences(STORAGE_PREFERENCES, Context.MODE_PRIVATE)
        preferences.getStringSet(SharedDocumentIndex.LEGACY_KEY, null)?.let { legacy ->
            val imported = documentIndex.migrate(legacy)
            preferences.edit().remove(SharedDocumentIndex.LEGACY_KEY).apply()
            Log.i("WorkBench", "[WorkBench][SharedStorage] state=index_migrated documents=$imported")
        }
        return try {
            directoryMessage(uri)
        } catch (_: Exception) {
            clearDirectory()
            null
        }
    }

    private fun directoryMessage(uri: Uri): Map<String, String> =
        mapOf("displayName" to directoryDisplayName(uri))

    private fun directoryDisplayName(uri: Uri): String {
        val documentUri =
            DocumentsContract.buildDocumentUriUsingTree(
                uri,
                DocumentsContract.getTreeDocumentId(uri),
            )
        contentResolver.query(
            documentUri,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val displayName = cursor.getString(0)?.trim()
                if (!displayName.isNullOrEmpty()) {
                    return displayName
                }
            }
        }
        return "Selected folder"
    }

    private fun storedDirectoryUri(): Uri? {
        val raw =
            getSharedPreferences(STORAGE_PREFERENCES, Context.MODE_PRIVATE)
                .getString(STORAGE_DIRECTORY_URI, null)
                ?: return null
        val uri = Uri.parse(raw)
        val retained =
            contentResolver.persistedUriPermissions.any {
                it.uri == uri && it.isReadPermission && it.isWritePermission
            }
        if (!retained) {
            getSharedPreferences(STORAGE_PREFERENCES, Context.MODE_PRIVATE)
                .edit()
                .remove(STORAGE_DIRECTORY_URI)
                .remove(SharedDocumentIndex.LEGACY_KEY)
                .apply()
            documentIndex.reset()
            sharedHistoryCache.reset()
            return null
        }
        return uri
    }

    private fun clearDirectory() {
        releaseStoredDirectory()
        getSharedPreferences(STORAGE_PREFERENCES, Context.MODE_PRIVATE)
            .edit()
            .remove(STORAGE_DIRECTORY_URI)
            .remove(SharedDocumentIndex.LEGACY_KEY)
            .apply()
        documentIndex.reset()
        sharedHistoryCache.reset()
    }

    private fun releaseStoredDirectory(except: Uri? = null) {
        val raw =
            getSharedPreferences(STORAGE_PREFERENCES, Context.MODE_PRIVATE)
                .getString(STORAGE_DIRECTORY_URI, null)
                ?: return
        val uri = Uri.parse(raw)
        if (uri == except) {
            return
        }
        try {
            contentResolver.releasePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        } catch (_: SecurityException) {
            // The provider may already have revoked access.
        }
    }

    private fun exportFiles(
        paths: List<String>,
        result: MethodChannel.Result,
    ) {
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        storageExecutor.execute {
            try {
                var exported = 0
                for (path in paths.distinct()) {
                    if (exportInternalFile(directory, path)) {
                        exported++
                    }
                }
                runOnUiThread { result.success(exported) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "export_failed",
                        "Could not save files to the selected folder.",
                        null,
                    )
                }
            }
        }
    }

    private fun ensureMemoDirectory(result: MethodChannel.Result) {
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        storageExecutor.execute {
            try {
                resolveOrCreateMemoDirectory(directory)
                runOnUiThread { result.success(null) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "memo_directory_failed",
                        "Could not create the $MEMO_SUBDIRECTORY_NAME folder.",
                        null,
                    )
                }
            }
        }
    }

    private fun resolveOrCreateMemoDirectory(directory: Uri): Uri {
        val indexed = indexedDocument(directory, MEMO_SUBDIRECTORY_INDEX_KEY)
        if (indexed != null && isDirectoryDocument(indexed)) {
            return indexed
        }
        val existing = existingDirectoryChild(directory, MEMO_SUBDIRECTORY_NAME)
        if (existing != null) {
            rememberDocument(MEMO_SUBDIRECTORY_INDEX_KEY, existing)
            return existing
        }
        val rootDocument =
            DocumentsContract.buildDocumentUriUsingTree(
                directory,
                DocumentsContract.getTreeDocumentId(directory),
            )
        val created =
            DocumentsContract.createDocument(
                contentResolver,
                rootDocument,
                DocumentsContract.Document.MIME_TYPE_DIR,
                MEMO_SUBDIRECTORY_NAME,
            ) ?: throw IllegalStateException(
                "The document provider rejected the memo subfolder.",
            )
        rememberDocument(MEMO_SUBDIRECTORY_INDEX_KEY, created)
        return created
    }

    private fun exportInternalFile(
        directory: Uri,
        sourcePath: String,
    ): Boolean {
        val source = File(sourcePath).canonicalFile
        val internalRoot = filesDir.canonicalFile
        if (!source.isFile ||
            !source.path.startsWith("${internalRoot.path}${File.separator}")
        ) {
            throw SecurityException("Source is outside app storage.")
        }
        val extension = source.extension.lowercase()
        val mimeType =
            when (extension) {
                "wav" -> "audio/wav"
                "txt" -> "text/plain"
                "md" -> "text/markdown"
                else -> throw IllegalArgumentException("Unsupported export type.")
            }
        val isMarkdownMemo = extension == "md"
        val exportKey =
            if (isMarkdownMemo) {
                "$MEMO_SUBDIRECTORY_NAME/${source.name}"
            } else {
                source.name
            }
        val indexedTarget = indexedDocument(directory, exportKey)
        if (indexedTarget != null) {
            if (sharedHistoryCache.isCurrentExport(source, exportKey)) {
                return false
            }
            if (!sharedHistoryCache.hasExportRecord(exportKey) &&
                sharedDocumentIsCurrent(indexedTarget, source)
            ) {
                updateHistoryCache(directory, source)
                sharedHistoryCache.markExported(source, exportKey)
                return false
            }
        }
        val parentDocument =
            if (isMarkdownMemo) {
                resolveOrCreateMemoDirectory(directory)
            } else {
                DocumentsContract.buildDocumentUriUsingTree(
                    directory,
                    DocumentsContract.getTreeDocumentId(directory),
                )
            }
        val target =
            indexedTarget
                ?: (
                    if (isMarkdownMemo) {
                        existingChildInParent(
                            directory,
                            parentDocument,
                            source.name,
                        )
                    } else {
                        existingExportChild(directory, source.name)
                    }
                )
                ?: DocumentsContract.createDocument(
                    contentResolver,
                    parentDocument,
                    mimeType,
                    source.name,
                )
                ?: throw IllegalStateException("The document provider rejected the file.")
        source.inputStream().use { input ->
            contentResolver.openOutputStream(target, "wt")?.use { output ->
                input.copyTo(output)
                output.flush()
            } ?: throw IllegalStateException("The document provider is not writable.")
        }
        rememberDocument(exportKey, target)
        updateHistoryCache(directory, source)
        sharedHistoryCache.markExported(source, exportKey)
        return true
    }

    private fun updateHistoryCache(directory: Uri, source: File) {
        try {
            if (sharedHistoryCache.indexExportedFile(source)) {
                // A recovery batch can contain only unchanged files. Queue a
                // snapshot for an index update, including a missing
                // fingerprint, without forcing a full database copy for
                // non-history exports such as Markdown voice notes.
                queueSharedHistorySnapshot(directory, reason = "export")
            }
        } catch (_: Exception) {
            try {
                sharedHistoryCache.invalidateSnapshots()
            } catch (_: Exception) {
                // A later cache read falls back to the shared document scan.
            }
            Log.w(
                "WorkBench",
                "[WorkBench][SharedStorage] state=history_cache_update_failed " +
                    "fallback=shared_scan",
            )
        }
    }

    private fun queueSharedHistorySnapshot(
        directory: Uri,
        reason: String,
    ) {
        if (storageClosing) return
        // Retained files and the live index are already durable. Collapse a
        // burst of index/export updates into one pending recovery copy so old
        // backup work cannot occupy the file export queue indefinitely.
        synchronized(historySnapshotLock) {
            requestedHistorySnapshot = directory to reason
            if (historySnapshotQueued) return
            historySnapshotQueued = true
        }
        historySnapshotHandler.postDelayed({
            if (storageClosing) return@postDelayed
            storageExecutor.execute {
                val request = synchronized(historySnapshotLock) {
                    historySnapshotQueued = false
                    requestedHistorySnapshot.also { requestedHistorySnapshot = null }
                }
                if (request != null && storedDirectoryUri() == request.first) {
                    writeSharedHistorySnapshot(request.first, request.second)
                }
            }
        }, 1_000L)
    }

    private fun writeSharedHistorySnapshot(
        directory: Uri,
        reason: String,
    ) {
        val localSnapshot = File(cacheDir, "workbench-history-cache.sqlite3")
        try {
            val counts = sharedHistoryCache.writeRecoverySnapshot(localSnapshot)
            val slots =
                HISTORY_SNAPSHOT_FILE_NAMES.map { name ->
                    val document =
                        indexedDocument(directory, name)
                            ?: findChild(directory, name)
                            ?: predictableExternalStorageChild(directory, name)
                    HistorySnapshotSlot(
                        name = name,
                        document = document,
                        modifiedAtMillis =
                            document?.let(::documentLastModified) ?: Long.MIN_VALUE,
                    )
                }
            val slot =
                slots.firstOrNull { it.document == null }
                    ?: slots.minBy { it.modifiedAtMillis }
            val rootDocument =
                DocumentsContract.buildDocumentUriUsingTree(
                    directory,
                    DocumentsContract.getTreeDocumentId(directory),
                )
            val target =
                slot.document
                    ?: DocumentsContract.createDocument(
                        contentResolver,
                        rootDocument,
                        HISTORY_SNAPSHOT_MIME_TYPE,
                        slot.name,
                    )
                    ?: throw IllegalStateException(
                        "The document provider rejected the history snapshot.",
                    )
            localSnapshot.inputStream().use { input ->
                contentResolver.openOutputStream(target, "wt")?.use { output ->
                    input.copyTo(output)
                    output.flush()
                } ?: throw IllegalStateException(
                    "The document provider rejected the history snapshot write.",
                )
            }
            rememberDocument(slot.name, target)
            Log.i(
                "WorkBench",
                "[WorkBench][SharedStorage] state=history_snapshot_saved " +
                    "reason=$reason transcripts=${counts.transcripts} " +
                    "messages=${counts.messages} " +
                    "conversation_turns=${counts.conversationTurns}",
            )
        } catch (_: Exception) {
            Log.w(
                "WorkBench",
                "[WorkBench][SharedStorage] state=history_snapshot_failed " +
                    "reason=$reason fallback=durable_files",
            )
        } finally {
            localSnapshot.delete()
            File("${localSnapshot.path}.part").delete()
        }
    }

    private fun restoreSharedHistorySnapshot(directory: Uri): Boolean {
        val candidates =
            HISTORY_SNAPSHOT_FILE_NAMES
                .mapNotNull { name ->
                    val document =
                        indexedDocument(directory, name)
                            ?: findChild(directory, name)
                            ?: predictableExternalStorageChild(directory, name)
                    document?.let {
                        HistorySnapshotSlot(
                            name = name,
                            document = it,
                            modifiedAtMillis = documentLastModified(it),
                        )
                    }
                }.sortedByDescending { it.modifiedAtMillis }
        for ((index, candidate) in candidates.withIndex()) {
            val localSnapshot =
                File(cacheDir, "workbench-history-restore-$index.sqlite3")
            try {
                copyHistorySnapshotToLocal(candidate.document!!, localSnapshot)
                val counts =
                    sharedHistoryCache.restoreRecoverySnapshot(localSnapshot)
                rememberDocument(candidate.name, candidate.document)
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] state=history_snapshot_restored " +
                        "transcripts=${counts.transcripts} " +
                        "messages=${counts.messages} " +
                        "conversation_turns=${counts.conversationTurns}",
                )
                return true
            } catch (_: Exception) {
                Log.w(
                    "WorkBench",
                    "[WorkBench][SharedStorage] state=history_snapshot_rejected " +
                        "slot=${index + 1}",
                )
            } finally {
                localSnapshot.delete()
            }
        }
        Log.i(
            "WorkBench",
            "[WorkBench][SharedStorage] state=history_snapshot_absent " +
                "fallback=durable_files",
        )
        return false
    }

    private fun copyHistorySnapshotToLocal(
        document: Uri,
        target: File,
    ) {
        if (target.exists() && !target.delete()) {
            throw IllegalStateException("Could not replace a local snapshot.")
        }
        contentResolver.openInputStream(document)?.use { input ->
            target.outputStream().use { output ->
                val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                var copied = 0L
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) {
                        break
                    }
                    copied += count
                    if (copied > MAX_HISTORY_SNAPSHOT_BYTES) {
                        throw IllegalArgumentException(
                            "The history snapshot exceeds the size limit.",
                        )
                    }
                    output.write(buffer, 0, count)
                }
                output.flush()
            }
        } ?: throw IllegalStateException(
            "The document provider rejected the history snapshot read.",
        )
    }

    private fun sharedDocumentIsCurrent(
        document: Uri,
        source: File,
    ): Boolean {
        val sourceModified = source.lastModified()
        if (sourceModified <= 0) {
            return false
        }
        val (documentModified, documentSize) = documentMetadata(document)
        if (documentModified <= 0) {
            return false
        }
        if (documentModified > sourceModified) {
            return true
        }
        return documentModified == sourceModified &&
            documentSize >= 0 &&
            documentSize == source.length()
    }

    private fun documentMetadata(document: Uri): Pair<Long, Long> =
        try {
            contentResolver.query(
                document,
                arrayOf(
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    DocumentsContract.Document.COLUMN_SIZE,
                ),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val modified = if (!cursor.isNull(0)) cursor.getLong(0) else 0L
                    val size = if (!cursor.isNull(1)) cursor.getLong(1) else -1L
                    modified to size
                } else {
                    0L to -1L
                }
            } ?: (0L to -1L)
        } catch (_: Exception) {
            0L to -1L
        }

    private fun findChild(
        directory: Uri,
        displayName: String,
    ): Uri? {
        val children =
            DocumentsContract.buildChildDocumentsUriUsingTree(
                directory,
                DocumentsContract.getTreeDocumentId(directory),
            )
        val projection =
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            )
        contentResolver.query(children, projection, null, null, null)?.use { cursor ->
            val idColumn =
                cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                )
            val nameColumn =
                cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                )
            while (cursor.moveToNext()) {
                if (cursor.getString(nameColumn) == displayName) {
                    return DocumentsContract.buildDocumentUriUsingTree(
                        directory,
                        cursor.getString(idColumn),
                    )
                }
            }
        }
        return null
    }

    private fun readCorrectionInstructions(result: MethodChannel.Result) {
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        storageExecutor.execute {
            try {
                val document =
                    indexedDocument(directory, CORRECTION_PROMPT_FILE_NAME)
                        ?: findChild(directory, CORRECTION_PROMPT_FILE_NAME)
                        ?: predictableExternalStorageChild(
                            directory,
                            CORRECTION_PROMPT_FILE_NAME,
                        )
                val instructions = document?.let(::readTranscriptText)
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] state=prompt_read " +
                        "found=${document != null}",
                )
                runOnUiThread { result.success(instructions) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "prompt_read_failed",
                        "Could not read the correction prompt.",
                        null,
                    )
                }
            }
        }
    }

    private fun writeCorrectionInstructions(
        instructions: String,
        result: MethodChannel.Result,
    ) {
        val validated = validateCorrectionInstructions(instructions)
        if (validated == null) {
            result.error(
                "invalid_instructions",
                "Correction instructions must contain 1 to 10000 valid characters.",
                null,
            )
            return
        }
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        storageExecutor.execute {
            try {
                val rootDocument =
                    DocumentsContract.buildDocumentUriUsingTree(
                        directory,
                        DocumentsContract.getTreeDocumentId(directory),
                    )
                val document =
                    indexedDocument(directory, CORRECTION_PROMPT_FILE_NAME)
                        ?: findChild(directory, CORRECTION_PROMPT_FILE_NAME)
                        ?: predictableExternalStorageChild(
                            directory,
                            CORRECTION_PROMPT_FILE_NAME,
                        )
                        ?: DocumentsContract.createDocument(
                            contentResolver,
                            rootDocument,
                            "text/plain",
                            CORRECTION_PROMPT_FILE_NAME,
                        )
                        ?: throw IllegalStateException(
                            "The document provider rejected the prompt.",
                        )
                contentResolver.openOutputStream(document, "wt")?.use { output ->
                    output.writer(Charsets.UTF_8).use { writer ->
                        writer.write(validated)
                        writer.write("\n")
                        writer.flush()
                    }
                } ?: throw IllegalStateException(
                    "The document provider is not writable.",
                )
                rememberDocument(CORRECTION_PROMPT_FILE_NAME, document)
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] state=prompt_saved",
                )
                runOnUiThread { result.success(null) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "prompt_write_failed",
                        "Could not save the correction prompt.",
                        null,
                    )
                }
            }
        }
    }

    private fun validateCorrectionInstructions(value: String): String? {
        val trimmed = value.trim()
        if (trimmed.isEmpty() ||
            trimmed.length > MAX_CORRECTION_PROMPT_CHARACTERS
        ) {
            return null
        }
        for (character in trimmed) {
            if (character.code < 0x20 &&
                character != '\t' &&
                character != '\n' &&
                character != '\r'
            ) {
                return null
            }
        }
        return trimmed
    }

    private fun readAgentServerSettings(result: MethodChannel.Result) {
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        storageExecutor.execute {
            try {
                val document =
                    indexedDocument(directory, AGENT_SERVER_SETTINGS_FILE_NAME)
                        ?: findChild(directory, AGENT_SERVER_SETTINGS_FILE_NAME)
                        ?: predictableExternalStorageChild(
                            directory,
                            AGENT_SERVER_SETTINGS_FILE_NAME,
                        )
                val settings = document?.let(::readTranscriptText)
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] " +
                        "state=agent_server_settings_read " +
                        "found=${document != null}",
                )
                runOnUiThread { result.success(settings) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "server_settings_read_failed",
                        "Could not read the shared agent server settings.",
                        null,
                    )
                }
            }
        }
    }

    private fun writeAgentServerSettings(
        settings: String,
        result: MethodChannel.Result,
    ) {
        val validated = validateAgentServerSettings(settings)
        if (validated == null) {
            result.error(
                "invalid_server_settings",
                "Agent server settings are invalid or contain a secret.",
                null,
            )
            return
        }
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        storageExecutor.execute {
            try {
                val rootDocument =
                    DocumentsContract.buildDocumentUriUsingTree(
                        directory,
                        DocumentsContract.getTreeDocumentId(directory),
                    )
                val document =
                    indexedDocument(directory, AGENT_SERVER_SETTINGS_FILE_NAME)
                        ?: findChild(directory, AGENT_SERVER_SETTINGS_FILE_NAME)
                        ?: predictableExternalStorageChild(
                            directory,
                            AGENT_SERVER_SETTINGS_FILE_NAME,
                        )
                        ?: DocumentsContract.createDocument(
                            contentResolver,
                            rootDocument,
                            "application/json",
                            AGENT_SERVER_SETTINGS_FILE_NAME,
                        )
                        ?: throw IllegalStateException(
                            "The document provider rejected the server settings.",
                        )
                contentResolver.openOutputStream(document, "wt")?.use { output ->
                    output.writer(Charsets.UTF_8).use { writer ->
                        writer.write(validated)
                        writer.write("\n")
                        writer.flush()
                    }
                } ?: throw IllegalStateException(
                    "The document provider is not writable.",
                )
                rememberDocument(AGENT_SERVER_SETTINGS_FILE_NAME, document)
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] " +
                        "state=agent_server_settings_saved secret=false",
                )
                runOnUiThread { result.success(null) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "server_settings_write_failed",
                        "Could not save the shared agent server settings.",
                        null,
                    )
                }
            }
        }
    }

    private fun validateAgentServerSettings(value: String): String? {
        val trimmed = value.trim()
        if (trimmed.isEmpty() ||
            trimmed.length > MAX_AGENT_SERVER_SETTINGS_CHARACTERS
        ) {
            return null
        }
        return try {
            val root = JSONObject(trimmed)
            if (root.length() != 2 ||
                root.optInt("version", -1) != 1 ||
                !root.has("agentServers")
            ) {
                return null
            }
            val servers = root.getJSONArray("agentServers")
            if (servers.length() > 8) {
                return null
            }
            val ids = mutableSetOf<String>()
            val hosts = mutableSetOf<String>()
            val agents = mutableSetOf<String>()
            val allowedKeys =
                setOf(
                    "id",
                    "host",
                    "port",
                    "path",
                    "authHeader",
                    "agentNames",
                )
            for (index in 0 until servers.length()) {
                val server = servers.getJSONObject(index)
                val keys = server.keys().asSequence().toSet()
                if (keys != allowedKeys) {
                    return null
                }
                val id = server.getString("id").trim()
                val host = server.getString("host").trim()
                val port = server.getInt("port")
                val path = server.getString("path")
                val auth = server.getString("authHeader")
                if (!id.matches(Regex("^[A-Za-z0-9_-]{1,64}$")) ||
                    !isValidIpv4(host) ||
                    port !in 1..65535 ||
                    path != "/ws" ||
                    auth !in setOf(
                        "authorizationBearer",
                        "xVoiceApiToken",
                    ) ||
                    !ids.add(id) ||
                    !hosts.add(host)
                ) {
                    return null
                }
                val names = server.getJSONArray("agentNames")
                if (names.length() !in 1..4) {
                    return null
                }
                for (nameIndex in 0 until names.length()) {
                    val name = names.getString(nameIndex).trim()
                    if (name.isEmpty() ||
                        name.length > 64 ||
                        name.any { it.code < 0x20 || it.code == 0x7f } ||
                        !agents.add(name.lowercase())
                    ) {
                        return null
                    }
                }
            }
            trimmed
        } catch (_: Exception) {
            null
        }
    }

    private fun isValidIpv4(value: String): Boolean {
        val parts = value.split('.')
        if (parts.size != 4) {
            return false
        }
        return parts.all { part ->
            val number = part.toIntOrNull()
            part.isNotEmpty() &&
                part.length <= 3 &&
                part.all(Char::isDigit) &&
                number != null &&
                number in 0..255
        }
    }

    private fun readSpeakerSignatureRecovery(result: MethodChannel.Result) {
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        storageExecutor.execute {
            try {
                val document =
                    indexedDocument(
                        directory,
                        SPEAKER_SIGNATURE_RECOVERY_FILE_NAME,
                    )
                        ?: findChild(
                            directory,
                            SPEAKER_SIGNATURE_RECOVERY_FILE_NAME,
                        )
                        ?: predictableExternalStorageChild(
                            directory,
                            SPEAKER_SIGNATURE_RECOVERY_FILE_NAME,
                        )
                val recovery =
                    document?.let { source ->
                        contentResolver.openInputStream(source)?.use { input ->
                            val output = ByteArrayOutputStream()
                            val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                            var total = 0
                            while (true) {
                                val count = input.read(buffer)
                                if (count < 0) {
                                    break
                                }
                                total += count
                                if (total >
                                    MAX_SPEAKER_SIGNATURE_RECOVERY_BYTES
                                ) {
                                    throw IllegalArgumentException(
                                        "Speaker recovery data is too large.",
                                    )
                                }
                                output.write(buffer, 0, count)
                            }
                            output.toByteArray()
                        }
                    }
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] " +
                        "state=speaker_signatures_read " +
                        "found=${document != null}",
                )
                runOnUiThread { result.success(recovery) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "speaker_recovery_read_failed",
                        "Could not read the shared speaker signature recovery.",
                        null,
                    )
                }
            }
        }
    }

    private fun writeSpeakerSignatureRecovery(
        recovery: ByteArray,
        result: MethodChannel.Result,
    ) {
        if (recovery.isEmpty() ||
            recovery.size > MAX_SPEAKER_SIGNATURE_RECOVERY_BYTES
        ) {
            result.error(
                "invalid_speaker_recovery",
                "Speaker signature recovery data has an invalid size.",
                null,
            )
            return
        }
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        storageExecutor.execute {
            try {
                val rootDocument =
                    DocumentsContract.buildDocumentUriUsingTree(
                        directory,
                        DocumentsContract.getTreeDocumentId(directory),
                    )
                val document =
                    indexedDocument(
                        directory,
                        SPEAKER_SIGNATURE_RECOVERY_FILE_NAME,
                    )
                        ?: findChild(
                            directory,
                            SPEAKER_SIGNATURE_RECOVERY_FILE_NAME,
                        )
                        ?: predictableExternalStorageChild(
                            directory,
                            SPEAKER_SIGNATURE_RECOVERY_FILE_NAME,
                        )
                        ?: DocumentsContract.createDocument(
                            contentResolver,
                            rootDocument,
                            "application/octet-stream",
                            SPEAKER_SIGNATURE_RECOVERY_FILE_NAME,
                        )
                        ?: throw IllegalStateException(
                            "The document provider rejected speaker recovery.",
                        )
                contentResolver.openOutputStream(document, "wt")?.use { output ->
                    output.write(recovery)
                    output.flush()
                } ?: throw IllegalStateException(
                    "The document provider is not writable.",
                )
                rememberDocument(SPEAKER_SIGNATURE_RECOVERY_FILE_NAME, document)
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] " +
                        "state=speaker_signatures_saved profiles=private",
                )
                runOnUiThread { result.success(null) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "speaker_recovery_write_failed",
                        "Could not save the shared speaker signature recovery.",
                        null,
                    )
                }
            }
        }
    }

    private fun listTranscriptions(
        result: MethodChannel.Result,
        reconcileShared: Boolean,
    ) {
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        historyExecutor.execute {
            try {
                var source = "cache"
                val entries =
                    if (reconcileShared ||
                        !sharedHistoryCache.hasTranscriptSnapshot()
                    ) {
                        try {
                            refreshSharedHistory(directory, messages = false)
                            val recoveredConversationTurns =
                                sharedHistoryCache
                                    .reconcileConversationTurnsFromTranscripts()
                            Log.i(
                                "WorkBench",
                                "[WorkBench][Conversation] " +
                                    "state=shared_text_reconciled " +
                                    "turns=$recoveredConversationTurns",
                            )
                            queueSharedHistorySnapshot(
                                directory,
                                reason = "transcript_scan",
                            )
                            source = "shared"
                            sharedHistoryCache.listTranscripts()
                        } catch (error: Exception) {
                            val cached = sharedHistoryCache.listTranscripts()
                            if (cached.isEmpty()) {
                                throw error
                            }
                            source = "cache_fallback"
                            cached
                        }
                    } else {
                        sharedHistoryCache.listTranscripts()
                    }
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] state=list_ready " +
                        "source=$source " +
                        "transcriptions=${entries.size}",
                )
                runOnUiThread { result.success(entries) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "list_failed",
                        "Could not read transcriptions from the selected folder.",
                        null,
                    )
                }
            }
        }
    }

    private fun refreshSharedHistory(directory: Uri, messages: Boolean) {
        fun checkActive() = check(!storageClosing) { "Activity closed during refresh." }
        sharedHistoryCache.rebuildFromDocuments(
            cacheDir = cacheDir,
            messages = messages,
            enumerate = { add ->
                val children =
                    DocumentsContract.buildChildDocumentsUriUsingTree(
                        directory,
                        DocumentsContract.getTreeDocumentId(directory),
                    )
                val projection =
                    arrayOf(
                        DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                        DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                        DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                    )
                val rows = contentResolver.query(children, projection, null, null, null)
                    ?: throw IllegalStateException("The document listing is unavailable.")
                rows.use { cursor ->
                    val idColumn = cursor.getColumnIndexOrThrow(projection[0])
                    val nameColumn = cursor.getColumnIndexOrThrow(projection[1])
                    val modifiedColumn = cursor.getColumnIndex(projection[2])
                    while (cursor.moveToNext()) {
                        checkActive()
                        val name = cursor.getString(nameColumn)?.trim().orEmpty()
                        if (name.endsWith(".message.txt", ignoreCase = true) != messages) continue
                        val document =
                            DocumentsContract.buildDocumentUriUsingTree(
                                directory,
                                cursor.getString(idColumn),
                            )
                        val modified =
                            if (modifiedColumn >= 0 && !cursor.isNull(modifiedColumn)) {
                                cursor.getLong(modifiedColumn)
                            } else {
                                0L
                            }
                        add(name, document.toString(), modified)
                    }
                }
                documentIndex.forEachDocument { name, uri ->
                    checkActive()
                    add(name, uri, null)
                }
            },
            resolveIndexedTime = { raw ->
                checkActive()
                val document = Uri.parse(raw)
                if (documentBelongsToTree(directory, document) && documentExists(document)) {
                    documentLastModified(document)
                } else {
                    null
                }
            },
            readDocument = { raw ->
                checkActive()
                try {
                    readTranscriptText(Uri.parse(raw))
                } catch (_: Exception) {
                    ""
                }
            },
            stillCurrent = { !storageClosing && storedDirectoryUri() == directory },
        )
    }

    private fun listMessages(
        result: MethodChannel.Result,
        reconcileShared: Boolean,
    ) {
        val directory = storedDirectoryUri()
        if (directory == null) {
            result.error(
                "directory_unavailable",
                "Choose the shared save folder again.",
                null,
            )
            return
        }
        historyExecutor.execute {
            try {
                var source = "cache"
                val entries =
                    if (reconcileShared ||
                        !sharedHistoryCache.hasMessageSnapshot()
                    ) {
                        try {
                            refreshSharedHistory(directory, messages = true)
                            queueSharedHistorySnapshot(
                                directory,
                                reason = "message_scan",
                            )
                            source = "shared"
                            sharedHistoryCache.listMessages()
                        } catch (error: Exception) {
                            val cached = sharedHistoryCache.listMessages()
                            if (cached.isEmpty()) {
                                throw error
                            }
                            source = "cache_fallback"
                            cached
                        }
                    } else {
                        sharedHistoryCache.listMessages()
                    }
                Log.i(
                    "WorkBench",
                    "[WorkBench][SharedStorage] state=message_list_ready " +
                        "source=$source " +
                        "messages=${entries.size}",
                )
                runOnUiThread { result.success(entries) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "message_list_failed",
                        "Could not read messages from the selected folder.",
                        null,
                    )
                }
            }
        }
    }

    private fun indexConversation(
        turns: List<Map<String, Any?>>,
        result: MethodChannel.Result,
    ) {
        historyExecutor.execute {
            try {
                if (sharedHistoryCache.replaceConversationTurns(turns)) {
                    storedDirectoryUri()?.let { directory ->
                        queueSharedHistorySnapshot(directory, reason = "conversation_index")
                    }
                }
                Log.i(
                    "WorkBench",
                    "[WorkBench][Conversation] state=indexed " +
                        "turns=${turns.size}",
                )
                runOnUiThread { result.success(null) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "conversation_index_failed",
                        "Could not index the saved conversation.",
                        null,
                    )
                }
            }
        }
    }

    private fun listConversations(result: MethodChannel.Result) {
        historyExecutor.execute {
            try {
                var entries = sharedHistoryCache.listConversationTurns()
                if (entries.isEmpty()) {
                    val recovered =
                        sharedHistoryCache
                            .reconcileConversationTurnsFromTranscripts()
                    if (recovered > 0) {
                        storedDirectoryUri()?.let { directory ->
                            queueSharedHistorySnapshot(
                                directory,
                                reason = "conversation_recovery",
                            )
                        }
                        entries = sharedHistoryCache.listConversationTurns()
                        Log.i(
                            "WorkBench",
                            "[WorkBench][Conversation] " +
                                "state=shared_text_reconciled turns=$recovered",
                        )
                    }
                }
                Log.i(
                    "WorkBench",
                    "[WorkBench][Conversation] state=list_ready " +
                        "turns=${entries.size}",
                )
                runOnUiThread { result.success(entries) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error(
                        "conversation_list_failed",
                        "Could not read saved conversations.",
                        null,
                    )
                }
            }
        }
    }

    private fun playAudio(
        fileName: String,
        result: MethodChannel.Result,
    ) {
        if (fileName.contains("/") ||
            fileName.contains("\\") ||
            !fileName.lowercase().endsWith(".wav")
        ) {
            result.error("invalid_audio", "The saved audio name is invalid.", null)
            return
        }
        val directory = storedDirectoryUri()
        val document =
            directory?.let {
                indexedDocument(it, fileName) ?: findChild(it, fileName)
            }
        if (document == null) {
            result.error("audio_missing", "The saved WAV file is unavailable.", null)
            return
        }
        stopSharedAudio()
        val player = MediaPlayer()
        var resultPending = true
        sharedAudioPlayer = player
        sharedAudioFileName = fileName
        player.setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build(),
        )
        player.setOnPreparedListener { prepared ->
            if (sharedAudioPlayer !== prepared) {
                return@setOnPreparedListener
            }
            prepared.start()
            Log.i(
                "WorkBench",
                "[WorkBench][SharedStorage] state=playback_started " +
                    "source=shared_folder",
            )
            if (resultPending) {
                resultPending = false
                result.success(null)
            }
        }
        player.setOnCompletionListener { completed ->
            if (sharedAudioPlayer !== completed) {
                return@setOnCompletionListener
            }
            val completedName = sharedAudioFileName
            stopSharedAudio()
            Log.i(
                "WorkBench",
                "[WorkBench][SharedStorage] state=playback_completed " +
                    "source=shared_folder",
            )
            storageChannel.invokeMethod(
                "playbackCompleted",
                mapOf("fileName" to completedName),
            )
        }
        player.setOnErrorListener { failed, _, _ ->
            if (sharedAudioPlayer === failed) {
                val failedName = sharedAudioFileName
                stopSharedAudio()
                if (resultPending) {
                    resultPending = false
                    result.error(
                        "audio_playback",
                        "The saved WAV file could not be played.",
                        null,
                    )
                } else {
                    storageChannel.invokeMethod(
                        "playbackCompleted",
                        mapOf("fileName" to failedName),
                    )
                }
            }
            true
        }
        try {
            player.setDataSource(applicationContext, document)
            player.prepareAsync()
        } catch (_: Exception) {
            stopSharedAudio()
            if (resultPending) {
                resultPending = false
                result.error(
                    "audio_playback",
                    "The saved WAV file could not be opened.",
                    null,
                )
            }
        }
    }

    private fun readTranscriptText(document: Uri): String {
        val input = contentResolver.openInputStream(document) ?: return ""
        return input.bufferedReader(Charsets.UTF_8).use { reader ->
            val text = StringBuilder()
            val buffer = CharArray(4096)
            while (text.length < 65_536) {
                val remaining = minOf(buffer.size, 65_536 - text.length)
                val count = reader.read(buffer, 0, remaining)
                if (count <= 0) {
                    break
                }
                text.append(buffer, 0, count)
            }
            text.toString().trim()
        }
    }

    private fun rememberDocument(name: String, document: Uri) {
        if (!storageClosing) documentIndex.remember(name, document.toString())
    }

    private fun indexedDocument(directory: Uri, name: String): Uri? {
        val document = documentIndex.find(name)?.let(Uri::parse) ?: return null
        return document.takeIf {
            documentBelongsToTree(directory, it) && documentExists(it)
        }
    }

    private fun existingExportChild(directory: Uri, name: String): Uri? {
        // ExternalStorageProvider document IDs already contain the full path.
        // An exact query can establish absence without enumerating a large
        // folder for each new transcript. Other providers retain the scan.
        return if (directory.authority == "com.android.externalstorage.documents") {
            predictableExternalStorageChild(directory, name)
        } else {
            findChild(directory, name)
        }
    }

    private fun existingDirectoryChild(directory: Uri, name: String): Uri? =
        existingExportChild(directory, name)?.takeIf(::isDirectoryDocument)

    private fun existingChildInParent(
        directory: Uri,
        parentDocument: Uri,
        name: String,
    ): Uri? {
        if (directory.authority == "com.android.externalstorage.documents") {
            val parentId = DocumentsContract.getDocumentId(parentDocument)
            val candidate =
                DocumentsContract.buildDocumentUriUsingTree(
                    directory,
                    "$parentId/$name",
                )
            return candidate.takeIf(::documentExists)
        }
        return findChildInParent(directory, parentDocument, name)
    }

    private fun findChildInParent(
        directory: Uri,
        parentDocument: Uri,
        displayName: String,
    ): Uri? {
        val children =
            DocumentsContract.buildChildDocumentsUriUsingTree(
                directory,
                DocumentsContract.getDocumentId(parentDocument),
            )
        val projection =
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            )
        contentResolver.query(children, projection, null, null, null)?.use { cursor ->
            val idColumn =
                cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                )
            val nameColumn =
                cursor.getColumnIndexOrThrow(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                )
            while (cursor.moveToNext()) {
                if (cursor.getString(nameColumn) == displayName) {
                    return DocumentsContract.buildDocumentUriUsingTree(
                        directory,
                        cursor.getString(idColumn),
                    )
                }
            }
        }
        return null
    }

    private fun isDirectoryDocument(document: Uri): Boolean =
        try {
            contentResolver.query(
                document,
                arrayOf(DocumentsContract.Document.COLUMN_MIME_TYPE),
                null,
                null,
                null,
            )?.use { cursor ->
                cursor.moveToFirst() &&
                    cursor.getString(0) == DocumentsContract.Document.MIME_TYPE_DIR
            } == true
        } catch (_: Exception) {
            false
        }

    private fun predictableExternalStorageChild(
        directory: Uri,
        name: String,
    ): Uri? {
        if (directory.authority != "com.android.externalstorage.documents") {
            return null
        }
        val parentId = DocumentsContract.getTreeDocumentId(directory)
        val document =
            DocumentsContract.buildDocumentUriUsingTree(
                directory,
                "$parentId/$name",
            )
        return document.takeIf(::documentExists)
    }

    private fun documentBelongsToTree(
        directory: Uri,
        document: Uri,
    ): Boolean =
        try {
            directory.authority == document.authority &&
                directory.authority == document.authority &&
                DocumentsContract.getTreeDocumentId(directory) ==
                DocumentsContract.getTreeDocumentId(document)
        } catch (_: IllegalArgumentException) {
            false
        }

    private fun documentExists(document: Uri): Boolean =
        try {
            contentResolver.query(
                document,
                arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID),
                null,
                null,
                null,
            )?.use { it.moveToFirst() } == true
        } catch (_: Exception) {
            false
        }

    private fun documentLastModified(document: Uri): Long =
        try {
            contentResolver.query(
                document,
                arrayOf(DocumentsContract.Document.COLUMN_LAST_MODIFIED),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst() && !cursor.isNull(0)) {
                    cursor.getLong(0)
                } else {
                    0L
                }
            } ?: 0L
        } catch (_: Exception) {
            0L
        }

    private fun stopSharedAudio() {
        val player = sharedAudioPlayer
        sharedAudioPlayer = null
        sharedAudioFileName = null
        if (player != null) {
            try {
                player.stop()
            } catch (_: IllegalStateException) {
                // A player still preparing can be released without stopping.
            }
            player.reset()
            player.release()
        }
    }

    override fun onDestroy() {
        storageClosing = true
        exitReportHandler.removeCallbacksAndMessages(null)
        pendingDirectoryResult?.error(
            "activity_closed",
            "The folder picker was closed.",
            null,
        )
        pendingDirectoryResult = null
        if (::gemmaBridge.isInitialized) {
            gemmaBridge.dispose()
        }
        if (::mossBridge.isInitialized) mossBridge.dispose()
        stopSharedAudio()
        historySnapshotHandler.removeCallbacksAndMessages(null)
        storageExecutor.shutdown()
        historyExecutor.shutdown()
        MicrophoneCaptureService.pendingStart?.invoke("Microphone activity closed")
        MicrophoneCaptureService.pendingStart = null
        stopService(Intent(applicationContext, MicrophoneCaptureService::class.java))
        microphoneExecutor.shutdown()
        WorkBenchLc3.dispose()
        super.onDestroy()
    }
}

private data class HistorySnapshotSlot(
    val name: String,
    val document: Uri?,
    val modifiedAtMillis: Long,
)
