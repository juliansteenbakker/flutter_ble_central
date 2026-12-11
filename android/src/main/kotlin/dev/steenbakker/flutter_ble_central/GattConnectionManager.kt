package dev.steenbakker.flutter_ble_central

import android.Manifest
import android.bluetooth.*
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.RequiresPermission
import dev.steenbakker.flutter_ble_central.handlers.BondStateHandler
import dev.steenbakker.flutter_ble_central.handlers.MtuChangedHandler
import dev.steenbakker.flutter_ble_central.handlers.ConnectionStateHandler
import dev.steenbakker.flutter_ble_central.handlers.CharacteristicValueHandler
import java.util.*
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Manages GATT connections for multiple BLE devices.
 *
 * Handles:
 * - Connecting/disconnecting from devices
 * - Service discovery
 * - Characteristic read/write/notify operations
 * - Connection state tracking
 * - Operation queuing to avoid conflicts
 */
class GattConnectionManager(
    private val context: Context,
    private val connectionStateHandler: ConnectionStateHandler,
    private val characteristicValueHandler: CharacteristicValueHandler,
    private val bondStateHandler: BondStateHandler,
    private val mtuChangedHandler: MtuChangedHandler
) {
    companion object {
        private const val TAG = "GattConnectionManager"
        private const val CCCD_UUID = "00002902-0000-1000-8000-00805f9b34fb"
        private const val OPERATION_TIMEOUT_MS = 10000L // 10 seconds
        // ATT gives a request 30 seconds before the link is dropped
        private const val CALLBACK_TIMEOUT_MS = 30000L
        private const val SERVICES_TARGET = "services"

        /**
         * Convert GATT status code to human-readable error message
         */
        private fun getGattStatusMessage(status: Int): String {
            return when (status) {
                BluetoothGatt.GATT_SUCCESS -> "Success"
                BluetoothGatt.GATT_READ_NOT_PERMITTED -> "Read not permitted"
                BluetoothGatt.GATT_WRITE_NOT_PERMITTED -> "Write not permitted"
                BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION -> "Insufficient authentication"
                BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED -> "Request not supported"
                BluetoothGatt.GATT_INSUFFICIENT_ENCRYPTION -> "Insufficient encryption"
                BluetoothGatt.GATT_INVALID_OFFSET -> "Invalid offset"
                BluetoothGatt.GATT_INVALID_ATTRIBUTE_LENGTH -> "Invalid attribute length"
                BluetoothGatt.GATT_CONNECTION_CONGESTED -> "Connection congested"
                BluetoothGatt.GATT_FAILURE -> "GATT failure"
                0x0085 -> "Connection terminated by peer"
                0x0016 -> "Connection terminated by local host"
                0x003E -> "Connection failed to establish"
                0x0022 -> "LMP response timeout"
                0x0100 -> "Device not found"
                else -> "GATT error ($status)"
            }
        }
    }

    // Store active GATT connections by device address
    private val gattConnections = ConcurrentHashMap<String, BluetoothGatt>()

    // Connections asked to disconnect whose callback has not come yet
    private val disconnecting: MutableSet<String> = ConcurrentHashMap.newKeySet()

    // Store discovered services by device address
    private val discoveredServices = ConcurrentHashMap<String, List<BluetoothGattService>>()

    // Store pending callbacks for async operations
    private val serviceDiscoveryCallbacks = ConcurrentHashMap<String, Pair<(List<Map<String, Any>>) -> Unit, (String) -> Unit>>()
    private val characteristicReadCallbacks = ConcurrentHashMap<String, Pair<(ByteArray) -> Unit, (String) -> Unit>>()
    private val descriptorReadCallbacks = ConcurrentHashMap<String, Pair<(ByteArray) -> Unit, (String) -> Unit>>()
    private val rssiCallbacks = ConcurrentHashMap<String, Pair<(Int) -> Unit, (String) -> Unit>>()
    private val mtuCallbacks = ConcurrentHashMap<String, Pair<(Int) -> Unit, (String) -> Unit>>()
    private val phyReadCallbacks = ConcurrentHashMap<String, Pair<(Int, Int) -> Unit, (String) -> Unit>>()
    private val reliableWriteCallbacks = ConcurrentHashMap<String, Pair<() -> Unit, (String) -> Unit>>()
    private val connectionTimeouts = ConcurrentHashMap<String, Runnable>()

    // Each connection runs one GATT operation at a time, so the queues are per device
    private val operationQueues = HashMap<String, LinkedList<GattOperation>>()
    private val currentOperations = HashMap<String, GattOperation>()
    private val handler = Handler(Looper.getMainLooper())
    private val queueLock = Any() // Lock for thread-safe queue operations

    // Bond state broadcast receiver
    private val bondStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == BluetoothDevice.ACTION_BOND_STATE_CHANGED) {
                val device = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
                }
                val bondState = intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, BluetoothDevice.BOND_NONE)
                device?.let {
                    Log.d(TAG, "Bond state changed: ${it.address}, state=$bondState")
                    bondStateHandler.publishBondState(it.address, bondState)
                }
            }
        }
    }

    init {
        // Register bond state receiver
        val filter = IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(bondStateReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            context.registerReceiver(bondStateReceiver, filter)
        }
    }

    /** Thrown by an operation that could not start, with the reason to report. */
    private class OperationFailed(message: String) : Exception(message)

    private enum class GattCallback { CHARACTERISTIC_READ, CHARACTERISTIC_WRITE, DESCRIPTOR_READ, DESCRIPTOR_WRITE, SERVICE_DISCOVERY }

    /**
     * Represents a GATT operation (read, write, etc.)
     *
     * [callback] and [target] name the callback that finishes it, so a late
     * callback from an operation that already timed out can't finish the next one.
     */
    private class GattOperation(
        val address: String,
        val callback: GattCallback,
        val target: String,
        val operation: () -> Boolean,
        val onSuccess: (() -> Unit)? = null,
        val onError: ((String) -> Unit)? = null,
        val timeoutMs: Long = OPERATION_TIMEOUT_MS
    ) {
        var timeout: Runnable? = null
    }

    /**
     * Connect to a BLE device
     *
     * Returns why the connection could not be started, or null once it has.
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun connect(
        context: Context,
        address: String,
        autoConnect: Boolean,
        timeout: Int
    ): String? {
        try {
            val bluetoothManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
            val adapter = bluetoothManager.adapter
            val device = adapter.getRemoteDevice(address)

            if (gattConnections.containsKey(address)) {
                if (address !in disconnecting) return "Already connected to device"
                // The disconnect asked for is still on its way. Waiting for it
                // would make a connect straight after it fail, so the old client
                // is closed now and its late callback is ignored.
                close(address, disconnect = false)
            }

            val gattCallback = createGattCallback(address)

            val gatt =
                device.connectGatt(context, autoConnect, gattCallback, BluetoothDevice.TRANSPORT_LE)

            gattConnections[address] = gatt

            // Set up timeout
            if (timeout > 0) {
                val timeoutRunnable = Runnable {
                    if (gattConnections.containsKey(address) &&
                        getConnectionState(address) != BluetoothProfile.STATE_CONNECTED) {
                        // A link that never came up reports no disconnect, so
                        // the client is closed here rather than in the callback.
                        close(address)
                    }
                }
                connectionTimeouts[address] = timeoutRunnable
                handler.postDelayed(timeoutRunnable, (timeout * 1000).toLong())
            }
            return null
        } catch (e: Exception) {
            Log.e(TAG, "Error connecting to device: ${e.message}")
            return e.message ?: "Connection error"
        }
    }

    /**
     * Disconnect from a BLE device
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun disconnect(address: String) {
        gattConnections[address]?.let { gatt ->
            try {
                // Closing here would unregister the client before the stack
                // reports the disconnect, so onConnectionStateChange would never
                // fire and nothing waiting on the connection state would hear
                // that it finished. The callback closes it and clears the rest.
                gatt.disconnect()
                disconnecting.add(address)
            } catch (e: Exception) {
                Log.e(TAG, "Error disconnecting: ${e.message}")
                // No callback is coming, so report it and clean up here.
                close(address, disconnect = false)
            }
        }
    }

    /**
     * Closes every connection without waiting for the stack to report it,
     * for when Bluetooth turns off.
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun closeAll() {
        gattConnections.keys.toList().forEach { close(it) }
    }

    /**
     * Closes a connection and reports it disconnected. Once closed the stack
     * sends no more callbacks for it, so nothing else will.
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    private fun close(address: String, disconnect: Boolean = true) {
        val gatt = gattConnections[address] ?: return
        if (disconnect) {
            try {
                gatt.disconnect()
            } catch (e: Exception) {
                Log.e(TAG, "Error disconnecting: ${e.message}")
            }
        }
        try {
            gatt.close()
        } catch (e: Exception) {
            Log.e(TAG, "Error closing: ${e.message}")
        }
        forget(address)
        connectionStateHandler.publishConnectionState(
            address,
            BluetoothProfile.STATE_DISCONNECTED
        )
    }

    /**
     * Drops everything held for a connection that is gone, failing the calls
     * still waiting on it since their callbacks will not come anymore.
     */
    private fun forget(address: String) {
        failOperations(address)
        gattConnections.remove(address)
        disconnecting.remove(address)
        discoveredServices.remove(address)
        // Reads are failed with the operation queue.
        characteristicReadCallbacks.entries.removeIf { it.key.startsWith("$address:") }
        descriptorReadCallbacks.entries.removeIf { it.key.startsWith("$address:") }
        val reason = "Device disconnected"
        serviceDiscoveryCallbacks.remove(address)?.second?.invoke(reason)
        rssiCallbacks.remove(address)?.second?.invoke(reason)
        mtuCallbacks.remove(address)?.second?.invoke(reason)
        phyReadCallbacks.remove(address)?.second?.invoke(reason)
        reliableWriteCallbacks.remove(address)?.second?.invoke(reason)
        connectionTimeouts[address]?.let { handler.removeCallbacks(it) }
        connectionTimeouts.remove(address)
    }

    /**
     * Get connection state for a device
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun getConnectionState(address: String): Int {
        gattConnections[address] ?: return BluetoothProfile.STATE_DISCONNECTED
        try {
            val bluetoothManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
            val adapter = bluetoothManager.adapter
            val device = adapter.getRemoteDevice(address)
            return bluetoothManager.getConnectionState(device, BluetoothProfile.GATT)
        } catch (e: Exception) {
            Log.e(TAG, "Error getting connection state: ${e.message}")
            return BluetoothProfile.STATE_DISCONNECTED
        }
    }

    /**
     * Discover services on a connected device
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun discoverServices(address: String, onComplete: (List<Map<String, Any>>) -> Unit, onError: (String) -> Unit) {
        if (gattConnections[address] == null) {
            onError("Device not connected")
            return
        }

        // Discovered again every time rather than answered from the last
        // result: a peripheral can change its services on the same link without
        // onServiceChanged ever arriving.
        if (!awaitCallback(serviceDiscoveryCallbacks, address, Pair(onComplete, onError), "Service discovery")) return

        // Starting discovery empties the services BluetoothGatt matches callbacks
        // against, so it waits its turn behind the operations in flight. Until
        // it answers, nothing is sent to a characteristic it may replace.
        discoveredServices.remove(address)
        enqueueOperation(GattOperation(
            address = address,
            callback = GattCallback.SERVICE_DISCOVERY,
            target = SERVICES_TARGET,
            operation = {
                val gatt = gattConnections[address]
                if (gatt == null) {
                    false
                } else {
                    // Asked again, the stack answers from its own cache of the
                    // last discovery, so that is cleared first.
                    refreshCache(gatt)
                    gatt.discoverServices()
                }
            },
            onError = { error ->
                serviceDiscoveryCallbacks.remove(address)?.second?.invoke(
                    if (error == "Operation failed") "Failed to start service discovery" else error
                )
            },
            timeoutMs = CALLBACK_TIMEOUT_MS
        ))
    }

    /**
     * Read a characteristic value
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun readCharacteristic(
        address: String,
        serviceUuid: String,
        characteristicUuid: String,
        onComplete: (ByteArray) -> Unit,
        onError: (String) -> Unit
    ) {
        val characteristic = getCharacteristic(address, serviceUuid, characteristicUuid)
        if (characteristic == null) {
            onError("Characteristic not found")
            return
        }

        // Validate characteristic supports read
        if (characteristic.properties and BluetoothGattCharacteristic.PROPERTY_READ == 0) {
            onError("Characteristic does not support read")
            return
        }

        // Keyed by the uuids the callback reports rather than the ones asked
        // for: a short uuid comes back expanded to its 128 bit form, and a key
        // built from the short one would never be found again.
        val key = "$address:${characteristic.service.uuid}:${characteristic.uuid}"
        // A failed read is answered by both the callback and the queue, and a
        // queued one by the queue only, so whichever comes first answers it.
        val callbacks = answerOnce(onComplete, onError)

        enqueueOperation(GattOperation(
            address = address,
            callback = GattCallback.CHARACTERISTIC_READ,
            target = target(characteristic),
            operation = {
                // Store callbacks before initiating read
                characteristicReadCallbacks[key] = callbacks
                gattConnections[address]?.readCharacteristic(characteristic) ?: false
            },
            onSuccess = null, // Handled in callback
            onError = {
                characteristicReadCallbacks.remove(key, callbacks)
                callbacks.second(it)
            }
        ))
    }

    /**
     * Write a characteristic value
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun writeCharacteristic(
        address: String,
        serviceUuid: String,
        characteristicUuid: String,
        value: ByteArray,
        withoutResponse: Boolean,
        onComplete: () -> Unit,
        onError: (String) -> Unit
    ) {
        val characteristic = getCharacteristic(address, serviceUuid, characteristicUuid)
        if (characteristic == null) {
            onError("Characteristic not found")
            return
        }

        // Validate characteristic supports write
        val requiresResponse = !withoutResponse
        val hasWriteProperty = characteristic.properties and BluetoothGattCharacteristic.PROPERTY_WRITE != 0
        val hasWriteNoResponseProperty = characteristic.properties and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE != 0

        if (requiresResponse && !hasWriteProperty) {
            onError("Characteristic does not support write with response")
            return
        }

        if (!requiresResponse && !hasWriteNoResponseProperty) {
            onError("Characteristic does not support write without response")
            return
        }

        enqueueOperation(GattOperation(
            address = address,
            callback = GattCallback.CHARACTERISTIC_WRITE,
            target = target(characteristic),
            operation = {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        val writeType = if (withoutResponse) {
                            BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                        } else {
                            BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                        }
                        gattConnections[address]?.writeCharacteristic(
                            characteristic,
                            value,
                            writeType
                        ) == BluetoothStatusCodes.SUCCESS
                    } else {
                        @Suppress("DEPRECATION")
                        characteristic.value = value
                        @Suppress("DEPRECATION")
                        characteristic.writeType = if (withoutResponse) {
                            BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                        } else {
                            BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                        }
                        @Suppress("DEPRECATION")
                        gattConnections[address]?.writeCharacteristic(characteristic) ?: false
                    }
            },
            onSuccess = onComplete,
            onError = onError
        ))
    }

    /**
     * Enable or disable characteristic notifications
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun setCharacteristicNotification(
        address: String,
        serviceUuid: String,
        characteristicUuid: String,
        enable: Boolean,
        onComplete: () -> Unit,
        onError: (String) -> Unit
    ) {
        val characteristic = getCharacteristic(address, serviceUuid, characteristicUuid)
        if (characteristic == null) {
            onError("Characteristic not found")
            return
        }

        // Validate characteristic supports notify or indicate
        val hasNotify = characteristic.properties and BluetoothGattCharacteristic.PROPERTY_NOTIFY != 0
        val hasIndicate = characteristic.properties and BluetoothGattCharacteristic.PROPERTY_INDICATE != 0

        if (!hasNotify && !hasIndicate) {
            onError("Characteristic does not support notify or indicate")
            return
        }

        enqueueOperation(GattOperation(
            address = address,
            callback = GattCallback.DESCRIPTOR_WRITE,
            target = "${target(characteristic)}:$CCCD_UUID",
            operation = {
                val gatt = gattConnections[address]
                    ?: throw OperationFailed("Device not connected")

                // Enable local notifications
                if (!gatt.setCharacteristicNotification(characteristic, enable)) {
                    throw OperationFailed("Failed to set characteristic notification")
                }

                // Write to CCCD descriptor
                val descriptor = characteristic.getDescriptor(UUID.fromString(CCCD_UUID))
                    ?: throw OperationFailed("CCCD descriptor not found")

                val value = if (enable) {
                    if (characteristic.properties and BluetoothGattCharacteristic.PROPERTY_NOTIFY != 0) {
                        BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                    } else {
                        BluetoothGattDescriptor.ENABLE_INDICATION_VALUE
                    }
                } else {
                    BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
                }

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    gatt.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    descriptor.value = value
                    @Suppress("DEPRECATION")
                    gatt.writeDescriptor(descriptor)
                }
            },
            onSuccess = onComplete,
            onError = onError
        ))
    }

    /**
     * Read a descriptor value
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun readDescriptor(
        address: String,
        serviceUuid: String,
        characteristicUuid: String,
        descriptorUuid: String,
        onComplete: (ByteArray) -> Unit,
        onError: (String) -> Unit
    ) {
        val descriptor = getDescriptor(address, serviceUuid, characteristicUuid, descriptorUuid)
        if (descriptor == null) {
            onError("Descriptor not found")
            return
        }

        // Keyed the same way as a characteristic read, and for the same reason.
        val key = "$address:${descriptor.characteristic.service.uuid}:" +
            "${descriptor.characteristic.uuid}:${descriptor.uuid}"
        val callbacks = answerOnce(onComplete, onError)

        enqueueOperation(GattOperation(
            address = address,
            callback = GattCallback.DESCRIPTOR_READ,
            target = target(descriptor),
            operation = {
                // Store callbacks before initiating read
                descriptorReadCallbacks[key] = callbacks
                gattConnections[address]?.readDescriptor(descriptor) ?: false
            },
            onSuccess = null, // Handled in callback
            onError = {
                descriptorReadCallbacks.remove(key, callbacks)
                callbacks.second(it)
            }
        ))
    }

    /**
     * Write a descriptor value
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun writeDescriptor(
        address: String,
        serviceUuid: String,
        characteristicUuid: String,
        descriptorUuid: String,
        value: ByteArray,
        onComplete: () -> Unit,
        onError: (String) -> Unit
    ) {
        enqueueOperation(GattOperation(
            address = address,
            callback = GattCallback.DESCRIPTOR_WRITE,
            target = "${parseUuid(serviceUuid)}:${parseUuid(characteristicUuid)}:${parseUuid(descriptorUuid)}",
            operation = {
                val descriptor = getDescriptor(address, serviceUuid, characteristicUuid, descriptorUuid)
                    ?: throw OperationFailed("Descriptor not found")
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    gattConnections[address]?.writeDescriptor(descriptor, value) == BluetoothStatusCodes.SUCCESS
                } else {
                    @Suppress("DEPRECATION")
                    descriptor.value = value
                    @Suppress("DEPRECATION")
                    gattConnections[address]?.writeDescriptor(descriptor) ?: false
                }
            },
            onSuccess = onComplete,
            onError = onError
        ))
    }

    /**
     * Read an RSSI value
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun readRssi(address: String, onComplete: (Int) -> Unit, onError: (String) -> Unit) {
        val gatt = gattConnections[address]
        if (gatt == null) {
            onError("Device not connected")
            return
        }

        // Store callbacks for later invocation
        if (!awaitCallback(rssiCallbacks, address, Pair(onComplete, onError), "RSSI read")) return

        if (!gatt.readRemoteRssi()) {
            rssiCallbacks.remove(address)
            onError("Failed to read RSSI")
        }
        // Result will be delivered via BluetoothGattCallback.onReadRemoteRssi
    }

    /**
     * Request MTU size
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun requestMtu(address: String, mtu: Int, onComplete: (Int) -> Unit, onError: (String) -> Unit) {
        val gatt = gattConnections[address]
        if (gatt == null) {
            onError("Device not connected")
            return
        }

        // Store callbacks for later invocation
        if (!awaitCallback(mtuCallbacks, address, Pair(onComplete, onError), "MTU request")) return

        if (!gatt.requestMtu(mtu)) {
            mtuCallbacks.remove(address)
            onError("Failed to request MTU")
        }
        // Result will be delivered via BluetoothGattCallback.onMtuChanged
    }

    // Private helper methods

    private fun createGattCallback(address: String): BluetoothGattCallback {
        return object : BluetoothGattCallback() {
            @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                Log.d(TAG, "Connection state changed: $address, status=$status, newState=$newState")
                if (gattConnections[address] !== gatt) {
                    // A client already closed for a newer connection.
                    gatt.close()
                    return
                }

                when (newState) {
                    BluetoothProfile.STATE_CONNECTED -> {
                        // Cancel connection timeout
                        connectionTimeouts[address]?.let { handler.removeCallbacks(it) }
                        connectionTimeouts.remove(address)
                        connectionStateHandler.publishConnectionState(address, newState)
                    }
                    BluetoothProfile.STATE_DISCONNECTED -> {
                        // Forgotten first, so a getConnectionState prompted by
                        // the event no longer finds the closing client.
                        forget(address)
                        gatt.close()
                        connectionStateHandler.publishConnectionState(address, newState)
                    }
                }
            }

            override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                val callbacks = serviceDiscoveryCallbacks.remove(address)
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    val services = gatt.services
                    discoveredServices[address] = services
                    Log.d(TAG, "Services discovered: ${services.size} services")
                    callbacks?.first?.invoke(serializeServices(services))
                } else {
                    val errorMsg = "Service discovery failed: ${getGattStatusMessage(status)}"
                    Log.e(TAG, errorMsg)
                    callbacks?.second?.invoke(errorMsg)
                }
                completeOperation(address, GattCallback.SERVICE_DISCOVERY, SERVICES_TARGET, status == BluetoothGatt.GATT_SUCCESS)
            }

            override fun onCharacteristicRead(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
                status: Int
            ) {
                val key = "$address:${characteristic.service.uuid}:${characteristic.uuid}"
                val callbacks = characteristicReadCallbacks.remove(key)

                if (status == BluetoothGatt.GATT_SUCCESS) {
                    callbacks?.first?.invoke(value)
                } else {
                    callbacks?.second?.invoke("Characteristic read failed: ${getGattStatusMessage(status)}")
                }
                completeOperation(address, GattCallback.CHARACTERISTIC_READ, target(characteristic), status == BluetoothGatt.GATT_SUCCESS)
            }

            @Deprecated("Deprecated in API level 33")
            @Suppress("DEPRECATION")
            override fun onCharacteristicRead(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int
            ) {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                    onCharacteristicRead(gatt, characteristic, characteristic.value, status)
                }
            }

            override fun onCharacteristicWrite(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int
            ) {
                completeOperation(address, GattCallback.CHARACTERISTIC_WRITE, target(characteristic), status == BluetoothGatt.GATT_SUCCESS)
            }

            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray
            ) {
                characteristicValueHandler.publishCharacteristicValue(
                    address,
                    characteristic.service.uuid.toString(),
                    characteristic.uuid.toString(),
                    value
                )
            }

            @Deprecated("Deprecated in API level 33")
            @Suppress("DEPRECATION")
            override fun onCharacteristicChanged(
                gatt: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic
            ) {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                    onCharacteristicChanged(gatt, characteristic, characteristic.value)
                }
            }

            override fun onDescriptorRead(
                gatt: BluetoothGatt,
                descriptor: BluetoothGattDescriptor,
                status: Int,
                value: ByteArray
            ) {
                val key = "$address:${descriptor.characteristic.service.uuid}:${descriptor.characteristic.uuid}:${descriptor.uuid}"
                val callbacks = descriptorReadCallbacks.remove(key)

                if (status == BluetoothGatt.GATT_SUCCESS) {
                    callbacks?.first?.invoke(value)
                } else {
                    callbacks?.second?.invoke("Descriptor read failed: ${getGattStatusMessage(status)}")
                }
                completeOperation(address, GattCallback.DESCRIPTOR_READ, target(descriptor), status == BluetoothGatt.GATT_SUCCESS)
            }

            @Deprecated("Deprecated in API level 33")
            @Suppress("DEPRECATION")
            override fun onDescriptorRead(
                gatt: BluetoothGatt,
                descriptor: BluetoothGattDescriptor,
                status: Int
            ) {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                    onDescriptorRead(gatt, descriptor, status, descriptor.value)
                }
            }

            override fun onDescriptorWrite(
                gatt: BluetoothGatt,
                descriptor: BluetoothGattDescriptor,
                status: Int
            ) {
                completeOperation(address, GattCallback.DESCRIPTOR_WRITE, target(descriptor), status == BluetoothGatt.GATT_SUCCESS)
            }

            override fun onReadRemoteRssi(gatt: BluetoothGatt, rssi: Int, status: Int) {
                val callbacks = rssiCallbacks.remove(address)
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    callbacks?.first?.invoke(rssi)
                } else {
                    callbacks?.second?.invoke("Failed to read RSSI: ${getGattStatusMessage(status)}")
                }
            }

            override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
                val callbacks = mtuCallbacks.remove(address)
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    mtuChangedHandler.publishMtu(address, mtu)
                    callbacks?.first?.invoke(mtu)
                } else {
                    callbacks?.second?.invoke("Failed to change MTU: ${getGattStatusMessage(status)}")
                }
            }

            override fun onPhyRead(gatt: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    val callbacks = phyReadCallbacks.remove(address)
                    if (status == BluetoothGatt.GATT_SUCCESS) {
                        callbacks?.first?.invoke(txPhy, rxPhy)
                    } else {
                        callbacks?.second?.invoke("Failed to read PHY: ${getGattStatusMessage(status)}")
                    }
                }
            }

            override fun onPhyUpdate(gatt: BluetoothGatt, txPhy: Int, rxPhy: Int, status: Int) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    if (status == BluetoothGatt.GATT_SUCCESS) {
                        Log.d(TAG, "PHY updated: txPhy=$txPhy, rxPhy=$rxPhy")
                    } else {
                        Log.e(TAG, "PHY update failed: ${getGattStatusMessage(status)}")
                    }
                }
            }

            override fun onReliableWriteCompleted(gatt: BluetoothGatt, status: Int) {
                val callbacks = reliableWriteCallbacks.remove(address)
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    callbacks?.first?.invoke()
                } else {
                    callbacks?.second?.invoke("Reliable write failed: ${getGattStatusMessage(status)}")
                }
            }

            @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
            override fun onServiceChanged(gatt: BluetoothGatt) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    Log.d(TAG, "Service changed for device: $address")
                    // Clear cached services so they will be re-discovered
                    discoveredServices.remove(address)
                    // Automatically trigger service discovery
                    gatt.discoverServices()
                }
            }
        }
    }

    /**
     * Clears the stack's cache of [gatt]'s services. BluetoothGatt.refresh is
     * hidden, so it is reached by reflection, and a platform without it keeps
     * its cache.
     */
    private fun refreshCache(gatt: BluetoothGatt) {
        try {
            gatt.javaClass.getMethod("refresh").invoke(gatt)
        } catch (e: Exception) {
            Log.w(TAG, "Could not clear the service cache: ${e.message}")
        }
    }

    private fun getCharacteristic(
        address: String,
        serviceUuid: String,
        characteristicUuid: String
    ): BluetoothGattCharacteristic? {
        val services = discoveredServices[address] ?: return null
        val wantedService = parseUuid(serviceUuid) ?: return null
        val wantedCharacteristic = parseUuid(characteristicUuid) ?: return null
        val service = services.find { it.uuid == wantedService } ?: return null
        return service.characteristics.find { it.uuid == wantedCharacteristic }
    }

    private fun getDescriptor(
        address: String,
        serviceUuid: String,
        characteristicUuid: String,
        descriptorUuid: String
    ): BluetoothGattDescriptor? {
        val characteristic = getCharacteristic(address, serviceUuid, characteristicUuid) ?: return null
        val wanted = parseUuid(descriptorUuid) ?: return null
        return characteristic.descriptors.find { it.uuid == wanted }
    }

    private fun serializeServices(services: List<BluetoothGattService>): List<Map<String, Any>> {
        return services.map { service ->
            mapOf(
                "uuid" to service.uuid.toString(),
                "isPrimary" to (service.type == BluetoothGattService.SERVICE_TYPE_PRIMARY),
                "characteristics" to service.characteristics.map { char ->
                    mapOf(
                        "uuid" to char.uuid.toString(),
                        "serviceUuid" to service.uuid.toString(),
                        "properties" to mapOf(
                            "broadcast" to (char.properties and BluetoothGattCharacteristic.PROPERTY_BROADCAST != 0),
                            "read" to (char.properties and BluetoothGattCharacteristic.PROPERTY_READ != 0),
                            "writeWithoutResponse" to (char.properties and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE != 0),
                            "write" to (char.properties and BluetoothGattCharacteristic.PROPERTY_WRITE != 0),
                            "notify" to (char.properties and BluetoothGattCharacteristic.PROPERTY_NOTIFY != 0),
                            "indicate" to (char.properties and BluetoothGattCharacteristic.PROPERTY_INDICATE != 0),
                            "authenticatedSignedWrites" to (char.properties and BluetoothGattCharacteristic.PROPERTY_SIGNED_WRITE != 0),
                            "extendedProperties" to (char.properties and BluetoothGattCharacteristic.PROPERTY_EXTENDED_PROPS != 0)
                        ),
                        "descriptors" to char.descriptors.map { desc ->
                            mapOf(
                                "uuid" to desc.uuid.toString(),
                                "characteristicUuid" to char.uuid.toString(),
                                "serviceUuid" to service.uuid.toString()
                            )
                        }
                    )
                }
            )
        }
    }

    /** Wraps a read's callbacks so only the first of them is called. */
    private fun answerOnce(
        onComplete: (ByteArray) -> Unit,
        onError: (String) -> Unit
    ): Pair<(ByteArray) -> Unit, (String) -> Unit> {
        val answered = AtomicBoolean(false)
        return Pair(
            { value -> if (answered.compareAndSet(false, true)) onComplete(value) },
            { error -> if (answered.compareAndSet(false, true)) onError(error) }
        )
    }

    /**
     * Stores the callbacks of a call that waits on a GATT callback. A second call
     * while one is waiting is rejected, and one whose callback never comes is
     * failed after [CALLBACK_TIMEOUT_MS] so later calls are not blocked.
     */
    private fun <T> awaitCallback(
        callbacks: ConcurrentHashMap<String, Pair<T, (String) -> Unit>>,
        address: String,
        pending: Pair<T, (String) -> Unit>,
        name: String
    ): Boolean {
        if (callbacks.putIfAbsent(address, pending) != null) {
            pending.second("$name already in progress")
            return false
        }
        handler.postDelayed({
            if (callbacks.remove(address, pending)) pending.second("$name timed out")
        }, CALLBACK_TIMEOUT_MS)
        return true
    }

    private fun enqueueOperation(operation: GattOperation) {
        synchronized(queueLock) {
            operationQueues.getOrPut(operation.address) { LinkedList() }.add(operation)
        }
        executeNextOperation(operation.address)
    }

    private fun executeNextOperation(address: String) {
        val operation = synchronized(queueLock) {
            if (currentOperations.containsKey(address)) return
            val queue = operationQueues[address] ?: return
            val next = queue.poll()
            if (queue.isEmpty()) operationQueues.remove(address)
            next ?: return
            currentOperations[address] = next
            next
        }

        val timeoutRunnable = Runnable {
            if (finishOperation(operation)) {
                Log.e(TAG, "Operation timeout for device: $address")
                operation.onError?.invoke("Operation timeout")
                executeNextOperation(address)
            }
        }
        operation.timeout = timeoutRunnable
        handler.postDelayed(timeoutRunnable, operation.timeoutMs)

        var error = "Operation failed"
        val success = try {
            operation.operation()
        } catch (e: OperationFailed) {
            error = e.message ?: error
            false
        } catch (e: Exception) {
            Log.e(TAG, "Operation error: ${e.message}")
            false
        }

        if (!success && finishOperation(operation)) {
            operation.onError?.invoke(error)
            executeNextOperation(address)
        }
    }

    /**
     * Clears [operation] if it is still the current one for its device.
     *
     * @return Whether it was, so only one of its endings reports it.
     */
    private fun finishOperation(operation: GattOperation): Boolean {
        synchronized(queueLock) {
            if (currentOperations[operation.address] !== operation) return false
            currentOperations.remove(operation.address)
        }
        operation.timeout?.let { handler.removeCallbacks(it) }
        return true
    }

    private fun target(characteristic: BluetoothGattCharacteristic) =
        "${characteristic.service.uuid}:${characteristic.uuid}"

    private fun target(descriptor: BluetoothGattDescriptor) =
        "${target(descriptor.characteristic)}:${descriptor.uuid}"

    private fun completeOperation(address: String, callback: GattCallback, target: String, success: Boolean) {
        val operation = synchronized(queueLock) { currentOperations[address] }
        if (operation == null || operation.callback != callback || operation.target != target) {
            Log.w(TAG, "Ignoring $callback for $target on $address, no operation is waiting for it")
            return
        }
        if (!finishOperation(operation)) return

        if (success) {
            operation.onSuccess?.invoke()
        } else {
            operation.onError?.invoke("Operation failed")
        }
        executeNextOperation(address)
    }

    /**
     * Fails the current and queued operations of a device that is gone.
     */
    private fun failOperations(address: String) {
        val operations = synchronized(queueLock) {
            listOfNotNull(currentOperations.remove(address)) +
                (operationQueues.remove(address) ?: emptyList())
        }
        operations.forEach { operation ->
            operation.timeout?.let { handler.removeCallbacks(it) }
            operation.onError?.invoke("Device disconnected")
        }
    }

    /**
     * Create a bond (pair) with a device
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun createBond(address: String, onStarted: () -> Unit, onError: (String) -> Unit) {
        try {
            val bluetoothManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
            val adapter = bluetoothManager.adapter
            val device = adapter.getRemoteDevice(address)

            if (device.bondState == BluetoothDevice.BOND_BONDED) {
                // Nothing to wait for, so report the bond as the other platforms do.
                onStarted()
                bondStateHandler.publishBondState(address, BluetoothDevice.BOND_BONDED)
                return
            }

            if (device.bondState == BluetoothDevice.BOND_BONDING) {
                // Its outcome is published like that of a new one.
                onStarted()
                return
            }

            if (device.createBond()) {
                // Result will be delivered via BroadcastReceiver
                onStarted()
            } else {
                onError("Failed to start bonding process")
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error creating bond: ${e.message}")
            onError(e.message ?: "Bond creation error")
        }
    }

    /**
     * Remove a bond (unpair) with a device
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun removeBond(address: String, onComplete: () -> Unit, onError: (String) -> Unit) {
        try {
            val bluetoothManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
            val adapter = bluetoothManager.adapter
            val device = adapter.getRemoteDevice(address)

            if (device.bondState == BluetoothDevice.BOND_NONE) {
                onError("Device is not bonded")
                return
            }

            // Use reflection to call the hidden removeBond method
            val method = device.javaClass.getMethod("removeBond")
            val result = method.invoke(device) as Boolean

            if (result) {
                onComplete()
            } else {
                onError("Failed to remove bond")
            }
        } catch (e: Exception) {
            Log.e(TAG, "Error removing bond: ${e.message}")
            onError(e.message ?: "Bond removal error")
        }
    }

    /**
     * Get bond state for a device
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun getBondState(address: String): Int {
        return try {
            val bluetoothManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
            val adapter = bluetoothManager.adapter
            val device = adapter.getRemoteDevice(address)
            device.bondState
        } catch (e: Exception) {
            Log.e(TAG, "Error getting bond state: ${e.message}")
            BluetoothDevice.BOND_NONE
        }
    }

    /**
     * Set preferred PHY (Physical Layer) for a device (BLE 5.0+)
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun setPreferredPhy(
        address: String,
        txPhy: Int,
        rxPhy: Int,
        phyOptions: Int,
        onComplete: () -> Unit,
        onError: (String) -> Unit
    ) {
        val gatt = gattConnections[address]
        if (gatt == null) {
            onError("Device not connected")
            return
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // Dart sends the PHY_LE_* values, but setPreferredPhy takes PHY_LE_*_MASK bits
            val phyMasks = mapOf(
                BluetoothDevice.PHY_LE_1M to BluetoothDevice.PHY_LE_1M_MASK,
                BluetoothDevice.PHY_LE_2M to BluetoothDevice.PHY_LE_2M_MASK,
                BluetoothDevice.PHY_LE_CODED to BluetoothDevice.PHY_LE_CODED_MASK
            )
            val txPhyMask = phyMasks[txPhy]
            val rxPhyMask = phyMasks[rxPhy]

            if (txPhyMask == null || rxPhyMask == null) {
                onError("Invalid PHY value. Must be 1 (LE_1M), 2 (LE_2M), or 3 (LE_CODED)")
                return
            }

            // Validate PHY options (NO_PREFERRED=0, S2=1, S8=2)
            val validPhyOptions = listOf(
                BluetoothDevice.PHY_OPTION_NO_PREFERRED,
                BluetoothDevice.PHY_OPTION_S2,
                BluetoothDevice.PHY_OPTION_S8
            )

            if (phyOptions !in validPhyOptions) {
                onError("Invalid PHY options. Must be 0 (NO_PREFERRED), 1 (S2), or 2 (S8)")
                return
            }

            gatt.setPreferredPhy(txPhyMask, rxPhyMask, phyOptions)
            // Result will be delivered via onPhyUpdate callback
            onComplete()
        } else {
            onError("PHY control not supported on this Android version (requires Android 8.0+)")
        }
    }

    /**
     * Read current PHY for a device (BLE 5.0+)
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun readPhy(address: String, onComplete: (Int, Int) -> Unit, onError: (String) -> Unit) {
        val gatt = gattConnections[address]
        if (gatt == null) {
            onError("Device not connected")
            return
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // Store callbacks for later invocation
            if (!awaitCallback(phyReadCallbacks, address, Pair(onComplete, onError), "PHY read")) return
            gatt.readPhy()
            // Result will be delivered via onPhyRead callback
        } else {
            onError("PHY control not supported on this Android version (requires Android 8.0+)")
        }
    }

    /**
     * Begin a reliable write transaction
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun beginReliableWrite(address: String, onComplete: () -> Unit, onError: (String) -> Unit) {
        val gatt = gattConnections[address]
        if (gatt == null) {
            onError("Device not connected")
            return
        }

        val result = gatt.beginReliableWrite()
        if (result) {
            onComplete()
        } else {
            onError("Failed to begin reliable write")
        }
    }

    /**
     * Execute (commit) a reliable write transaction
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun executeReliableWrite(address: String, onComplete: () -> Unit, onError: (String) -> Unit) {
        val gatt = gattConnections[address]
        if (gatt == null) {
            onError("Device not connected")
            return
        }

        // Store callbacks for later invocation
        if (!awaitCallback(reliableWriteCallbacks, address, Pair(onComplete, onError), "Reliable write")) return

        if (!gatt.executeReliableWrite()) {
            reliableWriteCallbacks.remove(address)
            onError("Failed to execute reliable write")
        }
        // Result will be delivered via onReliableWriteCompleted callback
    }

    /**
     * Abort (rollback) a reliable write transaction
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun abortReliableWrite(address: String, onComplete: () -> Unit, onError: (String) -> Unit) {
        val gatt = gattConnections[address]
        if (gatt == null) {
            onError("Device not connected")
            return
        }

        gatt.abortReliableWrite()
        onComplete()
    }

    /**
     * Request connection priority for a device
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun requestConnectionPriority(address: String, priority: Int, onComplete: () -> Unit, onError: (String) -> Unit) {
        val gatt = gattConnections[address]
        if (gatt == null) {
            onError("Device not connected")
            return
        }

        // Validate priority value
        val validPriorities = listOf(
            BluetoothGatt.CONNECTION_PRIORITY_HIGH,
            BluetoothGatt.CONNECTION_PRIORITY_BALANCED,
            BluetoothGatt.CONNECTION_PRIORITY_LOW_POWER
        )

        if (priority !in validPriorities) {
            onError("Invalid priority value. Must be 0 (HIGH), 1 (BALANCED), or 2 (LOW_POWER)")
            return
        }

        val result = gatt.requestConnectionPriority(priority)
        if (result) {
            onComplete()
        } else {
            onError("Failed to request connection priority")
        }
    }

    /**
     * Clean up all connections
     */
    @RequiresPermission(Manifest.permission.BLUETOOTH_CONNECT)
    fun cleanup() {
        // Disconnect all devices (snapshot keys to avoid ConcurrentModificationException).
        // The engine is going away, so no callback will arrive to close these for us.
        gattConnections.keys.toList().forEach { address ->
            try {
                gattConnections[address]?.let {
                    it.disconnect()
                    it.close()
                }
            } catch (e: Exception) {
                Log.e(TAG, "Error disconnecting: ${e.message}")
            }
            forget(address)
        }

        synchronized(queueLock) {
            currentOperations.values.forEach { op -> op.timeout?.let { handler.removeCallbacks(it) } }
            currentOperations.clear()
            operationQueues.clear()
        }

        // Unregister bond state receiver
        try {
            context.unregisterReceiver(bondStateReceiver)
        } catch (e: Exception) {
            Log.e(TAG, "Error unregistering bond receiver: ${e.message}")
        }
    }
}
