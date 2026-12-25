package pk.lanbeam.lanbeam

import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.webkit.MimeTypeMap
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.concurrent.thread

class MainActivity : FlutterActivity() {
    private var picking: MethodChannel.Result? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "lanbeam/native")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "deviceName" -> result.success(
                        Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME)
                            ?: Build.MODEL
                    )
                    "pick" -> pick(call.argument<Boolean>("media") == true, result)
                    "create" -> background(result) { create(call.argument<String>("name")!!) }
                    "commit" -> background(result) {
                        val fd = ParcelFileDescriptor.adoptFd(call.argument<Int>("fd")!!)
                        fd.use { it.fileDescriptor.sync() }
                        val v = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                        contentResolver.update(Uri.parse(call.argument<String>("uri")), v, null, null)
                        null
                    }
                    "abort" -> background(result) {
                        ParcelFileDescriptor.adoptFd(call.argument<Int>("fd")!!).close()
                        contentResolver.delete(Uri.parse(call.argument<String>("uri")), null, null)
                        null
                    }
                    "closeFds" -> background(result) {
                        (call.arguments as List<*>).forEach {
                            ParcelFileDescriptor.adoptFd(it as Int).close()
                        }
                        null
                    }
                    "wifiLock" -> {
                        setWifiLock(call.arguments as Boolean)
                        result.success(null)
                    }
                    "open" -> try {
                        val uri = Uri.parse(call.arguments as String)
                        startActivity(
                            Intent(Intent.ACTION_VIEW)
                                .setDataAndType(uri, contentResolver.getType(uri))
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        )
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("open", e.message, null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        thread {
            try {
                val r = work()
                runOnUiThread { result.success(r) }
            } catch (e: Exception) {
                runOnUiThread { result.error("io", e.message, null) }
            }
        }
    }

    /** Creates a hidden (pending) entry in Download/LANBeam and hands its descriptor to Dart. */
    private fun create(name: String): Map<String, Any> {
        val ext = name.substringAfterLast('.', "").lowercase()
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            ?: "application/octet-stream"
        val v = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/LANBeam")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, v)
            ?: throw IllegalStateException("Could not create $name")
        val fd = contentResolver.openFileDescriptor(uri, "rw")
            ?: throw IllegalStateException("Could not open $name")
        return mapOf("uri" to uri.toString(), "fd" to fd.detachFd())
    }

    private fun setWifiLock(on: Boolean) {
        if (on && wifiLock == null) {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            // Turns off Wi-Fi power saving, which otherwise stalls the radio between bursts.
            wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "lanbeam").apply {
                setReferenceCounted(false)
                acquire()
            }
        } else if (!on) {
            wifiLock?.release()
            wifiLock = null
        }
    }

    private fun pick(media: Boolean, result: MethodChannel.Result) {
        if (picking != null) return result.error("busy", "A picker is already open", null)
        picking = result
        val i = Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*")
            .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
        if (media) i.putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(i, PICK)
        } catch (e: Exception) {
            picking = null
            result.error("pick", e.message, null)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != PICK) {
            @Suppress("DEPRECATION")
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val result = picking ?: return
        picking = null
        val uris = mutableListOf<Uri>()
        if (resultCode == Activity.RESULT_OK && data != null) {
            val clip = data.clipData
            if (clip != null) {
                for (n in 0 until clip.itemCount) uris.add(clip.getItemAt(n).uri)
            } else {
                data.data?.let { uris.add(it) }
            }
        }
        background(result) { uris.map { openSource(it) } }
    }

    private fun openSource(uri: Uri): Map<String, Any> {
        var name = "file"
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) name = it.getString(0) ?: name
        }
        val pfd = contentResolver.openFileDescriptor(uri, "r")
            ?: throw IllegalStateException("Could not open $name")
        // Local files report their size and can be read at any offset, so no copy is needed.
        if (pfd.statSize >= 0) {
            return mapOf("name" to name, "size" to pfd.statSize, "fd" to pfd.detachFd())
        }
        // Cloud documents arrive as a pipe: spool to cache. Unlinking the file while it is open
        // makes Android free the space as soon as the descriptor closes.
        val tmp = File.createTempFile("send", null, cacheDir)
        ParcelFileDescriptor.AutoCloseInputStream(pfd).use { i -> tmp.outputStream().use { o -> i.copyTo(o) } }
        val local = ParcelFileDescriptor.open(tmp, ParcelFileDescriptor.MODE_READ_ONLY)
        val size = tmp.length()
        tmp.delete()
        return mapOf("name" to name, "size" to size, "fd" to local.detachFd())
    }

    override fun onDestroy() {
        setWifiLock(false)
        super.onDestroy()
    }

    private companion object {
        const val PICK = 4782
    }
}
