package dev.steenbakker.flutter_ble_central

import android.util.Log
import io.flutter.plugin.common.MethodChannel.Result
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Passes on the first reply to a method call and drops any after it.
 *
 * Flutter throws on a second reply, and from a posted reply that takes the
 * app down, so a path that answers twice is logged here instead.
 */
class ReplyOnce(private val result: Result) : Result {
  private val answered = AtomicBoolean(false)

  override fun success(value: Any?) {
    if (claim()) result.success(value)
  }

  override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
    if (claim()) result.error(errorCode, errorMessage, errorDetails)
  }

  override fun notImplemented() {
    if (claim()) result.notImplemented()
  }

  private fun claim(): Boolean {
    if (answered.compareAndSet(false, true)) return true
    Log.w("FlutterBleCentral", "Dropped a second reply to a method call")
    return false
  }
}
