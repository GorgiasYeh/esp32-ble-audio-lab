package lab.esp32bleaudio.core

/** 可控的傳輸層：可模擬傳送佇列滿（背壓），並記錄所有訊息。對應 Swift `FakeTransport`。 */
class FakeTransport : VirtualDeviceTransport {
    var accepting = true
    var acceptingFiles = true
    val audio = mutableListOf<Bytes>()
    val status = mutableListOf<Bytes>()
    val power = mutableListOf<Boolean>()
    val files = mutableListOf<Bytes>()
    override var maxNotifyLength = 244

    override fun sendAudio(data: Bytes): Boolean {
        if (!accepting) return false
        audio += data
        return true
    }
    override fun sendStatus(data: Bytes) { status += data }
    override fun sendFile(data: Bytes): Boolean {
        if (!acceptingFiles) return false
        files += data
        return true
    }
    override fun devicePowerChanged(on: Boolean) { power += on }

    val packets: List<StreamPacket> get() = audio.mapNotNull(StreamPacket::decode)
    val messages: List<DeviceMessage> get() = status.mapNotNull(DeviceMessage::decode)
    val responses: List<DeviceMessage.Response> get() = messages.filterIsInstance<DeviceMessage.Response>()
    val lastStatus: StatusSnapshot? get() = messages.filterIsInstance<DeviceMessage.Status>().lastOrNull()?.status
}

/** 測試用的裝置：不啟動 20 ms 計時器（測試呼叫 tick），假編碼器，虛擬時間。 */
class DeviceHarness(edit: VirtualDevice.Config.() -> Unit = {}) {
    val scheduler = ManualScheduler()
    val transport = FakeTransport()
    val device = VirtualDevice(
        VirtualDevice.Config().apply {
            usesTimer = false
            makeEncoder = { FakeEncoder() }
            edit()
        },
        scheduler,
    ).also { it.transport = transport }

    fun control(c: Command, req: Int = 1) = device.handleControl(c.encode(req))
}

fun frame(i: Int): Bytes = FakeEncoder.payload(i.toLong(), 60)
