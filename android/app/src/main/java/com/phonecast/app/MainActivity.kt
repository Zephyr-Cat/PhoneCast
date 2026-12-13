package com.phonecast.app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import com.phonecast.app.data.PreferencesManager
import com.phonecast.app.model.TransportPolicy
import com.phonecast.app.model.VideoCodec
import com.phonecast.app.model.VideoFps
import com.phonecast.app.model.VideoQuality
import com.phonecast.app.network.RelayWebSocketClient
import com.phonecast.app.service.ScreenCastService
import com.phonecast.app.state.CastStateRepository
import com.phonecast.app.ui.PhoneCastScreen
import com.phonecast.app.ui.theme.PhoneCastTheme
import com.phonecast.app.webrtc.WebRtcCastEngine
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {

    private lateinit var prefs: PreferencesManager
    private lateinit var snackbarHostState: SnackbarHostState

    private var pendingServerUrl: String = ""
    private var pendingHostKey = ""
    private var pendingRoomId: String = ""
    private var pendingQuality: VideoQuality = VideoQuality.HD_720P
    private var pendingFps: VideoFps = VideoFps.FPS_30
    private var pendingCodec: VideoCodec = VideoCodec.H264
    private var pendingAudioEnabled: Boolean = true
    private var pendingPolicy: TransportPolicy = TransportPolicy()

    private val permissionsLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { results ->
        if (pendingAudioEnabled && results[Manifest.permission.RECORD_AUDIO] == false) {
            showMessage("未授予音频权限，本次将仅共享画面")
        }
        launchScreenCaptureConsent()
    }

    private val screenCaptureLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val data = result.data
        if (pendingHostKey.isBlank()) {
            showMessage("请重新输入开房密钥并授权")
            return@registerForActivityResult
        }
        if (result.resultCode == Activity.RESULT_OK && data != null) {
            val startIntent = ScreenCastService.createStartIntent(
                context = this,
                resultCode = result.resultCode,
                resultData = data,
                serverUrl = pendingServerUrl.ifBlank { prefs.serverUrl },
                hostKey = pendingHostKey,
                roomId = pendingRoomId.ifBlank { prefs.roomId },
                quality = pendingQuality,
                fps = pendingFps,
                codec = pendingCodec,
                audioEnabled = pendingAudioEnabled,
                policy = pendingPolicy,
            )
            ContextCompat.startForegroundService(this, startIntent)
        } else {
            showMessage("已取消屏幕录制授权")
        }
        pendingHostKey = ""
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        prefs = PreferencesManager(this)
        lifecycleScope.launch(Dispatchers.IO) {
            try {
                WebRtcCastEngine.ensureFactoryInitialized(applicationContext)
            } catch (_: Throwable) {
                // ScreenCastService will retry initialization.
            }
        }
        pendingQuality = prefs.videoQuality
        pendingFps = prefs.videoFps
        pendingCodec = prefs.videoCodec
        pendingAudioEnabled = prefs.audioEnabled
        pendingPolicy = prefs.transportPolicy

        setContent {
            PhoneCastTheme {
                val uiState by CastStateRepository.state.collectAsStateWithLifecycle()
                val hostState = remember { SnackbarHostState() }
                snackbarHostState = hostState

                var serverUrl by remember { mutableStateOf(prefs.serverUrl) }
                var hostKey by remember(serverUrl) { mutableStateOf("") }
                var roomId by remember { mutableStateOf(prefs.roomId) }
                var selectedQuality by remember { mutableStateOf(prefs.videoQuality) }
                var selectedFps by remember { mutableStateOf(prefs.videoFps) }
                var selectedCodec by remember { mutableStateOf(prefs.videoCodec) }
                var audioEnabled by remember { mutableStateOf(prefs.audioEnabled) }
                var transportPolicy by remember { mutableStateOf(prefs.transportPolicy) }

                PhoneCastScreen(
                    uiState = uiState,
                    serverUrl = serverUrl,
                    roomId = roomId,
                    hostKey = hostKey,
                    onHostKeyChange = { hostKey = it },
                    onRotateInvite = {
                        startService(Intent(this, ScreenCastService::class.java).apply {
                            action = ScreenCastService.ACTION_ROTATE_INVITE
                        })
                    },
                    selectedQuality = selectedQuality,
                    selectedFps = selectedFps,
                    selectedCodec = selectedCodec,
                    audioEnabled = audioEnabled,
                    transportPolicy = transportPolicy,
                    snackbarHostState = hostState,
                    onServerUrlChange = { value ->
                        serverUrl = value
                        prefs.serverUrl = value
                    },
                    onRoomIdChange = { value ->
                        roomId = value
                        prefs.roomId = value
                    },
                    onQualitySelect = { quality ->
                        selectedQuality = quality
                        prefs.videoQuality = quality
                    },
                    onFpsSelect = { fps ->
                        selectedFps = fps
                        prefs.videoFps = fps
                    },
                    onCodecSelect = { codec ->
                        selectedCodec = codec
                        prefs.videoCodec = codec
                    },
                    onAudioEnabledChange = { enabled ->
                        audioEnabled = enabled
                        prefs.audioEnabled = enabled
                    },
                    onTransportPolicyChange = { nextPolicy ->
                        if (!nextPolicy.hasAny()) {
                            showMessage("请至少保留一种传输方式开启")
                            return@PhoneCastScreen
                        }
                        transportPolicy = nextPolicy
                        pendingPolicy = nextPolicy
                        prefs.transportPolicy = nextPolicy
                        if (uiState.isServiceRunning) {
                            startService(ScreenCastService.createUpdatePolicyIntent(this, nextPolicy))
                            showMessage("已切换策略：${nextPolicy.summaryLabel()}")
                        }
                    },
                    onStartCastClick = {
                        beginStartCastFlow(
                            serverUrl,
                            roomId,
                            hostKey,
                            selectedQuality,
                            selectedFps,
                            selectedCodec,
                            audioEnabled,
                            transportPolicy,
                        )
                    },
                    onStopCastClick = {
                        startService(ScreenCastService.createStopIntent(this))
                    },
                )
            }
        }
    }

    private fun beginStartCastFlow(
        rawServerUrl: String,
        rawRoomId: String,
        hostKey: String,
        quality: VideoQuality,
        fps: VideoFps,
        codec: VideoCodec,
        audioEnabled: Boolean,
        policy: TransportPolicy,
    ) {
        val cleanUrl = rawServerUrl.trim()
        val cleanRoom = rawRoomId.trim()
        if (hostKey.isBlank()) {
            showMessage("请输入节点开房密钥")
            return
        }

        if (!policy.hasAny()) {
            showMessage("请至少开启一种传输方式")
            return
        }

        try {
            RelayWebSocketClient.buildSenderEndpoint(cleanUrl, cleanRoom, policy)
        } catch (e: Exception) {
            showMessage(e.message ?: "请检查节点地址与房间号格式")
            return
        }

        val effectiveAudio = audioEnabled && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

        prefs.serverUrl = cleanUrl
        prefs.roomId = cleanRoom
        prefs.videoQuality = quality
        prefs.videoFps = fps
        prefs.videoCodec = codec
        prefs.audioEnabled = effectiveAudio
        prefs.transportPolicy = policy

        pendingServerUrl = cleanUrl
        pendingRoomId = cleanRoom
        pendingHostKey = hostKey.trim()
        pendingQuality = quality
        pendingFps = fps
        pendingCodec = codec
        pendingAudioEnabled = effectiveAudio
        pendingPolicy = policy

        val missingPermissions = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            missingPermissions.add(Manifest.permission.POST_NOTIFICATIONS)
        }
        if (effectiveAudio &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            missingPermissions.add(Manifest.permission.RECORD_AUDIO)
        }

        if (missingPermissions.isNotEmpty()) {
            permissionsLauncher.launch(missingPermissions.toTypedArray())
        } else {
            launchScreenCaptureConsent()
        }
    }

    private fun launchScreenCaptureConsent() {
        val projectionManager =
            getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        screenCaptureLauncher.launch(projectionManager.createScreenCaptureIntent())
    }

    private fun showMessage(message: String) {
        if (!::snackbarHostState.isInitialized) return
        lifecycleScope.launch {
            snackbarHostState.showSnackbar(message)
        }
    }
}
