//
//  BLEManager.swift
//  PALApp
//
//  Created by Eric Bariaux on 27/04/2024.
//

import Foundation
import CoreBluetooth
import Combine
import os

enum BLEStatus {
    case off
    case on
    case scanning
    case connecting
    case connected
    case linked
    case disconnected
}

protocol BLEManagerDelegate: AnyObject {
    func establishedConnection()
    func lostConnection()
}

class BLEManager : NSObject, ObservableObject {
    
    weak var delegate: BLEManagerDelegate?
    let log = Logger(subsystem: "be.nelcea.PALApp", category: "BLE")

    init(deviceRegistry: WearableDeviceRegistry) {
        self.deviceRegistry = deviceRegistry
    }
    
    @Published var status: BLEStatus = .off
    
    var servicesRegistry: [CBUUID: CBService] = [:]
    var characteristicsRegistry: [CBUUID: CBCharacteristic] = [:]

    let valueChanges = PassthroughSubject<(CBUUID, Data), Error>()
    
    var connectedDevice: WearableDevice?
    
    private static var sharedCentralManager: CBCentralManager?

    private var deviceRegistry: WearableDeviceRegistry

    private var manager: CBCentralManager?
    private var peripheral: CBPeripheral?
    
    private var uuidToConnect: UUID?
    private var peripheralToConnect: CBPeripheral?
    private var pendingNotifyCharacteristics: Set<CBUUID> = []

    func reconnect(to: UUID) {
        uuidToConnect = to
        if let existing = Self.sharedCentralManager {
            existing.delegate = self
            manager = existing
        } else {
            let created = CBCentralManager(delegate: self, queue: nil, options: [
                CBCentralManagerOptionRestoreIdentifierKey: "omi.listen.connection"
            ])
            Self.sharedCentralManager = created
            manager = created
        }
        if let manager, manager.state == .poweredOn {
            forceConnect()
        }
    }
    
    func stopConnecting() {
        uuidToConnect = nil
        pendingNotifyCharacteristics.removeAll()
        if let manager, manager.delegate === self {
            manager.stopScan()
            if let peripheralToConnect {
                manager.cancelPeripheralConnection(peripheralToConnect)
            }
        }
        peripheralToConnect = nil
    }
    
    func disconnect() {
        pendingNotifyCharacteristics.removeAll()
        if let manager, let peripheral {
            manager.cancelPeripheralConnection(peripheral)
        }
        if let manager, manager.delegate === self {
            manager.delegate = nil
        }
        self.peripheral = nil
    }
    
    func setNotify(enabled: Bool, forCharacteristics characteristicId: CBUUID) {
        if enabled {
            pendingNotifyCharacteristics.insert(characteristicId)
        } else {
            pendingNotifyCharacteristics.remove(characteristicId)
        }
        if let peripheral, let characteritic = characteristicsRegistry[characteristicId] {
            if enabled {
                pendingNotifyCharacteristics.remove(characteristicId)
            }
            peripheral.setNotifyValue(enabled, for: characteritic)
        }
    }
    
    /// Force connection to a peripheral irrelevant of the power state of the manager, will result in error if not powered on
    private func forceConnect() {
        if let manager, let uuid = uuidToConnect {
            if let p = manager.retrievePeripherals(withIdentifiers: [uuid]).first {
                peripheralToConnect = p
                status = .connecting
                if p.state == .connected {
                    centralManager(manager, didConnect: p)
                } else if p.state != .connecting {
                    manager.connect(p, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
                }
                // connect do not timeout, need to explicitly cancel it
                uuidToConnect = nil
            } else {
                manager.scanForPeripherals(withServices: [Friend.deviceConfiguration.scanServiceUUID])
            }
        }
    }
}

extension BLEManager : CBCentralManagerDelegate {

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // reconnect(to:) has already registered the saved device UUID. The
        // powered-on callback reattaches service/codec observers to that device.
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        peripheralToConnect = restored.first { $0.identifier == uuidToConnect }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        status = (central.state == .poweredOn ? .on : .off)

        if central.state == .poweredOn && uuidToConnect != nil {
            forceConnect()
        }
    }
    
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard peripheral.identifier == uuidToConnect else { return }
        central.stopScan()
        peripheralToConnect = peripheral
        uuidToConnect = nil
        central.connect(peripheral, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        status = .connected
        delegate?.establishedConnection()
        print("[Omi] BLE connected")
        self.peripheral = peripheral
        log.info("Did connect to peripheral with identifier: \(peripheral.identifier)")
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        log.warning("Did fail to connect \(peripheral): \(error?.localizedDescription ?? "unknown")")
        status = .disconnected
        guard peripheralToConnect?.identifier == peripheral.identifier,
              manager?.delegate === self else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self,
                  let manager = self.manager,
                  manager.delegate === self,
                  manager.state == .poweredOn,
                  self.peripheralToConnect?.identifier == peripheral.identifier,
                  self.peripheral == nil else { return }
            self.status = .connecting
            manager.connect(peripheral, options: [CBConnectPeripheralOptionNotifyOnDisconnectionKey: true])
        }
    }
    
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, timestamp: CFAbsoluteTime, isReconnecting: Bool, error: (any Error)?) {
        log.info("Did disconnect \(peripheral), isReconnecting \(isReconnecting)")
        if let error {
            log.info("\(error.localizedDescription)")
        }
        connectedDevice = nil
        characteristicsRegistry.removeAll()
        servicesRegistry.removeAll()
        self.peripheral = nil
        status = .disconnected
        
        self.delegate?.lostConnection()
        /*
         Did disconnect <CBPeripheral: 0x301d20410, identifier = CDB4FE3D-F827-2E5E-BCE0-39FAA839BD8E, name = Friend, mtu = 23, state = disconnected>
         The connection has timed out unexpectedly.
         */
    }

}

extension BLEManager : CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        print("[Omi] services discovered count=\(peripheral.services?.count ?? 0) error=\(error?.localizedDescription ?? "none")")
        if let services = peripheral.services {
            for service in services {
                if let wearable = deviceRegistry.deviceTypeForService(uuid: service.uuid) {
                    connectedDevice = wearable.init(bleManager: self, name: peripheral.name ?? peripheral.identifier.uuidString)
                    status = .linked
                }
            }
            
            for service in services {
                log.debug("Discovered service \(service)")
                servicesRegistry[service.uuid] = service
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        print("[Omi] characteristics discovered service=\(service.uuid.uuidString) count=\(service.characteristics?.count ?? 0) error=\(error?.localizedDescription ?? "none")")
        if let characteristics = service.characteristics {
            for c in characteristics {
                characteristicsRegistry[c.uuid] = c
                log.debug("Discovered characteristic \(c)")
                if let connectedDevice {
                    if type(of: connectedDevice).deviceConfiguration.notifyCharacteristicsUUIDs.contains(c.uuid)
                        || pendingNotifyCharacteristics.remove(c.uuid) != nil {
                        log.debug("Asking for notifications")
                        peripheral.setNotifyValue(true, for: c)
                        peripheral.readValue(for: c)
                    } else {
                        peripheral.readValue(for: c)
                    }
                } else if pendingNotifyCharacteristics.remove(c.uuid) != nil {
                    log.debug("Asking for queued notifications")
                    peripheral.setNotifyValue(true, for: c)
                }
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        if let v = characteristic.value {
            valueChanges.send((characteristic.uuid, v))
        }
    }

}
