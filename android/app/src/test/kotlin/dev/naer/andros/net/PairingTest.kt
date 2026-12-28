package dev.naer.andros.net

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingTest {
    private fun wrongFor(code: String, n: Int) =
        (0..999_999).asSequence().map { "%06d".format(it) }.filter { it != code }.take(n).toList()

    @Test
    fun limitsDistinctWrongCodesButNotRepeats() {
        // QR akisi: ayni yanlis kod tekrar tekrar gelir, kilitlenmemeli.
        var code = Pairing.begin("Mac")
        val one = wrongFor(code, 1).first()
        repeat(50) { assertFalse(Pairing.consume(one)) }
        assertFalse(Pairing.isLocked())
        assertTrue(Pairing.consume(code))

        // Kaba kuvvet: 5 farkli yanlis kod kilitler.
        code = Pairing.begin("x")
        wrongFor(code, 5).forEach { assertFalse(Pairing.consume(it)) }
        assertTrue(Pairing.isLocked())
        assertFalse(Pairing.consume(code))
        assertEquals("", Pairing.begin("x"))

        // Kullanicinin onayladigi QR kilidi acar.
        Pairing.preauthorize("123456", "Mac")
        assertTrue(Pairing.consume("123456"))
    }
}
