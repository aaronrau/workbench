package dev.opensourceglasses.even_g2_r1_poc

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper

/**
 * Logical export names can differ from provider display names. Keep these
 * mappings private and separate from history snapshots. Never materialize the
 * full set of document URIs on the Java heap, even during a folder refresh.
 */
internal class SharedDocumentIndex(context: Context) :
    SQLiteOpenHelper(context, "workbench_document_index.db", null, 1) {
    companion object {
        const val LEGACY_KEY = "shared_audio_document_index"
        private const val PAGE_SIZE = 256
    }

    override fun onCreate(database: SQLiteDatabase) {
        database.execSQL(
            "CREATE TABLE documents (name TEXT PRIMARY KEY NOT NULL, uri TEXT NOT NULL)",
        )
    }

    override fun onUpgrade(database: SQLiteDatabase, oldVersion: Int, newVersion: Int) =
        error("Unexpected document index version.")

    // SharedPreferences already loads its string set when reading the selected
    // folder. Consume that set once, without constructing a second collection.
    // A process death between commits can safely replay the migration.
    @Synchronized
    fun migrate(legacy: Set<String>): Int {
        val database = writableDatabase
        var imported = 0
        database.beginTransaction()
        try {
            database.compileStatement(
                "INSERT OR IGNORE INTO documents(name, uri) VALUES (?, ?)",
            ).use { insert ->
                for (value in legacy) {
                    val separator = value.indexOf('\n')
                    if (separator <= 0 || separator == value.lastIndex) continue
                    insert.bindString(1, value.substring(0, separator))
                    insert.bindString(2, value.substring(separator + 1))
                    imported += insert.executeUpdateDelete()
                }
            }
            database.setTransactionSuccessful()
        } finally {
            database.endTransaction()
        }
        return imported
    }

    fun reset() {
        writableDatabase.delete("documents", null, null)
    }

    fun remember(name: String, uri: String) {
        writableDatabase.execSQL(
            "INSERT OR REPLACE INTO documents(name, uri) VALUES (?, ?)",
            arrayOf(name, uri),
        )
    }

    fun find(name: String): String? =
        readableDatabase.rawQuery(
            "SELECT uri FROM documents WHERE name = ?",
            arrayOf(name),
        ).use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        }

    fun forEachDocument(visit: (String, String) -> Unit) {
        var lastName = ""
        do {
            val count =
                readableDatabase.rawQuery(
                    "SELECT name, uri FROM documents WHERE name > ? ORDER BY name LIMIT $PAGE_SIZE",
                    arrayOf(lastName),
                ).use { cursor ->
                    while (cursor.moveToNext()) {
                        lastName = cursor.getString(0)
                        visit(lastName, cursor.getString(1))
                    }
                    cursor.count
                }
        } while (count == PAGE_SIZE)
    }
}
