// App 對裝置的唯一介面（ADR 0002）。對應 Swift：DeviceLink.swift。
package lab.esp32bleaudio.core

/**
 * 實作：[LoopbackLink]（記憶體內虛擬裝置）、[GattLink]（BLE，平台呼叫由 App 的 AndroidGatt 提供）。
 * 傳的都是 GATT 層的原始 bytes，讓兩種實作的行為對 App 完全一樣。
 * 所有 delegate 回呼都在 link 的 scheduler 執行緒上。
 */
interface DeviceLink {
    val kind: LinkKind
    var delegate: DeviceLinkDelegate?
    val state: LinkState
    /** ATT MTU（未連線為 0）。 */
    val mtu: Int
    val deviceName: String

    /** 開始連線；斷線後會自動重連，直到呼叫 [disconnect]。 */
    fun connect()
    fun disconnect()
    /** 寫入 Control characteristic。 */
    fun sendControl(data: Bytes)
}

interface DeviceLinkDelegate {
    fun onStateChanged(link: DeviceLink, state: LinkState)
    fun onAudio(link: DeviceLink, data: Bytes)
    fun onStatus(link: DeviceLink, data: Bytes)
    /** File characteristic 的 notify（檔案分塊，v0.2）。 */
    fun onFile(link: DeviceLink, data: Bytes) {}
    /** 給 log 用的事件（例如 connected、disconnected、mtu）。 */
    fun onEvent(link: DeviceLink, event: String, detail: String)
}

enum class LinkKind { VIRTUAL, BLE }

sealed interface LinkState {
    val label: String

    data object Idle : LinkState { override val label = "未連線" }
    data object Scanning : LinkState { override val label = "掃描中" }
    data object Connecting : LinkState { override val label = "連線中" }
    data object Discovering : LinkState { override val label = "已連線，探索服務" }
    /** Audio / Status（與 File）Notify 已訂閱、Control 可寫。 */
    data object Ready : LinkState { override val label = "已訂閱" }
    data object WaitingReconnect : LinkState { override val label = "斷線，等待重連" }
    data class Unavailable(val why: String) : LinkState { override val label get() = why }
}
