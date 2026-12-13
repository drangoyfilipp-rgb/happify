package com.hiddify.hiddify.bg

/** A disabled preference invalidates old callbacks, including delayed ones. */
internal class HappifyWatchScope {
    private var serial = 0L
    private var cleanup: (() -> Unit)? = null

    @Synchronized
    fun current(ticket: Long) = ticket == serial && cleanup != null

    @Synchronized
    fun update(enabled: Boolean, subscribe: (Long) -> (() -> Unit)) {
        if (enabled == (cleanup != null)) return
        val ticket = ++serial
        val previous = cleanup
        cleanup = null
        previous?.invoke()
        if (enabled) cleanup = subscribe(ticket)
    }
}
