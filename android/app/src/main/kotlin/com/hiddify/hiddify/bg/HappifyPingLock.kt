package com.hiddify.hiddify.bg

import kotlinx.coroutines.delay

// Both transitions use one monitor. The owner alone releases the test slot.
// Never hold the monitor across suspension or start the tunnel on a test timeout.
object HappifyPingLock {
    private var testing = false
    private var starting = 0

    @Synchronized
    fun test(on: Boolean): Boolean {
        if (on && (testing || starting != 0)) return false
        testing = on
        return true
    }

    suspend fun <T> startingService(block: suspend () -> T): T {
        synchronized(this) { starting++ }
        try {
            repeat(200) {
                val free = synchronized(this) { !testing }
                if (free) return block()
                delay(100L)
            }
            error("Offline test still stopping")
        } finally {
            synchronized(this) { starting-- }
        }
    }
}
