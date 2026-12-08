package com.example.memory_lens

import android.app.Activity
import android.content.Intent
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

class MainActivity : FlutterActivity() {
    private data class BackupPick(
        val file: File,
        val importing: Boolean,
        val limit: Int,
        val reply: MethodChannel.Result,
    )

    private val backupRequest = 2701
    private var pendingBackup: BackupPick? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "memorylens/backup_files")
            .setMethodCallHandler { call, reply ->
                val importing = call.method == "import"
                if (!importing && call.method != "export") {
                    reply.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")
                val limit = call.argument<Int>("limit")
                if (pendingBackup != null || path == null || limit == null) {
                    reply.error("picker_unavailable", null, null)
                    return@setMethodCallHandler
                }

                val file = File(path)
                val intent = Intent(
                    if (importing) Intent.ACTION_OPEN_DOCUMENT else Intent.ACTION_CREATE_DOCUMENT
                ).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = if (importing) "*/*" else "application/octet-stream"
                    if (!importing) putExtra(Intent.EXTRA_TITLE, file.name)
                }
                pendingBackup = BackupPick(file, importing, limit, reply)
                try {
                    startActivityForResult(intent, backupRequest)
                } catch (_: Exception) {
                    pendingBackup = null
                    reply.error("picker_unavailable", null, null)
                }
            }
    }

    @Deprecated("Uses the activity result callback provided by FlutterActivity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != backupRequest) return
        val pending = pendingBackup ?: return
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pendingBackup = null
            pending.reply.success(false)
            return
        }
        Thread {
            var error: String? = null
            try {
                if (pending.importing) {
                    val input = contentResolver.openInputStream(uri) ?: throw IOException()
                    input.use { source ->
                        pending.file.outputStream().use { output ->
                            val buffer = ByteArray(64 * 1024)
                            var total = 0L
                            while (true) {
                                val read = source.read(buffer)
                                if (read == -1) break
                                total += read
                                if (total > pending.limit) {
                                    error = "file_too_large"
                                    break
                                }
                                output.write(buffer, 0, read)
                            }
                        }
                    }
                } else {
                    val output = contentResolver.openOutputStream(uri, "wt") ?: throw IOException()
                    output.use { destination ->
                        pending.file.inputStream().use { it.copyTo(destination) }
                    }
                }
            } catch (_: Exception) {
                error = if (pending.importing) "file_read_failed" else "file_write_failed"
                if (!pending.importing) {
                    // ACTION_CREATE_DOCUMENT creates a new entry for each export.
                    runCatching { DocumentsContract.deleteDocument(contentResolver, uri) }
                }
            }
            val failure = error
            runOnUiThread {
                pendingBackup = null
                if (failure == null) pending.reply.success(true)
                else pending.reply.error(failure, null, null)
            }
        }.start()
    }
}
