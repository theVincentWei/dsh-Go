package io.github.ccch1mneyyy.dsh_app.media

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.view.KeyEvent
import androidx.core.app.NotificationCompat
import io.github.ccch1mneyyy.dsh_app.MainActivity
import io.github.ccch1mneyyy.dsh_app.R
import io.github.ccch1mneyyy.dsh_app.i18n.AppStrings

/**
 * 音频产物后台播放的前台服务 (media/MediaVideoPlugin.kt 驱动):纯音频退后台/锁屏
 * 继续播,通知栏与锁屏出现媒体控制条。服务只承载「前台身份 + 通知 + MediaSession」,
 * 播放器本体仍在 plugin,两侧经 [bridge] 在主线程上对账。暂停后通知保留
 * [PAUSED_KEEP_MS] 供从锁屏点回来,超时或播完/关页即收,不常驻空转。
 */
class MediaPlaybackService : Service() {
    /** 主线程单例桥:plugin 实现状态与命令;各自的生命周期里挂上/摘下。
     *  放 companion 外:companion 内嵌套类型无法以 `MediaPlaybackService.Bridge` 引用。 */
    internal interface Bridge {
        fun title(): String
        fun playing(): Boolean
        fun positionMs(): Int
        fun durationMs(): Int
        fun speed(): Float
        fun onPlay(): Boolean
        fun onPause(): Boolean
        fun onSeekTo(positionMs: Long)
    }

    companion object {
        @Volatile internal var bridge: Bridge? = null
        /** 服务在跑与否:plugin 据此决定 refresh 是否拉活——用户 STOP/划掉通知收摊后,
         *  worker 的命令完成回调不能把服务再拉起来。 */
        @Volatile internal var running = false

        private const val CHANNEL = "media_playback_v2"
        private const val NOTIFICATION_ID = 0xd571
        /** 暂停后保留通知的时长:够从锁屏点回,又不常驻空转。 */
        private const val PAUSED_KEEP_MS = 60_000L
        /** 播放中的进度刷新节拍:ColorOS 锁屏媒体卡片不(完全)按 speed 外推进度,定期重发 playbackState 保实时。 */
        private const val PROGRESS_TICK_MS = 2_000L
        private const val ACTION_REFRESH = "io.github.ccch1mneyyy.dsh_app.media.REFRESH"

        /** 播放状态有变时由 plugin 调:服务没跑就以前台身份拉起。 */
        internal fun refresh(context: Context) {
            if (bridge == null) return
            context.startForegroundService(
                Intent(context, MediaPlaybackService::class.java).setAction(ACTION_REFRESH),
            )
        }

        /** 全部停了/页面关了:服务还收着就停掉(对没跑的服务是 no-op)。 */
        internal fun stop(context: Context) {
            context.stopService(Intent(context, MediaPlaybackService::class.java))
        }

        /** 播完这类「不会再有播放」的收场:没有在播就立即收,别留通知挂着。 */
        internal fun stopIfIdle(context: Context) {
            if (bridge?.playing() == true) refresh(context) else stop(context)
        }

        internal fun ensureChannel(context: Context) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            // IMPORTANCE_DEFAULT 是媒体控制条的标准档:不弹横幅不出声,但通知栏卡片与
            // 锁屏媒体区正常展示。IMPORTANCE_LOW 会被 ColorOS 等折叠进「不重要通知」
            // (真机实测 mUnimportant=true,卡片直接不可见)。渠道创建后 importance 代码
            // 改不动,只能换新 ID 让存量设备拿到正确档位;旧渠道留着不管。
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL, AppStrings.get(context, R.string.media_playback_channel), NotificationManager.IMPORTANCE_DEFAULT),
            )
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private var session: MediaSessionCompat? = null
    private var stopWhenIdle: Runnable? = null
    private var progressTick: Runnable? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        running = true
        ensureChannel(this)
        val s = MediaSessionCompat(this, "dsh_audio")
        // 命令只投递:plugin 在 worker 执行完后回刷服务(通知档位/倒计时),这里不读
        // 播放器也不刷通知——主线程零 MediaPlayer binder 调用(后台 media.server 延迟
        // 会把主线程卡到 ANR,真机实锤)。
        s.setCallback(object : MediaSessionCompat.Callback() {
            override fun onPlay() { bridge?.onPlay() }
            override fun onPause() { bridge?.onPause() }
            override fun onSeekTo(pos: Long) { bridge?.onSeekTo(pos) }
            override fun onStop() {
                bridge?.onPause()
                stopIdleNow()
            }
        })
        // 耳机/蓝牙线控与「划掉暂停态通知」都从 media button 进来。
        s.setMediaButtonReceiver(
            PendingIntent.getService(
                this, 0, Intent(this, MediaPlaybackService::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        )
        s.isActive = true
        session = s
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == Intent.ACTION_MEDIA_BUTTON) handleMediaButton(intent)
        startForegroundWith(bridge?.playing() == true)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        stopIdleTimer()
        cancelProgressTick()
        stopForeground(STOP_FOREGROUND_REMOVE)
        session?.release()
        session = null
        super.onDestroy()
    }

    /** 通知按钮/线控/划掉通知都汇到这里:key UP 才是有效动作。命令只投递,生效后的
     *  通知刷新由 plugin 的 worker 完成回调负责;STOP(划掉暂停态通知/线控停止)要
     *  立即收摊,不等那一拍。 */
    private fun handleMediaButton(intent: Intent) {
        val event = intent.getParcelableExtra<KeyEvent>(Intent.EXTRA_KEY_EVENT) ?: return
        if (event.action != KeyEvent.ACTION_UP) return
        val b = bridge ?: return
        when (event.keyCode) {
            KeyEvent.KEYCODE_MEDIA_PLAY -> b.onPlay()
            KeyEvent.KEYCODE_MEDIA_PAUSE -> b.onPause()
            KeyEvent.KEYCODE_MEDIA_STOP -> { b.onPause(); stopIdleNow() }
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, KeyEvent.KEYCODE_HEADSETHOOK ->
                if (b.playing()) b.onPause() else b.onPlay()
        }
    }

    /** 状态调度单点:读最新播放态刷通知,播放中起进度拍,暂停/收摊走保留倒计时。 */
    private fun refreshNow() {
        startForegroundWith(bridge?.playing() == true)
    }

    private fun startForegroundWith(playing: Boolean) {
        val notification = buildNotification(playing)
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        syncSession()
        if (playing) { stopIdleTimer(); scheduleProgressTick() } else { cancelProgressTick(); scheduleIdleStop() }
    }

    /** 播放中的进度拍:2s 一拍重发 playbackState,位置外推交给系统,但 ColorOS 锁屏
     *  卡片不(完全)外推,定期重发保进度实时。拍间发现翻转到暂停(播完/被控暂停,
     *  plugin 侧回刷还没来)就地切暂停档走保留倒计时;暂停/收摊即停,不空转。 */
    private fun scheduleProgressTick() {
        cancelProgressTick()
        val tick = Runnable {
            progressTick = null
            if (bridge?.playing() == true) {
                syncSession()
                scheduleProgressTick()
            } else {
                startForegroundWith(false)
            }
        }
        progressTick = tick
        main.postDelayed(tick, PROGRESS_TICK_MS)
    }

    private fun cancelProgressTick() {
        progressTick?.let(main::removeCallbacks)
        progressTick = null
    }

    private fun scheduleIdleStop() {
        stopIdleTimer()
        val stop = Runnable { stopIdleNow() }
        stopWhenIdle = stop
        main.postDelayed(stop, PAUSED_KEEP_MS)
    }

    private fun stopIdleTimer() {
        stopWhenIdle?.let(main::removeCallbacks)
        stopWhenIdle = null
    }

    private fun stopIdleNow() {
        stopIdleTimer()
        cancelProgressTick()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    /** 进度条交给系统按 playbackState 外推,状态一变才刷新,不自己滴答。 */
    private fun syncSession() {
        val s = session ?: return
        val b = bridge ?: return
        val playing = b.playing()
        s.setPlaybackState(
            PlaybackStateCompat.Builder()
                .setActions(
                    PlaybackStateCompat.ACTION_PLAY or
                        PlaybackStateCompat.ACTION_PAUSE or
                        PlaybackStateCompat.ACTION_PLAY_PAUSE or
                        PlaybackStateCompat.ACTION_SEEK_TO or
                        PlaybackStateCompat.ACTION_STOP
                )
                .setState(
                    if (playing) PlaybackStateCompat.STATE_PLAYING else PlaybackStateCompat.STATE_PAUSED,
                    b.positionMs().toLong(),
                    if (playing) b.speed() else 0f,
                )
                .build()
        )
        s.setMetadata(
            MediaMetadataCompat.Builder()
                .putString(MediaMetadataCompat.METADATA_KEY_TITLE, b.title())
                .putLong(MediaMetadataCompat.METADATA_KEY_DURATION, b.durationMs().toLong())
                .build()
        )
    }

    private fun buildNotification(playing: Boolean): Notification {
        val b = bridge
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        // 通知上的播放/暂停复用线控同一条路:服务活着才收得到(暂停态通知保留一阵)。
        val toggle = PendingIntent.getService(
            this, 0,
            Intent(this, MediaPlaybackService::class.java)
                .setAction(Intent.ACTION_MEDIA_BUTTON)
                .putExtra(Intent.EXTRA_KEY_EVENT, KeyEvent(KeyEvent.ACTION_UP, if (playing) KeyEvent.KEYCODE_MEDIA_PAUSE else KeyEvent.KEYCODE_MEDIA_PLAY)),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_dsh)
            .setContentTitle(b?.title() ?: AppStrings.get(this, R.string.media_playback_fallback_title))
            .setContentIntent(open)
            .setOnlyAlertOnce(true)
            .setOngoing(playing)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .addAction(
                if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                AppStrings.get(this, if (playing) R.string.media_playback_pause else R.string.media_playback_play),
                toggle,
            )
            .setStyle(
                androidx.media.app.NotificationCompat.MediaStyle()
                    .setMediaSession(session?.sessionToken)
                    .setShowActionsInCompactView(0)
            )
            .build()
    }
}
