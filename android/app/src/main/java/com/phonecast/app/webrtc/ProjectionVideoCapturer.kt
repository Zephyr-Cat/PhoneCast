package com.phonecast.app.webrtc

import android.content.Context
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.projection.MediaProjection
import android.os.Build
import android.util.Log
import android.view.Surface
import org.webrtc.CapturerObserver
import org.webrtc.SurfaceTextureHelper
import org.webrtc.ThreadUtils
import org.webrtc.VideoCapturer
import org.webrtc.VideoFrame
import org.webrtc.VideoSink

/**
 * Screen capturer backed by an externally owned MediaProjection.
 * Resizes a single VirtualDisplay on rotation instead of recreating it (Android 14+ restriction).
 */
class ProjectionVideoCapturer(
    private val mediaProjection: MediaProjection,
    initialDensityDpi: Int,
) : VideoCapturer, VideoSink {

    private var surfaceTextureHelper: SurfaceTextureHelper? = null
    private var capturerObserver: CapturerObserver? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var inputSurface: Surface? = null

    @Volatile
    private var width: Int = 0

    @Volatile
    private var height: Int = 0

    @Volatile
    private var densityDpi: Int = initialDensityDpi.coerceAtLeast(160)

    @Volatile
    private var isDisposed: Boolean = false

    @Synchronized
    override fun initialize(
        surfaceTextureHelper: SurfaceTextureHelper,
        applicationContext: Context,
        capturerObserver: CapturerObserver,
    ) {
        check(!isDisposed) { "ProjectionVideoCapturer is disposed" }
        this.surfaceTextureHelper = surfaceTextureHelper
        this.capturerObserver = capturerObserver
    }

    @Synchronized
    override fun startCapture(width: Int, height: Int, framerate: Int) {
        if (isDisposed) return
        val helper = surfaceTextureHelper ?: return
        this.width = width
        this.height = height

        ThreadUtils.invokeAtFrontUninterruptibly(helper.handler) {
            if (isDisposed) return@invokeAtFrontUninterruptibly
            helper.setTextureSize(width, height)
            val surface = Surface(helper.surfaceTexture)
            inputSurface = surface
            virtualDisplay = mediaProjection.createVirtualDisplay(
                VIRTUAL_DISPLAY_NAME,
                width,
                height,
                densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                surface,
                null,
                null,
            )
            helper.startListening(this)
            capturerObserver?.onCapturerStarted(true)
            Log.i(TAG, "ProjectionVideoCapturer started: ${width}x${height} @ ${framerate}fps (dpi=$densityDpi)")
        }
    }

    @Synchronized
    fun updateFormat(newWidth: Int, newHeight: Int, newDensityDpi: Int, framerate: Int) {
        if (isDisposed) return
        if (newWidth <= 0 || newHeight <= 0) return
        if (newWidth == width && newHeight == height && newDensityDpi == densityDpi) return
        densityDpi = newDensityDpi.coerceAtLeast(160)
        changeCaptureFormat(newWidth, newHeight, framerate)
    }

    @Synchronized
    override fun changeCaptureFormat(newWidth: Int, newHeight: Int, framerate: Int) {
        if (isDisposed) return
        val helper = surfaceTextureHelper ?: return
        width = newWidth
        height = newHeight

        ThreadUtils.invokeAtFrontUninterruptibly(helper.handler) {
            if (isDisposed) return@invokeAtFrontUninterruptibly
            val vd = virtualDisplay ?: return@invokeAtFrontUninterruptibly
            try {
                helper.setTextureSize(newWidth, newHeight)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    val oldSurface = inputSurface
                    val nextSurface = Surface(helper.surfaceTexture)
                    vd.resize(newWidth, newHeight, densityDpi)
                    vd.surface = nextSurface
                    inputSurface = nextSurface
                    try {
                        oldSurface?.release()
                    } catch (_: Exception) {
                    }
                } else {
                    val oldSurface = inputSurface
                    try {
                        vd.release()
                    } catch (_: Exception) {
                    }
                    try {
                        oldSurface?.release()
                    } catch (_: Exception) {
                    }
                    val nextSurface = Surface(helper.surfaceTexture)
                    inputSurface = nextSurface
                    virtualDisplay = mediaProjection.createVirtualDisplay(
                        VIRTUAL_DISPLAY_NAME,
                        newWidth,
                        newHeight,
                        densityDpi,
                        DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                        nextSurface,
                        null,
                        null,
                    )
                }
                Log.i(TAG, "ProjectionVideoCapturer resized cleanly to ${newWidth}x${newHeight} (dpi=$densityDpi)")
            } catch (e: Exception) {
                Log.e(TAG, "Failed to resize VirtualDisplay to ${newWidth}x${newHeight}", e)
            }
        }
    }

    @Synchronized
    override fun stopCapture() {
        val helper = surfaceTextureHelper ?: return
        ThreadUtils.invokeAtFrontUninterruptibly(helper.handler) {
            try {
                helper.stopListening()
            } catch (_: Exception) {
            }
            capturerObserver?.onCapturerStopped()
            try {
                virtualDisplay?.surface = null
            } catch (_: Exception) {
            }
            try {
                virtualDisplay?.release()
            } catch (_: Exception) {
            }
            virtualDisplay = null
            try {
                inputSurface?.release()
            } catch (_: Exception) {
            }
            inputSurface = null
        }
    }

    @Synchronized
    override fun dispose() {
        if (isDisposed) return
        isDisposed = true
        stopCapture()
        surfaceTextureHelper = null
        capturerObserver = null
    }

    override fun onFrame(frame: VideoFrame) {
        if (!isDisposed) {
            capturerObserver?.onFrameCaptured(frame)
        }
    }

    override fun isScreencast(): Boolean = true

    companion object {
        private const val TAG = "ProjectionVideoCapturer"
        private const val VIRTUAL_DISPLAY_NAME = "PhoneCast-WebRTC-Display"
    }
}
