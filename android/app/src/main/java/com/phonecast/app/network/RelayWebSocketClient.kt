package com.phonecast.app.network

import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.phonecast.app.model.TransportPolicy
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.min

class RelayWebSocketClient(
    private val rawNodeUrl: String,
    private val roomId: String,
    private val hostKey: String,
    initialPolicy: TransportPolicy,
    private val onConnected: (inviteUrl: String, expiresAt: Long) -> Unit,
    private val onRoomStatus: (senderOnline: Boolean, viewers: Int) -> Unit,
    private val onViewerJoin: (viewerId: String, sessionId: String, effectivePolicy: TransportPolicy, iceConfig: JSONObject) -> Unit,
    private val onViewerLeave: (viewerId: String) -> Unit,
    private val onRtcAnswer: (viewerId: String, sessionId: String, sdp: String) -> Unit,
    private val onRtcIce: (viewerId: String, sessionId: String, sdpMid: String, sdpMLineIndex: Int, candidate: String) -> Unit,
    private val onReconnecting: (attempt: Int, delayMs: Long, reason: String) -> Unit,
    private val onFatalError: (String) -> Unit,
) {

    private val client: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .writeTimeout(10, TimeUnit.SECONDS)
        .pingInterval(20, TimeUnit.SECONDS)
        .retryOnConnectionFailure(true)
        .build()

    private val mainHandler = Handler(Looper.getMainLooper())
    private val activeSocket = AtomicReference<WebSocket?>(null)
    private val isClosedManually = AtomicBoolean(false)
    private val isConnectedFlag = AtomicBoolean(false)

    @Volatile
    private var currentPolicy: TransportPolicy = initialPolicy

    @Volatile
    private var streamCodecId = "h264"

    @Volatile
    private var streamFps = 30

    @Volatile
    private var streamAudioEnabled = false

    @Volatile
    private var streamWidth = 0

    @Volatile
    private var streamHeight = 0

    @Volatile
    private var resumeToken = ""
    @Volatile
    private var reconnectAttempt = 0
    private var pendingReconnectRunnable: Runnable? = null

    fun setStreamMeta(codecId: String, fps: Int, audioEnabled: Boolean, width: Int = streamWidth, height: Int = streamHeight) {
        streamCodecId = codecId
        streamFps = fps
        streamAudioEnabled = audioEnabled
        streamWidth = width
        streamHeight = height
        sendStreamMetaIfConnected()
    }

    fun updatePolicy(policy: TransportPolicy) {
        currentPolicy = policy
        val ws = activeSocket.get() ?: return
        if (!isConnectedFlag.get()) return
        sendJson(
            ws,
            JSONObject().apply {
                put("type", "policy_update")
                put("policy", policyToJson(policy))
            },
        )
    }

    fun sendRtcOffer(viewerId: String, sessionId: String, sdp: String) {
        val ws = activeSocket.get() ?: return
        if (!isConnectedFlag.get()) return
        sendJson(
            ws,
            JSONObject().apply {
                put("type", "rtc_offer")
                put("viewerId", viewerId)
                put("sessionId", sessionId)
                put("sdp", sdp)
            },
        )
    }

    fun sendRtcIce(viewerId: String, sessionId: String, sdpMid: String, sdpMLineIndex: Int, candidate: String) {
        val ws = activeSocket.get() ?: return
        if (!isConnectedFlag.get()) return
        sendJson(
            ws,
            JSONObject().apply {
                put("type", "rtc_ice")
                put("viewerId", viewerId)
                put("sessionId", sessionId)
                put(
                    "candidate",
                    JSONObject().apply {
                        put("candidate", candidate)
                        put("sdpMid", sdpMid)
                        put("sdpMLineIndex", sdpMLineIndex)
                    },
                )
            },
        )
    }

    fun connect() {
        isClosedManually.set(false)
        reconnectAttempt = 0
        openSocket()
    }

    private fun openSocket() {
        if (isClosedManually.get()) return

        val endpoint = try {
            buildSenderEndpoint(rawNodeUrl, roomId, currentPolicy)
        } catch (e: Exception) {
            onFatalError(e.message ?: "节点地址格式无效")
            return
        }

        val request = Request.Builder()
            .url(endpoint)
            .build()

        val ws = client.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (activeSocket.get() !== webSocket) {
                    webSocket.close(1000, "Stale socket")
                    return
                }
                sendJson(webSocket, JSONObject().apply {
                    put("type", "auth")
                    if (resumeToken.isEmpty()) put("key", hostKey) else put("resume", resumeToken)
                })
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (activeSocket.get() !== webSocket) return
                handleTextSignaling(text)
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                if (activeSocket.get() !== webSocket) return
                webSocket.close(1000, null)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (activeSocket.get() !== webSocket) return
                isConnectedFlag.set(false)
                activeSocket.compareAndSet(webSocket, null)

                if (isClosedManually.get()) return

                if (code in 4000..4999) {
                    onFatalError(when (code) {
                        4001 -> "房间已被占用，请更换房间号"
                        4003 -> "开房密钥错误，请核对节点与密钥"
                        4004 -> "房间已失效，请重新开始共享"
                        4029 -> "连接过于频繁，请稍后重试"
                        else -> "节点拒绝连接 ($code)"
                    })
                    return
                }
                scheduleReconnect("连接关闭 ($code${if (reason.isNotBlank()) ": $reason" else ""})")
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (activeSocket.get() !== webSocket) return
                isConnectedFlag.set(false)
                activeSocket.compareAndSet(webSocket, null)

                if (isClosedManually.get()) return

                val msg = t.message ?: t.javaClass.simpleName
                Log.w(TAG, "Signaling WebSocket failure: $msg")
                scheduleReconnect(msg)
            }
        })

        activeSocket.getAndSet(ws)?.close(1000, "Replacing socket")
    }

    fun rotateInvite() {
        val ws = activeSocket.get() ?: return
        if (isConnectedFlag.get()) sendJson(ws, JSONObject().put("type", "rotate_invite"))
    }

    private fun sendHello(ws: WebSocket) {
        sendJson(
            ws,
            JSONObject().apply {
                put("type", "hello")
                put("policy", policyToJson(currentPolicy))
                put(
                    "meta",
                    JSONObject().apply {
                        put("codec", streamCodecId)
                        put("fps", streamFps)
                        put("audio", streamAudioEnabled)
                        put("width", streamWidth)
                        put("height", streamHeight)
                    },
                )
            },
        )
    }

    private fun sendStreamMetaIfConnected() {
        val ws = activeSocket.get() ?: return
        if (!isConnectedFlag.get()) return
        sendJson(
            ws,
            JSONObject().apply {
                put("type", "stream_meta")
                put("codec", streamCodecId)
                put("fps", streamFps)
                put("audio", streamAudioEnabled)
                put("width", streamWidth)
                put("height", streamHeight)
            },
        )
    }

    private fun sendJson(ws: WebSocket, obj: JSONObject) {
        try {
            ws.send(obj.toString())
        } catch (e: Exception) {
            Log.w(TAG, "Failed to send signaling JSON: ${e.message}")
        }
    }

    private fun handleTextSignaling(text: String) {
        try {
            val json = JSONObject(text)
            if (json.optString("type") == "host_ready") {
                val ws = activeSocket.get() ?: return
                resumeToken = json.getString("resume")
                val invite = json.getString("invite")
                val expiresAt = json.getLong("expiresAt")
                reconnectAttempt = 0
                if (!isConnectedFlag.getAndSet(true)) sendHello(ws)
                onConnected(buildViewerWebUrl(rawNodeUrl, roomId, invite), expiresAt)
                return
            }
            if (!isConnectedFlag.get()) return
            when (json.optString("type")) {
                "status" -> {
                    val senderOnline = json.optBoolean("senderOnline", false)
                    val viewers = json.optInt("viewers", 0)
                    onRoomStatus(senderOnline, viewers)
                }
                "viewer_join" -> {
                    val viewerId = json.optString("viewerId", "")
                    val sessionId = json.optString("sessionId", "")
                    val effObj = json.optJSONObject("effectivePolicy")
                    val iceObj = json.optJSONObject("iceConfig") ?: JSONObject()
                    if (viewerId.isNotEmpty() && sessionId.isNotEmpty()) {
                        val effective = parsePolicy(effObj, currentPolicy)
                        onViewerJoin(viewerId, sessionId, effective, iceObj)
                    }
                }
                "viewer_leave" -> {
                    val viewerId = json.optString("viewerId", "")
                    if (viewerId.isNotEmpty()) {
                        onViewerLeave(viewerId)
                    }
                }
                "rtc_answer" -> {
                    val viewerId = json.optString("viewerId", "")
                    val sessionId = json.optString("sessionId", "")
                    val sdp = json.optString("sdp", "")
                    if (viewerId.isNotEmpty() && sessionId.isNotEmpty() && sdp.isNotEmpty()) {
                        onRtcAnswer(viewerId, sessionId, sdp)
                    }
                }
                "rtc_ice" -> {
                    val viewerId = json.optString("viewerId", "")
                    val sessionId = json.optString("sessionId", "")
                    val candObj = json.optJSONObject("candidate") ?: return
                    val candLine = candObj.optString("candidate", "")
                    val sdpMid = candObj.optString("sdpMid", "0")
                    val sdpMLineIndex = candObj.optInt("sdpMLineIndex", 0)
                    if (viewerId.isNotEmpty() && sessionId.isNotEmpty() && candLine.isNotEmpty()) {
                        onRtcIce(viewerId, sessionId, sdpMid, sdpMLineIndex, candLine)
                    }
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "Ignored malformed signaling message: ${e.message}")
        }
    }

    private fun scheduleReconnect(reason: String) {
        if (isClosedManually.get()) return
        reconnectAttempt += 1
        val delayMs = min(10_000L, 1_000L * (1L shl min(reconnectAttempt - 1, 3)))
        onReconnecting(reconnectAttempt, delayMs, reason)

        pendingReconnectRunnable?.let { mainHandler.removeCallbacks(it) }
        val task = Runnable {
            if (!isClosedManually.get()) {
                openSocket()
            }
        }
        pendingReconnectRunnable = task
        mainHandler.postDelayed(task, delayMs)
    }

    fun close() {
        isClosedManually.set(true)
        isConnectedFlag.set(false)
        pendingReconnectRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingReconnectRunnable = null
        activeSocket.getAndSet(null)?.close(1000, "Sender stopped")
        client.dispatcher.executorService.shutdown()
        client.connectionPool.evictAll()
    }

    companion object {
        private const val TAG = "RelayWebSocketClient"

        private fun policyToJson(p: TransportPolicy): JSONObject = JSONObject().apply {
            put("p2p", p.allowP2p)
            put("udp", p.allowServerUdp)
            put("tcp", p.allowTcp)
        }

        private fun parsePolicy(obj: JSONObject?, fallback: TransportPolicy): TransportPolicy {
            if (obj == null) return fallback
            return TransportPolicy(
                allowP2p = obj.optBoolean("p2p", fallback.allowP2p),
                allowServerUdp = obj.optBoolean("udp", fallback.allowServerUdp),
                allowTcp = obj.optBoolean("tcp", fallback.allowTcp),
            )
        }

        fun buildSenderEndpoint(
            rawNodeUrl: String,
            roomId: String,
            policy: TransportPolicy = TransportPolicy(),
        ): String {
            val trimmedUrl = rawNodeUrl.trim()
            val trimmedRoom = roomId.trim()
            require(trimmedUrl.isNotEmpty()) { "请输入节点 WebSocket 地址" }
            require(trimmedRoom.length in 1..64) { "房间号长度应为 1 至 64 个字符" }

            val withScheme = when {
                trimmedUrl.startsWith("https://", ignoreCase = true) ->
                    "wss://" + trimmedUrl.substring("https://".length)
                trimmedUrl.startsWith("http://", ignoreCase = true) ->
                    "ws://" + trimmedUrl.substring("http://".length)
                trimmedUrl.startsWith("ws://", ignoreCase = true) ||
                    trimmedUrl.startsWith("wss://", ignoreCase = true) -> trimmedUrl
                else -> "wss://$trimmedUrl"
            }

            val parsed = Uri.parse(withScheme)
            val host = parsed.host
            require(!host.isNullOrBlank()) { "节点地址缺少有效主机名或 IP" }

            require(parsed.userInfo == null && parsed.fragment == null && parsed.query == null) {
                "请输入节点地址，请勿包含账号、查询参数或邀请链接"
            }
            val normalizedPath = if (parsed.path.isNullOrBlank() || parsed.path == "/") "/ws" else parsed.path

            return parsed.buildUpon()
                .path(normalizedPath)
                .clearQuery()
                .appendQueryParameter("role", "sender")
                .appendQueryParameter("room", trimmedRoom)
                .appendQueryParameter("p2p", if (policy.allowP2p) "1" else "0")
                .appendQueryParameter("udp", if (policy.allowServerUdp) "1" else "0")
                .appendQueryParameter("tcp", if (policy.allowTcp) "1" else "0")
                .build()
                .toString()
        }

        private fun buildViewerWebUrl(rawNodeUrl: String, roomId: String, invite: String): String {
            val trimmedUrl = rawNodeUrl.trim()
            val trimmedRoom = roomId.trim()
            if (trimmedUrl.isEmpty()) return ""

            val httpLike = when {
                trimmedUrl.startsWith("wss://", ignoreCase = true) ->
                    "https://" + trimmedUrl.substring("wss://".length)
                trimmedUrl.startsWith("ws://", ignoreCase = true) ->
                    "http://" + trimmedUrl.substring("ws://".length)
                trimmedUrl.startsWith("http://", ignoreCase = true) ||
                    trimmedUrl.startsWith("https://", ignoreCase = true) -> trimmedUrl
                else -> "https://$trimmedUrl"
            }

            val parsed = Uri.parse(httpLike)
            if (parsed.host.isNullOrBlank()) return ""

            return parsed.buildUpon()
                .path("/")
                .clearQuery()
                .appendQueryParameter("room", trimmedRoom)
                .appendQueryParameter("autoconnect", "1")
                .encodedFragment("invite=$invite")
                .build()
                .toString()
        }
    }
}
