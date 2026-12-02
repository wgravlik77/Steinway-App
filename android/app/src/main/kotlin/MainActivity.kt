package com.example.pdfapp

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val channelName = "steinway/incoming_pdf"
    private val pendingPdfs = ArrayDeque<Map<String, String>>()
    private val temporaryPdfs = mutableMapOf<String, File>()
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private var pdfChannel: MethodChannel? = null
    private var activityDestroyed = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pdfChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            channelName
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "takePendingPdfs" -> {
                        val events = pendingPdfs.toList()
                        pendingPdfs.clear()
                        result.success(events)
                    }
                    "releaseIncomingPdf" -> {
                        val id = call.argument<String>("id")
                        val file = if (id != null) temporaryPdfs.remove(id) else null
                        // Только файлы, которые создал этот экземпляр Activity.
                        if (file != null && !file.delete() && file.exists()) {
                            result.error("CACHE_DELETE", "Временная копия не удалена", null)
                        } else {
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        acceptPdfIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        acceptPdfIntent(intent)
    }

    @Suppress("DEPRECATION")
    private fun getPdfUri(intent: Intent): Uri? {
        val uri = when (intent.action) {
            Intent.ACTION_VIEW -> intent.data
            Intent.ACTION_SEND -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                }
            }
            else -> return null
        }
        if (uri != null) return uri
        val clip = intent.clipData
        return if (clip != null && clip.itemCount > 0) clip.getItemAt(0).uri else null
    }

    private fun acceptPdfIntent(intent: Intent?) {
        if (intent == null ||
            (intent.action != Intent.ACTION_VIEW && intent.action != Intent.ACTION_SEND)
        ) return

        val uri = try {
            getPdfUri(intent)
        } catch (_: Exception) {
            null
        }
        if (uri == null || (uri.scheme != "content" && uri.scheme != "file")) {
            publishError("Не удалось получить файл. Передай PDF через «Открыть с помощью» или «Поделиться».")
            return
        }

        // Чтение ContentProvider и копирование PDF выполняются вне UI-потока.
        ioExecutor.execute {
            var copy: File? = null
            try {
                val folder = File(cacheDir, "incoming_pdfs")
                if (!folder.isDirectory && !folder.mkdirs()) {
                    throw IOException("Нет доступа к папке временных файлов")
                }
                // Удаляем только старые временные копии из собственной папки.
                val cutoff = System.currentTimeMillis() - 24L * 60 * 60 * 1000
                folder.listFiles()?.filter {
                    it.isFile && it.name.startsWith("incoming_") && it.lastModified() < cutoff
                }?.forEach { it.delete() }

                val name = getDisplayName(uri)
                val target = File.createTempFile("incoming_", ".pdf", folder)
                copy = target
                contentResolver.openInputStream(uri)?.use { input ->
                    target.outputStream().use { output -> input.copyTo(output) }
                } ?: throw IOException("Источник не предоставил доступ к файлу")

                // Не доверяем только расширению и MIME-типу входящего запроса.
                val header = ByteArray(1024)
                val read = target.inputStream().use { it.read(header) }
                if (read <= 0 || !String(header, 0, read, Charsets.US_ASCII).contains("%PDF-")) {
                    throw IOException("Переданный файл не является PDF")
                }
                val id = UUID.randomUUID().toString()
                runOnUiThread {
                    if (activityDestroyed) {
                        target.delete()
                    } else {
                        temporaryPdfs[id] = target
                        pendingPdfs.addLast(mapOf(
                            "id" to id,
                            "path" to target.absolutePath,
                            "name" to name
                        ))
                        pdfChannel?.invokeMethod("incomingPdfAvailable", null)
                    }
                }
            } catch (_: Exception) {
                copy?.delete()
                runOnUiThread {
                    if (!activityDestroyed) {
                        publishError("Не удалось прочитать PDF. Убедись, что файл скачан, и передай его ещё раз.")
                    }
                }
            }
        }
    }

    private fun getDisplayName(uri: Uri): String {
        var name: String? = null
        try {
            contentResolver.query(
                uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null
            )?.use { cursor ->
                val column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (column >= 0 && cursor.moveToFirst()) name = cursor.getString(column)
            }
        } catch (_: Exception) {
            // У некоторых провайдеров имя недоступно, но содержимое читается.
        }
        val clean = (name ?: uri.lastPathSegment ?: "Документ")
            .substringAfterLast('/').substringAfterLast('\\')
            .replace('\n', ' ').replace('\r', ' ').take(180)
            .ifBlank { "Документ" }
        return if (clean.endsWith(".pdf", ignoreCase = true)) clean else "$clean.pdf"
    }

    private fun publishError(message: String) {
        if (activityDestroyed) return
        pendingPdfs.addLast(mapOf("error" to message))
        pdfChannel?.invokeMethod("incomingPdfAvailable", null)
    }

    override fun onDestroy() {
        activityDestroyed = true
        pdfChannel?.setMethodCallHandler(null)
        pdfChannel = null
        ioExecutor.shutdown()
        super.onDestroy()
    }
}
