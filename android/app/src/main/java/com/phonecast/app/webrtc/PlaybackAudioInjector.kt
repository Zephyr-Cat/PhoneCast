package com.phonecast.app.webrtc

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.os.Build
import android.os.SystemClock
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import org.webrtc.audio.JavaAudioDeviceModule
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Captures system playback audio (Android 10+) via MediaProjection and feeds
 * 48 kHz stereo PCM into WebRTC's JavaAudioDeviceModule without opening the mic.
 */
@RequiresApi(Build.VERSION_CODES.Q)
class PlaybackAudioInjector(
    private val context: Context,
    private val mediaProjection: MediaProjection,
) : JavaAudioDeviceModule.AudioBufferCallback {

    private val running = AtomicBoolean(false)
    private val lock = Any()

    @Volatile
    private var audioRecord: AudioRecord? = null

    private var tempStereoBuf = ByteArray(0)

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running.get()) return true
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            Log.w(TAG, "RECORD_AUDIO permission not granted; internal audio disabled")
            return false
        }

        return try {
            val captureConfig = AudioPlaybackCaptureConfiguration.Builder(mediaProjection)
                .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                .addMatchingUsage(AudioAttributes.USAGE_GAME)
                .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                .build()

            val audioFormat = AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(SAMPLE_RATE)
                .setChannelMask(AudioFormat.CHANNEL_IN_STEREO)
                .build()

            val minBufBytes = AudioRecord.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_STEREO,
                AudioFormat.ENCODING_PCM_16BIT,
            )
            if (minBufBytes <= 0) {
                throw IllegalStateException("Unsupported 48kHz stereo AudioPlaybackCapture (code=$minBufBytes)")
            }

            // 10 ms stereo 16-bit PCM @ 48 kHz = 1920 bytes
            val record = AudioRecord.Builder()
                .setAudioPlaybackCaptureConfig(captureConfig)
                .setAudioFormat(audioFormat)
                .setBufferSizeInBytes(maxOf(minBufBytes * 2, FRAME_10MS_STEREO_BYTES * 8))
                .build()

            if (record.state != AudioRecord.STATE_INITIALIZED) {
                record.release()
                throw IllegalStateException("AudioRecord failed to initialize")
            }

            record.startRecording()
            synchronized(lock) {
                audioRecord = record
            }
            running.set(true)
            Log.i(TAG, "Internal playback audio capture started (48kHz stereo -> WebRTC Opus)")
            true
        } catch (e: Exception) {
            Log.w(TAG, "Failed to start PlaybackAudioInjector: ${e.message}", e)
            stop()
            false
        }
    }

    override fun onBuffer(
        buffer: ByteBuffer,
        audioFormat: Int,
        channelCount: Int,
        sampleRate: Int,
        bytesRead: Int,
        captureTimeNs: Long,
    ): Long {
        val capacity = buffer.capacity()
        val record = audioRecord
        if (!running.get() || record == null || capacity <= 0) {
            zeroBuffer(buffer)
            SystemClock.sleep(10L)
            return System.nanoTime()
        }

        try {
            if (channelCount == 2 && sampleRate == SAMPLE_RATE) {
                buffer.clear()
                var total = 0
                while (total < capacity && running.get()) {
                    val read = record.read(buffer, capacity - total, AudioRecord.READ_BLOCKING)
                    if (read <= 0) {
                        zeroBuffer(buffer)
                        SystemClock.sleep(10L)
                        return System.nanoTime()
                    }
                    total += read
                    buffer.position(total)
                }
                buffer.rewind()
                return System.nanoTime()
            }

            // Downmix stereo 10 ms frame when WebRTC requests mono or another rate.
            val stereoBytesNeeded = if (channelCount == 1) capacity * 2 else capacity
            if (tempStereoBuf.size < stereoBytesNeeded) {
                tempStereoBuf = ByteArray(stereoBytesNeeded)
            }
            var total = 0
            while (total < stereoBytesNeeded && running.get()) {
                val read = record.read(
                    tempStereoBuf,
                    total,
                    stereoBytesNeeded - total,
                    AudioRecord.READ_BLOCKING,
                )
                if (read <= 0) {
                    zeroBuffer(buffer)
                    SystemClock.sleep(10L)
                    return System.nanoTime()
                }
                total += read
            }

            buffer.clear()
            if (channelCount == 1) {
                val samples = capacity / 2
                var i = 0
                while (i < samples) {
                    val idx = i * 4
                    val left = (tempStereoBuf[idx].toInt() and 0xFF) or (tempStereoBuf[idx + 1].toInt() shl 8)
                    val right = (tempStereoBuf[idx + 2].toInt() and 0xFF) or (tempStereoBuf[idx + 3].toInt() shl 8)
                    val mixed = (left + right) / 2
                    buffer.put((mixed and 0xFF).toByte())
                    buffer.put(((mixed shr 8) and 0xFF).toByte())
                    i++
                }
            } else {
                buffer.put(tempStereoBuf, 0, minOf(capacity, stereoBytesNeeded))
            }
            buffer.rewind()
        } catch (e: Exception) {
            if (running.get()) {
                Log.w(TAG, "AudioPlaybackCapture read exception: ${e.message}")
            }
            zeroBuffer(buffer)
            SystemClock.sleep(10L)
        }

        return System.nanoTime()
    }

    private fun zeroBuffer(buffer: ByteBuffer) {
        buffer.clear()
        val cap = buffer.capacity()
        for (i in 0 until cap) {
            buffer.put(0)
        }
        buffer.rewind()
    }

    fun stop() {
        running.set(false)
        val rec: AudioRecord?
        synchronized(lock) {
            rec = audioRecord
            audioRecord = null
        }
        if (rec != null) {
            try {
                rec.stop()
            } catch (_: Exception) {
            }
            try {
                rec.release()
            } catch (_: Exception) {
            }
        }
    }

    companion object {
        private const val TAG = "PlaybackAudioInjector"
        private const val SAMPLE_RATE = 48_000
        private const val FRAME_10MS_STEREO_BYTES = 480 * 2 * 2
    }
}
