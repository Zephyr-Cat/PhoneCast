package com.phonecast.app.service

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.hardware.display.DisplayManager
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import android.view.Surface
import android.view.WindowManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import com.phonecast.app.MainActivity
import com.phonecast.app.R
import com.phonecast.app.model.CastPhase
import com.phonecast.app.model.TransportPolicy
import com.phonecast.app.model.VideoCodec
import com.phonecast.app.model.VideoFps
import com.phonecast.app.model.VideoQuality
import com.phonecast.app.network.RelayWebSocketClient
import com.phonecast.app.state.CastStateRepository
import com.phonecast.app.webrtc.WebRtcCastEngine
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

class ScreenCastService : Service() {

    private val mainHandler = Handler(Looper.getMainLooper())

    private var mediaProjection: MediaProjection? = null
    private var webrtcEngine: WebRtcCastEngine? = null
    private var webSocketClient: RelayWebSocketClient? = null
    private var displayManager: DisplayManager? = null
    private var displayListenerRegistered = false
    private var isCasting = false

    private var activeQuality: VideoQuality = VideoQuality.HD_720P
    private var activeFps: VideoFps = VideoFps.FPS_30
    private var activeCodec: VideoCodec = VideoCodec.H264
    private var activePolicy: TransportPolicy = TransportPolicy()
    private var activeWidth = 0
    private var activeHeight = 0

    private var pendingResizeRunnable: Runnable? = null

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            Log.i(TAG, "MediaProjection stopped by system/user")
            mainHandler.post {
                stopCasting(errorMessage = null)
            }
        }

        override fun onCapturedContentResize(width: Int, height: Int) {
            if (width > 0 && height > 0) {
                scheduleOrientationCheck(overrideWidth = width, overrideHeight = height)
            }
        }
    }

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) = Unit
        override fun onDisplayRemoved(displayId: Int) = Unit
        override fun onDisplayChanged(displayId: Int) {
            if (displayId == Display.DEFAULT_DISPLAY) {
                scheduleOrientationCheck()
            }
        }
    }

    private val statsTicker = object : Runnable {
        override fun run() {
            if (!isCasting) return
            webrtcEngine?.pollStats()
            mainHandler.postDelayed(this, STATS_INTERVAL_MS)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (isCasting) {
            scheduleOrientationCheck()
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopCasting(errorMessage = null)
                return START_NOT_STICKY
            }
            ACTION_ROTATE_INVITE -> {
                webSocketClient?.rotateInvite()
                return START_NOT_STICKY
            }
            ACTION_UPDATE_POLICY -> {
                if (isCasting) {
                    val policy = TransportPolicy(
                        allowP2p = intent.getBooleanExtra(EXTRA_ALLOW_P2P, true),
                        allowServerUdp = intent.getBooleanExtra(EXTRA_ALLOW_UDP, true),
                        allowTcp = intent.getBooleanExtra(EXTRA_ALLOW_TCP, true),
                    )
                    if (policy.hasAny()) {
                        activePolicy = policy
                        webSocketClient?.updatePolicy(policy)
                        Log.i(TAG, "Live transport policy updated -> ${policy.summaryLabel()}")
                    }
                }
                return START_NOT_STICKY
            }
            ACTION_START -> {
                val wantAudio = intent.getBooleanExtra(EXTRA_AUDIO_ENABLED, false)
                val hasMicPermission = ContextCompat.checkSelfPermission(
                    this,
                    Manifest.permission.RECORD_AUDIO,
                ) == PackageManager.PERMISSION_GRANTED
                val enableAudio = wantAudio && hasMicPermission && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

                // Android 14+ requires startForeground() with the matching FGS type before getMediaProjection().
                ensureNotificationChannel()
                try {
                    promoteToForeground("正在初始化 WebRTC 屏幕共享...", includeMicrophoneType = enableAudio)
                } catch (se: SecurityException) {
                    Log.e(TAG, "Failed to startForeground for MediaProjection (stale/revoked token)", se)
                    stopCasting("录屏前台服务权限已失效，请重新点击「开始共享」授权")
                    return START_NOT_STICKY
                }

                val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, Activity.RESULT_CANCELED)
                val resultData = IntentCompat.getParcelableExtra(intent, EXTRA_RESULT_DATA, Intent::class.java)
                val serverUrl = intent.getStringExtra(EXTRA_SERVER_URL).orEmpty().trim()
                val hostKey = intent.getStringExtra(EXTRA_HOST_KEY).orEmpty().trim()
                val roomId = intent.getStringExtra(EXTRA_ROOM_ID).orEmpty().trim()
                val quality = VideoQuality.fromId(intent.getStringExtra(EXTRA_QUALITY_ID))
                val fps = VideoFps.fromValue(intent.getIntExtra(EXTRA_FPS, VideoFps.FPS_30.value))
                val codec = VideoCodec.fromId(intent.getStringExtra(EXTRA_CODEC_ID))
                val policy = TransportPolicy(
                    allowP2p = intent.getBooleanExtra(EXTRA_ALLOW_P2P, true),
                    allowServerUdp = intent.getBooleanExtra(EXTRA_ALLOW_UDP, true),
                    allowTcp = intent.getBooleanExtra(EXTRA_ALLOW_TCP, true),
                ).let { if (it.hasAny()) it else TransportPolicy() }

                if (resultCode != Activity.RESULT_OK || resultData == null) {
                    stopCasting("未获得录屏授权，无法开始共享")
                    return START_NOT_STICKY
                }
                if (serverUrl.isEmpty() || roomId.isEmpty() || hostKey.isEmpty()) {
                    stopCasting("请填写节点地址、房间号和开房密钥")
                    return START_NOT_STICKY
                }

                startCasting(resultCode, resultData, serverUrl, roomId, hostKey, quality, fps, codec, enableAudio, policy)
                return START_NOT_STICKY
            }
            else -> {
                stopSelf()
                return START_NOT_STICKY
            }
        }
    }

    private fun startCasting(
        resultCode: Int,
        resultData: Intent,
        serverUrl: String,
        roomId: String,
        hostKey: String,
        quality: VideoQuality,
        fps: VideoFps,
        codec: VideoCodec,
        enableAudio: Boolean,
        policy: TransportPolicy,
    ) {
        releaseResourcesOnly()

        activeQuality = quality
        activeFps = fps
        activeCodec = codec
        activePolicy = policy

        val (targetWidth, targetHeight, densityDpi) = computeCaptureSpec(quality)
        activeWidth = targetWidth
        activeHeight = targetHeight

        CastStateRepository.update {
            it.copy(
                phase = CastPhase.CONNECTING,
                isServiceRunning = true,
                wsConnected = false,
                viewerCount = 0,
                bitrateKbps = 0.0,
                rttMs = null,
                activeTransportLabel = "连接中",
                encodedWidth = targetWidth,
                encodedHeight = targetHeight,
                encodedFps = fps.value,
                activeCodec = codec,
                audioActive = enableAudio,
                activeRoomId = roomId,
                activeServerUrl = serverUrl,
                statusMessage = "正在连接信令节点...",
                errorMessage = null,
            )
        }

        val projectionManager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        val projection = try {
            projectionManager.getMediaProjection(resultCode, resultData)
        } catch (e: Exception) {
            Log.e(TAG, "getMediaProjection failed", e)
            stopCasting("获取 MediaProjection 失败：${e.message}")
            return
        }

        if (projection == null) {
            stopCasting("系统拒绝了录屏令牌，请重新授权")
            return
        }

        // Android 14+ requires registering a callback before createVirtualDisplay().
        projection.registerCallback(projectionCallback, mainHandler)
        mediaProjection = projection
        isCasting = true

        val dm = getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
        displayManager = dm
        dm.registerDisplayListener(displayListener, mainHandler)
        displayListenerRegistered = true

        lateinit var wsClient: RelayWebSocketClient

        val engine = WebRtcCastEngine(
            context = this,
            mediaProjection = projection,
            initialWidth = targetWidth,
            initialHeight = targetHeight,
            initialDensityDpi = densityDpi,
            quality = quality,
            fps = fps,
            preferredCodec = codec,
            requestAudio = enableAudio,
            onSendOffer = { viewerId, sessionId, sdp ->
                wsClient.sendRtcOffer(viewerId, sessionId, sdp)
            },
            onSendIce = { viewerId, sessionId, sdpMid, sdpMLineIndex, candidate ->
                wsClient.sendRtcIce(viewerId, sessionId, sdpMid, sdpMLineIndex, candidate)
            },
            onStatsUpdated = { snapshot ->
                mainHandler.post {
                    if (!isCasting) return@post
                    CastStateRepository.update {
                        it.copy(
                            bitrateKbps = snapshot.bitrateKbps,
                            rttMs = snapshot.rttMs,
                            activeTransportLabel = snapshot.activeTransportLabel,
                        )
                    }
                }
            },
            onError = { err ->
                mainHandler.post {
                    stopCasting(err)
                }
            },
        )
        webrtcEngine = engine

        if (!engine.start()) {
            return
        }

        val actualAudio = engine.isAudioActive
        CastStateRepository.update { it.copy(audioActive = actualAudio) }

        wsClient = RelayWebSocketClient(
            rawNodeUrl = serverUrl,
            roomId = roomId,
            hostKey = hostKey,
            initialPolicy = policy,
            onConnected = { inviteUrl, expiresAt ->
                mainHandler.post {
                    if (!isCasting) return@post
                    CastStateRepository.update {
                        it.copy(
                            phase = CastPhase.STREAMING,
                            wsConnected = true,
                            inviteUrl = inviteUrl,
                            inviteExpiresAt = expiresAt,
                            activeTransportLabel = if (it.viewerCount > 0) it.activeTransportLabel else "等待观众",
                            statusMessage = "在线待命 · 房间 $roomId",
                            errorMessage = null,
                        )
                    }
                    updateNotification("房间 $roomId · 等待观众连接")
                }
            },
            onRoomStatus = { _, viewers ->
                mainHandler.post {
                    if (!isCasting) return@post
                    CastStateRepository.update {
                        it.copy(
                            viewerCount = viewers,
                            activeTransportLabel = if (viewers == 0) "等待观众" else it.activeTransportLabel,
                            statusMessage = if (it.wsConnected) {
                                if (viewers > 0) "正在推流 · 房间 $roomId · $viewers 人观看"
                                else "在线待命 · 房间 $roomId · 等待观众加入"
                            } else {
                                it.statusMessage
                            },
                        )
                    }
                    updateNotification("房间 $roomId · $viewers 人正在观看")
                }
            },
            onViewerJoin = { viewerId, sessionId, effectivePolicy, iceConfig ->
                engine.handleViewerJoin(viewerId, sessionId, effectivePolicy, iceConfig)
            },
            onViewerLeave = { viewerId ->
                engine.handleViewerLeave(viewerId)
            },
            onRtcAnswer = { viewerId, sessionId, sdp ->
                engine.handleRtcAnswer(viewerId, sessionId, sdp)
            },
            onRtcIce = { viewerId, sessionId, sdpMid, sdpMLineIndex, candidate ->
                engine.handleRtcIce(viewerId, sessionId, sdpMid, sdpMLineIndex, candidate)
            },
            onReconnecting = { attempt, delayMs, reason ->
                mainHandler.post {
                    if (!isCasting) return@post
                    engine.closeAllPeers()
                    val sec = max(1L, delayMs / 1000L)
                    CastStateRepository.update {
                        it.copy(
                            phase = CastPhase.RECONNECTING,
                            wsConnected = false,
                            bitrateKbps = 0.0,
                            rttMs = null,
                            activeTransportLabel = "重连中",
                            statusMessage = "信令中断，第 $attempt 次重连中 (${sec}s)...",
                            errorMessage = reason,
                        )
                    }
                    updateNotification("连接中断，正在重连房间 $roomId...")
                }
            },
            onFatalError = { err ->
                mainHandler.post {
                    stopCasting(err)
                }
            },
        )
        wsClient.setStreamMeta(codec.id, fps.value, actualAudio, targetWidth, targetHeight)
        webSocketClient = wsClient
        wsClient.connect()

        mainHandler.removeCallbacks(statsTicker)
        mainHandler.postDelayed(statsTicker, STATS_INTERVAL_MS)
    }

    private fun scheduleOrientationCheck(overrideWidth: Int? = null, overrideHeight: Int? = null) {
        if (!isCasting) return
        pendingResizeRunnable?.let { mainHandler.removeCallbacks(it) }
        val task = Runnable {
            if (!isCasting) return@Runnable
            val (newW, newH, newDpi) = computeCaptureSpec(activeQuality, overrideWidth, overrideHeight)
            if (newW == activeWidth && newH == activeHeight) return@Runnable

            activeWidth = newW
            activeHeight = newH
            webrtcEngine?.updateCaptureSize(newW, newH, newDpi)
            webSocketClient?.setStreamMeta(
                activeCodec.id,
                activeFps.value,
                webrtcEngine?.isAudioActive == true,
                newW,
                newH,
            )
            CastStateRepository.update {
                it.copy(encodedWidth = newW, encodedHeight = newH)
            }
        }
        pendingResizeRunnable = task
        mainHandler.postDelayed(task, ORIENTATION_DEBOUNCE_MS)
    }

    private fun computeCaptureSpec(
        quality: VideoQuality,
        overrideWidth: Int? = null,
        overrideHeight: Int? = null,
    ): Triple<Int, Int, Int> {
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val dm = getSystemService(Context.DISPLAY_SERVICE) as DisplayManager
        val defaultDisplay = dm.getDisplay(Display.DEFAULT_DISPLAY)
        val densityDpi = resources.configuration.densityDpi.coerceAtLeast(160)

        val rawW: Int
        val rawH: Int

        if (overrideWidth != null && overrideHeight != null && overrideWidth > 0 && overrideHeight > 0) {
            rawW = overrideWidth
            rawH = overrideHeight
        } else {
            val baseW: Int
            val baseH: Int
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val bounds = wm.maximumWindowMetrics.bounds
                baseW = bounds.width().coerceAtLeast(320)
                baseH = bounds.height().coerceAtLeast(320)
            } else {
                val metrics = DisplayMetrics()
                @Suppress("DEPRECATION")
                wm.defaultDisplay.getRealMetrics(metrics)
                baseW = metrics.widthPixels.coerceAtLeast(320)
                baseH = metrics.heightPixels.coerceAtLeast(320)
            }

            val rotation = defaultDisplay?.rotation ?: Surface.ROTATION_0
            val isLandscape = rotation == Surface.ROTATION_90 || rotation == Surface.ROTATION_270
            val shortPx = min(baseW, baseH)
            val longPx = max(baseW, baseH)
            if (isLandscape) {
                rawW = longPx
                rawH = shortPx
            } else {
                rawW = shortPx
                rawH = longPx
            }
        }

        val shortSide = min(rawW, rawH)
        val longSide = max(rawW, rawH)
        val scale = min(
            1.0f,
            min(
                quality.shortSidePx.toFloat() / shortSide.toFloat(),
                quality.maxLongSidePx.toFloat() / longSide.toFloat(),
            ),
        )

        val alignedWidth = alignTo16((rawW * scale).roundToInt()).coerceAtLeast(256)
        val alignedHeight = alignTo16((rawH * scale).roundToInt()).coerceAtLeast(256)

        return Triple(alignedWidth, alignedHeight, densityDpi)
    }

    private fun alignTo16(value: Int): Int = ((value + 8) / 16) * 16

    private fun releaseResourcesOnly() {
        isCasting = false
        mainHandler.removeCallbacks(statsTicker)
        pendingResizeRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingResizeRunnable = null

        if (displayListenerRegistered) {
            try {
                displayManager?.unregisterDisplayListener(displayListener)
            } catch (_: Exception) {
            }
            displayListenerRegistered = false
        }
        displayManager = null

        webSocketClient?.close()
        webSocketClient = null

        webrtcEngine?.dispose()
        webrtcEngine = null

        mediaProjection?.let { projection ->
            try {
                projection.unregisterCallback(projectionCallback)
            } catch (_: Exception) {
            }
            try {
                projection.stop()
            } catch (_: Exception) {
            }
        }
        mediaProjection = null
        activeWidth = 0
        activeHeight = 0
    }

    private fun stopCasting(errorMessage: String?) {
        releaseResourcesOnly()
        CastStateRepository.resetToIdle(errorMessage)
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        releaseResourcesOnly()
        if (CastStateRepository.state.value.isServiceRunning) {
            CastStateRepository.resetToIdle(null)
        }
        super.onDestroy()
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                getString(R.string.notification_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = getString(R.string.notification_channel_description)
                setShowBadge(false)
            }
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(channel)
        }
    }

    private fun promoteToForeground(contentText: String, includeMicrophoneType: Boolean) {
        val notification = buildNotification(contentText)
        val fgType = when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && includeMicrophoneType ->
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ->
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            else -> 0
        }
        ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, fgType)
    }

    private fun updateNotification(contentText: String) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIFICATION_ID, buildNotification(contentText))
    }

    private fun buildNotification(contentText: String): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openPendingIntent = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val stopIntent = Intent(this, ScreenCastService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPendingIntent = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_notification_cast)
            .setContentTitle("PhoneCast 正在共享屏幕")
            .setContentText(contentText)
            .setOngoing(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setContentIntent(openPendingIntent)
            .addAction(0, "停止共享", stopPendingIntent)
            .build()
    }

    companion object {
        private const val TAG = "ScreenCastService"
        private const val CHANNEL_ID = "phone_cast_media_projection"
        private const val NOTIFICATION_ID = 1001

        private const val ORIENTATION_DEBOUNCE_MS = 220L
        private const val STATS_INTERVAL_MS = 1000L

        const val ACTION_START = "com.phonecast.app.action.START_CAST"
        const val ACTION_STOP = "com.phonecast.app.action.STOP_CAST"
        const val ACTION_ROTATE_INVITE = "com.phonecast.app.action.ROTATE_INVITE"
        private const val EXTRA_HOST_KEY = "extra_host_key"
        const val ACTION_UPDATE_POLICY = "com.phonecast.app.action.UPDATE_POLICY"

        const val EXTRA_RESULT_CODE = "extra_result_code"
        const val EXTRA_RESULT_DATA = "extra_result_data"
        const val EXTRA_SERVER_URL = "extra_server_url"
        const val EXTRA_ROOM_ID = "extra_room_id"
        const val EXTRA_QUALITY_ID = "extra_quality_id"
        const val EXTRA_FPS = "extra_fps"
        const val EXTRA_CODEC_ID = "extra_codec_id"
        const val EXTRA_AUDIO_ENABLED = "extra_audio_enabled"
        const val EXTRA_ALLOW_P2P = "extra_allow_p2p"
        const val EXTRA_ALLOW_UDP = "extra_allow_udp"
        const val EXTRA_ALLOW_TCP = "extra_allow_tcp"

        fun createStartIntent(
            context: Context,
            resultCode: Int,
            resultData: Intent,
            serverUrl: String,
            roomId: String,
            hostKey: String,
            quality: VideoQuality,
            fps: VideoFps,
            codec: VideoCodec,
            audioEnabled: Boolean,
            policy: TransportPolicy,
        ): Intent {
            return Intent(context, ScreenCastService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_RESULT_CODE, resultCode)
                putExtra(EXTRA_RESULT_DATA, resultData)
                putExtra(EXTRA_SERVER_URL, serverUrl)
                putExtra(EXTRA_ROOM_ID, roomId)
                putExtra(EXTRA_HOST_KEY, hostKey)
                putExtra(EXTRA_QUALITY_ID, quality.id)
                putExtra(EXTRA_FPS, fps.value)
                putExtra(EXTRA_CODEC_ID, codec.id)
                putExtra(EXTRA_AUDIO_ENABLED, audioEnabled)
                putExtra(EXTRA_ALLOW_P2P, policy.allowP2p)
                putExtra(EXTRA_ALLOW_UDP, policy.allowServerUdp)
                putExtra(EXTRA_ALLOW_TCP, policy.allowTcp)
            }
        }

        fun createUpdatePolicyIntent(context: Context, policy: TransportPolicy): Intent {
            return Intent(context, ScreenCastService::class.java).apply {
                action = ACTION_UPDATE_POLICY
                putExtra(EXTRA_ALLOW_P2P, policy.allowP2p)
                putExtra(EXTRA_ALLOW_UDP, policy.allowServerUdp)
                putExtra(EXTRA_ALLOW_TCP, policy.allowTcp)
            }
        }

        fun createStopIntent(context: Context): Intent {
            return Intent(context, ScreenCastService::class.java).apply {
                action = ACTION_STOP
            }
        }
    }
}
