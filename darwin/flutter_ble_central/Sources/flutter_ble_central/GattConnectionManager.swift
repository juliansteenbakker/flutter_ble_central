//
//  GattConnectionManager.swift
//  flutter_ble_central
//

import Foundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif
import CoreBluetooth

/// Mirrors the Dart `GattConnectionState`.
enum GattConnectionState: Int {
    case disconnected = 0
    case connecting = 1
    case connected = 2
    case disconnecting = 3
}

/**
 Serves the GATT client half on iOS and macOS: holds a connection per
 peripheral, keeps what it serves, and answers each Dart call once Core
 Bluetooth has finished the operation rather than when the request went in.

 Every member is touched on `queue`, the same serial queue Core Bluetooth
 delivers its callbacks on, so the delegate callbacks and the calls coming down
 from Dart cannot race each other. Only the replies and the stream publishes hop
 to the platform thread, as Flutter channels require.
 */
final class GattConnectionManager: NSObject {

    /// Identifies one characteristic on one peripheral, for the operations that
    /// are outstanding against it.
    private struct OperationKey: Hashable {
        let peripheral: UUID
        let service: String
        let characteristic: String
        let descriptor: String

        init(_ peripheral: UUID, _ service: String, _ characteristic: String,
             _ descriptor: String = "") {
            self.peripheral = peripheral
            self.service = service
            self.characteristic = characteristic
            self.descriptor = descriptor
        }
    }

    private struct ParkedWrite {
        let characteristic: CBCharacteristic
        let value: Data
        let result: FlutterResult
        /// Set for a write with response queued behind writes without response,
        /// so it goes out in the order it was made.
        let key: OperationKey?
    }

    /// What is known about one peripheral this plugin is holding open.
    private final class Connection {
        let peripheral: CBPeripheral
        /// Filled in by discoverServices; a read or a write finds what it needs
        /// here rather than going back to the peripheral for it.
        var services: [CBService] = []
        /// Callbacks still outstanding on the discovery in progress.
        var pendingDiscovery = 0
        var discoveryResult: FlutterResult?
        /// Cancels a connection attempt that never lands.
        var timeout: DispatchWorkItem?
        /// The last state published, so only changes are sent.
        var state: GattConnectionState = .disconnected
        /// Set on a connect made while the previous link was still closing, so
        /// that link's disconnect, which comes later, is not taken for this one's.
        var awaitsOldDisconnect = false
        /// Writes without response held back while Core Bluetooth's buffer for
        /// them is full, oldest first.
        var parkedWrites: [ParkedWrite] = []
        /// How many parked writes went out, so a stall check sees progress.
        var sentWrites = 0
        var stallCheck: DispatchWorkItem?

        init(peripheral: CBPeripheral) {
            self.peripheral = peripheral
        }
    }

    /// Set by `attach`, since the central manager is created after this.
    private var centralManager: CBCentralManager!
    private let queue: DispatchQueue

    private let connectionStateHandler: ConnectionEventHandler
    private let characteristicValueHandler: ConnectionEventHandler

    /// Held so that Core Bluetooth does not let the peripherals go: it does not
    /// retain one that is being connected to, and the connection is dropped
    /// silently if nothing else does.
    private var connections: [UUID: Connection] = [:]

    /// Queued per target, oldest first: Core Bluetooth answers the operations on
    /// one characteristic in the order they went in, so a second call before the
    /// first is answered waits behind it instead of taking its place.
    private var readResults: [OperationKey: [FlutterResult]] = [:]
    private var writeResults: [OperationKey: [FlutterResult]] = [:]
    private var notifyResults: [OperationKey: [FlutterResult]] = [:]
    private var descriptorReadResults: [OperationKey: [FlutterResult]] = [:]
    private var descriptorWriteResults: [OperationKey: [FlutterResult]] = [:]
    private var rssiResults: [UUID: [FlutterResult]] = [:]

    init(
        queue: DispatchQueue,
        connectionStateHandler: ConnectionEventHandler,
        characteristicValueHandler: ConnectionEventHandler
    ) {
        self.queue = queue
        self.connectionStateHandler = connectionStateHandler
        self.characteristicValueHandler = characteristicValueHandler
        super.init()
    }

    /// Hands over the central manager. Set on `queue`, so that every call from
    /// Dart, which is queued after it, finds it there.
    func attach(_ centralManager: CBCentralManager) {
        queue.async { self.centralManager = centralManager }
    }

    // MARK: - Helpers

    /// The canonical lowercase 128 bit form, so a uuid matches what the Android
    /// implementation reports and round-trips against the one Dart sent back.
    static func fullUuid(_ uuid: CBUUID) -> String {
        let text = uuid.uuidString.lowercased()
        switch text.count {
        case 4:
            return "0000\(text)-0000-1000-8000-00805f9b34fb"
        case 8:
            return "\(text)-0000-1000-8000-00805f9b34fb"
        default:
            return text
        }
    }

    /// Accepts the 16 bit ("A1B2"), 32 bit ("A1B2C3D4") and 128 bit forms, with
    /// or without dashes, the way the Android and Windows sides do.
    ///
    /// `CBUUID(string:)` raises an Objective-C exception on anything it does not
    /// recognise, and that cannot be caught from Swift: it takes the app down
    /// rather than reaching Dart. So the shape is checked, and expanded onto the
    /// Bluetooth Base UUID, before it is handed over.
    ///
    /// - Parameter value: The uuid Dart sent.
    /// - Returns: The parsed uuid, or nil when it is not one.
    static func parseUuid(_ value: String) -> CBUUID? {
        let hex = value.replacingOccurrences(of: "-", with: "").lowercased()
        // `isHexDigit` also accepts the fullwidth digits and letters, which
        // `CBUUID(string:)` does not.
        guard hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }

        let full: String
        switch hex.count {
        case 4:
            full = "0000\(hex)-0000-1000-8000-00805f9b34fb"
        case 8:
            full = "\(hex)-0000-1000-8000-00805f9b34fb"
        case 32:
            let characters = Array(hex)
            full = String(characters[0..<8]) + "-"
                + String(characters[8..<12]) + "-"
                + String(characters[12..<16]) + "-"
                + String(characters[16..<20]) + "-"
                + String(characters[20..<32])
        default:
            return nil
        }
        return CBUUID(string: full)
    }

    /// Replies to Dart, which has to happen on the platform thread.
    private func reply(_ result: @escaping FlutterResult, _ value: Any?) {
        DispatchQueue.main.async { result(value) }
    }

    private func fail(_ result: @escaping FlutterResult, _ code: String,
                      _ message: String) {
        DispatchQueue.main.async {
            result(FlutterError(code: code, message: message, details: nil))
        }
    }

    private static func enqueue<Key: Hashable>(
        _ result: @escaping FlutterResult, _ key: Key,
        _ results: inout [Key: [FlutterResult]]
    ) {
        results[key, default: []].append(result)
    }

    /// Takes the oldest result waiting on `key`.
    private static func dequeue<Key: Hashable>(
        _ key: Key, _ results: inout [Key: [FlutterResult]]
    ) -> FlutterResult? {
        guard var waiting = results[key], !waiting.isEmpty else { return nil }
        let result = waiting.removeFirst()
        results[key] = waiting.isEmpty ? nil : waiting
        return result
    }

    /// The peripheral behind an address Dart sent, whether it is one this plugin
    /// is already holding or one the system merely knows about.
    private func peripheral(for address: String) -> CBPeripheral? {
        guard let identifier = UUID(uuidString: address) else { return nil }
        if let connection = connections[identifier] { return connection.peripheral }
        return centralManager.retrievePeripherals(withIdentifiers: [identifier]).first
    }

    /// Looks up a characteristic that discoverServices already found.
    private func characteristic(
        _ connection: Connection, _ serviceUuid: String, _ characteristicUuid: String
    ) -> CBCharacteristic? {
        guard let service = connection.services.first(
            where: { GattConnectionManager.fullUuid($0.uuid) == serviceUuid }
        ) else { return nil }
        return service.characteristics?.first(
            where: { GattConnectionManager.fullUuid($0.uuid) == characteristicUuid }
        )
    }

    private func publishState(_ connection: Connection, _ state: GattConnectionState) {
        guard connection.state != state else { return }
        connection.state = state
        connectionStateHandler.publish([
            "address": connection.peripheral.identifier.uuidString,
            "state": state.rawValue,
        ])
    }

    /// Answers everything still outstanding against a peripheral, so that a
    /// disconnect never leaves a Dart future hanging.
    private func failOutstanding(_ identifier: UUID, _ message: String) {
        failAll(&readResults, identifier, "READ_ERROR", message)
        failAll(&writeResults, identifier, "WRITE_ERROR", message)
        failAll(&notifyResults, identifier, "NOTIFICATION_ERROR", message)
        failAll(&descriptorReadResults, identifier, "READ_DESCRIPTOR_ERROR", message)
        failAll(&descriptorWriteResults, identifier, "WRITE_DESCRIPTOR_ERROR", message)

        for result in rssiResults.removeValue(forKey: identifier) ?? [] {
            fail(result, "RSSI_ERROR", message)
        }
        if let connection = connections[identifier] {
            failParkedWrites(connection, message)
        }
        if let connection = connections[identifier],
           let result = connection.discoveryResult {
            connection.discoveryResult = nil
            connection.pendingDiscovery = 0
            fail(result, "SERVICE_DISCOVERY_ERROR", message)
        }
    }

    private func failAll(
        _ results: inout [OperationKey: [FlutterResult]], _ identifier: UUID,
        _ code: String, _ message: String
    ) {
        // The keys are taken first: each entry is removed from the dictionary it
        // came out of, which is not something to do while iterating it.
        for key in results.keys.filter({ $0.peripheral == identifier }) {
            for result in results.removeValue(forKey: key) ?? [] {
                fail(result, code, message)
            }
        }
    }

    // MARK: - Connection

    func connect(address: String, timeout: Int, result: @escaping FlutterResult) {
        queue.async { [weak self] in
            guard let self = self else { return }

            // Core Bluetooth ignores the request then, so it would sit in connecting.
            guard self.centralManager.state == .poweredOn else {
                self.fail(result, "CONNECTION_ERROR", "Bluetooth is not powered on")
                return
            }
            guard let peripheral = self.peripheral(for: address) else {
                self.fail(result, "CONNECTION_ERROR",
                          "No peripheral with that identifier is known; scan for it first")
                return
            }
            let identifier = peripheral.identifier

            if let existing = self.connections[identifier] {
                if existing.peripheral.state == .connected {
                    self.fail(result, "CONNECTION_ERROR", "Already connected to device")
                    return
                }
                // An attempt that has not landed yet is replaced, so its timer
                // has to go with it or it would cancel the one taking over.
                existing.timeout?.cancel()
            }
            let closing = self.connections[identifier]?.state == .disconnecting
            if let existing = self.connections[identifier], closing {
                self.publishState(existing, .disconnected)
                self.failOutstanding(identifier, "The peripheral disconnected")
            }

            let connection = Connection(peripheral: peripheral)
            connection.awaitsOldDisconnect = closing
            peripheral.delegate = self
            self.connections[identifier] = connection

            // Core Bluetooth never gives up on its own, so the timeout Dart asked
            // for is kept here. Dart counts it in seconds, as Android does.
            if timeout > 0 {
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    guard let current = self.connections[identifier],
                          current.peripheral.state != .connected else { return }
                    self.centralManager.cancelPeripheralConnection(current.peripheral)
                    self.publishState(current, .disconnected)
                    // Answered before the connection is dropped, since that is
                    // where a discovery still in flight is parked.
                    self.failOutstanding(identifier, "The connection timed out")
                    self.connections.removeValue(forKey: identifier)
                }
                connection.timeout = work
                self.queue.asyncAfter(
                    deadline: .now() + .seconds(timeout), execute: work
                )
            }

            self.centralManager.connect(peripheral, options: nil)
            self.publishState(connection, .connecting)

            // Answered as soon as the request is in, the way the Android side does
            // it; the outcome arrives on the connection state stream.
            self.reply(result, nil)
        }
    }

    func disconnect(address: String, result: @escaping FlutterResult) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier] else {
                self.fail(result, "CONNECTION_ERROR", "Device not connected")
                return
            }
            connection.timeout?.cancel()
            connection.timeout = nil
            self.centralManager.cancelPeripheralConnection(connection.peripheral)

            // Core Bluetooth reports nothing back for an attempt that is
            // cancelled before it lands, so that one is torn down here rather
            // than waited on.
            if connection.peripheral.state == .connected {
                self.publishState(connection, .disconnecting)
            } else {
                self.publishState(connection, .disconnected)
                self.failOutstanding(identifier, "The connection was cancelled")
                self.connections.removeValue(forKey: identifier)
            }
            self.reply(result, nil)
        }
    }

    func connectionState(address: String, result: @escaping FlutterResult) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier] else {
                self.reply(result, GattConnectionState.disconnected.rawValue)
                return
            }
            let state: GattConnectionState
            switch connection.peripheral.state {
            case .connected: state = .connected
            case .connecting: state = .connecting
            case .disconnecting: state = .disconnecting
            default: state = .disconnected
            }
            self.reply(result, state.rawValue)
        }
    }

    /// Reports the MTU the link negotiated. Core Bluetooth offers no way to ask
    /// for one, so the size Dart requested is ignored.
    func mtu(address: String, result: @escaping FlutterResult) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier],
                  connection.peripheral.state == .connected else {
                self.fail(result, "MTU_ERROR", "Device not connected")
                return
            }
            // Core Bluetooth reports the largest payload a write can carry; the
            // ATT MTU is three bytes larger, which is what Dart reports.
            let payload = connection.peripheral.maximumWriteValueLength(for: .withoutResponse)
            self.reply(result, payload + 3)
        }
    }

    func readRssi(address: String, result: @escaping FlutterResult) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier],
                  connection.peripheral.state == .connected else {
                self.fail(result, "RSSI_ERROR", "Device not connected")
                return
            }
            GattConnectionManager.enqueue(result, identifier, &self.rssiResults)
            connection.peripheral.readRSSI()
        }
    }

    // MARK: - Discovery

    func discoverServices(address: String, result: @escaping FlutterResult) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier],
                  connection.peripheral.state == .connected else {
                self.fail(result, "SERVICE_DISCOVERY_ERROR", "Device not connected")
                return
            }
            if connection.discoveryResult != nil {
                self.fail(result, "SERVICE_DISCOVERY_ERROR",
                          "A discovery is already running for this device")
                return
            }
            // The parked writes hold characteristics this discovery replaces.
            self.failParkedWrites(connection, "Services are being rediscovered")
            connection.discoveryResult = result
            connection.pendingDiscovery = 0
            connection.services = []
            connection.peripheral.discoverServices(nil)
        }
    }

    /// Called on `queue` once no discovery callback is outstanding.
    private func finishDiscovery(_ connection: Connection) {
        guard let result = connection.discoveryResult else { return }
        connection.discoveryResult = nil

        let services: [[String: Any]] = connection.services.map { service in
            let serviceUuid = GattConnectionManager.fullUuid(service.uuid)
            let characteristics: [[String: Any]] =
                (service.characteristics ?? []).map { characteristic in
                    let characteristicUuid =
                        GattConnectionManager.fullUuid(characteristic.uuid)
                    let properties = characteristic.properties
                    let descriptors: [[String: Any]] =
                        (characteristic.descriptors ?? []).map { descriptor in
                            [
                                "uuid": GattConnectionManager.fullUuid(descriptor.uuid),
                                "characteristicUuid": characteristicUuid,
                                "serviceUuid": serviceUuid,
                            ]
                        }
                    return [
                        "uuid": characteristicUuid,
                        "serviceUuid": serviceUuid,
                        "properties": [
                            "broadcast": properties.contains(.broadcast),
                            "read": properties.contains(.read),
                            "writeWithoutResponse":
                                properties.contains(.writeWithoutResponse),
                            "write": properties.contains(.write),
                            "notify": properties.contains(.notify),
                            "indicate": properties.contains(.indicate),
                            "authenticatedSignedWrites":
                                properties.contains(.authenticatedSignedWrites),
                            "extendedProperties":
                                properties.contains(.extendedProperties),
                        ],
                        "descriptors": descriptors,
                    ]
                }
            return [
                "uuid": serviceUuid,
                "isPrimary": service.isPrimary,
                "characteristics": characteristics,
            ]
        }

        reply(result, services)
    }

    // MARK: - Characteristics

    func readCharacteristic(
        address: String, serviceUuid: String, characteristicUuid: String,
        result: @escaping FlutterResult
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier],
                  connection.peripheral.state == .connected else {
                self.fail(result, "READ_ERROR", "Device not connected")
                return
            }
            guard let characteristic = self.characteristic(
                connection, serviceUuid, characteristicUuid
            ) else {
                self.fail(result, "READ_ERROR",
                          "Characteristic not found; call discoverServices before reading")
                return
            }
            guard characteristic.properties.contains(.read) else {
                self.fail(result, "READ_ERROR",
                          "Characteristic does not support read")
                return
            }
            let key = OperationKey(identifier, serviceUuid, characteristicUuid)
            GattConnectionManager.enqueue(result, key, &self.readResults)
            connection.peripheral.readValue(for: characteristic)
        }
    }

    func writeCharacteristic(
        address: String, serviceUuid: String, characteristicUuid: String,
        value: Data, withoutResponse: Bool, result: @escaping FlutterResult
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier],
                  connection.peripheral.state == .connected else {
                self.fail(result, "WRITE_ERROR", "Device not connected")
                return
            }
            guard let characteristic = self.characteristic(
                connection, serviceUuid, characteristicUuid
            ) else {
                self.fail(result, "WRITE_ERROR",
                          "Characteristic not found; call discoverServices before writing")
                return
            }
            let required: CBCharacteristicProperties =
                withoutResponse ? .writeWithoutResponse : .write
            guard characteristic.properties.contains(required) else {
                self.fail(result, "WRITE_ERROR", withoutResponse
                    ? "Characteristic does not support write without response"
                    : "Characteristic does not support write")
                return
            }

            if withoutResponse {
                // Core Bluetooth drops a longer one silently rather than failing.
                let limit = connection.peripheral.maximumWriteValueLength(
                    for: .withoutResponse
                )
                guard value.count <= limit else {
                    self.fail(result, "WRITE_ERROR",
                              "The value is \(value.count) bytes; a write without "
                              + "response carries at most \(limit)")
                    return
                }
                connection.parkedWrites.append(ParkedWrite(
                    characteristic: characteristic, value: value, result: result,
                    key: nil
                ))
                self.sendParkedWrites(connection)
                return
            }

            let key = OperationKey(identifier, serviceUuid, characteristicUuid)
            if !connection.parkedWrites.isEmpty {
                connection.parkedWrites.append(ParkedWrite(
                    characteristic: characteristic, value: value, result: result,
                    key: key
                ))
                return
            }
            GattConnectionManager.enqueue(result, key, &self.writeResults)
            connection.peripheral.writeValue(
                value, for: characteristic, type: .withResponse
            )
        }
    }

    func setCharacteristicNotification(
        address: String, serviceUuid: String, characteristicUuid: String,
        enable: Bool, result: @escaping FlutterResult
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier],
                  connection.peripheral.state == .connected else {
                self.fail(result, "NOTIFICATION_ERROR", "Device not connected")
                return
            }
            guard let characteristic = self.characteristic(
                connection, serviceUuid, characteristicUuid
            ) else {
                self.fail(result, "NOTIFICATION_ERROR",
                          "Characteristic not found; call discoverServices first")
                return
            }
            if enable, !characteristic.properties.contains(.notify),
               !characteristic.properties.contains(.indicate) {
                self.fail(result, "NOTIFICATION_ERROR",
                          "Characteristic supports neither notify nor indicate")
                return
            }
            let key = OperationKey(identifier, serviceUuid, characteristicUuid)
            GattConnectionManager.enqueue(result, key, &self.notifyResults)
            connection.peripheral.setNotifyValue(enable, for: characteristic)
        }
    }

    /// Sends the parked writes without response while Core Bluetooth has room
    /// for them. Each is answered once it is handed over, since Core Bluetooth
    /// reports nothing back for one of these.
    private func sendParkedWrites(_ connection: Connection) {
        while let write = connection.parkedWrites.first,
              write.key != nil || connection.peripheral.canSendWriteWithoutResponse {
            sendFirstParkedWrite(connection)
        }
        guard !connection.parkedWrites.isEmpty, connection.stallCheck == nil else {
            return
        }

        // Some iOS and macOS versions never report that there is room again.
        // If nothing moved for a while the oldest goes out anyway, as it did
        // before flow control was respected, and Core Bluetooth may drop it.
        let sent = connection.sentWrites
        let check = DispatchWorkItem { [weak self, weak connection] in
            guard let self = self, let connection = connection else { return }
            connection.stallCheck = nil
            if connection.sentWrites == sent, !connection.parkedWrites.isEmpty {
                self.sendFirstParkedWrite(connection)
            }
            self.sendParkedWrites(connection)
        }
        connection.stallCheck = check
        queue.asyncAfter(deadline: .now() + .milliseconds(200), execute: check)
    }

    private func sendFirstParkedWrite(_ connection: Connection) {
        let write = connection.parkedWrites.removeFirst()
        connection.sentWrites += 1
        if let key = write.key {
            GattConnectionManager.enqueue(write.result, key, &writeResults)
            connection.peripheral.writeValue(
                write.value, for: write.characteristic, type: .withResponse
            )
        } else {
            connection.peripheral.writeValue(
                write.value, for: write.characteristic, type: .withoutResponse
            )
            reply(write.result, nil)
        }
    }

    private func failParkedWrites(_ connection: Connection, _ message: String) {
        connection.stallCheck?.cancel()
        connection.stallCheck = nil
        for write in connection.parkedWrites {
            fail(write.result, "WRITE_ERROR", message)
        }
        connection.parkedWrites = []
    }

    // MARK: - Descriptors

    func readDescriptor(
        address: String, serviceUuid: String, characteristicUuid: String,
        descriptorUuid: String, result: @escaping FlutterResult
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier],
                  connection.peripheral.state == .connected else {
                self.fail(result, "READ_DESCRIPTOR_ERROR", "Device not connected")
                return
            }
            guard let characteristic = self.characteristic(
                    connection, serviceUuid, characteristicUuid),
                  let descriptor = characteristic.descriptors?.first(where: {
                      GattConnectionManager.fullUuid($0.uuid) == descriptorUuid
                  }) else {
                self.fail(result, "READ_DESCRIPTOR_ERROR", "Descriptor not found")
                return
            }
            let key = OperationKey(
                identifier, serviceUuid, characteristicUuid, descriptorUuid
            )
            GattConnectionManager.enqueue(result, key, &self.descriptorReadResults)
            connection.peripheral.readValue(for: descriptor)
        }
    }

    func writeDescriptor(
        address: String, serviceUuid: String, characteristicUuid: String,
        descriptorUuid: String, value: Data, result: @escaping FlutterResult
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let identifier = UUID(uuidString: address),
                  let connection = self.connections[identifier],
                  connection.peripheral.state == .connected else {
                self.fail(result, "WRITE_DESCRIPTOR_ERROR", "Device not connected")
                return
            }
            guard let characteristic = self.characteristic(
                    connection, serviceUuid, characteristicUuid),
                  let descriptor = characteristic.descriptors?.first(where: {
                      GattConnectionManager.fullUuid($0.uuid) == descriptorUuid
                  }) else {
                self.fail(result, "WRITE_DESCRIPTOR_ERROR", "Descriptor not found")
                return
            }
            // Core Bluetooth raises rather than answering when the client
            // configuration descriptor is written by hand.
            guard descriptor.uuid.uuidString.caseInsensitiveCompare(
                CBUUIDClientCharacteristicConfigurationString
            ) != .orderedSame else {
                self.fail(result, "WRITE_DESCRIPTOR_ERROR",
                          "Use setCharacteristicNotification to write the client "
                          + "characteristic configuration descriptor")
                return
            }
            let key = OperationKey(
                identifier, serviceUuid, characteristicUuid, descriptorUuid
            )
            GattConnectionManager.enqueue(result, key, &self.descriptorWriteResults)
            connection.peripheral.writeValue(value, for: descriptor)
        }
    }

    // MARK: - Background Restoration

    /**
     Takes back the peripherals Core Bluetooth kept connected while the app was
     gone, after it relaunched the app into the background.

     Called from the central manager delegate, already on `queue`.

     Pointing each peripheral's delegate back at this object is the part that
     matters: a restored connection is still open and its characteristics are still
     notifying, but every callback they make goes nowhere until the delegate is set,
     so the link would come back alive and deaf.
     */
    func restore(_ peripherals: [CBPeripheral]) {
        for peripheral in peripherals {
            let state: GattConnectionState
            switch peripheral.state {
            case .connected: state = .connected
            case .connecting: state = .connecting
            case .disconnecting: state = .disconnecting
            // A peripheral that is no longer connected is nothing to take back;
            // Dart reaches it through the system the way it did the first time.
            default: continue
            }

            let connection = Connection(peripheral: peripheral)
            peripheral.delegate = self
            // What was discovered before the relaunch comes back with the
            // peripheral, so a read or a write finds it without discovering again.
            connection.services = peripheral.services ?? []
            connections[peripheral.identifier] = connection
            publishState(connection, state)
        }

        print("[flutter_ble_central] Restored \(connections.count) connection(s)")
    }

    /**
     Publishes the state of every connection this manager holds.

     A connection state is only published when it changes, so a listener that
     attaches afterwards hears nothing about it. That is the position Dart is in
     after a background relaunch, where the connection was restored before the app
     was up, so a new listener is brought up to date instead.
     */
    func republishConnectionStates() {
        queue.async { [weak self] in
            guard let self = self else { return }
            for connection in self.connections.values {
                self.connectionStateHandler.publish([
                    "address": connection.peripheral.identifier.uuidString,
                    "state": connection.state.rawValue,
                ])
            }
        }
    }

    // MARK: - Central manager callbacks

    /// Called from the central manager delegate, already on `queue`.
    func handleDidConnect(_ peripheral: CBPeripheral) {
        guard let connection = connections[peripheral.identifier] else { return }
        connection.timeout?.cancel()
        connection.timeout = nil
        publishState(connection, .connected)
    }

    func handleDidFailToConnect(_ peripheral: CBPeripheral, error: Error?) {
        guard let connection = connections[peripheral.identifier] else { return }
        connection.timeout?.cancel()
        publishState(connection, .disconnected)
        failOutstanding(peripheral.identifier,
                        error?.localizedDescription ?? "The connection failed")
        connections.removeValue(forKey: peripheral.identifier)
    }

    func handleDidDisconnect(_ peripheral: CBPeripheral, error: Error?) {
        guard let connection = connections[peripheral.identifier] else { return }
        if connection.awaitsOldDisconnect {
            connection.awaitsOldDisconnect = false
            return
        }
        connection.timeout?.cancel()
        publishState(connection, .disconnected)
        failOutstanding(peripheral.identifier,
                        error?.localizedDescription ?? "The peripheral disconnected")
        connections.removeValue(forKey: peripheral.identifier)
    }

    /// Core Bluetooth drops every connection when Bluetooth goes off or resets,
    /// without reporting a disconnect for any of them, so they are torn down here.
    func handleBluetoothUnavailable() {
        for (identifier, connection) in connections {
            connection.timeout?.cancel()
            publishState(connection, .disconnected)
            failOutstanding(identifier, "Bluetooth is no longer available")
        }
        connections.removeAll()
    }

    // No deinit teardown is needed. Unlike WinRT, Core Bluetooth drops what a
    // central manager holds when the manager itself goes away, and this one
    // lives as long as the plugin does.
}

// MARK: - CBPeripheralDelegate

extension GattConnectionManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let connection = connections[peripheral.identifier],
              connection.discoveryResult != nil else { return }

        if let error = error {
            let result = connection.discoveryResult
            connection.discoveryResult = nil
            if let result = result {
                fail(result, "SERVICE_DISCOVERY_ERROR", error.localizedDescription)
            }
            return
        }

        connection.services = peripheral.services ?? []
        connection.pendingDiscovery = connection.services.count
        if connection.pendingDiscovery == 0 {
            finishDiscovery(connection)
            return
        }
        for service in connection.services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard let connection = connections[peripheral.identifier],
              connection.discoveryResult != nil else { return }

        connection.pendingDiscovery -= 1

        // A service that refuses to be read is reported without its
        // characteristics rather than failing the whole discovery.
        if error == nil {
            let characteristics = service.characteristics ?? []
            connection.pendingDiscovery += characteristics.count
            for characteristic in characteristics {
                peripheral.discoverDescriptors(for: characteristic)
            }
        }

        if connection.pendingDiscovery == 0 {
            finishDiscovery(connection)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverDescriptorsFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let connection = connections[peripheral.identifier],
              connection.discoveryResult != nil else { return }

        connection.pendingDiscovery -= 1
        if connection.pendingDiscovery == 0 {
            finishDiscovery(connection)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let service = characteristic.service else { return }
        let serviceUuid = GattConnectionManager.fullUuid(service.uuid)
        let characteristicUuid = GattConnectionManager.fullUuid(characteristic.uuid)
        let key = OperationKey(peripheral.identifier, serviceUuid, characteristicUuid)

        // This one callback carries both a read that was asked for and a
        // notification that arrived on its own, so a pending read wins.
        if let result = GattConnectionManager.dequeue(key, &readResults) {
            if let error = error {
                fail(result, "READ_ERROR", error.localizedDescription)
            } else {
                reply(result, [UInt8](characteristic.value ?? Data()))
            }
            return
        }

        guard error == nil, let value = characteristic.value else { return }
        characteristicValueHandler.publish([
            "address": peripheral.identifier.uuidString,
            "serviceUuid": serviceUuid,
            "characteristicUuid": characteristicUuid,
            "value": FlutterStandardTypedData(bytes: value),
        ])
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let service = characteristic.service else { return }
        let key = OperationKey(
            peripheral.identifier,
            GattConnectionManager.fullUuid(service.uuid),
            GattConnectionManager.fullUuid(characteristic.uuid)
        )
        guard let result = GattConnectionManager.dequeue(key, &writeResults) else { return }
        if let error = error {
            fail(result, "WRITE_ERROR", error.localizedDescription)
        } else {
            reply(result, nil)
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let connection = connections[peripheral.identifier] else { return }
        sendParkedWrites(connection)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let service = characteristic.service else { return }
        let key = OperationKey(
            peripheral.identifier,
            GattConnectionManager.fullUuid(service.uuid),
            GattConnectionManager.fullUuid(characteristic.uuid)
        )
        guard let result = GattConnectionManager.dequeue(key, &notifyResults) else { return }
        if let error = error {
            fail(result, "NOTIFICATION_ERROR", error.localizedDescription)
        } else {
            reply(result, nil)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor descriptor: CBDescriptor,
        error: Error?
    ) {
        guard let characteristic = descriptor.characteristic,
              let service = characteristic.service else { return }
        let key = OperationKey(
            peripheral.identifier,
            GattConnectionManager.fullUuid(service.uuid),
            GattConnectionManager.fullUuid(characteristic.uuid),
            GattConnectionManager.fullUuid(descriptor.uuid)
        )
        guard let result = GattConnectionManager.dequeue(key, &descriptorReadResults) else { return }
        if let error = error {
            fail(result, "READ_DESCRIPTOR_ERROR", error.localizedDescription)
            return
        }
        reply(result, [UInt8](GattConnectionManager.descriptorBytes(descriptor)))
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor descriptor: CBDescriptor,
        error: Error?
    ) {
        guard let characteristic = descriptor.characteristic,
              let service = characteristic.service else { return }
        let key = OperationKey(
            peripheral.identifier,
            GattConnectionManager.fullUuid(service.uuid),
            GattConnectionManager.fullUuid(characteristic.uuid),
            GattConnectionManager.fullUuid(descriptor.uuid)
        )
        guard let result = GattConnectionManager.dequeue(key, &descriptorWriteResults) else { return }
        if let error = error {
            fail(result, "WRITE_DESCRIPTOR_ERROR", error.localizedDescription)
        } else {
            reply(result, nil)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didReadRSSI RSSI: NSNumber,
        error: Error?
    ) {
        guard let result = GattConnectionManager.dequeue(
            peripheral.identifier, &rssiResults
        ) else { return }
        if let error = error {
            fail(result, "RSSI_ERROR", error.localizedDescription)
        } else {
            reply(result, RSSI.intValue)
        }
    }

    /// A descriptor's value is typed by its uuid rather than always being bytes,
    /// so the ones Core Bluetooth hands back as a number or a string are put back
    /// into the bytes the Android side reports.
    private static func descriptorBytes(_ descriptor: CBDescriptor) -> Data {
        switch descriptor.value {
        case let data as Data:
            return data
        case let number as NSNumber:
            var value = number.uint16Value
            return Data(bytes: &value, count: MemoryLayout<UInt16>.size)
        case let text as String:
            return Data(text.utf8)
        default:
            return Data()
        }
    }
}
