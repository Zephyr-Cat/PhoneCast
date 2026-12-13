package com.phonecast.app.webrtc

import android.content.Context
import android.media.projection.MediaProjection
import android.os.Build
import android.os.SystemClock
import android.util.Log
import com.phonecast.app.model.TransportPolicy
import com.phonecast.app.model.VideoCodec
import com.phonecast.app.model.VideoFps
import com.phonecast.app.model.VideoQuality
import org.json.JSONArray
import org.json.JSONObject
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.DataChannel
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.DefaultVideoEncoderFactory
import org.webrtc.EglBase
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RTCStatsReport
import org.webrtc.RtpParameters
import org.webrtc.RtpReceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.SurfaceTextureHelper
import org.webrtc.VideoSource
import org.webrtc.VideoTrack
import org.webrtc.audio.JavaAudioDeviceModule
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

data class WebRtcStatsSnapshot(
    val bitrateKbps: Double,
    val rttMs: Int?,
    val activeTransportLabel: String,
    val connectedPeers: Int,
)

/**
 * Broadcasts a single screen/audio capture pipeline to multiple WebRTC viewers,
 * applying each viewer's negotiated ICE policy independently.
 */
class WebRtcCastEngine(
    private val context: Context,
    private val mediaProjection: MediaProjection,
    initialWidth: Int,
    initialHeight: Int,
    initialDensityDpi: Int,
    private val quality: VideoQuality,
    private val fps: VideoFps,
    private val preferredCodec: VideoCodec,
    private val requestAudio: Boolean,
    private val onSendOffer: (viewerId: String, sessionId: String, sdp: String) -> Unit,
    private val onSendIce: (viewerId: String, sessionId: String, sdpMid: String, sdpMLineIndex: Int, candidate: String) -> Unit,
    private val onStatsUpdated: (WebRtcStatsSnapshot) -> Unit,
    private val onError: (String) -> Unit,
) {

    private class ViewerPeerSession(
        val viewerId: String,
        val sessionId: String,
        val effectivePolicy: TransportPolicy,
        val pc: PeerConnection,
    ) {
        val pendingRemoteIce = ArrayList<IceCandidate>()

        @Volatile
        var videoSender: org.webrtc.RtpSender? = null

        @Volatile
        var remoteDescriptionSet: Boolean = false

        @Volatile
        var lastBytesSent: Long = 0L

        @Volatile
        var lastStatsMs: Long = 0L

        @Volatile
        var currentBitrateKbps: Double = 0.0

        @Volatile
        var currentRttMs: Int? = null

        @Volatile
        var transportLabel: String = "协商中"

        @Volatile
        var isConnected: Boolean = false
    }

    private val signalingExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PhoneCast-WebRTC-Signaling")
    }
    private val disposed = AtomicBoolean(false)
    private val peers = ConcurrentHashMap<String, ViewerPeerSession>()

    private var eglBase: EglBase? = null
    private var audioDeviceModule: JavaAudioDeviceModule? = null
    private var playbackAudioInjector: PlaybackAudioInjector? = null
    private var factory: PeerConnectionFactory? = null
    private var surfaceTextureHelper: SurfaceTextureHelper? = null
    private var videoCapturer: ProjectionVideoCapturer? = null
    private var videoSource: VideoSource? = null
    private var videoTrack: VideoTrack? = null
    private var audioSource: AudioSource? = null
    private var audioTrack: AudioTrack? = null

    @Volatile
    var isAudioActive: Boolean = false
        private set

    private var currentWidth: Int = initialWidth
    private var currentHeight: Int = initialHeight
    private var currentDensityDpi: Int = initialDensityDpi

    fun start(): Boolean {
        return try {
            ensureFactoryInitialized(context.applicationContext)

            val egl = EglBase.create()
            eglBase = egl

            var injector: PlaybackAudioInjector? = null
            if (requestAudio && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val candidate = PlaybackAudioInjector(context, mediaProjection)
                if (candidate.start()) {
                    injector = candidate
                    playbackAudioInjector = candidate
                }
            }

            val admBuilder = JavaAudioDeviceModule.builder(context.applicationContext)
                .setInputSampleRate(48_000)
                .setOutputSampleRate(48_000)
                .setUseStereoInput(true)
                .setUseStereoOutput(true)
                .setUseHardwareAcousticEchoCanceler(false)
                .setUseHardwareNoiseSuppressor(false)
                .setUseLowLatency(true)

            if (injector != null) {
                admBuilder.setAudioBufferCallback(injector)
            }

            val adm = admBuilder.createAudioDeviceModule()
            // Keep the physical mic closed; audio is injected via PlaybackAudioInjector.
            adm.setAudioRecordEnabled(false)
            adm.setSpeakerMute(true)
            audioDeviceModule = adm

            val encoderFactory = DefaultVideoEncoderFactory(egl.eglBaseContext, true, true)
            val supportedCodecNames = encoderFactory.supportedCodecs.map { it.name }.distinct()
            Log.i(TAG, "Hardware/Default video encoders available: $supportedCodecNames")
            val decoderFactory = DefaultVideoDecoderFactory(egl.eglBaseContext)

            val pcFactory = PeerConnectionFactory.builder()
                .setAudioDeviceModule(adm)
                .setVideoEncoderFactory(encoderFactory)
                .setVideoDecoderFactory(decoderFactory)
                .createPeerConnectionFactory()
            factory = pcFactory

            val texHelper = SurfaceTextureHelper.create("PhoneCast-Capture", egl.eglBaseContext)
            surfaceTextureHelper = texHelper

            val vSource = pcFactory.createVideoSource(true) // isScreencast = true
            videoSource = vSource

            val capturer = ProjectionVideoCapturer(mediaProjection, currentDensityDpi)
            capturer.initialize(texHelper, context.applicationContext, vSource.capturerObserver)
            capturer.startCapture(currentWidth, currentHeight, fps.value)
            vSource.adaptOutputFormat(currentWidth, currentHeight, fps.value)
            videoCapturer = capturer

            videoTrack = pcFactory.createVideoTrack("phonecast_video", vSource).apply {
                setEnabled(true)
            }

            if (injector != null) {
                val audioConstraints = MediaConstraints().apply {
                    mandatory.add(MediaConstraints.KeyValuePair("googEchoCancellation", "false"))
                    mandatory.add(MediaConstraints.KeyValuePair("googAutoGainControl", "false"))
                    mandatory.add(MediaConstraints.KeyValuePair("googNoiseSuppression", "false"))
                    mandatory.add(MediaConstraints.KeyValuePair("googHighpassFilter", "false"))
                    mandatory.add(MediaConstraints.KeyValuePair("googAudioMirroring", "false"))
                }
                val aSource = pcFactory.createAudioSource(audioConstraints)
                audioSource = aSource
                audioTrack = pcFactory.createAudioTrack("phonecast_audio", aSource).apply {
                    setEnabled(true)
                }
                isAudioActive = true
            } else {
                isAudioActive = false
            }

            Log.i(
                TAG,
                "WebRtcCastEngine started: ${currentWidth}x${currentHeight}@${fps.value}fps, codec=${preferredCodec.id}, audio=$isAudioActive",
            )
            true
        } catch (e: Exception) {
            Log.e(TAG, "Failed to start WebRtcCastEngine", e)
            dispose()
            onError("启动 WebRTC 引擎失败：${e.message ?: e.javaClass.simpleName}")
            false
        }
    }

    fun updateCaptureSize(newWidth: Int, newHeight: Int, newDensityDpi: Int) {
        if (disposed.get()) return
        if (newWidth <= 0 || newHeight <= 0) return
        if (newWidth == currentWidth && newHeight == currentHeight) return
        currentWidth = newWidth
        currentHeight = newHeight
        currentDensityDpi = newDensityDpi

        signalingExecutor.execute {
            if (disposed.get()) return@execute
            try {
                videoCapturer?.updateFormat(newWidth, newHeight, newDensityDpi, fps.value)
                videoSource?.adaptOutputFormat(newWidth, newHeight, fps.value)
            } catch (e: Exception) {
                Log.w(TAG, "Failed to update WebRTC capture size: ${e.message}")
            }
        }
    }

    fun handleViewerJoin(
        viewerId: String,
        sessionId: String,
        effectivePolicy: TransportPolicy,
        iceConfigJson: JSONObject,
    ) {
        signalingExecutor.execute {
            if (disposed.get()) return@execute
            val pcFactory = factory ?: return@execute
            val vTrack = videoTrack ?: return@execute

            closeViewerLocked(viewerId)

            val rtcConfig = buildRtcConfig(effectivePolicy, iceConfigJson)
            lateinit var session: ViewerPeerSession

            val observer = object : PeerConnection.Observer {
                override fun onSignalingChange(newState: PeerConnection.SignalingState) = Unit

                override fun onIceConnectionChange(newState: PeerConnection.IceConnectionState) {
                    Log.i(TAG, "Viewer $viewerId ($sessionId) ICE state -> $newState")
                    when (newState) {
                        PeerConnection.IceConnectionState.CONNECTED,
                        PeerConnection.IceConnectionState.COMPLETED -> {
                            session.isConnected = true
                            pollStats()
                        }
                        PeerConnection.IceConnectionState.DISCONNECTED -> {
                            session.transportLabel = "链路波动"
                            emitAggregatedStats()
                        }
                        PeerConnection.IceConnectionState.FAILED -> {
                            session.isConnected = false
                            session.transportLabel = "不可达"
                            emitAggregatedStats()
                        }
                        PeerConnection.IceConnectionState.CLOSED -> {
                            session.isConnected = false
                        }
                        else -> Unit
                    }
                }

                override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit
                override fun onIceGatheringChange(newState: PeerConnection.IceGatheringState) = Unit

                override fun onIceCandidate(candidate: IceCandidate) {
                    if (disposed.get()) return
                    // Drop non-relay candidates when P2P is disabled.
                    if (!effectivePolicy.allowP2p && !candidate.sdp.contains(" typ relay", ignoreCase = true)) {
                        return
                    }
                    onSendIce(
                        viewerId,
                        sessionId,
                        candidate.sdpMid ?: "0",
                        candidate.sdpMLineIndex,
                        candidate.sdp,
                    )
                }

                override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) = Unit
                override fun onAddStream(stream: MediaStream) = Unit
                override fun onRemoveStream(stream: MediaStream) = Unit
                override fun onDataChannel(dc: DataChannel) = Unit
                override fun onRenegotiationNeeded() = Unit
                override fun onAddTrack(receiver: RtpReceiver, streams: Array<out MediaStream>) = Unit
            }

            val pc = pcFactory.createPeerConnection(rtcConfig, observer)
            if (pc == null) {
                Log.e(TAG, "createPeerConnection returned null for viewer $viewerId")
                return@execute
            }

            session = ViewerPeerSession(viewerId, sessionId, effectivePolicy, pc)
            peers[viewerId] = session

            val streamIds = listOf("phonecast_stream")
            val videoSender = pc.addTrack(vTrack, streamIds)
            session.videoSender = videoSender
            if (videoSender != null) {
                configureVideoSenderParameters(videoSender)
            }

            val aTrack = audioTrack
            if (aTrack != null && isAudioActive) {
                val audioSender = pc.addTrack(aTrack, streamIds)
                if (audioSender != null) {
                    try {
                        val params = audioSender.parameters
                        for (enc in params.encodings) {
                            enc.maxBitrateBps = 128_000
                        }
                        audioSender.parameters = params
                    } catch (e: Exception) {
                        Log.w(TAG, "Ignored audio sender bitrate param: ${e.message}")
                    }
                }
            }

            val offerConstraints = MediaConstraints().apply {
                mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveVideo", "false"))
                mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveAudio", "false"))
            }

            pc.createOffer(
                object : SimpleSdpObserver("createOffer-$viewerId") {
                    override fun onCreateSuccess(desc: SessionDescription) {
                        signalingExecutor.execute {
                            if (disposed.get() || peers[viewerId] !== session) return@execute
                            val tunedSdp = tuneOfferSdp(desc.description, preferredCodec)
                            val finalDesc = SessionDescription(desc.type, tunedSdp)
                            pc.setLocalDescription(
                                object : SimpleSdpObserver("setLocalDesc-$viewerId") {
                                    override fun onSetSuccess() {
                                        onSendOffer(viewerId, sessionId, tunedSdp)
                                    }
                                },
                                finalDesc,
                            )
                        }
                    }
                },
                offerConstraints,
            )
        }
    }

    fun handleRtcAnswer(viewerId: String, sessionId: String, sdp: String) {
        signalingExecutor.execute {
            if (disposed.get()) return@execute
            val session = peers[viewerId] ?: return@execute
            if (session.sessionId != sessionId) return@execute

            val answerDesc = SessionDescription(SessionDescription.Type.ANSWER, sdp)
            session.pc.setRemoteDescription(
                object : SimpleSdpObserver("setRemoteDesc-$viewerId") {
                    override fun onSetSuccess() {
                        signalingExecutor.execute {
                            if (disposed.get() || peers[viewerId] !== session) return@execute
                            session.remoteDescriptionSet = true
                            // Re-apply bitrate/framerate bounds after SDP negotiation; libwebrtc can reset them.
                            session.videoSender?.let { configureVideoSenderParameters(it) }
                            val iter = session.pendingRemoteIce.iterator()
                            while (iter.hasNext()) {
                                val cand = iter.next()
                                iter.remove()
                                try {
                                    session.pc.addIceCandidate(cand)
                                } catch (_: Exception) {
                                }
                            }
                        }
                    }
                },
                answerDesc,
            )
        }
    }

    fun handleRtcIce(viewerId: String, sessionId: String, sdpMid: String, sdpMLineIndex: Int, candidateLine: String) {
        signalingExecutor.execute {
            if (disposed.get()) return@execute
            val session = peers[viewerId] ?: return@execute
            if (session.sessionId != sessionId) return@execute
            if (candidateLine.isBlank()) return@execute
            if (!session.effectivePolicy.allowP2p && !candidateLine.contains(" typ relay", ignoreCase = true)) {
                return@execute
            }

            val cand = IceCandidate(sdpMid, sdpMLineIndex, candidateLine)
            if (session.remoteDescriptionSet) {
                try {
                    session.pc.addIceCandidate(cand)
                } catch (_: Exception) {
                }
            } else {
                session.pendingRemoteIce.add(cand)
            }
        }
    }

    fun handleViewerLeave(viewerId: String) {
        signalingExecutor.execute {
            closeViewerLocked(viewerId)
            emitAggregatedStats()
        }
    }

    fun closeAllPeers() {
        signalingExecutor.execute {
            for (viewerId in peers.keys.toList()) {
                closeViewerLocked(viewerId)
            }
            emitAggregatedStats()
        }
    }

    fun pollStats() {
        if (disposed.get()) return
        val activeSessions = peers.values.toList()
        if (activeSessions.isEmpty()) {
            emitAggregatedStats()
            return
        }
        for (session in activeSessions) {
            try {
                session.pc.getStats { report ->
                    updateSessionStats(session, report)
                    emitAggregatedStats()
                }
            } catch (_: Exception) {
            }
        }
    }

    private fun updateSessionStats(session: ViewerPeerSession, report: RTCStatsReport) {
        val map = report.statsMap
        var totalBytesSent = 0L
        var selectedPairId: String? = null

        for (stat in map.values) {
            if (stat.type == "transport") {
                val id = stat.members["selectedCandidatePairId"] as? String
                if (!id.isNullOrBlank()) {
                    selectedPairId = id
                }
            } else if (stat.type == "outbound-rtp") {
                val bytes = (stat.members["bytesSent"] as? Number)?.toLong() ?: 0L
                totalBytesSent += bytes
            }
        }

        val now = SystemClock.elapsedRealtime()
        if (session.lastStatsMs > 0L && now > session.lastStatsMs && totalBytesSent >= session.lastBytesSent) {
            val dtSec = (now - session.lastStatsMs) / 1000.0
            session.currentBitrateKbps = (totalBytesSent - session.lastBytesSent) / 1024.0 / dtSec
        }
        session.lastBytesSent = totalBytesSent
        session.lastStatsMs = now

        val pair = selectedPairId?.let { map[it] } ?: map.values.firstOrNull { stat ->
            stat.type == "candidate-pair" &&
                stat.members["nominated"] == true &&
                stat.members["state"] == "succeeded"
        }

        if (pair != null) {
            val rttSec = (pair.members["currentRoundTripTime"] as? Number)?.toDouble()
            session.currentRttMs = rttSec?.let { (it * 1000.0).roundToInt() }

            val localId = pair.members["localCandidateId"] as? String
            val remoteId = pair.members["remoteCandidateId"] as? String
            val localCand = localId?.let { map[it] }
            val remoteCand = remoteId?.let { map[it] }

            val localType = (localCand?.members?.get("candidateType") as? String).orEmpty()
            val remoteType = (remoteCand?.members?.get("candidateType") as? String).orEmpty()
            val localRelayProto = (localCand?.members?.get("relayProtocol") as? String).orEmpty().lowercase()
            val remoteRelayProto = (remoteCand?.members?.get("relayProtocol") as? String).orEmpty().lowercase()

            val isRelayed = localType == "relay" || remoteType == "relay"
            session.transportLabel = when {
                !isRelayed && (localType.isNotEmpty() || remoteType.isNotEmpty()) -> "P2P UDP 直连"
                localRelayProto == "tls" || localRelayProto == "tcp" ||
                    remoteRelayProto == "tls" || remoteRelayProto == "tcp" -> "TCP (TLS)"
                localRelayProto == "udp" || remoteRelayProto == "udp" -> "服务器 UDP"
                !isRelayed -> "链路未知"
                !session.effectivePolicy.allowServerUdp && session.effectivePolicy.allowTcp -> "TCP (TLS)"
                session.effectivePolicy.allowServerUdp && !session.effectivePolicy.allowTcp -> "服务器 UDP"
                else -> "中继协议未知"
            }
        }
    }

    private fun emitAggregatedStats() {
        val activeSessions = peers.values.toList()
        if (activeSessions.isEmpty()) {
            onStatsUpdated(
                WebRtcStatsSnapshot(
                    bitrateKbps = 0.0,
                    rttMs = null,
                    activeTransportLabel = "等待观众",
                    connectedPeers = 0,
                ),
            )
            return
        }

        val totalKbps = activeSessions.sumOf { it.currentBitrateKbps }
        val rtts = activeSessions.mapNotNull { it.currentRttMs }
        val avgRtt = if (rtts.isNotEmpty()) rtts.average().roundToInt() else null
        val labels = activeSessions.map { it.transportLabel }.distinct()
        val label = when {
            labels.size == 1 -> labels[0]
            labels.size > 1 -> labels.joinToString("/")
            else -> "协商中"
        }
        val connected = activeSessions.count { it.isConnected }

        onStatsUpdated(
            WebRtcStatsSnapshot(
                bitrateKbps = totalKbps,
                rttMs = avgRtt,
                activeTransportLabel = label,
                connectedPeers = connected,
            ),
        )
    }

    private fun configureVideoSenderParameters(sender: org.webrtc.RtpSender) {
        try {
            val params = sender.parameters
            params.degradationPreference = RtpParameters.DegradationPreference.MAINTAIN_FRAMERATE
            val maxBps = quality.maxBitrateBps(fps, preferredCodec)
            val minBps = quality.minBitrateBps(preferredCodec)
            for (enc in params.encodings) {
                enc.maxBitrateBps = maxBps
                enc.minBitrateBps = minBps
                enc.maxFramerate = fps.value
            }
            val applied = sender.setParameters(params)
            Log.i(
                TAG,
                "Applied video RtpParameters (ok=$applied): pref=MAINTAIN_FRAMERATE, bitrate=${minBps / 1000}-${maxBps / 1000}kbps, maxFps=${fps.value}",
            )
        } catch (e: Exception) {
            Log.w(TAG, "Failed to apply video sender RtpParameters: ${e.message}")
        }
    }

    private fun buildRtcConfig(
        effectivePolicy: TransportPolicy,
        iceConfigJson: JSONObject,
    ): PeerConnection.RTCConfiguration {
        val iceServers = mutableListOf<PeerConnection.IceServer>()
        val serversArr = iceConfigJson.optJSONArray("iceServers") ?: JSONArray()
        for (i in 0 until serversArr.length()) {
            val entry = serversArr.optJSONObject(i) ?: continue
            val urls = mutableListOf<String>()
            val urlsVal = entry.opt("urls")
            if (urlsVal is JSONArray) {
                for (j in 0 until urlsVal.length()) {
                    val u = urlsVal.optString(j).trim()
                    if (u.isNotEmpty()) urls.add(u)
                }
            } else if (urlsVal is String && urlsVal.isNotBlank()) {
                urls.add(urlsVal.trim())
            }
            if (urls.isEmpty()) continue

            val builder = PeerConnection.IceServer.builder(urls)
            val username = entry.optString("username", "").trim()
            val credential = entry.optString("credential", "").trim()
            if (username.isNotEmpty()) builder.setUsername(username)
            if (credential.isNotEmpty()) builder.setPassword(credential)
            iceServers.add(builder.createIceServer())
        }

        val serverPolicyStr = iceConfigJson.optString("iceTransportPolicy", "all")
        val useRelayOnly = !effectivePolicy.allowP2p || serverPolicyStr.equals("relay", ignoreCase = true)

        return PeerConnection.RTCConfiguration(iceServers).apply {
            iceTransportsType = if (useRelayOnly) {
                PeerConnection.IceTransportsType.RELAY
            } else {
                PeerConnection.IceTransportsType.ALL
            }
            bundlePolicy = PeerConnection.BundlePolicy.MAXBUNDLE
            rtcpMuxPolicy = PeerConnection.RtcpMuxPolicy.REQUIRE
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
            iceCandidatePoolSize = 4
            enableDscp = true
        }
    }

    private fun closeViewerLocked(viewerId: String) {
        val removed = peers.remove(viewerId) ?: return
        try {
            removed.pc.close()
        } catch (_: Exception) {
        }
        try {
            removed.pc.dispose()
        } catch (_: Exception) {
        }
    }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) return

        // Stop AudioRecord first to unblock READ_BLOCKING on WebRTC's audio thread.
        try {
            playbackAudioInjector?.stop()
        } catch (_: Exception) {
        }
        playbackAudioInjector = null

        val cleanup = Runnable {
            for (viewerId in peers.keys.toList()) {
                closeViewerLocked(viewerId)
            }
            try {
                videoCapturer?.dispose()
            } catch (_: Exception) {
            }
            videoCapturer = null
            try {
                videoTrack?.dispose()
            } catch (_: Exception) {
            }
            videoTrack = null
            try {
                videoSource?.dispose()
            } catch (_: Exception) {
            }
            videoSource = null
            try {
                audioTrack?.dispose()
            } catch (_: Exception) {
            }
            audioTrack = null
            try {
                audioSource?.dispose()
            } catch (_: Exception) {
            }
            audioSource = null
            try {
                surfaceTextureHelper?.dispose()
            } catch (_: Exception) {
            }
            surfaceTextureHelper = null
            try {
                factory?.dispose()
            } catch (_: Exception) {
            }
            factory = null
            try {
                audioDeviceModule?.release()
            } catch (_: Exception) {
            }
            audioDeviceModule = null
            try {
                eglBase?.release()
            } catch (_: Exception) {
            }
            eglBase = null
        }

        try {
            val future = signalingExecutor.submit(cleanup)
            future.get(3, java.util.concurrent.TimeUnit.SECONDS)
        } catch (_: Exception) {
        } finally {
            signalingExecutor.shutdownNow()
        }
    }

    private open class SimpleSdpObserver(private val tag: String) : SdpObserver {
        override fun onCreateSuccess(desc: SessionDescription) = Unit
        override fun onSetSuccess() = Unit
        override fun onCreateFailure(error: String) {
            Log.w(TAG, "$tag createFailure: $error")
        }

        override fun onSetFailure(error: String) {
            Log.w(TAG, "$tag setFailure: $error")
        }
    }

    companion object {
        private const val TAG = "WebRtcCastEngine"
        private val webrtcInitialized = AtomicBoolean(false)

        fun ensureFactoryInitialized(appContext: Context) {
            if (webrtcInitialized.compareAndSet(false, true)) {
                val options = PeerConnectionFactory.InitializationOptions.builder(appContext)
                    .setEnableInternalTracer(false)
                    .createInitializationOptions()
                PeerConnectionFactory.initialize(options)
            }
        }

        // Prefer the selected video codec in m=video and request stereo 128 kbps Opus.
        private fun tuneOfferSdp(rawSdp: String, preferredCodec: VideoCodec): String {
            var sdp = preferVideoCodecInSdp(rawSdp, preferredCodec.sdpName)
            sdp = enhanceOpusStereoInSdp(sdp)
            return sdp
        }

        private fun preferVideoCodecInSdp(sdp: String, codecName: String): String {
            val lines = sdp.split("\r\n").toMutableList()
            val mVideoIdx = lines.indexOfFirst { it.startsWith("m=video ") }
            if (mVideoIdx < 0) return sdp

            val preferredPts = mutableListOf<String>()
            val rtxByApt = mutableMapOf<String, String>()
            val rtpmapRegex = Regex("^a=rtpmap:(\\d+)\\s+([A-Za-z0-9_-]+)/\\d+", RegexOption.IGNORE_CASE)
            val aptRegex = Regex("^a=fmtp:(\\d+)\\s+.*\\bapt=(\\d+)")

            var i = mVideoIdx + 1
            while (i < lines.size && !lines[i].startsWith("m=")) {
                val line = lines[i]
                rtpmapRegex.find(line)?.let { m ->
                    if (m.groupValues[2].equals(codecName, ignoreCase = true)) {
                        preferredPts.add(m.groupValues[1])
                    }
                }
                aptRegex.find(line)?.let { m ->
                    rtxByApt[m.groupValues[2]] = m.groupValues[1]
                }
                i++
            }
            if (preferredPts.isEmpty()) return sdp

            val orderedPreferred = mutableListOf<String>()
            for (pt in preferredPts) {
                orderedPreferred.add(pt)
                rtxByApt[pt]?.let { orderedPreferred.add(it) }
            }

            val parts = lines[mVideoIdx].split(" ")
            if (parts.size <= 3) return sdp
            val header = parts.take(3)
            val payloads = parts.drop(3)
            val front = orderedPreferred.filter { it in payloads }
            val rest = payloads.filter { it !in front }
            lines[mVideoIdx] = (header + front + rest).joinToString(" ")
            return lines.joinToString("\r\n")
        }

        private fun enhanceOpusStereoInSdp(sdp: String): String {
            val lines = sdp.split("\r\n").toMutableList()
            val opusRegex = Regex("^a=rtpmap:(\\d+)\\s+opus/48000/2", RegexOption.IGNORE_CASE)
            var opusPt: String? = null
            var rtpmapIdx = -1
            for (idx in lines.indices) {
                val m = opusRegex.find(lines[idx])
                if (m != null) {
                    opusPt = m.groupValues[1]
                    rtpmapIdx = idx
                    break
                }
            }
            if (opusPt == null) return sdp

            val fmtpPrefix = "a=fmtp:$opusPt "
            val fmtpIdx = lines.indexOfFirst { it.startsWith(fmtpPrefix) }
            if (fmtpIdx >= 0) {
                var line = lines[fmtpIdx]
                if (!line.contains("stereo=1", ignoreCase = true)) line += ";stereo=1"
                if (!line.contains("sprop-stereo=1", ignoreCase = true)) line += ";sprop-stereo=1"
                if (!line.contains("maxaveragebitrate=", ignoreCase = true)) line += ";maxaveragebitrate=128000"
                if (!line.contains("useinbandfec=", ignoreCase = true)) line += ";useinbandfec=1"
                lines[fmtpIdx] = line
            } else if (rtpmapIdx >= 0) {
                lines.add(
                    rtpmapIdx + 1,
                    "a=fmtp:$opusPt minptime=10;useinbandfec=1;stereo=1;sprop-stereo=1;maxaveragebitrate=128000",
                )
            }
            return lines.joinToString("\r\n")
        }
    }
}
