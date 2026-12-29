package io.github.ccch1mneyyy.dsh_app.media

import android.app.Activity
import android.app.Application
import android.content.Context
import android.graphics.Bitmap
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.PowerManager
import android.view.WindowManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** Local materialized videos and loopback stream URLs; separate from launch playback. */
class MediaVideoPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler {
    private lateinit var methods: MethodChannel
    private lateinit var textures: TextureRegistry
    private lateinit var app: Application
    private lateinit var audio: AudioManager
    private val main = Handler(Looper.getMainLooper())
    // 并发容器:worker 线程的快照刷新要遍历它,主线程同时在做 open/close。
    private val clips = ConcurrentHashMap<Long, Clip>()
    /** detach 的纯音频会话:页面关了播放继续(后台播的产品预期),通知栏是唯一停止
     *  入口;换播/被挤掉/App 收尾才真正释放。上限 [DETACHED_CAPACITY],新的 detach
     *  挤掉旧的。键 = detachKey(本地文件绝对路径/流式文件名)。 */
    private val detached = LinkedHashMap<String, Clip>()
    private val DETACHED_CAPACITY = 1
    private val posterWorker = Executors.newSingleThreadExecutor { r -> Thread(r, "dsh-video-poster").apply { isDaemon = true } }
    private val probing = AtomicBoolean(false)
    private var activity: Activity? = null
    private var foreground = false
    private var attached = false
    private var keepScreenOn = false
    private var focusListener: AudioManager.OnAudioFocusChangeListener? = null

    // —— 播放器单一线程:MediaPlayer 的全部读数与命令都在 worker 串行执行,主线程
    //    零 MediaPlayer binder 调用(media.server 对后台 App 的 binder 请求可能延迟
    //    秒级,主线程同步等 >5s 即 ANR,真机锁屏实锤)。主线程只投递命令、收 result、
    //    更新 UI/通知;跨线程的状态交换走下面的快照。——
    private var workerThread: HandlerThread? = null
    private var worker: Handler? = null
    private val snapshot = AtomicReference(PlaybackSnapshot())
    private var snapshotTick: Runnable? = null

    /** 播放器状态快照:worker 每秒整体替换([AtomicReference]),服务/通知/常亮屏只读
     *  它,微秒级纯内存;title/position 的旧一拍对通知显示无感。 */
    internal data class PlaybackSnapshot(
        val title: String = "",
        val playing: Boolean = false,
        val audioPlaying: Boolean = false,
        val positionMs: Int = 0,
        val durationMs: Int = 0,
        val speed: Float = 1f,
    )

    private val SNAPSHOT_TICK_MS = 1_000L

    /** 纯音频(没有视频轨)也走这个播放器:画面交给 App 侧的音频形态渲染。
     *  player 由 worker 线程构造(open 时才存在),事件回调因此全部落在 worker;
     *  跨线程读写的状态字段加 @Volatile。path 是断点续播的 detach 键(本地文件绝对
     *  路径/流式文件名)。 */
    private class Clip(val producer: TextureRegistry.SurfaceProducer) {
        var player: MediaPlayer? = null
        var path: String? = null
        @Volatile var prepared = false
        @Volatile var audioOnly = false
        var title = ""
        var pending: MethodChannel.Result? = null
        var timeout: Runnable? = null
        @Volatile var buffering = false
    }
    private val lifecycle = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityResumed(a: Activity) { if (a === activity) foreground = true }
        override fun onActivityPaused(a: Activity) {
            if (a !== activity) return
            foreground = false
            // 退后台只暂停视频(没有画面,后台播无意义);纯音频继续播,
            // 由前台服务(MediaPlaybackService)保活,通知栏可控制。
            val videoClips = clips.values.filter { it.prepared && !it.audioOnly }
            if (videoClips.isNotEmpty()) {
                worker?.post {
                    videoClips.forEach { runCatching { it.player?.pause() } }
                    refreshSnapshot()
                    main.post { updateKeepScreenOn() }
                }
            }
            // 音频还在播就守住焦点;没有任何出声的了才放(读快照,主线程不碰播放器)。
            if (!snapshot.get().playing) abandonFocus()
            updateKeepScreenOn()
        }
        override fun onActivityCreated(a: Activity, state: Bundle?) {}
        override fun onActivityStarted(a: Activity) {}
        override fun onActivityStopped(a: Activity) {}
        override fun onActivitySaveInstanceState(a: Activity, state: Bundle) {}
        override fun onActivityDestroyed(a: Activity) { if (a === activity) closeAll() }
    }
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        app = binding.applicationContext as Application
        audio = app.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        textures = binding.textureRegistry
        methods = MethodChannel(binding.binaryMessenger, "dsh/media_video").also { it.setMethodCallHandler(this) }
        ensureWorker()
        MediaPlaybackService.bridge = playbackBridge
        attached = true
        app.registerActivityLifecycleCallbacks(lifecycle)
    }
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        attached = false
        methods.setMethodCallHandler(null)
        app.unregisterActivityLifecycleCallbacks(lifecycle)
        closeAll()
        MediaPlaybackService.bridge = null
        snapshotTick?.let { worker?.removeCallbacks(it) }
        snapshotTick = null
        workerThread?.quitSafely()
        workerThread = null
        worker = null
        posterWorker.shutdownNow()
    }
    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivityForConfigChanges() { foreground = false; closeAll(); activity = null }
    override fun onDetachedFromActivity() = onDetachedFromActivityForConfigChanges()

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "open" -> openFile(call.argument<String>("path"), result)
            "openUrl" -> openUrl(call.argument<String>("url"), result)
            "poster" -> poster(call.argument<String>("path"), result)
            "posterUrl" -> posterUrl(call.argument<String>("url"), result)
            "frame" -> frame(call.argument<String>("path"), call.argument<Number>("timeMs")?.toLong() ?: 0L, result)
            "frameUrl" -> frameUrl(call.argument<String>("url"), call.argument<Number>("timeMs")?.toLong() ?: 0L, result)
            else -> {
                val id = call.argument<Number>("texture")?.toLong() ?: -1L
                if (call.method == "close") { close(id); result.success(null); return }
                val clip = clips[id]
                if (clip == null || !clip.prepared) { result.error("closed", "video is closed", null); return }
                try {
                    when (call.method) {
                        "play" -> {
                            // 非前台只拦视频;纯音频放行(退后台/锁屏继续播是本次的需求)。
                            if (!foreground && !clip.audioOnly) { result.error("background", "app is not in foreground", null); return }
                            // 焦点是 audioserver 的快调用(无后台延迟惩罚),留在主线程。
                            if (!requestFocus()) { result.error("audio_focus", "audio focus unavailable", null); return }
                            runCommand(id, clip, {
                                clips.values.filter { it !== clip && it.prepared }.forEach { runCatching { it.player?.pause() } }
                                clip.player?.start()
                            }, { ok -> if (ok) result.success(null) else result.error("playback", "video playback failed", null) })
                        }
                        "pause" -> {
                            runCommand(id, clip, { clip.player?.pause() }, { ok -> if (ok) result.success(null) else result.error("playback", "video playback failed", null) })
                            abandonFocus()
                        }
                        "seek" -> {
                            runCommand(id, clip, {
                                val target = MediaVideos.seek(call.argument<Number>("positionMs")?.toLong() ?: 0, clip.player?.duration ?: 0)
                                if (Build.VERSION.SDK_INT >= 26) clip.player?.seekTo(target.toLong(), MediaPlayer.SEEK_CLOSEST_SYNC) else clip.player?.seekTo(target)
                            }, { ok -> if (ok) result.success(null) else result.error("playback", "video playback failed", null) })
                        }
                        "speed" -> {
                            val rate = call.argument<Number>("rate")?.toFloat() ?: 1f
                            runCommand(id, clip, {
                                if (Build.VERSION.SDK_INT >= 23) clip.player?.let { p ->
                                    p.playbackParams = p.playbackParams.setSpeed(rate)
                                }
                            }, { ok -> if (ok) result.success(null) else result.error("playback", "video playback failed", null) })
                        }
                        "state" -> {
                            // Dart 每 400ms 轮询 UI 进度:实时读,但读数放 worker,不卡主线程。
                            worker?.post {
                                val value = clip.player?.let { p ->
                                    runCatching {
                                        mapOf(
                                            "positionMs" to p.currentPosition,
                                            "durationMs" to p.duration,
                                            "playing" to p.isPlaying,
                                            "buffering" to clip.buffering,
                                        )
                                    }.getOrNull()
                                }
                                main.post {
                                    if (value != null) result.success(value)
                                    else { close(id, "playback"); result.error("playback", "video playback failed", null) }
                                }
                            }
                        }
                        else -> result.notImplemented()
                    }
                } catch (_: Exception) { close(id); result.error("playback", "video playback failed", null) }
            }
        }
    }

    private fun openFile(path: String?, result: MethodChannel.Result) {
        if (!MediaVideos.localFile(path)) { result.error("invalid", "a local video file is required", null); return }
        // detach 键 = 绝对路径:同文件关页重开,原生断点续播。
        startSession(path!!, File(path!!).name, { player -> FileInputStream(path!!).use { player.setDataSource(it.fd) } }, result)
    }

    private fun openUrl(url: String?, result: MethodChannel.Result) {
        if (!MediaVideos.loopbackUrl(url)) { result.error("invalid", "a loopback stream url is required", null); return }
        // 流式 URL 的路径末段就是展示用文件名(/v/<token>/<name>,VideoStreamServer._urlOf)。
        // token 每次换流都变,detach 键退而用文件名近似同文件。
        val name = url?.let { runCatching { Uri.parse(it).lastPathSegment }.getOrNull() }
            ?.let { runCatching { Uri.decode(it) }.getOrNull() }
            ?.takeIf { it.isNotBlank() }
        startSession(name, name ?: "", { player -> player.setDataSource(url!!) }, result)
    }

    private fun startSession(detachKey: String?, title: String, setSource: (MediaPlayer) -> Unit, result: MethodChannel.Result) {
        // 断点续播:先把同键的 detached 摘出来(避免被下面的 closeAll 误杀),再收尾。
        val resumed = detachKey?.let { detached.remove(it) }
        closeAll()
        var resumeMs = 0
        if (resumed != null) {
            // 快照此刻的主体就是 resumed:position 即关页后播到的位置(≤1s 误差)。
            resumeMs = snapshot.get().positionMs
            releaseDetached(resumed)
        }
        // TextureRegistry 只在主线程:create/回调/setSize/release 都是 platform 线程 API。
        val producer = try { textures.createSurfaceProducer() } catch (_: Exception) {
            result.error("unsupported", "cannot open video", null); return
        }
        val surface = producer
        val id = surface.id()
        val clip = Clip(surface).also { it.pending = result; it.title = title; it.path = detachKey }
        clips[id] = clip
        val timeout = Runnable { if (clip.pending != null) close(id, "timeout") }
        clip.timeout = timeout
        main.postDelayed(timeout, 20_000)
        surface.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceAvailable() {
                if (clips[id] !== clip) return
                val p = clip.player ?: return
                val win = surface.surface
                worker?.post { runCatching { p.setSurface(win) } }
            }
            override fun onSurfaceCleanup() {
                if (clips[id] !== clip) return
                pauseAll()
                val p = clip.player
                worker?.post { runCatching { p?.setSurface(null) } }
            }
        })
        val initialWindow = surface.surface
        // MediaPlayer 全生命周期在 worker:构造即把事件 Handler 绑到 worker Looper,
        // prepared/seek 完成/播完/出错/TimeProvider 内部逻辑(会同步读 position 这类
        // binder)全部落在 worker——锁屏时 media.server 延迟 binder 只可能阻塞 worker,
        // 主线程免疫(第二轮 ANR 的根治点)。TextureRegistry 的 surface 引用在主线程取好
        // 再传进来;worker 内部对同一 player 天然串行,内部锁互斥只发生在 worker。
        worker?.post {
            val p = runCatching {
                MediaPlayer().apply {
                    // 锁屏后 CPU 可能休眠:播放内核自带 PARTIAL_WAKE_LOCK(WAKE_LOCK 权限已在),
                    // 暂停/释放时自动交回,不需要手动管理。
                    setWakeMode(app, PowerManager.PARTIAL_WAKE_LOCK)
                    setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
                    setOnVideoSizeChangedListener { _, w, h ->
                        main.post { if (clips[id] === clip && w > 0 && h > 0) surface.setSize(w, h) }
                    }
                    setOnCompletionListener {
                        if (clips[id] !== clip) return@setOnCompletionListener
                        refreshSnapshot()
                        main.post {
                            abandonFocus()
                            updateKeepScreenOn()
                            // 播完:快照已刷新,stopIfIdle 的收摊判定准确。
                            if (clip.audioOnly) refreshService(completed = true)
                        }
                    }
                    setOnInfoListener { _, what, _ ->
                        if (clips[id] !== clip) return@setOnInfoListener false
                        when (what) {
                            MediaPlayer.MEDIA_INFO_BUFFERING_START -> clip.buffering = true
                            MediaPlayer.MEDIA_INFO_BUFFERING_END -> clip.buffering = false
                        }
                        false
                    }
                    setOnErrorListener { _, _, _ -> main.post { close(id, "playback") }; true }
                    setOnPreparedListener { mp ->
                        if (clips[id] !== clip) return@setOnPreparedListener
                        // 没有视频轨=纯音频:照常 prepared,宽高报 0,App 侧走音频形态;
                        // 纹理不会来帧,也不再据此拒播。
                        val audioOnly = mp.videoWidth <= 0 || mp.videoHeight <= 0
                        if (audioOnly && mp.duration <= 0) { main.post { close(id, "unsupported") }; return@setOnPreparedListener }
                        clip.prepared = true
                        clip.audioOnly = audioOnly
                        if (!audioOnly) main.post { if (clips[id] === clip) surface.setSize(mp.videoWidth, mp.videoHeight) }
                        // 原生断点续播:关页 detach 记下的位置,prepared 后接着放。
                        // Dart 自己的进度存档 seek 若随后到来(位置近似),后发覆盖,殊途同归。
                        if (audioOnly && resumeMs > 500) runCatching {
                            if (Build.VERSION.SDK_INT >= 26) mp.seekTo(resumeMs.toLong(), MediaPlayer.SEEK_CLOSEST_SYNC) else mp.seekTo(resumeMs)
                        }
                        main.post {
                            clip.timeout?.let(main::removeCallbacks)
                            val pending = clip.pending
                            clip.pending = null
                            pending?.success(
                                mapOf(
                                    "texture" to id,
                                    "width" to mp.videoWidth,
                                    "height" to mp.videoHeight,
                                    "durationMs" to mp.duration,
                                    "audioOnly" to audioOnly,
                                )
                            )
                        }
                    }
                }
            }.getOrNull()
            if (p == null || clips[id] !== clip) {
                runCatching { p?.release() }
                main.post { close(id, "unsupported") }
                return@post
            }
            clip.player = p
            val ok = runCatching {
                setSource(p)
                p.setSurface(initialWindow)
                p.prepareAsync()
            }.isSuccess
            if (!ok) {
                runCatching { p.release() }
                main.post { close(id, "unsupported") }
            }
        }
    }

    private fun requestFocus(): Boolean {
        if (focusListener != null) return true
        val listener = object : AudioManager.OnAudioFocusChangeListener {
            override fun onAudioFocusChange(change: Int) {
                if (change <= 0) main.post {
                    // A queued loss must not pause a later request; cleanup here is best effort.
                    if (focusListener === this) runCatching { pauseAll() }
                }
            }
        }
        focusListener = listener
        var granted = false
        try {
            granted = audio.requestAudioFocus(listener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
            return granted
        } finally {
            if (!granted) abandonFocus()
        }
    }
    private fun abandonFocus() {
        val listener = focusListener ?: return
        focusListener = null
        audio.abandonAudioFocus(listener)
    }
    private fun pauseAll() {
        // 被打断(来电/抢焦点):全暂停(active 与 detached 都算)。命令走 worker,
        // 收尾(常亮屏/服务档位)在快照刷新后。
        val prepared = (clips.values.asSequence() + detached.values.asSequence())
            .filter { it.prepared && it.player != null }.toList()
        if (prepared.isNotEmpty()) {
            worker?.post {
                prepared.forEach { runCatching { it.player?.pause() } }
                refreshSnapshot()
                main.post {
                    updateKeepScreenOn()
                    refreshService()
                }
            }
        }
        abandonFocus()
    }
    private fun closeAll() {
        // App 级收尾/换播:active 与 detached 全部真正释放,detach 的断点随之作废。
        clips.keys.toList().forEach { close(it, allowDetach = false) }
        detached.values.toList().forEach { releaseDetached(it) }
        detached.clear()
        abandonFocus()
        if (clips.isEmpty() && detached.isEmpty()) {
            snapshot.set(PlaybackSnapshot())
            runCatching { MediaPlaybackService.stop(app) }
        }
    }

    /** 页面关了但播放继续:纯音频会话 detach 而不是释放。服务/通知/焦点原样保留
     *  (还在播就继续挂),通知栏成为唯一的停止入口。 */
    private fun detach(clip: Clip) {
        val path = clip.path ?: return releaseDetached(clip)
        while (detached.size >= DETACHED_CAPACITY) {
            val eldest = detached.keys.firstOrNull() ?: break
            detached.remove(eldest)?.let { releaseDetached(it) }
        }
        // texture 即刻归还:音频没有画面,detach 后不再需要 producer;
        // cleanup 回调里的 pauseAll 有 clips 身份检查,不会误停 detached 的播放。
        val p = clip.player
        worker?.post { runCatching { p?.setSurface(null) } }
        runCatching { clip.producer.release() }
        detached[path] = clip
    }

    /** 真正释放一个 detached 会话(player 挪 worker release;producer 已在 detach 时归还)。 */
    private fun releaseDetached(clip: Clip) {
        clip.timeout?.let(main::removeCallbacks)
        clip.pending = null
        val player = clip.player
        worker?.post {
            runCatching { player?.release() }
            refreshSnapshot()
        }
    }

    /** 纯音频的播放状态有变:让前台服务跟上(拉起/暂停态/收摊)。服务调用失败不致命——
     *  后台启动限制收紧的 ROM 上顶多丢保活与通知,播放本身不受影响。
     *  服务已死且没在播时不再拉活:那是用户刚 STOP/划掉通知收的摊,尊重它。 */
    private fun refreshService(completed: Boolean = false) {
        // detached 会话也算数:页面关了播放还在,通知/服务必须继续跟上。
        if (clips.values.none { it.audioOnly } && detached.isEmpty()) return
        runCatching {
            val playing = snapshot.get().audioPlaying
            when {
                completed -> if (playing) MediaPlaybackService.refresh(app) else MediaPlaybackService.stopIfIdle(app)
                MediaPlaybackService.running || playing -> MediaPlaybackService.refresh(app)
            }
        }
    }

    /** 只在 worker 线程调(快照刷新):MediaPlayer 读数是 binder,主线程禁用。 */
    private fun isPlaying(clip: Clip): Boolean = runCatching { clip.player?.isPlaying == true }.getOrDefault(false)

    // —— worker 线程与快照 ——

    private fun ensureWorker() {
        if (worker != null) return
        val t = HandlerThread("dsh-media-player").apply { start() }
        workerThread = t
        worker = Handler(t.looper)
        scheduleSnapshotTick()
    }

    /** 每秒刷新快照(worker 自续):服务/通知/常亮屏的全部播放器读数都来自这里。 */
    private fun scheduleSnapshotTick() {
        snapshotTick?.let { worker?.removeCallbacks(it) }
        val tick = object : Runnable {
            override fun run() {
                refreshSnapshot()
                worker?.postDelayed(this, SNAPSHOT_TICK_MS)
            }
        }
        snapshotTick = tick
        worker?.postDelayed(tick, SNAPSHOT_TICK_MS)
    }

    private fun refreshSnapshot() {
        // detached 会话也在快照里:页面关了播放还在,通知/服务的读数不能断。
        val audio = (clips.values.asSequence() + detached.values.asSequence())
            .firstOrNull { it.audioOnly && it.prepared && it.player != null }
        val audioPlaying = audio?.let { isPlaying(it) } ?: false
        val anyPlaying = audioPlaying ||
            (clips.values.asSequence() + detached.values.asSequence())
                .any { it !== audio && it.prepared && isPlaying(it) }
        val next = if (audio == null) {
            PlaybackSnapshot(playing = anyPlaying)
        } else {
            runCatching {
                val p = audio.player ?: return@runCatching PlaybackSnapshot(title = audio.title, playing = anyPlaying)
                PlaybackSnapshot(
                    title = audio.title,
                    playing = anyPlaying,
                    audioPlaying = audioPlaying,
                    positionMs = p.currentPosition,
                    durationMs = p.duration,
                    speed = if (Build.VERSION.SDK_INT >= 23) p.playbackParams.speed else 1f,
                )
            }.getOrDefault(PlaybackSnapshot(title = audio.title, playing = anyPlaying))
        }
        snapshot.set(next)
    }

    /** channel 命令:投递 worker 串行执行;完成后刷快照、回主线程收尾(result/常亮屏/
     *  服务档位)。失败统一关会话。主线程全程零 MediaPlayer binder 调用。 */
    private fun runCommand(id: Long, clip: Clip, command: () -> Unit, then: (Boolean) -> Unit) {
        worker?.post {
            val ok = runCatching(command).isSuccess
            refreshSnapshot()
            main.post {
                if (ok) {
                    updateKeepScreenOn()
                    then(true)
                    // 纯音频起前台服务:后台/锁屏保活 + 通知栏媒体控制条;视频前台播不需要。
                    if (clip.audioOnly) refreshService()
                } else {
                    close(id, "playback")
                    then(false)
                }
            }
        }
    }

    /** 通知栏/锁屏/线控的读数与命令:读数全走快照(纯内存),命令投递 worker。
     *  返回值语义是「已受理」;生效后的服务刷新由 worker 完成回调(workerThenRefresh)
     *  负责,这里不再直接刷。 */
    private val playbackBridge = object : MediaPlaybackService.Bridge {
        // 通知栏控制的是后台正在放的那首:active 优先,没有则找 detached。
        private fun clip(): Clip? = clips.values.firstOrNull { it.audioOnly && it.prepared && it.player != null }
            ?: detached.values.firstOrNull { it.audioOnly && it.prepared && it.player != null }
        override fun title(): String = snapshot.get().title.ifBlank { clip()?.title ?: "" }
        override fun playing(): Boolean = snapshot.get().audioPlaying
        override fun positionMs(): Int = snapshot.get().positionMs
        override fun durationMs(): Int = snapshot.get().durationMs
        override fun speed(): Float = snapshot.get().speed
        override fun onPlay(): Boolean {
            val clip = clip() ?: return false
            // 焦点( audioserver 快调用)主线程;播放命令走 worker。
            if (!requestFocus()) return false
            val p = clip.player ?: return false
            workerThenRefresh {
                // 暂停在结尾再恢复:MediaPlayer 的 start() 不动,从头来。
                if (p.duration > 0 && p.currentPosition >= p.duration) p.seekTo(0)
                p.start()
            }
            return true
        }
        override fun onPause(): Boolean {
            val clip = clip() ?: return false
            val p = clip.player ?: return false
            workerThenRefresh { p.pause() }
            abandonFocus()
            updateKeepScreenOn()
            return true
        }
        override fun onSeekTo(positionMs: Long) {
            val clip = clip() ?: return
            val p = clip.player ?: return
            workerThenRefresh {
                // 与主路径 "seek" 分支同构:先经 MediaVideos.seek 清洗成 Int 再走 long 重载。
                val position = MediaVideos.seek(positionMs, p.duration)
                if (Build.VERSION.SDK_INT >= 26) p.seekTo(position.toLong(), MediaPlayer.SEEK_CLOSEST_SYNC) else p.seekTo(position)
            }
        }
    }

    /** bridge 命令:worker 执行 → 刷快照 → 回主线程刷服务(通知档位/倒计时跟上)。 */
    private fun workerThenRefresh(command: () -> Unit) {
        worker?.post {
            runCatching(command)
            refreshSnapshot()
            main.post { refreshService() }
        }
    }

    /** 播放中屏幕常亮,音频与视频一视同仁:窗口级 FLAG_KEEP_SCREEN_ON,前台有效、暂停即灭,不需要任何权限。
     *  播放与否读快照(worker 每秒刷新):主线程不再直读 MediaPlayer.isPlaying(binder)。 */
    private fun updateKeepScreenOn() {
        val on = snapshot.get().playing
        if (on == keepScreenOn) return
        keepScreenOn = on
        val window = activity?.window ?: return
        if (on) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }
    /** 关会话:纯音频的正常关闭(页面 dispose)走 detach——播放继续,不停播;
     *  出错/超时/视频/App 收尾才真正释放。 */
    private fun close(id: Long, code: String = "closed", allowDetach: Boolean = true) {
        val clip = clips.remove(id) ?: return
        clip.timeout?.let(main::removeCallbacks)
        clip.pending?.error(code, "video unavailable", null)
        clip.pending = null
        if (allowDetach && code == "closed" && clip.audioOnly && clip.prepared && clip.player != null) {
            detach(clip)
            return
        }
        val player = clip.player
        val producer = clip.producer
        // player.release 也是 media.server binder:挪 worker;producer(TextureRegistry)
        // 是 platform 线程 API,留在主线程。
        worker?.post {
            runCatching { player?.release() }
            refreshSnapshot()
        }
        runCatching { producer.release() }
        if (clips.isEmpty() && detached.isEmpty()) {
            abandonFocus()
            // 会话全没了(页面关了/换片):前台服务与通知一并收掉,不常驻空转。
            snapshot.set(PlaybackSnapshot())
            runCatching { MediaPlaybackService.stop(app) }
        }
        updateKeepScreenOn()
    }

    private fun poster(path: String?, result: MethodChannel.Result) {
        if (!MediaVideos.localFile(path)) { result.error("invalid", "a local video file is required", null); return }
        extractFrame({ retriever -> FileInputStream(path!!).use { retriever.setDataSource(it.fd) } }, 0L, MediaVideos.POSTER_MAX_DIM, 80, result)
    }

    private fun posterUrl(url: String?, result: MethodChannel.Result) {
        if (!MediaVideos.loopbackUrl(url)) { result.error("invalid", "a loopback stream url is required", null); return }
        extractFrame({ retriever -> retriever.setDataSource(url, HashMap<String, String>()) }, 0L, MediaVideos.POSTER_MAX_DIM, 80, result)
    }

    /// 拖动进度条的画面预览:同海报一路的抽帧,任意时刻、更小的图。
    private fun frame(path: String?, timeMs: Long, result: MethodChannel.Result) {
        if (!MediaVideos.localFile(path)) { result.error("invalid", "a local video file is required", null); return }
        extractFrame({ retriever -> FileInputStream(path!!).use { retriever.setDataSource(it.fd) } }, timeMs * 1000, MediaVideos.PREVIEW_MAX_DIM, 75, result)
    }

    private fun frameUrl(url: String?, timeMs: Long, result: MethodChannel.Result) {
        if (!MediaVideos.loopbackUrl(url)) { result.error("invalid", "a loopback stream url is required", null); return }
        extractFrame({ retriever -> retriever.setDataSource(url, HashMap<String, String>()) }, timeMs * 1000, MediaVideos.PREVIEW_MAX_DIM, 75, result)
    }

    private fun extractFrame(setSource: (MediaMetadataRetriever) -> Unit, timeUs: Long, maxDim: Int, quality: Int, result: MethodChannel.Result) {
        // A broken platform decoder must not accumulate workers when cards scroll.
        if (!probing.compareAndSet(false, true)) { result.success(null); return }
        var answered = false
        val timeout = Runnable { if (!answered) { answered = true; result.error("timeout", "frame extraction timed out", null) } }
        main.postDelayed(timeout, 10_000)
        posterWorker.execute {
            val bytes = runCatching {
                val retriever = MediaMetadataRetriever()
                try {
                    setSource(retriever)
                    val w = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
                    val h = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
                    if (w <= 0 || h <= 0) return@runCatching null
                    // API 26 cannot request a scaled frame: avoid a large full-resolution
                    // bitmap just for a scrolling card or a drag preview. Playback is still available.
                    if (Build.VERSION.SDK_INT < 27 && w.toLong() * h > 4_000_000L) return@runCatching null
                    val (pw, ph) = MediaVideos.scaledSize(w, h, maxDim)
                    val frame = if (Build.VERSION.SDK_INT >= 27) retriever.getScaledFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, pw, ph) else retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                    if (frame == null) return@runCatching null
                    try {
                        val (sw, sh) = MediaVideos.scaledSize(frame.width, frame.height, maxDim)
                        val scaled = if (sw == frame.width && sh == frame.height) frame else Bitmap.createScaledBitmap(frame, sw, sh, true)
                        try { ByteArrayOutputStream().use { scaled.compress(Bitmap.CompressFormat.JPEG, quality, it); it.toByteArray() } }
                        finally { if (scaled !== frame) scaled.recycle() }
                    } finally { frame.recycle() }
                } finally { runCatching { retriever.release() } }
            }.getOrNull()
            probing.set(false)
            main.post {
                main.removeCallbacks(timeout)
                if (!answered) { answered = true; if (attached) result.success(bytes) }
            }
        }
    }
}

internal object MediaVideos {
    fun localFile(path: String?): Boolean = path != null && File(path).isAbsolute && File(path).isFile

    /** Only the app's own loopback stream server may be handed to the player. */
    private val LOOPBACK_HOSTS = setOf("localhost", "127.0.0.1", "[::1]", "::1", "[0:0:0:0:0:0:0:1]")
    fun loopbackUrl(url: String?): Boolean {
        if (url.isNullOrEmpty()) return false
        val uri = runCatching { Uri.parse(url) }.getOrNull() ?: return false
        if ((uri.scheme ?: "").lowercase() != "http") return false
        val host = (uri.host ?: return false).lowercase()
        return host in LOOPBACK_HOSTS
    }

    fun seek(position: Long, duration: Int): Int = position.coerceIn(0L, maxOf(0, duration).toLong()).toInt()

    /// 卡片海报 / 拖动预览各自的最长边(像素)。预览小一档:屏幕上一闪而过。
    const val POSTER_MAX_DIM = 512
    const val PREVIEW_MAX_DIM = 320

    fun scaledSize(width: Int, height: Int, maxDim: Int): Pair<Int, Int> {
        val scale = minOf(1.0, maxDim.toDouble() / maxOf(1, width, height))
        return maxOf(1, (width * scale).toInt()) to maxOf(1, (height * scale).toInt())
    }
}
