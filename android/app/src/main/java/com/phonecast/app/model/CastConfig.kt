package com.phonecast.app.model

import android.media.MediaFormat

data class TransportPolicy(
    val allowP2p: Boolean = true,
    val allowServerUdp: Boolean = true,
    val allowTcp: Boolean = true,
) {
    fun hasAny(): Boolean = allowP2p || allowServerUdp || allowTcp

    fun summaryLabel(): String {
        val parts = mutableListOf<String>()
        if (allowP2p) parts.add("P2P")
        if (allowServerUdp) parts.add("服务器 UDP")
        if (allowTcp) parts.add("TCP 兜底")
        return if (parts.isEmpty()) "未开启" else parts.joinToString(" → ")
    }
}

enum class VideoFps(val value: Int, val label: String) {
    FPS_30(30, "30 fps"),
    FPS_60(60, "60 fps");

    companion object {
        fun fromValue(value: Int): VideoFps = entries.firstOrNull { it.value == value } ?: FPS_30
    }
}

enum class VideoCodec(
    val id: String,
    val mimeType: String,
    val sdpName: String,
    val label: String,
    val bitrateFactor: Float,
) {
    H264("h264", MediaFormat.MIMETYPE_VIDEO_AVC, "H264", "H.264 通用", 1.0f),
    H265("h265", MediaFormat.MIMETYPE_VIDEO_HEVC, "H265", "H.265 省流", 0.72f);

    companion object {
        fun fromId(id: String?): VideoCodec =
            entries.firstOrNull { it.id.equals(id, ignoreCase = true) } ?: H264
    }
}

enum class VideoQuality(
    val id: String,
    val label: String,
    val shortSidePx: Int,
    val maxLongSidePx: Int,
    private val maxBitrate30Bps: Int,
    private val maxBitrate60Bps: Int,
    private val minBitrateBps: Int,
) {
    SD_540P(
        id = "540p",
        label = "540p 省流",
        shortSidePx = 540,
        maxLongSidePx = 960,
        maxBitrate30Bps = 2_000_000,
        maxBitrate60Bps = 3_000_000,
        minBitrateBps = 400_000,
    ),
    HD_720P(
        id = "720p",
        label = "720p 均衡",
        shortSidePx = 720,
        maxLongSidePx = 1280,
        maxBitrate30Bps = 3_000_000,
        maxBitrate60Bps = 4_200_000,
        minBitrateBps = 500_000,
    ),
    FHD_1080P(
        id = "1080p",
        label = "1080p 超清",
        shortSidePx = 1080,
        maxLongSidePx = 1920,
        maxBitrate30Bps = 4_500_000,
        maxBitrate60Bps = 5_000_000,
        minBitrateBps = 600_000,
    );

    fun maxBitrateBps(fps: VideoFps, codec: VideoCodec): Int {
        val base = if (fps == VideoFps.FPS_60) maxBitrate60Bps else maxBitrate30Bps
        return (base * codec.bitrateFactor).toInt()
    }

    fun minBitrateBps(codec: VideoCodec): Int {
        return (minBitrateBps * codec.bitrateFactor).toInt().coerceAtLeast(250_000)
    }

    companion object {
        fun fromId(id: String?): VideoQuality {
            return entries.firstOrNull { it.id.equals(id, ignoreCase = true) } ?: HD_720P
        }
    }
}

enum class CastPhase {
    IDLE,
    STARTING,
    CONNECTING,
    STREAMING,
    RECONNECTING,
    ERROR,
}

data class CastUiState(
    val phase: CastPhase = CastPhase.IDLE,
    val isServiceRunning: Boolean = false,
    val wsConnected: Boolean = false,
    val viewerCount: Int = 0,
    val bitrateKbps: Double = 0.0,
    val rttMs: Int? = null,
    val activeTransportLabel: String = "待协商",
    val encodedWidth: Int = 0,
    val encodedHeight: Int = 0,
    val encodedFps: Int = 0,
    val activeCodec: VideoCodec = VideoCodec.H264,
    val audioActive: Boolean = false,
    val activeRoomId: String = "",
    val inviteUrl: String = "",
    val inviteExpiresAt: Long = 0,
    val activeServerUrl: String = "",
    val statusMessage: String = "待机中，等待开始共享",
    val errorMessage: String? = null,
)
