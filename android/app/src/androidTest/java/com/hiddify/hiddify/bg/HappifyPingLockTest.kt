package com.hiddify.hiddify.bg

import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HappifyPingLockTest {
    @Test
    fun noOverlap() = runBlocking {
        assertTrue(HappifyPingLock.test(true))
        val started = async(start = CoroutineStart.UNDISPATCHED) {
            HappifyPingLock.startingService { assertFalse(HappifyPingLock.test(true)) }
        }
        try {
            assertFalse(started.isCompleted)
        } finally {
            HappifyPingLock.test(false)
        }
        started.await()
        assertTrue(HappifyPingLock.test(true))
        assertTrue(HappifyPingLock.test(false))
    }
}
