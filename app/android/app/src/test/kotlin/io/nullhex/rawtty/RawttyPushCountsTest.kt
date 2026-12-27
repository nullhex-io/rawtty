package io.nullhex.rawtty

import io.nullhex.rawtty.RawttyLiveActivityManager.Counted
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class RawttyPushCountsTest {
    private val none = Counted("", emptySet(), emptySet())

    private fun Counted.push(
        terminal: String,
        status: String,
        host: String = "a",
        scope: String = "alerts",
    ) = RawttyLiveActivityManager.afterPush(this, host, terminal, status, scope)

    @Test
    fun countsSessionsNotPushesAndKeepsHostsApart() {
        val waiting = none.push("t1", "blocked")!!.push("t1", "blocked")!!
        assertEquals(setOf("t1"), waiting.blocked)

        val finished = waiting.push("t1", "done")!!
        assertEquals(emptySet<String>(), finished.blocked)
        assertEquals(setOf("t1"), finished.unread)

        assertEquals(emptySet<String>(), waiting.push("t1", "done", scope = "needs_input")!!.blocked)
        assertNull(waiting.push("t2", "done", scope = "needs_input"))

        // A push from a host too old to name itself counts as before.
        assertEquals(setOf("t1", "t2"), waiting.push("t2", "blocked", host = "")!!.blocked)

        assertNull(waiting.push("t1", "done", host = "b"))
        assertEquals(Counted("b", setOf("t2"), emptySet()), waiting.push("t2", "blocked", host = "b"))
    }
}
