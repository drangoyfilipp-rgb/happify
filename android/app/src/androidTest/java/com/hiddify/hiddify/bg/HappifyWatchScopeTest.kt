package com.hiddify.hiddify.bg

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HappifyWatchScopeTest {
    @Test
    fun disabledHasNoNetworkCallbacksAndOldEventsStayInvalid() {
        val scope = HappifyWatchScope()
        val tickets = mutableListOf<Long>()
        var stops = 0
        fun change(enabled: Boolean) = scope.update(enabled) { ticket ->
            tickets.add(ticket)
            val stop: () -> Unit = { stops++ }
            stop
        }
        change(false)
        assertTrue(tickets.isEmpty())
        change(true)
        change(true)
        val first = tickets.single()
        assertTrue(scope.current(first))
        change(false)
        change(false)
        assertEquals(1, stops)
        assertFalse(scope.current(first))
        change(true)
        assertFalse(scope.current(first))
        assertTrue(scope.current(tickets.last()))
    }
}
