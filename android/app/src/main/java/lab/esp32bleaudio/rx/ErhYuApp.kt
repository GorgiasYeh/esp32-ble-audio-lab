package lab.esp32bleaudio.rx

import android.app.Application

/** 連線與虛擬裝置跟著 process 走，不跟著 Activity（轉螢幕不會斷線、不會停錄）。 */
class ErhYuApp : Application() {
    val rx: RxController by lazy { RxController(this) }
}
