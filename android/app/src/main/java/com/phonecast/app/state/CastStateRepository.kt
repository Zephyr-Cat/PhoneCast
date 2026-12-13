package com.phonecast.app.state

import com.phonecast.app.model.CastPhase
import com.phonecast.app.model.CastUiState
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

object CastStateRepository {
    private val _state = MutableStateFlow(CastUiState())
    val state: StateFlow<CastUiState> = _state.asStateFlow()

    fun update(transform: (CastUiState) -> CastUiState) {
        _state.update(transform)
    }

    fun resetToIdle(errorMessage: String? = null) {
        _state.value = CastUiState(
            phase = if (errorMessage != null) CastPhase.ERROR else CastPhase.IDLE,
            isServiceRunning = false,
            wsConnected = false,
            viewerCount = 0,
            bitrateKbps = 0.0,
            rttMs = null,
            activeTransportLabel = "待协商",
            encodedWidth = 0,
            encodedHeight = 0,
            encodedFps = 0,
            statusMessage = if (errorMessage != null) "推流已中止" else "待机中，等待开始共享",
            errorMessage = errorMessage,
        )
    }
}
