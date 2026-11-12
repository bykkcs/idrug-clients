package pw.idrug.connections.home

import org.junit.Assert.assertEquals
import org.junit.Test

class ConnectionLayoutPolicyTest {
    @Test
    fun `list mode always uses one column`() {
        assertEquals(
            1,
            resolveLocationColumnCount(
                layoutMode = LocationLayoutMode.LIST,
                availableWidthDp = 840,
                fontScale = 1f
            )
        )
    }

    @Test
    fun `phone grid keeps enough width for two readable cards`() {
        assertEquals(2, gridColumns(288, fontScale = 1f))
        assertEquals(2, gridColumns(368, fontScale = 1f))
    }

    @Test
    fun `wider grid adds columns only after readable width thresholds`() {
        assertEquals(2, gridColumns(479, fontScale = 1f))
        assertEquals(3, gridColumns(480, fontScale = 1f))
        assertEquals(3, gridColumns(719, fontScale = 1f))
        assertEquals(4, gridColumns(720, fontScale = 1f))
    }

    @Test
    fun `large fonts reduce grid density before text becomes cramped`() {
        assertEquals(2, gridColumns(840, fontScale = 1.3f))
        assertEquals(1, gridColumns(840, fontScale = 1.5f))
    }

    private fun gridColumns(widthDp: Int, fontScale: Float): Int =
        resolveLocationColumnCount(
            layoutMode = LocationLayoutMode.GRID,
            availableWidthDp = widthDp,
            fontScale = fontScale
        )
}
