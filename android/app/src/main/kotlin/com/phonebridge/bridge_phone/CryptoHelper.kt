package com.phonebridge.bridge_phone

import android.util.Base64
import org.json.JSONObject
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

object CryptoHelper {
    private const val TRANSFORMATION = "AES/GCM/NoPadding"
    private const val IV_LENGTH = 12
    private const val TAG_LENGTH_BITS = 128
    private const val TAG_LENGTH_BYTES = 16

    private val secureRandom = SecureRandom()

    fun generateKeyBase64(): String {
        val key = ByteArray(32)
        secureRandom.nextBytes(key)
        return Base64.encodeToString(key, Base64.NO_WRAP)
    }

    fun generateBridgeId(): String {
        val bytes = ByteArray(8)
        secureRandom.nextBytes(bytes)
        val hex = bytes.joinToString("") { "%02x".format(it) }
        return "pb_$hex"
    }

    fun encryptEnvelope(plainJson: String, keyBase64: String): String {
        val keyBytes = Base64.decode(keyBase64, Base64.DEFAULT)
        require(keyBytes.size == 32) { "AES-256 key must be 32 bytes" }

        val iv = ByteArray(IV_LENGTH)
        secureRandom.nextBytes(iv)

        val cipher = Cipher.getInstance(TRANSFORMATION)
        val keySpec = SecretKeySpec(keyBytes, "AES")
        val gcmSpec = GCMParameterSpec(TAG_LENGTH_BITS, iv)
        cipher.init(Cipher.ENCRYPT_MODE, keySpec, gcmSpec)

        val output = cipher.doFinal(plainJson.toByteArray(Charsets.UTF_8))
        val ctLen = output.size - TAG_LENGTH_BYTES
        val cipherText = output.copyOfRange(0, ctLen)
        val tag = output.copyOfRange(ctLen, output.size)

        val envelope = JSONObject()
        envelope.put("v", 1)
        envelope.put("iv", Base64.encodeToString(iv, Base64.NO_WRAP))
        envelope.put("ct", Base64.encodeToString(cipherText, Base64.NO_WRAP))
        envelope.put("tag", Base64.encodeToString(tag, Base64.NO_WRAP))
        return envelope.toString()
    }

    fun decryptEnvelope(envelopeJson: String, keyBase64: String): String? {
        return try {
            val keyBytes = Base64.decode(keyBase64, Base64.DEFAULT)
            if (keyBytes.size != 32) return null

            val env = JSONObject(envelopeJson)
            if (env.optInt("v", 0) != 1) return null

            val iv = Base64.decode(env.getString("iv"), Base64.DEFAULT)
            val ct = Base64.decode(env.getString("ct"), Base64.DEFAULT)
            val tag = Base64.decode(env.getString("tag"), Base64.DEFAULT)

            val combined = ByteArray(ct.size + tag.size)
            System.arraycopy(ct, 0, combined, 0, ct.size)
            System.arraycopy(tag, 0, combined, ct.size, tag.size)

            val cipher = Cipher.getInstance(TRANSFORMATION)
            val keySpec = SecretKeySpec(keyBytes, "AES")
            val gcmSpec = GCMParameterSpec(TAG_LENGTH_BITS, iv)
            cipher.init(Cipher.DECRYPT_MODE, keySpec, gcmSpec)

            val plain = cipher.doFinal(combined)
            String(plain, Charsets.UTF_8)
        } catch (_: Exception) {
            null
        }
    }
}
