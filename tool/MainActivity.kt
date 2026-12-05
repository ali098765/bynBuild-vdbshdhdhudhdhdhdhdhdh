package com.example.alad_pro

import android.app.Activity
import android.content.pm.ServiceInfo
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.media.MediaRecorder
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodCall
import java.io.ByteArrayOutputStream
import com.google.mlkit.common.model.DownloadConditions
import com.google.mlkit.nl.translate.TranslateLanguage
import com.google.mlkit.nl.translate.Translation
import com.google.mlkit.nl.translate.Translator
import com.google.mlkit.nl.translate.TranslatorOptions
import kotlin.concurrent.thread

class MainActivity : FlutterActivity() {
    private val methodName = "alad.pro/system_audio"
    private val eventName = "alad.pro/system_audio_events"
    private var offlineTranslator: Translator? = null
    private val requestCode = 7741
    private var pendingStart: MethodChannel.Result? = null
    private var captureSource: String = "system"
    private var projection: MediaProjection? = null
    private var recorder: AudioRecord? = null
    private var captureThread: Thread? = null
    private var eventSink: EventChannel.EventSink? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    @Volatile private var capturing = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, methodName).setMethodCallHandler { call, result ->
            when (call.method) {
                "startCapture" -> startCapture(call.argument<String>("source") ?: "system", result)
                "stopCapture" -> { stopCapture(); result.success(null) }
                "hasOverlayPermission" -> result.success(Build.VERSION.SDK_INT < Build.VERSION_CODES.M || android.provider.Settings.canDrawOverlays(this))
                "requestOverlayPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !android.provider.Settings.canDrawOverlays(this)) {
                        startActivity(Intent(android.provider.Settings.ACTION_MANAGE_OVERLAY_PERMISSION, android.net.Uri.parse("package:$packageName")))
                    }
                    result.success(null)
                }
                "showOverlay" -> { sendOverlay(TranslationOverlayService.ACTION_SHOW, call); result.success(null) }
                "updateOverlay" -> { sendOverlay(TranslationOverlayService.ACTION_UPDATE, call); result.success(null) }
                "hideOverlay" -> { sendOverlay(TranslationOverlayService.ACTION_HIDE, null); result.success(null) }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "alad.pro/offline_translation").setMethodCallHandler { call, result ->
            when (call.method) {
                "prepareOfflineTranslation" -> prepareOfflineTranslation(result)
                "translateOfflineText" -> translateOfflineText(call.argument<String>("text") ?: "", result)
                else -> result.notImplemented()
            }
        }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, eventName).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) { eventSink = events }
            override fun onCancel(arguments: Any?) { eventSink = null }
        })
    }

    private fun getArabicTranslator(): Translator {
        val existing = offlineTranslator
        if (existing != null) return existing
        val options = TranslatorOptions.Builder()
            .setSourceLanguage(TranslateLanguage.ENGLISH)
            .setTargetLanguage(TranslateLanguage.ARABIC)
            .build()
        return Translation.getClient(options).also { offlineTranslator = it }
    }

    private fun prepareOfflineTranslation(result: MethodChannel.Result) {
        try {
            getArabicTranslator().downloadModelIfNeeded(DownloadConditions.Builder().build())
                .addOnSuccessListener { result.success(true) }
                .addOnFailureListener { error -> result.error("OFFLINE_MODEL_DOWNLOAD", error.message, null) }
        } catch (e: Exception) {
            result.error("OFFLINE_TRANSLATION_INIT", e.message, null)
        }
    }

    private fun translateOfflineText(text: String, result: MethodChannel.Result) {
        if (text.isBlank()) { result.success(""); return }
        try {
            getArabicTranslator().translate(text)
                .addOnSuccessListener { translated -> result.success(translated) }
                .addOnFailureListener { error -> result.error("OFFLINE_TRANSLATION_FAILED", error.message, null) }
        } catch (e: Exception) {
            result.error("OFFLINE_TRANSLATION_FAILED", e.message, null)
        }
    }

    private fun sendOverlay(action: String, call: MethodCall?) {
        val intent = Intent(this, TranslationOverlayService::class.java).apply {
            this.action = action
            call?.argument<String>("text")?.let { putExtra(TranslationOverlayService.EXTRA_TEXT, it) }
            call?.argument<String>("stats")?.let { putExtra(TranslationOverlayService.EXTRA_STATS, it) }
            call?.argument<Number>("fontSize")?.toFloat()?.let { putExtra(TranslationOverlayService.EXTRA_FONT_SIZE, it) }
            call?.argument<Number>("opacity")?.toFloat()?.let { putExtra(TranslationOverlayService.EXTRA_OPACITY, it) }
            call?.argument<Number>("width")?.toInt()?.let { putExtra(TranslationOverlayService.EXTRA_WIDTH, it) }
            call?.argument<Boolean>("showStats")?.let { putExtra(TranslationOverlayService.EXTRA_SHOW_STATS, it) }
        }
        try { startService(intent) } catch (_: Exception) {}
    }

    private fun startCapture(source: String, result: MethodChannel.Result) {
        if (source == "system" && Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            result.error("UNSUPPORTED", "التقاط صوت التطبيقات يحتاج Android 10 أو أحدث.", null)
            return
        }
        if (capturing) { result.success(true); return }
        captureSource = source
        pendingStart = result
        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), 7742)
            return
        }
        if (captureSource == "microphone") {
            try {
                startCaptureForegroundService()
                beginRecording()
                pendingStart = null
                result.success(true)
            } catch (e: Exception) {
                stopCapture()
                pendingStart = null
                result.error("MIC_CAPTURE_FAILED", e.message, null)
            }
        } else {
            launchProjectionConsent()
        }
    }

    private fun startCaptureForegroundService() {
        val serviceIntent = Intent(this, ProjectionForegroundService::class.java).putExtra("mode", captureSource)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(serviceIntent) else startService(serviceIntent)
    }

    private fun launchProjectionConsent() {
        val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        @Suppress("DEPRECATION")
        startActivityForResult(manager.createScreenCaptureIntent(), requestCode)
    }

    @Deprecated("Deprecated in Android API, retained for FlutterActivity compatibility")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != this.requestCode) return
        val result = pendingStart
        pendingStart = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            result?.success(false)
            return
        }
        try {
            // Android 14+ requires the mediaProjection foreground service to be
            // running before getMediaProjection() is called.
            startCaptureForegroundService()
            mainHandler.postDelayed({
                try {
                    val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
                    projection = manager.getMediaProjection(resultCode, data)
                    beginRecording()
                    result?.success(true)
                } catch (e: Exception) {
                    stopCapture()
                    result?.error("CAPTURE_FAILED", e.message, null)
                }
            }, 350)
        } catch (e: Exception) {
            stopCapture()
            result?.error("CAPTURE_FAILED", e.message, null)
        }
    }

    @Deprecated("Deprecated in Android API, retained for FlutterActivity compatibility")
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 7742) {
            if (grantResults.isNotEmpty() && grantResults[0] == android.content.pm.PackageManager.PERMISSION_GRANTED) {
                if (captureSource == "microphone") {
                    try {
                        startCaptureForegroundService()
                        beginRecording()
                        pendingStart?.success(true)
                    } catch (e: Exception) {
                        pendingStart?.error("MIC_CAPTURE_FAILED", e.message, null)
                    }
                    pendingStart = null
                } else {
                    launchProjectionConsent()
                }
            } else {
                pendingStart?.error("PERMISSION_DENIED", "أندرويد يتطلب إذن الصوت للمصدر المحدد. تحقق من السماح بالوصول إلى الصوت.", null)
                pendingStart = null
            }
        }
    }

    private fun beginRecording() {
        val playbackConfig = if (captureSource == "system") {
            val mediaProjection = projection ?: throw IllegalStateException("موافقة التقاط صوت النظام غير متوفرة")
            AudioPlaybackCaptureConfiguration.Builder(mediaProjection)
                .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                .addMatchingUsage(AudioAttributes.USAGE_GAME)
                .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                .build()
        } else null
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(16000)
            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .build()
        val minBuffer = AudioRecord.getMinBufferSize(16000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val bufferSize = maxOf(minBuffer, 8192)
        val builder = AudioRecord.Builder()
            .setAudioFormat(format)
            .setBufferSizeInBytes(bufferSize)
        if (captureSource == "system") {
            builder.setAudioPlaybackCaptureConfig(playbackConfig!!)
        } else {
            builder.setAudioSource(MediaRecorder.AudioSource.MIC)
        }
        val audioRecord = builder.build()
        if (audioRecord.state != AudioRecord.STATE_INITIALIZED) {
            audioRecord.release()
            throw IllegalStateException("تعذر تهيئة مسجل صوت النظام")
        }
        recorder = audioRecord
        capturing = true
        audioRecord.startRecording()
        captureThread = thread(name = "ALAD-System-Audio") {
            val readBuffer = ByteArray(4096)
            val chunk = ByteArrayOutputStream()
            val chunkBytes = 16000 * 2 * 5
            while (capturing) {
                val count = audioRecord.read(readBuffer, 0, readBuffer.size)
                if (count > 0) {
                    chunk.write(readBuffer, 0, count)
                    if (chunk.size() >= chunkBytes) {
                        val bytes = chunk.toByteArray()
                        chunk.reset()
                        mainHandler.post { eventSink?.success(bytes) }
                    }
                } else if (count < 0) {
                    mainHandler.post { eventSink?.error("READ_ERROR", "تعذر قراءة صوت النظام: $count", null) }
                    break
                }
            }
        }
    }

    private fun stopCapture() {
        capturing = false
        try { recorder?.stop() } catch (_: Exception) {}
        try { recorder?.release() } catch (_: Exception) {}
        recorder = null
        try { projection?.stop() } catch (_: Exception) {}
        projection = null
        captureThread = null
        try {
            stopService(Intent(this, ProjectionForegroundService::class.java))
        } catch (_: Exception) {}
    }

    override fun onDestroy() {
        stopCapture()
        offlineTranslator?.close()
        offlineTranslator = null
        super.onDestroy()
    }
}
