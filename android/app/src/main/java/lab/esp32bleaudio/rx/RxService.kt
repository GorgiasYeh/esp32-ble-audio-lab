// 連著 BLE 裝置時的前景服務：App 在背景時系統才不會凍結它，錄音才收得完整（ADR 0021「BLE」）。
package lab.esp32bleaudio.rx

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.util.Log
import lab.esp32bleaudio.core.LinkKind
import lab.esp32bleaudio.core.LinkState
import lab.esp32bleaudio.core.RxSnapshot

/** 沒有自己的邏輯：連線在 [RxController]（跟著 process）。這裡只讓 process 活著並顯示通知。 */
class RxService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // 系統重啟服務時 process 是新的：碰一下 rx 就會重新建立並連線
        val s = (application as ErhYuApp).rx.snapshot
        try {
            startForeground(ID, notification(this, text(s)), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } catch (e: Exception) { // 權限被收回，或不允許從背景啟動
            Log.w("ErhYu", "前景服務無法啟動", e)
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    companion object {
        private const val ID = 1
        private const val CHANNEL = "connection"
        private var shown: String? = null

        /** 依狀態啟動、更新或停止。主執行緒呼叫。 */
        fun update(c: Context, s: RxSnapshot) {
            val active = s.linkKind == LinkKind.BLE && s.link != LinkState.Idle && s.link !is LinkState.Unavailable
            val text = if (active) text(s) else null
            if (text == shown) return
            val start = shown == null
            shown = text
            when {
                text == null -> c.stopService(Intent(c, RxService::class.java))
                start -> runCatching { c.startForegroundService(Intent(c, RxService::class.java)) }
                    .onFailure { shown = null; Log.w("ErhYu", "前景服務無法啟動", it) } // 在背景；回到前景後下次更新會再試
                else -> c.getSystemService(NotificationManager::class.java).notify(ID, notification(c, text))
            }
        }

        private fun text(s: RxSnapshot) = when {
            s.ready && s.recording -> "● 錄音中（第 ${s.device?.session} 段）"
            s.ready -> "已連線 ${s.deviceName}"
            else -> "等待裝置（${s.link.label}）"
        }

        private fun notification(c: Context, text: String): Notification {
            c.getSystemService(NotificationManager::class.java)
                .createNotificationChannel(NotificationChannel(CHANNEL, "裝置連線", NotificationManager.IMPORTANCE_LOW))
            val open = PendingIntent.getActivity(c, 0, Intent(c, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
            return Notification.Builder(c, CHANNEL).setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle("耳語").setContentText(text).setContentIntent(open).setOngoing(true).setOnlyAlertOnce(true)
                .setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE).build()
        }
    }
}
