package com.phonecast.app.ui

import android.os.Build
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.Cast
import androidx.compose.material.icons.rounded.CastConnected
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Dns
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.Hub
import androidx.compose.material.icons.rounded.MeetingRoom
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedCard
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.phonecast.app.model.CastPhase
import com.phonecast.app.model.CastUiState
import com.phonecast.app.model.TransportPolicy
import com.phonecast.app.model.VideoCodec
import com.phonecast.app.model.VideoFps
import com.phonecast.app.model.VideoQuality
import kotlinx.coroutines.launch
import java.util.Locale

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PhoneCastScreen(
    uiState: CastUiState,
    serverUrl: String,
    roomId: String,
    hostKey: String,
    onHostKeyChange: (String) -> Unit,
    onRotateInvite: () -> Unit,
    selectedQuality: VideoQuality,
    selectedFps: VideoFps,
    selectedCodec: VideoCodec,
    audioEnabled: Boolean,
    transportPolicy: TransportPolicy,
    snackbarHostState: SnackbarHostState,
    onServerUrlChange: (String) -> Unit,
    onRoomIdChange: (String) -> Unit,
    onQualitySelect: (VideoQuality) -> Unit,
    onFpsSelect: (VideoFps) -> Unit,
    onCodecSelect: (VideoCodec) -> Unit,
    onAudioEnabledChange: (Boolean) -> Unit,
    onTransportPolicyChange: (TransportPolicy) -> Unit,
    onStartCastClick: () -> Unit,
    onStopCastClick: () -> Unit,
) {
    val isActive = uiState.isServiceRunning
    val clipboardManager = LocalClipboardManager.current
    val scope = rememberCoroutineScope()

    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Surface(
                            color = MaterialTheme.colorScheme.primaryContainer,
                            shape = RoundedCornerShape(12.dp),
                            modifier = Modifier.size(36.dp),
                        ) {
                            Box(contentAlignment = Alignment.Center) {
                                Icon(
                                    imageVector = if (uiState.wsConnected) Icons.Rounded.CastConnected else Icons.Rounded.Cast,
                                    contentDescription = null,
                                    tint = MaterialTheme.colorScheme.onPrimaryContainer,
                                    modifier = Modifier.size(20.dp),
                                )
                            }
                        }
                        Text(
                            text = "PhoneCast",
                            style = MaterialTheme.typography.titleLarge,
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.background,
                ),
            )
        },
        snackbarHost = { SnackbarHost(hostState = snackbarHostState) },
        bottomBar = {
            Surface(
                color = MaterialTheme.colorScheme.background,
                tonalElevation = 2.dp,
            ) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .navigationBarsPadding()
                        .padding(horizontal = 20.dp, vertical = 14.dp),
                ) {
                    if (isActive) {
                        Button(
                            onClick = onStopCastClick,
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(56.dp),
                            shape = RoundedCornerShape(28.dp),
                            colors = ButtonDefaults.buttonColors(
                                containerColor = MaterialTheme.colorScheme.error,
                                contentColor = MaterialTheme.colorScheme.onError,
                            ),
                        ) {
                            Icon(imageVector = Icons.Rounded.Stop, contentDescription = null)
                            Spacer(modifier = Modifier.width(8.dp))
                            Text(
                                text = "停止共享",
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                    } else {
                        Button(
                            onClick = onStartCastClick,
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(56.dp),
                            shape = RoundedCornerShape(28.dp),
                        ) {
                            Icon(imageVector = Icons.Rounded.PlayArrow, contentDescription = null)
                            Spacer(modifier = Modifier.width(8.dp))
                            Text(
                                text = "开始共享",
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                    }
                }
            }
        },
    ) { innerPadding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            StatusCard(uiState = uiState)

            ConnectionConfigCard(
                serverUrl = serverUrl,
                roomId = roomId,
                hostKey = hostKey,
                onHostKeyChange = onHostKeyChange,
                viewerWebUrl = if (uiState.wsConnected) uiState.inviteUrl else "",
                expiresAt = uiState.inviteExpiresAt,
                onRotateInvite = onRotateInvite,
                enabled = !isActive,
                onServerUrlChange = onServerUrlChange,
                onRoomIdChange = onRoomIdChange,
                onCopyViewerUrl = { url ->
                    if (System.currentTimeMillis() >= uiState.inviteExpiresAt) {
                        scope.launch { snackbarHostState.showSnackbar("邀请已过期，请重置邀请") }
                    } else {
                        clipboardManager.setText(AnnotatedString(url))
                        scope.launch { snackbarHostState.showSnackbar("已复制观看邀请") }
                    }
                },
            )

            TransportPolicyCard(
                policy = transportPolicy,
                isLive = isActive,
                onPolicyChange = onTransportPolicyChange,
            )

            QualityConfigCard(
                selectedQuality = selectedQuality,
                selectedFps = selectedFps,
                selectedCodec = selectedCodec,
                audioEnabled = audioEnabled,
                enabled = !isActive,
                onQualitySelect = onQualitySelect,
                onFpsSelect = onFpsSelect,
                onCodecSelect = onCodecSelect,
                onAudioEnabledChange = onAudioEnabledChange,
            )

            Spacer(modifier = Modifier.height(8.dp))
        }
    }
}

@Composable
private fun StatusCard(uiState: CastUiState) {
    val containerColor = when (uiState.phase) {
        CastPhase.STREAMING -> MaterialTheme.colorScheme.primaryContainer
        CastPhase.CONNECTING, CastPhase.STARTING, CastPhase.RECONNECTING ->
            MaterialTheme.colorScheme.tertiaryContainer
        CastPhase.ERROR -> MaterialTheme.colorScheme.errorContainer
        CastPhase.IDLE -> MaterialTheme.colorScheme.surfaceContainerLow
    }

    val contentColor = when (uiState.phase) {
        CastPhase.STREAMING -> MaterialTheme.colorScheme.onPrimaryContainer
        CastPhase.CONNECTING, CastPhase.STARTING, CastPhase.RECONNECTING ->
            MaterialTheme.colorScheme.onTertiaryContainer
        CastPhase.ERROR -> MaterialTheme.colorScheme.onErrorContainer
        CastPhase.IDLE -> MaterialTheme.colorScheme.onSurface
    }

    val indicatorColor = when (uiState.phase) {
        CastPhase.STREAMING -> Color(0xFF2E7D32)
        CastPhase.CONNECTING, CastPhase.STARTING, CastPhase.RECONNECTING -> Color(0xFFEF6C00)
        CastPhase.ERROR -> MaterialTheme.colorScheme.error
        CastPhase.IDLE -> MaterialTheme.colorScheme.outline
    }

    val phaseTitle = when (uiState.phase) {
        CastPhase.IDLE -> "未共享"
        CastPhase.STARTING -> "正在准备"
        CastPhase.CONNECTING -> "连接节点中"
        CastPhase.STREAMING -> "WebRTC 实时共享"
        CastPhase.RECONNECTING -> "断线重连中"
        CastPhase.ERROR -> "推流异常"
    }

    Card(
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(24.dp),
        colors = CardDefaults.cardColors(
            containerColor = containerColor,
            contentColor = contentColor,
        ),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Box(
                    modifier = Modifier
                        .size(12.dp)
                        .clip(CircleShape)
                        .background(indicatorColor),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = phaseTitle,
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.SemiBold,
                    )
                    Text(
                        text = uiState.statusMessage,
                        style = MaterialTheme.typography.bodySmall,
                        color = contentColor.copy(alpha = 0.85f),
                    )
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                MetricTile(
                    label = "在线 · ${uiState.viewerCount} 人",
                    value = uiState.activeTransportLabel,
                    modifier = Modifier.weight(1f),
                )
                MetricTile(
                    label = if (uiState.rttMs != null) "RTT ${uiState.rttMs} ms" else "实时码率",
                    value = String.format(Locale.US, "%.1f KB/s", uiState.bitrateKbps),
                    modifier = Modifier.weight(1f),
                )
                MetricTile(
                    label = if (uiState.encodedFps > 0) "${uiState.activeCodec.id.uppercase(Locale.US)} · ${uiState.encodedFps}fps" else "编码输出",
                    value = if (uiState.encodedWidth > 0 && uiState.encodedHeight > 0) {
                        "${uiState.encodedWidth}×${uiState.encodedHeight}"
                    } else {
                        "--"
                    },
                    modifier = Modifier.weight(1f),
                )
            }

            if (!uiState.errorMessage.isNullOrBlank()) {
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = MaterialTheme.colorScheme.errorContainer,
                    contentColor = MaterialTheme.colorScheme.onErrorContainer,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.ErrorOutline,
                            contentDescription = null,
                            modifier = Modifier.size(18.dp),
                        )
                        Text(
                            text = uiState.errorMessage,
                            style = MaterialTheme.typography.bodySmall,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun MetricTile(
    label: String,
    value: String,
    modifier: Modifier = Modifier,
) {
    Surface(
        modifier = modifier,
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surface.copy(alpha = 0.65f),
        contentColor = MaterialTheme.colorScheme.onSurface,
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = label,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = value,
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun ConnectionConfigCard(
    serverUrl: String,
    roomId: String,
    hostKey: String,
    onHostKeyChange: (String) -> Unit,
    viewerWebUrl: String,
    expiresAt: Long,
    onRotateInvite: () -> Unit,
    enabled: Boolean,
    onServerUrlChange: (String) -> Unit,
    onRoomIdChange: (String) -> Unit,
    onCopyViewerUrl: (String) -> Unit,
) {
    OutlinedCard(
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(24.dp),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Text(
                text = "节点配置",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
            )

            OutlinedTextField(
                value = serverUrl,
                onValueChange = onServerUrlChange,
                enabled = enabled,
                singleLine = true,
                label = { Text("节点 WebSocket 地址 (WSS / WS)") },
                placeholder = { Text("wss://cast.example.com/ws") },
                supportingText = { Text("支持 HTTPS 域名（自动补全 wss:// 与 /ws）或局域网 ws://") },
                leadingIcon = { Icon(imageVector = Icons.Rounded.Dns, contentDescription = null) },
                keyboardOptions = KeyboardOptions(
                    keyboardType = KeyboardType.Uri,
                    imeAction = ImeAction.Next,
                ),
                shape = RoundedCornerShape(16.dp),
                modifier = Modifier.fillMaxWidth(),
            )

            OutlinedTextField(
                value = roomId,
                onValueChange = onRoomIdChange,
                enabled = enabled,
                singleLine = true,
                label = { Text("房间号") },
                placeholder = { Text("room1") },
                leadingIcon = { Icon(imageVector = Icons.Rounded.MeetingRoom, contentDescription = null) },
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Next),
                shape = RoundedCornerShape(16.dp),
                modifier = Modifier.fillMaxWidth(),
            )

            OutlinedTextField(
                value = hostKey,
                onValueChange = onHostKeyChange,
                enabled = enabled,
                singleLine = true,
                label = { Text("开房密钥") },
                supportingText = { Text("由节点管理员提供，仅在本次应用会话中使用") },
                visualTransformation = PasswordVisualTransformation(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Done),
                shape = RoundedCornerShape(16.dp),
                modifier = Modifier.fillMaxWidth(),
            )

            if (viewerWebUrl.isNotBlank()) {
                Surface(
                    shape = RoundedCornerShape(16.dp),
                    color = MaterialTheme.colorScheme.secondaryContainer.copy(alpha = 0.6f),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(start = 14.dp, end = 6.dp, top = 8.dp, bottom = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = "观看邀请 · 有效至 " + java.text.DateFormat.getTimeInstance().format(java.util.Date(expiresAt)),
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSecondaryContainer.copy(alpha = 0.8f),
                            )
                            Text(
                                text = "复制链接发给观众",
                                style = MaterialTheme.typography.bodySmall,
                                fontWeight = FontWeight.Medium,
                                color = MaterialTheme.colorScheme.onSecondaryContainer,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        IconButton(onClick = { onCopyViewerUrl(viewerWebUrl) }) {
                            Icon(
                                imageVector = Icons.Rounded.ContentCopy,
                                contentDescription = "复制链接",
                                tint = MaterialTheme.colorScheme.onSecondaryContainer,
                                modifier = Modifier.size(20.dp),
                            )
                        }
                    }
                }
                TextButton(onClick = onRotateInvite) {
                    Text("重置邀请并断开所有观众")
                }
            }
        }
    }
}

@Composable
private fun TransportPolicyCard(
    policy: TransportPolicy,
    isLive: Boolean,
    onPolicyChange: (TransportPolicy) -> Unit,
) {
    OutlinedCard(
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(24.dp),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.Hub,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.size(20.dp),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "传输方式与优先级",
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.SemiBold,
                    )
                    Text(
                        text = if (isLive) {
                            "推流中支持实时切换（与网页端取交集）"
                        } else {
                            "按 1 → 2 → 3 自动降级，关闭项绝不触发"
                        },
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }

            TransportSwitchRow(
                order = "1",
                title = "P2P 打洞直连 (UDP)",
                subtitle = "优先直连，延迟最低且不耗服务器流量",
                checked = policy.allowP2p,
                onCheckedChange = { onPolicyChange(policy.copy(allowP2p = it)) },
            )

            TransportSwitchRow(
                order = "2",
                title = "服务器 UDP 中转",
                subtitle = "禁用 P2P 或直连失败时走服务器 UDP，无打洞",
                checked = policy.allowServerUdp,
                onCheckedChange = { onPolicyChange(policy.copy(allowServerUdp = it)) },
            )

            TransportSwitchRow(
                order = "3",
                title = "TCP (TLS) 兜底",
                subtitle = "UDP 被封时走 443 / 5349 加密中转保障连通",
                checked = policy.allowTcp,
                onCheckedChange = { onPolicyChange(policy.copy(allowTcp = it)) },
            )
        }
    }
}

@Composable
private fun TransportSwitchRow(
    order: String,
    title: String,
    subtitle: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) {
    Surface(
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 14.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Surface(
                shape = CircleShape,
                color = if (checked) MaterialTheme.colorScheme.primaryContainer else MaterialTheme.colorScheme.surfaceContainerHighest,
                modifier = Modifier.size(26.dp),
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Text(
                        text = order,
                        style = MaterialTheme.typography.labelMedium,
                        fontWeight = FontWeight.Bold,
                        color = if (checked) MaterialTheme.colorScheme.onPrimaryContainer else MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = title,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.Medium,
                )
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Switch(
                checked = checked,
                onCheckedChange = onCheckedChange,
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun QualityConfigCard(
    selectedQuality: VideoQuality,
    selectedFps: VideoFps,
    selectedCodec: VideoCodec,
    audioEnabled: Boolean,
    enabled: Boolean,
    onQualitySelect: (VideoQuality) -> Unit,
    onFpsSelect: (VideoFps) -> Unit,
    onCodecSelect: (VideoCodec) -> Unit,
    onAudioEnabledChange: (Boolean) -> Unit,
) {
    val minMbps = selectedQuality.minBitrateBps(selectedCodec) / 1_000_000.0
    val maxMbps = selectedQuality.maxBitrateBps(selectedFps, selectedCodec) / 1_000_000.0
    val supportsInternalAudio = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

    OutlinedCard(
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(24.dp),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.Tune,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.size(20.dp),
                )
                Text(
                    text = "画质、帧率与编码",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                )
            }

            SingleChoiceSegmentedButtonRow(
                modifier = Modifier.fillMaxWidth(),
            ) {
                VideoQuality.entries.forEachIndexed { index, preset ->
                    SegmentedButton(
                        selected = preset == selectedQuality,
                        onClick = { onQualitySelect(preset) },
                        enabled = enabled,
                        shape = SegmentedButtonDefaults.itemShape(
                            index = index,
                            count = VideoQuality.entries.size,
                        ),
                        label = { Text(text = preset.id, maxLines = 1) },
                    )
                }
            }

            SingleChoiceSegmentedButtonRow(
                modifier = Modifier.fillMaxWidth(),
            ) {
                VideoFps.entries.forEachIndexed { index, fps ->
                    SegmentedButton(
                        selected = fps == selectedFps,
                        onClick = { onFpsSelect(fps) },
                        enabled = enabled,
                        shape = SegmentedButtonDefaults.itemShape(
                            index = index,
                            count = VideoFps.entries.size,
                        ),
                        label = { Text(text = fps.label, maxLines = 1) },
                    )
                }
            }

            SingleChoiceSegmentedButtonRow(
                modifier = Modifier.fillMaxWidth(),
            ) {
                VideoCodec.entries.forEachIndexed { index, codec ->
                    SegmentedButton(
                        selected = codec == selectedCodec,
                        onClick = { onCodecSelect(codec) },
                        enabled = enabled,
                        shape = SegmentedButtonDefaults.itemShape(
                            index = index,
                            count = VideoCodec.entries.size,
                        ),
                        label = { Text(text = codec.label, maxLines = 1) },
                    )
                }
            }

            Surface(
                shape = RoundedCornerShape(16.dp),
                color = MaterialTheme.colorScheme.surfaceContainerLow,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Rounded.VolumeUp,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary,
                        modifier = Modifier.size(20.dp),
                    )
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = "同步手机声音",
                            style = MaterialTheme.typography.bodyMedium,
                            fontWeight = FontWeight.Medium,
                        )
                        Text(
                            text = if (supportsInternalAudio) {
                                "48kHz 立体声 Opus 20ms 内录（128 kbps）"
                            } else {
                                "系统内录需要 Android 10 及以上"
                            },
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    Switch(
                        checked = supportsInternalAudio && audioEnabled,
                        onCheckedChange = onAudioEnabledChange,
                        enabled = enabled && supportsInternalAudio,
                    )
                }
            }

            Text(
                text = String.format(
                    Locale.US,
                    "%s · %s · %s · WebRTC GCC %.1f–%.1f Mbps",
                    selectedQuality.label,
                    selectedFps.label,
                    selectedCodec.label,
                    minMbps,
                    maxMbps,
                ),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}
