package pw.idrug.connections.home

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AdaptiveUiPolicyTest {
    @Test
    fun `website routing uses rows only when segments become cramped`() {
        assertTrue(shouldStackWebsiteRoutingOptions(319, fontScale = 1f))
        assertFalse(shouldStackWebsiteRoutingOptions(320, fontScale = 1f))
        assertTrue(shouldStackWebsiteRoutingOptions(480, fontScale = 1.3f))
    }

    @Test
    fun `account avatar preserves the hero except on compact content`() {
        assertEquals(72, resolveAccountAvatarSizeDp(328, fontScale = 1f))
        assertEquals(96, resolveAccountAvatarSizeDp(329, fontScale = 1f))
        assertEquals(72, resolveAccountAvatarSizeDp(480, fontScale = 1.3f))
    }

    @Test
    fun `payment choices fall back to rows for width font and option pressure`() {
        assertTrue(shouldStackPaymentOptions(263, fontScale = 1f, optionCount = 3))
        assertFalse(shouldStackPaymentOptions(264, fontScale = 1f, optionCount = 3))
        assertTrue(shouldStackPaymentOptions(480, fontScale = 1.3f, optionCount = 3))
        assertTrue(shouldStackPaymentOptions(600, fontScale = 1f, optionCount = 5))
        assertTrue(shouldStackPaymentOptions(600, fontScale = 1f, optionCount = 1))
    }

    @Test
    fun `amnezia editor reduces visible lines only under real height pressure`() {
        assertEquals(8, resolveAmneziaEditorMinLines(479, fontScale = 1f))
        assertEquals(8, resolveAmneziaEditorMinLines(800, fontScale = 1.5f))
        assertEquals(10, resolveAmneziaEditorMinLines(599, fontScale = 1f))
        assertEquals(10, resolveAmneziaEditorMinLines(800, fontScale = 1.3f))
        assertEquals(14, resolveAmneziaEditorMinLines(600, fontScale = 1f))
    }
}
