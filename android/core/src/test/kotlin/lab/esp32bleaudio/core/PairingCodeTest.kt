package lab.esp32bleaudio.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class PairingCodeTest {
    @Test fun showsSixDigitsWithLeadingZeros() {
        assertEquals("857 467", PairingCode.display(2, 857_467))
        assertEquals("000 042", PairingCode.display(2, 42), "前面的 0 不能省，板子上顯示的是 6 位")
    }

    @Test fun hidesOtherPairingMethodsAndBadNumbers() {
        assertNull(PairingCode.display(0, 1234), "輸入 PIN 的配對方式不是數字比對")
        assertNull(PairingCode.display(3, 123_456), "consent 沒有數字")
        assertNull(PairingCode.display(2, -1), "廣播沒帶數字時是預設值")
        assertNull(PairingCode.display(2, 1_000_000))
    }
}
