package io.nullhex.rawtty

import android.content.Context
import android.net.Uri
import androidx.core.content.FileProvider
import java.io.File

/**
 * Hands the one file being shared to the app the user picks. Its type is what the bytes showed
 * it to be; FileProvider alone would go by the name.
 */
class ShareFileProvider : FileProvider() {
    companion object {
        @Volatile
        private var mime = "application/octet-stream"

        private fun folder(context: Context) = File(context.cacheDir, "share")

        fun clear(context: Context) {
            folder(context).deleteRecursively()
        }

        /** Replaces the shared file and returns its address. */
        fun put(context: Context, name: String, type: String, bytes: ByteArray): Uri {
            clear(context)
            folder(context).mkdirs()
            val file = File(folder(context), name)
            file.writeBytes(bytes)
            mime = type
            return getUriForFile(context, "${context.packageName}.share", file)
        }
    }

    override fun getType(uri: Uri): String = mime
}
