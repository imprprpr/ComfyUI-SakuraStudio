package com.sakura.mobile

import android.content.ContentValues
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import kotlin.math.max
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    private val reqPickImage = 10042
    private var pendingPick: MethodChannel.Result? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        val preferences = getSharedPreferences("pairing", MODE_PRIVATE)
        val appearance = getSharedPreferences("appearance", MODE_PRIVATE)
        val presets = getSharedPreferences("presets", MODE_PRIVATE)
        MethodChannel(engine.dartExecutor.binaryMessenger, "sakura/mobile")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickImage" -> {
                        pendingPick?.success(null)
                        pendingPick = result
                        val intent = Intent(Intent.ACTION_GET_CONTENT).apply {
                            type = "image/*"
                            addCategory(Intent.CATEGORY_OPENABLE)
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(Intent.createChooser(intent, "选择参考图片"), reqPickImage)
                    }
                    "loadLoraPresets" -> result.success(presets.getString("json", "[]"))
                    "storeLoraPresets" -> {
                        presets.edit().putString("json", call.argument<String>("json") ?: "[]").apply()
                        result.success(null)
                    }
                    "loadAppearance" -> result.success(mapOf(
                        "palette" to appearance.getString("palette", "fern"),
                        "mode" to appearance.getString("mode", "dark"),
                        "accent" to if (appearance.contains("accent")) appearance.getLong("accent", 0) else null
                    ))
                    "storeAppearance" -> {
                        val look = appearance.edit()
                            .putString("palette", call.argument<String>("palette"))
                            .putString("mode", call.argument<String>("mode"))
                        val accent = call.argument<Number>("accent")
                        if (accent == null) look.remove("accent") else look.putLong("accent", accent.toLong())
                        look.apply()
                        result.success(null)
                    }
                    "loadPairing" -> result.success(mapOf(
                        "address" to preferences.getString("address", ""),
                        "code" to preferences.getString("code", ""),
                        "lanAddress" to preferences.getString("lanAddress", ""),
                        "remoteAddress" to preferences.getString("remoteAddress", ""),
                        "profile" to preferences.getString("profile", "lan")
                    ))
                    "storePairing" -> {
                        val editor = preferences.edit()
                            .putString("address", call.argument<String>("address"))
                            .putString("code", call.argument<String>("code"))
                        call.argument<String>("lanAddress")?.let { editor.putString("lanAddress", it) }
                        call.argument<String>("remoteAddress")?.let { editor.putString("remoteAddress", it) }
                        call.argument<String>("profile")?.let { editor.putString("profile", it) }
                        editor.apply()
                        result.success(null)
                    }
                    "saveImage" -> {
                        val path = call.argument<String>("path")
                        val name = call.argument<String>("name") ?: "Sakura.png"
                        Thread {
                            try {
                                requireNotNull(path)
                                saveImage(File(path), name)
                                mainHandler.post { result.success(null) }
                            } catch (err: Exception) {
                                mainHandler.post { result.error("save_failed", "保存失败。" + (err.message ?: ""), null) }
                            }
                        }.start()
                    }
                    else -> result.notImplemented()
                }
            }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != reqPickImage) return
        val callback = pendingPick
        pendingPick = null
        val uri: Uri? = if (resultCode == RESULT_OK) data?.data else null
        if (uri == null) {
            callback?.success(null)
            return
        }
        Thread {
            try {
                val decoded = prepareCaptionImage(uri)
                mainHandler.post { callback?.success(decoded) }
            } catch (err: Exception) {
                mainHandler.post { callback?.error("pick_failed", "读取图片失败。" + (err.message ?: ""), null) }
            }
        }.start()
    }

    private fun prepareCaptionImage(uri: Uri): Map<String, Any> {
        val source = ImageDecoder.createSource(contentResolver, uri)
        var origW = 0
        var origH = 0
        val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            origW = info.size.width
            origH = info.size.height
            val longest = max(origW, origH)
            if (longest > 1536) {
                val scale = 1536.0 / longest.toDouble()
                decoder.setTargetSize(
                    max(1, (origW * scale).roundToInt()),
                    max(1, (origH * scale).roundToInt())
                )
            }
        }
        var outW = bitmap.width
        var outH = bitmap.height
        if (origW > 0 && origH > 0) {
            val sameOrientation = (origW > origH) == (bitmap.width > bitmap.height)
            outW = if (sameOrientation) origW else origH
            outH = if (sameOrientation) origH else origW
        }
        val outFile = File(cacheDir, "caption_input.jpg")
        try {
            FileOutputStream(outFile).use { out ->
                bitmap.compress(Bitmap.CompressFormat.JPEG, 88, out)
            }
            return mapOf(
                "path" to outFile.absolutePath,
                "width" to outW,
                "height" to outH
            )
        } finally {
            bitmap.recycle()
        }
    }

    private fun saveImage(file: File, name: String) {
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, name)
            put(MediaStore.Images.Media.MIME_TYPE, "image/png")
            put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/Sakura")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val uri = contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("无法创建图库文件")
        try {
            val stream = contentResolver.openOutputStream(uri) ?: throw IOException("无法打开图库文件")
            stream.use { output -> file.inputStream().use { it.copyTo(output) } }
            values.clear()
            values.put(MediaStore.Images.Media.IS_PENDING, 0)
            contentResolver.update(uri, values, null, null)
        } catch (err: Exception) {
            contentResolver.delete(uri, null, null)
            throw err
        }
    }
}
