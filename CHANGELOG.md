# Changelog

## [2.0.0](https://github.com/juliansteenbakker/flutter_ble_central/compare/v1.2.0...v2.0.0) (2026-12-11)


### ⚠ BREAKING CHANGES

* **linux:** Linux error codes now match Android: READ_DESCRIPTOR_ERROR and WRITE_DESCRIPTOR_ERROR replace READ_ERROR and WRITE_ERROR for descriptors, an undiscovered characteristic fails with the code of the call instead of NOT_FOUND, and a call on a peripheral that is not connected fails with the code of the call instead of CONNECTION_ERROR.
* **linux:** readRssi on Linux now throws unsupported instead of returning the RSSI of the last advertisement.
* **apple:** scan results on iOS and macOS report service uuids in the full lowercase form (0000180d-0000-1000-8000-00805f9b34fb) instead of CBUUID.uuidString (180D), in scanRecord.serviceUuids and the scanRecord.serviceData keys.
* **web:** web error codes now match Android: SERVICE_DISCOVERY_ERROR replaces DISCOVER_ERROR, READ_DESCRIPTOR_ERROR and WRITE_DESCRIPTOR_ERROR replace READ_ERROR and WRITE_ERROR for descriptors, and an undiscovered characteristic or descriptor fails with the code of the call instead of NOT_FOUND. connect now throws CONNECTION_ERROR after timeout seconds.

### Bug Fixes

* **android:** answer each method call once ([#177](https://github.com/juliansteenbakker/flutter_ble_central/issues/177)) ([c5042a9](https://github.com/juliansteenbakker/flutter_ble_central/commit/c5042a9b6872c1724358289b952eabc5ae9e0bf7))
* **android:** close gatt clients on connect timeout and when Bluetooth turns off ([#178](https://github.com/juliansteenbakker/flutter_ble_central/issues/178)) ([3c334c0](https://github.com/juliansteenbakker/flutter_ble_central/commit/3c334c0827ff596c781d1aa625571ecafda655c3))
* **android:** discover services again when asked on the same link ([#223](https://github.com/juliansteenbakker/flutter_ble_central/issues/223)) ([d4159f1](https://github.com/juliansteenbakker/flutter_ble_central/commit/d4159f1212d5e344e8a54177147c0c99b17374e4))
* **android:** fail pending calls on disconnect and reject overlapping ones ([#180](https://github.com/juliansteenbakker/flutter_ble_central/issues/180)) ([5191844](https://github.com/juliansteenbakker/flutter_ble_central/commit/51918442c52d0d1779391722a3c9db74ab6bb932))
* **android:** finish a pending enable request when Bluetooth turns on ([#218](https://github.com/juliansteenbakker/flutter_ble_central/issues/218)) ([674692f](https://github.com/juliansteenbakker/flutter_ble_central/commit/674692f7f7991a9768d8205c2c53e1f6bcc27d76))
* **android:** keep permission and enable requests pending across rotation ([#190](https://github.com/juliansteenbakker/flutter_ble_central/issues/190)) ([c44c4b0](https://github.com/juliansteenbakker/flutter_ble_central/commit/c44c4b0f16cc6d5fd4ccb85473639f2b6911dadc))
* **android:** let connect follow a disconnect straight away ([#213](https://github.com/juliansteenbakker/flutter_ble_central/issues/213)) ([7aa2c35](https://github.com/juliansteenbakker/flutter_ble_central/commit/7aa2c35dfd8f9fe2c167753205117b4955c2d346))
* **android:** pass phy masks to setPreferredPhy and map the all-supported scan phy ([#187](https://github.com/juliansteenbakker/flutter_ble_central/issues/187)) ([e05f2fb](https://github.com/juliansteenbakker/flutter_ble_central/commit/e05f2fbdaab82a13eeef31200a94d4701cac53a1))
* **android:** queue gatt operations per device and drop them on disconnect ([#175](https://github.com/juliansteenbakker/flutter_ble_central/issues/175)) ([f51cb68](https://github.com/juliansteenbakker/flutter_ble_central/commit/f51cb68781c5221f6eafd03989eb5f84bac50f4c))
* **android:** report bad scan arguments instead of crashing after a dialog ([#189](https://github.com/juliansteenbakker/flutter_ble_central/issues/189)) ([9fb8fda](https://github.com/juliansteenbakker/flutter_ble_central/commit/9fb8fda1dec4d4d794784fe56cced5b76e271db8))
* **android:** report Bluetooth still off when enableBluetooth cannot turn it on ([#191](https://github.com/juliansteenbakker/flutter_ble_central/issues/191)) ([6803dc3](https://github.com/juliansteenbakker/flutter_ble_central/commit/6803dc3d2036470e36e1ad8d8b2cd8d02e986999))
* **apple:** let connect follow a disconnect straight away ([#216](https://github.com/juliansteenbakker/flutter_ble_central/issues/216)) ([f1eddc4](https://github.com/juliansteenbakker/flutter_ble_central/commit/f1eddc4caacf8f9b48dd1b3383779bc148ab2ae3))
* **apple:** queue results for repeated operations on one characteristic ([#179](https://github.com/juliansteenbakker/flutter_ble_central/issues/179)) ([334c603](https://github.com/juliansteenbakker/flutter_ble_central/commit/334c6034a89996f145878f1c555369e78039d3f8))
* **apple:** reject fullwidth uuids and connecting while Bluetooth is off ([#183](https://github.com/juliansteenbakker/flutter_ble_central/issues/183)) ([3c94481](https://github.com/juliansteenbakker/flutter_ble_central/commit/3c9448192c47ad9646ef3bacc5e65158ca590c26))
* **apple:** report scan uuids in the full lowercase form ([b116a7f](https://github.com/juliansteenbakker/flutter_ble_central/commit/b116a7f66b975e930c7bbf95f27d5406ad0f8fae))
* **apple:** respect flow control for writes without response ([#182](https://github.com/juliansteenbakker/flutter_ble_central/issues/182)) ([0eac88b](https://github.com/juliansteenbakker/flutter_ble_central/commit/0eac88b4283b352d9c5e44c7413d6fc4029ffddd))
* **apple:** tear down connections when Bluetooth turns off ([#181](https://github.com/juliansteenbakker/flutter_ble_central/issues/181)) ([3033819](https://github.com/juliansteenbakker/flutter_ble_central/commit/30338195ba79087e7f3691073882131220d6d214))
* **apple:** wire restore callbacks before creating the central manager ([#186](https://github.com/juliansteenbakker/flutter_ble_central/issues/186)) ([7bdd9ae](https://github.com/juliansteenbakker/flutter_ble_central/commit/7bdd9ae61740f9526c4e42bafd73f5aa28b984d8))
* let several listeners share the scan and state streams ([#176](https://github.com/juliansteenbakker/flutter_ble_central/issues/176)) ([ef38cbc](https://github.com/juliansteenbakker/flutter_ble_central/commit/ef38cbc788e4800ba166a325b1ca4e1c58fa4742))
* **linux:** accept a subscription BlueZ kept across a dropped link ([#199](https://github.com/juliansteenbakker/flutter_ble_central/issues/199)) ([f371ed8](https://github.com/juliansteenbakker/flutter_ble_central/commit/f371ed876a1cb90001e01705a948f3dbef08f689))
* **linux:** reconnect cleanly after a drop and join concurrent connects ([#195](https://github.com/juliansteenbakker/flutter_ble_central/issues/195)) ([731db31](https://github.com/juliansteenbakker/flutter_ble_central/commit/731db313f79ac6c7e6b8c49b5d2925931b0bca3a))
* **linux:** report errors with the same codes as Android ([05cadbf](https://github.com/juliansteenbakker/flutter_ble_central/commit/05cadbfb26a79d0e37efabaa70ca246457e2d26b))
* **linux:** retry opening BlueZ and report the state to early listeners ([#198](https://github.com/juliansteenbakker/flutter_ble_central/issues/198)) ([ce5fa00](https://github.com/juliansteenbakker/flutter_ble_central/commit/ce5fa005c39e4258bead25d79131206af9f1a8bb))
* **linux:** share discovery between the app's scan and connect ([#197](https://github.com/juliansteenbakker/flutter_ble_central/issues/197)) ([cf5201e](https://github.com/juliansteenbakker/flutter_ble_central/commit/cf5201e27517ed9799aca75a3db826cc750b15cd))
* **linux:** throw unsupported for readRssi and report the live mtu ([e311e84](https://github.com/juliansteenbakker/flutter_ble_central/commit/e311e84051724b2480379ffe0dd81160a203e042))
* **web:** honour the connect timeout and match the native error codes ([9ce670f](https://github.com/juliansteenbakker/flutter_ble_central/commit/9ce670ffc4c339d500c310508503f43a509b1e0a))
* **web:** keep notifications running when services are discovered again ([#184](https://github.com/juliansteenbakker/flutter_ble_central/issues/184)) ([aa26df5](https://github.com/juliansteenbakker/flutter_ble_central/commit/aa26df50eb6361b2f0a0964ea6ebc9c086029738))
* **web:** list devices matching any of the requested services ([#188](https://github.com/juliansteenbakker/flutter_ble_central/issues/188)) ([896950e](https://github.com/juliansteenbakker/flutter_ble_central/commit/896950e7e5f174ee2b938b8e0657944fc6195a1d))
* **web:** reconnect to devices picked before the page loaded ([#196](https://github.com/juliansteenbakker/flutter_ble_central/issues/196)) ([e361919](https://github.com/juliansteenbakker/flutter_ble_central/commit/e361919b0b4950682e40db9f97668696566baa73))
* **web:** report a Bluetooth adapter appearing or disappearing ([#194](https://github.com/juliansteenbakker/flutter_ble_central/issues/194)) ([72eb844](https://github.com/juliansteenbakker/flutter_ble_central/commit/72eb844d96724a9dca434e7cf231717ca85326fc))
* **web:** run a device's GATT operations one at a time ([#192](https://github.com/juliansteenbakker/flutter_ble_central/issues/192)) ([ef11e63](https://github.com/juliansteenbakker/flutter_ble_central/commit/ef11e63052f3523047ce522215fad96305fde7e6))
* **windows:** answer a failing connect once and leave newer connections alone ([#204](https://github.com/juliansteenbakker/flutter_ble_central/issues/204)) ([82fc552](https://github.com/juliansteenbakker/flutter_ble_central/commit/82fc5521d37180e5d4bfb89a8b47b4200c8f570b))
* **windows:** connect again after the link drops ([#202](https://github.com/juliansteenbakker/flutter_ble_central/issues/202)) ([f6847cd](https://github.com/juliansteenbakker/flutter_ble_central/commit/f6847cd427cd5b017ea7b8f313250ce1286de3b2))
* **windows:** drop scan results that arrive after stop ([#208](https://github.com/juliansteenbakker/flutter_ble_central/issues/208)) ([ffa8cfa](https://github.com/juliansteenbakker/flutter_ble_central/commit/ffa8cfa8f169434d018c80eb704c3822a181e4ef))
* **windows:** keep notifications running when services are discovered again ([#203](https://github.com/juliansteenbakker/flutter_ble_central/issues/203)) ([9a1f7b7](https://github.com/juliansteenbakker/flutter_ble_central/commit/9a1f7b796588f23d6ac1da56bcc301f21729ad5c))
* **windows:** let disconnect cancel a connect that is still starting ([#205](https://github.com/juliansteenbakker/flutter_ble_central/issues/205)) ([79730ec](https://github.com/juliansteenbakker/flutter_ble_central/commit/79730ec927a2617ef7d4a5ff1b69aa4627298093))
* **windows:** refuse to scan with Bluetooth off and report an aborted scan ([#206](https://github.com/juliansteenbakker/flutter_ble_central/issues/206)) ([6904468](https://github.com/juliansteenbakker/flutter_ble_central/commit/690446894d62d22163d9267069bfcf823d84dbcd))
* **windows:** reject an address that is not a whole number ([#209](https://github.com/juliansteenbakker/flutter_ble_central/issues/209)) ([4c4e76d](https://github.com/juliansteenbakker/flutter_ble_central/commit/4c4e76db934bb8915d82d4a614cc137baf07128d))
* **windows:** scan while connect waits for a new address to resolve ([#220](https://github.com/juliansteenbakker/flutter_ble_central/issues/220)) ([842b391](https://github.com/juliansteenbakker/flutter_ble_central/commit/842b391ce0f2dca149e98e2e00eea59210470147))
* **windows:** stop reading the plugin after the engine shuts down ([#210](https://github.com/juliansteenbakker/flutter_ble_central/issues/210)) ([c190e69](https://github.com/juliansteenbakker/flutter_ble_central/commit/c190e690e6c74bac88aaac38df12c124f8223776))
* **windows:** wait for the radio lookup before start and enableBluetooth ([#207](https://github.com/juliansteenbakker/flutter_ble_central/issues/207)) ([da89771](https://github.com/juliansteenbakker/flutter_ble_central/commit/da89771edcb064bac130ba007f6c942a898997d5))

## [1.2.0](https://github.com/juliansteenbakker/flutter_ble_central/compare/v1.1.1...v1.2.0) (2026-12-09)


### Features

* add Linux support over BlueZ ([#160](https://github.com/juliansteenbakker/flutter_ble_central/issues/160)) ([1b38736](https://github.com/juliansteenbakker/flutter_ble_central/commit/1b387364433cb6d0ae4c7bf1f51b7613ab72f611))
* add web support over Web Bluetooth ([#161](https://github.com/juliansteenbakker/flutter_ble_central/issues/161)) ([05e940d](https://github.com/juliansteenbakker/flutter_ble_central/commit/05e940d2b93ca37b56ec258c2cb20b8f48f87679))
* complete bonding, connection priority and MTU support on Windows ([#158](https://github.com/juliansteenbakker/flutter_ble_central/issues/158)) ([66f1f1f](https://github.com/juliansteenbakker/flutter_ble_central/commit/66f1f1ffffbc4d17930ef0118f743fe0d80df388))


### Bug Fixes

* **android:** recover the scan after Bluetooth or Android stops it ([#157](https://github.com/juliansteenbakker/flutter_ble_central/issues/157)) ([2643401](https://github.com/juliansteenbakker/flutter_ble_central/commit/264340184a3d51b37cb3a19cb737e7bbd821eb01))

## [1.1.1](https://github.com/juliansteenbakker/flutter_ble_central/compare/v1.1.0...v1.1.1) (2026-11-03)


### Bug Fixes

* exclude example from build_runner ([#151](https://github.com/juliansteenbakker/flutter_ble_central/issues/151)) ([d116cce](https://github.com/juliansteenbakker/flutter_ble_central/commit/d116cce628f327a1cc95477c956254be0209e2e3))


### Dependencies

* bump very_good_analysis from 10.3.0 to 11.0.0 ([#143](https://github.com/juliansteenbakker/flutter_ble_central/issues/143)) ([ff31a86](https://github.com/juliansteenbakker/flutter_ble_central/commit/ff31a864173d84e7eec68479fb75db0efb8d2486))

## [1.1.0](https://github.com/juliansteenbakker/flutter_ble_central/compare/v1.0.0...v1.1.0) (2026-09-03)


### Features

* **apple:** restore connections after a background relaunch ([31a668e](https://github.com/juliansteenbakker/flutter_ble_central/commit/31a668ee0f6134800d7387101ed6237acbc65ae5))
* **apple:** restore connections after a background relaunch ([ae26f30](https://github.com/juliansteenbakker/flutter_ble_central/commit/ae26f303caeefdcf0b926f24f322cbb62267def3))
* filter a scan by service uuid ([#138](https://github.com/juliansteenbakker/flutter_ble_central/issues/138)) ([86554ad](https://github.com/juliansteenbakker/flutter_ble_central/commit/86554adbce3182e0c8f7497decbdb400adb62446))


### Bug Fixes

* **android:** file a read under the uuid its callback reports ([#140](https://github.com/juliansteenbakker/flutter_ble_central/issues/140)) ([ddccc8d](https://github.com/juliansteenbakker/flutter_ble_central/commit/ddccc8de274d5a41340cada5f3d5221d01e2d942))
* **android:** key a read by the uuid its callback reports ([#141](https://github.com/juliansteenbakker/flutter_ble_central/issues/141)) ([2a1f246](https://github.com/juliansteenbakker/flutter_ble_central/commit/2a1f246f4ffc03747845c36911ad9c7000dff7fc))
* **android:** match short uuids and run without an activity ([#136](https://github.com/juliansteenbakker/flutter_ble_central/issues/136)) ([d82dbe9](https://github.com/juliansteenbakker/flutter_ble_central/commit/d82dbe9fa3a27993fbe9ef1bffe0a0e7d9663a62))

## [1.0.0](https://github.com/juliansteenbakker/flutter_ble_central/compare/v0.3.3...v1.0.0) (2026-09-02)


### ⚠ BREAKING CHANGES

The state types were renamed so this package and `flutter_ble_peripheral` no longer
declare colliding names. Both old names stay as deprecated aliases in 1.0 and are
removed in the next breaking release, so 0.3.x code keeps compiling with a warning.

* `BluetoothCentralState` is renamed to `CentralBluetoothState`. The entries and their order are unchanged, so existing switches keep working; only the type name moves ([#116](https://github.com/juliansteenbakker/flutter_ble_central/issues/116), [#128](https://github.com/juliansteenbakker/flutter_ble_central/issues/128))
* `FlutterBleCentral.onPeripheralStateChanged` is renamed to `onCentralStateChanged`; this package is central mode ([#116](https://github.com/juliansteenbakker/flutter_ble_central/issues/116), [#128](https://github.com/juliansteenbakker/flutter_ble_central/issues/128))
* `FlutterBleCentral.isAdvertising` is removed. No platform ever implemented it, so it always returned `false` ([59c1f8d](https://github.com/juliansteenbakker/flutter_ble_central/commit/59c1f8da8131e12a6bacb97e429fe6c8b31454cc))
* **android:** a disabled adapter now reports `turnedOff` instead of `denied`, so `denied` means only that the permission was refused. Code that read `denied` as "Bluetooth is off" has to switch on `turnedOff` ([#108](https://github.com/juliansteenbakker/flutter_ble_central/issues/108))
* **macos:** the declared deployment target is 10.15, up from 10.14, which was below Flutter's own floor and could not be honoured ([#111](https://github.com/juliansteenbakker/flutter_ble_central/issues/111))
* `lib/src/models/enums/bluetooth_central_state.dart` is now `central_bluetooth_state.dart`. Only a direct `package:flutter_ble_central/src/...` import breaks; everything is still exported from `package:flutter_ble_central/flutter_ble_central.dart` ([#116](https://github.com/juliansteenbakker/flutter_ble_central/issues/116))

### Features

* add a gatt connection manager for android ([#113](https://github.com/juliansteenbakker/flutter_ble_central/issues/113)) ([b8220ca](https://github.com/juliansteenbakker/flutter_ble_central/commit/b8220cadb78a8495c619d843644c37d28aa2f443))
* **apple:** serve the gatt client half ([#118](https://github.com/juliansteenbakker/flutter_ble_central/issues/118)) ([3fd7820](https://github.com/juliansteenbakker/flutter_ble_central/commit/3fd7820d20d87ef2e848e0491bb01d0d49bb0f08))
* **windows:** serve the gatt client half ([#117](https://github.com/juliansteenbakker/flutter_ble_central/issues/117)) ([6fd19e8](https://github.com/juliansteenbakker/flutter_ble_central/commit/6fd19e8d8294dcbf1ba93617622e9f7c83d4c6b8))
* rename the state enums so the two packages stop colliding ([#116](https://github.com/juliansteenbakker/flutter_ble_central/issues/116)) ([dfcd675](https://github.com/juliansteenbakker/flutter_ble_central/commit/dfcd67571207a0ce87b43913657a9b1fafacb34e))
* keep the old state names as deprecated aliases ([#128](https://github.com/juliansteenbakker/flutter_ble_central/issues/128)) ([6126f96](https://github.com/juliansteenbakker/flutter_ble_central/commit/6126f9692ef6445968ecd70654124a2d115623ac))
* remove isAdvertising, it was never implemented natively ([59c1f8d](https://github.com/juliansteenbakker/flutter_ble_central/commit/59c1f8da8131e12a6bacb97e429fe6c8b31454cc))
* add an interop harness that runs every call across two devices ([#120](https://github.com/juliansteenbakker/flutter_ble_central/issues/120)) ([728a7cb](https://github.com/juliansteenbakker/flutter_ble_central/commit/728a7cb7ebb56fc43ce105bbeaedb6fcfb0e7f9e))
* rebuild the example app and add pong over the gatt link ([#122](https://github.com/juliansteenbakker/flutter_ble_central/issues/122)) ([4e34ce5](https://github.com/juliansteenbakker/flutter_ble_central/commit/4e34ce55512781c1746b7c53f41be3db61c233d8))


### Bug Fixes

* **android:** report the disconnect instead of closing the client first ([#123](https://github.com/juliansteenbakker/flutter_ble_central/issues/123)) ([f71904e](https://github.com/juliansteenbakker/flutter_ble_central/commit/f71904e5d3763d0b8f9c80e15403486f67e243c6))
* report a disabled adapter as TurnedOff instead of Denied ([#108](https://github.com/juliansteenbakker/flutter_ble_central/issues/108)) ([8050f25](https://github.com/juliansteenbakker/flutter_ble_central/commit/8050f25c67b9029477e9b31165dbb577450cfbf6))
* drop the misleading wire value from FlutterBleCentralState ([#107](https://github.com/juliansteenbakker/flutter_ble_central/issues/107)) ([b936908](https://github.com/juliansteenbakker/flutter_ble_central/commit/b9369087c00571975d98a094a1d5b314906d731a))
* darwin callback queue, parse scan results off main thread ([#98](https://github.com/juliansteenbakker/flutter_ble_central/issues/98)) ([383a747](https://github.com/juliansteenbakker/flutter_ble_central/commit/383a74755a348121dd2501152fb289b0cb24fa4e))
* raise the macos deployment target to 10.15 ([#111](https://github.com/juliansteenbakker/flutter_ble_central/issues/111)) ([0b799ff](https://github.com/juliansteenbakker/flutter_ble_central/commit/0b799ff47d92edbb7712cf8123556b2356e2ebfb))
* correct the windows state reporting and plugin teardown ([#112](https://github.com/juliansteenbakker/flutter_ble_central/issues/112)) ([dd22813](https://github.com/juliansteenbakker/flutter_ble_central/commit/dd228131c5f6acb9aeb5b0174643c4f2cdc10434))
* **windows:** connect, scan uuids, and adapter queries against a real peripheral ([#121](https://github.com/juliansteenbakker/flutter_ble_central/issues/121)) ([5e6bfec](https://github.com/juliansteenbakker/flutter_ble_central/commit/5e6bfec67d1476aa72751bcd0a941455c7f6ae40))
* **windows:** report the advertisement and scan response as one scan result ([#124](https://github.com/juliansteenbakker/flutter_ble_central/issues/124)) ([eb0b97b](https://github.com/juliansteenbakker/flutter_ble_central/commit/eb0b97b66c8f7aa8fe17ef3ae04e814532b56664))
* return the converted map from Uint8ListMapStringConverter.toJson ([#106](https://github.com/juliansteenbakker/flutter_ble_central/issues/106)) ([057798e](https://github.com/juliansteenbakker/flutter_ble_central/commit/057798ed7925d1237dcc52b9124b053bd83b8ec3))
* **example:** defer link meter reports made while the tree is locked ([#125](https://github.com/juliansteenbakker/flutter_ble_central/issues/125)) ([cab1a11](https://github.com/juliansteenbakker/flutter_ble_central/commit/cab1a11b226b440d7422b8b2283f829de349c094))
* remove jetifier from example app, it fails the android build ([6340e7b](https://github.com/juliansteenbakker/flutter_ble_central/commit/6340e7b160c23cbe17a33c524fd66b2a2d0177e4))

## 0.3.3
- [Darwin] Fixed `CBCentralManager.authorization` macOS 10.15 availability guard
- [macOS] Removed CocoaPods integration from example app, migrated to Swift Package Manager
- [Darwin] Scan results are now parsed on CoreBluetooth's own callback queue instead of the main thread, so scan throughput no longer depends on how busy the Flutter UI is

## 0.3.2
- [Windows] Fixed crash when Bluetooth adapter is not present or Bluetooth is disabled
- [Windows] Added comprehensive exception handling throughout the plugin to prevent crashes from WinRT API failures
- [Windows] Fixed potential crashes in scan result processing and state change handlers

## 0.3.1
- Added RSSI to `useLightweightScanResult`

## 0.3.0
- Added `isBluetoothOn` getter to check if Bluetooth is powered on
- Added `isSupported` getter to check if BLE is supported on the device
- Added `enableBluetooth()` method (Android/Windows, returns false on Apple platforms)
- Added `openBluetoothSettings()` method to open system Bluetooth settings
- Added `openAppSettings()` method to open app settings
- [Android] Added Bluetooth state change listener using BroadcastReceiver
- [Android] Added StateChangedHandler for streaming state changes to Flutter
- [Android] Added activity lifecycle callbacks to refresh state when app resumes
- [Darwin] Fixed StateChangedHandler event channel name (was incorrectly using "peripheral" instead of "central")
- [Darwin] Added `hasPermission()` support using CBCentralManager.authorization API (iOS 13.1+/macOS 10.15+)
- [Windows] Added Bluetooth state change event channel
- [Windows] Added `isSupported`, `isBluetoothOn`, `hasPermission`, `enableBluetooth` method handlers
- [Windows] Added `openBluetoothSettings()` and `openAppSettings()` methods
- [Example] Complete redesign with Material 3 UI
- [Example] Added permission request dialogs with platform-specific UI
- [Example] Added Bluetooth off dialog with enable functionality

## 0.2.1

- [Android] Add a refresh timer that restarts the scan after 4 minutes to prevent Android from changing the state of the scan to "opportunistic".

## 0.2.0

- Update permission system
- Merge iOS and macOS codebase
- Update permission system
- Add enableTimingStats to FlutterBleCentral and disable it by default


## 0.1.0

- [Android] Added useLightweightScanResult for android to improve fast scanning.
- Updated dependencies

## 0.0.8
- [macOS] Fixed build errors.

## 0.0.7
- [Android] Fixed requestPermission not working correctly.

## 0.0.6

Fixed windows search state

## 0.0.5

Various improvements

## 0.0.4

Added windows support.

## 0.0.3

Fixed macOS device address.

## 0.0.2

Fixed serviceUUIDs not being found on android and iOS.

## 0.0.1

Initial release with advertisement data support for Android, iOS and MacOS.
