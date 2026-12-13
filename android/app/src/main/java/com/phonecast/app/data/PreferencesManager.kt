package com.phonecast.app.data

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import com.phonecast.app.model.TransportPolicy
import com.phonecast.app.model.VideoCodec
import com.phonecast.app.model.VideoFps
import com.phonecast.app.model.VideoQuality

class PreferencesManager(context: Context) {

    private val prefs: SharedPreferences =
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    var serverUrl: String
        get() = prefs.getString(KEY_SERVER_URL, DEFAULT_SERVER_URL).orEmpty().ifBlank { DEFAULT_SERVER_URL }
        set(value) {
            prefs.edit().putString(KEY_SERVER_URL, value.trim()).apply()
        }

    var roomId: String
        get() = prefs.getString(KEY_ROOM_ID, DEFAULT_ROOM_ID).orEmpty().ifBlank { DEFAULT_ROOM_ID }
        set(value) {
            prefs.edit().putString(KEY_ROOM_ID, value.trim()).apply()
        }

    var videoQuality: VideoQuality
        get() = VideoQuality.fromId(prefs.getString(KEY_QUALITY_ID, VideoQuality.HD_720P.id))
        set(value) {
            prefs.edit().putString(KEY_QUALITY_ID, value.id).apply()
        }

    var videoFps: VideoFps
        get() = VideoFps.fromValue(prefs.getInt(KEY_FPS, VideoFps.FPS_30.value))
        set(value) {
            prefs.edit().putInt(KEY_FPS, value.value).apply()
        }

    var videoCodec: VideoCodec
        get() = VideoCodec.fromId(prefs.getString(KEY_CODEC_ID, VideoCodec.H264.id))
        set(value) {
            prefs.edit().putString(KEY_CODEC_ID, value.id).apply()
        }

    var audioEnabled: Boolean
        get() = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            prefs.getBoolean(KEY_AUDIO_ENABLED, true)
        } else {
            false
        }
        set(value) {
            prefs.edit().putBoolean(KEY_AUDIO_ENABLED, value).apply()
        }

    var transportPolicy: TransportPolicy
        get() {
            val p2p = prefs.getBoolean(KEY_ALLOW_P2P, true)
            val udp = prefs.getBoolean(KEY_ALLOW_UDP, true)
            val tcp = prefs.getBoolean(KEY_ALLOW_TCP, true)
            val candidate = TransportPolicy(p2p, udp, tcp)
            return if (candidate.hasAny()) candidate else TransportPolicy()
        }
        set(value) {
            prefs.edit()
                .putBoolean(KEY_ALLOW_P2P, value.allowP2p)
                .putBoolean(KEY_ALLOW_UDP, value.allowServerUdp)
                .putBoolean(KEY_ALLOW_TCP, value.allowTcp)
                .apply()
        }

    companion object {
        private const val PREFS_NAME = "phone_cast_prefs"
        private const val KEY_SERVER_URL = "server_url"
        private const val KEY_ROOM_ID = "room_id"
        private const val KEY_QUALITY_ID = "quality_id"
        private const val KEY_FPS = "fps"
        private const val KEY_CODEC_ID = "codec_id"
        private const val KEY_AUDIO_ENABLED = "audio_enabled"
        private const val KEY_ALLOW_P2P = "allow_p2p"
        private const val KEY_ALLOW_UDP = "allow_server_udp"
        private const val KEY_ALLOW_TCP = "allow_tcp"

        const val DEFAULT_SERVER_URL = "wss://cast.example.com/ws"
        const val DEFAULT_ROOM_ID = "room1"
    }
}
