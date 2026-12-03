package dev.steenbakker.flutter_ble_central

import android.os.SystemClock

/**
 * Keeps scan starts within the budget Android allows an app.
 *
 * Android refuses a sixth scan start within 30 seconds of the first of the last
 * five. Up to Android 12 it does so without telling the app: the scan reports
 * as started and never delivers a result. Counting the starts here lets the
 * plugin refuse such a start out loud instead.
 */
class ScanStartLimiter(
  private val maxStarts: Int = 5,
  private val windowMs: Long = 30_000,
  private val clock: () -> Long = { SystemClock.elapsedRealtime() }
) {
  private val starts = ArrayDeque<Long>()

  /** Milliseconds until a start is allowed again; 0 when it is allowed now. */
  fun waitMs(): Long {
    val now = clock()
    while (starts.isNotEmpty() && now - starts.first() >= windowMs) starts.removeFirst()
    if (starts.size < maxStarts) return 0
    return windowMs - (now - starts.first())
  }

  /** Record a start that was handed to Android. */
  fun recordStart() {
    starts.addLast(clock())
    while (starts.size > maxStarts) starts.removeFirst()
  }
}
