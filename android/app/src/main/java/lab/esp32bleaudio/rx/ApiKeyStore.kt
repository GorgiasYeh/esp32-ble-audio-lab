// Claude API key：用 Android Keystore 裡的金鑰加密後存檔（ADR 0016 D1、ADR 0021 A5）。不進版控、不包進 App、不進備份。
package lab.esp32bleaudio.rx

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.content.edit
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** 加密用的 AES 金鑰在 Keystore 裡拿不出來，所以就算檔案被複製走也解不開。 */
class ApiKeyStore(context: Context, private val name: String = "anthropic-api-key") {
    private val prefs = context.getSharedPreferences("secrets", Context.MODE_PRIVATE)
    private val keystore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    val exists: Boolean get() = prefs.contains(name)

    /** 沒存過，或解不開（例如 Keystore 被清掉）回 null。 */
    fun load(): String? = runCatching {
        val data = Base64.decode(prefs.getString(name, null) ?: return null, Base64.NO_WRAP)
        val key = keystore.getKey(name, null) as SecretKey
        val c = Cipher.getInstance(AES_GCM).apply { init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data, 0, IV)) }
        c.doFinal(data, IV, data.size - IV).decodeToString()
    }.getOrNull()

    fun save(value: String) {
        val key = keystore.getKey(name, null) as SecretKey? ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(
                KeyGenParameterSpec.Builder(name, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256).build(),
            )
            generateKey()
        }
        val c = Cipher.getInstance(AES_GCM).apply { init(Cipher.ENCRYPT_MODE, key) }
        val out = c.iv + c.doFinal(value.toByteArray())
        prefs.edit { putString(name, Base64.encodeToString(out, Base64.NO_WRAP)) }
    }

    fun delete() {
        prefs.edit { remove(name) }
        keystore.deleteEntry(name)
    }

    private companion object {
        const val AES_GCM = "AES/GCM/NoPadding"
        const val IV = 12
    }
}
