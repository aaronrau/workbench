package dev.opensourceglasses.even_g2_r1_poc

import android.content.ContextWrapper
import android.database.DatabaseUtils
import android.database.sqlite.SQLiteDatabase
import java.io.File

// Run in an isolated app_process with a fresh scratch directory. All rows are
// synthetic. This test never opens the Work Bench application or its files.
object ValidateHistory {
    @JvmStatic
    fun main(args: Array<String>) {
        val root = File(args.single(), "test-data")
        check(root.mkdir())
        val context =
            object : ContextWrapper(null) {
                override fun getDatabasePath(name: String) = File(root, name)
            }
        try {
            val rows = 200_000
            SharedDocumentIndex(context).use { index ->
                val legacy = HashSet<String>()
                for (n in 1..rows) {
                    legacy.add("record-$n.raw.txt\ncontent://example.invalid/tree/fixture/document/$n")
                }
                legacy.addAll(listOf("missing", "\ninvalid", "empty\n"))
                check(index.migrate(legacy) == rows)
                legacy.clear()
                index.remember("record-1.raw.txt", "updated")
                check(index.migrate(setOf("record-1.raw.txt\nstale")) == 0)
            }
            SharedDocumentIndex(context).use { index ->
                check(index.find("record-1.raw.txt") == "updated")
                check(index.find("empty") == null)
                val interrupted =
                    object : AbstractSet<String>() {
                        override val size = 2
                        override fun iterator() =
                            sequence {
                                yield("interrupted.raw.txt\nplaceholder")
                                error("Interrupted migration")
                            }.iterator()
                    }
                check(runCatching { index.migrate(interrupted) }.isFailure)
                check(index.find("interrupted.raw.txt") == null)
                var total = 0
                index.forEachDocument { _, _ -> total++ }
                check(total == rows)
                println("Migration, reopen and paged enumeration passed for $total rows")
                index.reset()
                check(index.find("record-1.raw.txt") == null)
            }
            SharedHistoryCache(context).use { cache ->
                fun refresh(messages: Boolean, active: Boolean = true) {
                    cache.rebuildFromDocuments(
                        cacheDir = root,
                        messages = messages,
                        enumerate = { add ->
                            if (active && !messages) {
                                for (n in 1..50_000) {
                                    add("segment-$n.wav", "audio", n.toLong())
                                    add("segment-$n.txt", "legacy", n.toLong())
                                    add("segment-$n.raw.txt", "original", n.toLong())
                                    add("segment-$n.corrected.txt", "correction", n.toLong())
                                }
                            }
                            add("segment-50000.raw.txt", "stale", null)
                            add("unlisted.raw.txt", "missing", null)
                            add("unlisted.received.message.txt", "fallback", null)
                            add("sample.sent.message.txt", "sent", 2)
                            add("workbench-correction-prompt.txt", "ignored", 99_999)
                        },
                        resolveIndexedTime = { if (it == "fallback") 1L else null },
                        readDocument = { uri ->
                            check(uri !in setOf("audio", "stale", "missing", "ignored"))
                            uri
                        },
                        stillCurrent = { active },
                    )
                }
                refresh(false)
                refresh(true)
                val transcripts = cache.listTranscripts()
                check(transcripts.size == SharedHistoryCache.MAX_VISIBLE_TRANSCRIPTS)
                check(transcripts.first()["originalText"] == "original")
                check(transcripts.first()["correctedText"] == "correction")
                check(transcripts.first()["audioFileName"] == "segment-50000.wav")
                check(cache.listMessages().map { it["text"] } == listOf("sent", "fallback"))
                check(runCatching { refresh(false, active = false) }.isFailure)
                check(cache.listTranscripts() == transcripts)
                val first = mapOf(
                    "id" to "turn-1",
                    "conversationId" to "test",
                    "speakerId" to "voice",
                    "speakerLabel" to "Speaker 1",
                    "text" to "Synthetic test",
                    "startMs" to 0,
                    "endMs" to 100,
                    "confidence" to 0.95,
                    "updatedAtMillis" to 10L,
                )
                val second = first + ("id" to "turn-2")
                check(cache.replaceConversationTurns(listOf(first, second)))
                check(!cache.replaceConversationTurns(listOf(second, first)))
                check(cache.replaceConversationTurns(listOf(first)))
                val edited = first + ("speakerLabel" to "Speaker 2")
                check(cache.replaceConversationTurns(listOf(edited)))
                check(!cache.replaceConversationTurns(listOf(edited)))
                check(cache.listConversationTurns().single()["speakerLabel"] == "Speaker 2")
                val snapshot = File(root, "test.sqlite3")
                val counts = cache.writeRecoverySnapshot(snapshot)
                check(counts.transcripts == 50_000 && counts.messages == 2)
                check(counts.conversationTurns == 1)
                SQLiteDatabase.openDatabase(snapshot.path, null, SQLiteDatabase.OPEN_READONLY).use { db ->
                    db.rawQuery(
                        "SELECT name FROM sqlite_master WHERE name IN ('documents', 'exports')",
                        null,
                    ).use { check(it.count == 0) }
                }
                println("Refresh, cancellation, unchanged replay, edits and snapshot privacy passed")
                // Simulate the previous live schema without changing any rows.
                cache.writableDatabase.execSQL("DROP INDEX conversation_id_idx")
                cache.writableDatabase.version = 4
            }
            SharedHistoryCache(context).use { upgraded ->
                check(upgraded.hasTranscriptSnapshot() && upgraded.hasMessageSnapshot())
                check(upgraded.listConversationTurns().single()["speakerLabel"] == "Speaker 2")
                check(DatabaseUtils.queryNumEntries(upgraded.readableDatabase, "transcripts") == 50_000L)
                check(
                    DatabaseUtils.queryNumEntries(
                        upgraded.readableDatabase,
                        "sqlite_master",
                        "type = 'index' AND name = 'conversation_id_idx'",
                    ) == 1L,
                )
                check(root.listFiles().orEmpty().none { it.name.startsWith("history-scan-") })
                println("Schema upgrade preserved the existing history and snapshots")
            }
        } finally {
            check(root.deleteRecursively())
        }
    }
}
