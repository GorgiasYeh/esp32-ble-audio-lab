// 配對時要比對的 6 位數字（ADR 0012）。Samsung 對 CompanionDeviceManager 登記過的裝置會自動接受、不顯示數字，
// 所以 App 從系統的配對廣播自己拿數字顯示（ADR 0021 A4 實機補充）。
package lab.esp32bleaudio.core

object PairingCode {
    /** Android `BluetoothDevice.PAIRING_VARIANT_PASSKEY_CONFIRMATION`：數字比對。 */
    const val NUMERIC_COMPARISON = 2

    /** 數字比對才回傳「857 467」這種格式；其他配對方式、或數字不合理時回傳 null（不顯示，免得誤導）。 */
    fun display(variant: Int, key: Int): String? {
        if (variant != NUMERIC_COMPARISON || key !in 0..999_999) return null
        val s = "%06d".format(key)
        return "${s.take(3)} ${s.drop(3)}"
    }
}
