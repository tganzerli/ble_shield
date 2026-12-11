## 0.10.0

- A named client's `disconnect` or `dispose` while its GATT is paused no
  longer lets the device's held operations run. When the device is left with
  no owner, they fail with `cancelled` (`ShieldError.client` names the client)
  and never reach the device; before, they were sent ahead of the disconnect.
  `dispose` now ends the pause after giving up the ownerships, so a device
  left to other owners that are all paused stays held instead of being freed.
  A held auto-reconnect attempt is not failed: it follows
  `ShieldDevice.disconnect`'s `rearm` rules.
- `ShieldDevice.dispose` and `BleShield.dispose` no longer let GATT operations
  still waiting for the lock (held by a pause or behind other operations) run
  against a disposed device. They fail as disposed (`invalidArgument`); the
  operation already running finishes, and a disconnect already queued still
  runs. `BleShield.dispose` disposes every device before anything else,
  named clients included, and only then clears the pauses.
- A "connected" event repeated for a link this engine already opened (a plain
  `connect()` or a reconnection) no longer puts the device in `restoredIds`
  or the restored-id store. Connection events are not deduplicated, so the
  same link reported twice used to read as an OS restoration.
- iOS and macOS: `mtu` no longer stays at 23 after connecting until a
  `requestMtu`. CoreBluetooth reports the default until the connection
  settles and has no callback for the negotiated value, so the plugin reads it
  again on every peripheral callback of the connection and reports it when it
  changes; on an iPhone the negotiated value showed up during the service
  discovery. A connection with no GATT operation at all is not read again and
  keeps showing the value of the connect (23 on that iPhone).
- Android: the first `startScan` after Bluetooth went off and on with a scan
  running no longer fails with `scanFailed` (native code 1,
  `SCAN_FAILED_ALREADY_STARTED`). The scan could not be stopped while the
  adapter was off, so the system kept it registered; every scan start now
  unregisters it first.

## 0.9.0

- Writing more than 512 bytes to a characteristic or descriptor now throws
  `invalidArgument` before it reaches the device, on every platform. On
  Android 13 and later such a write used to fail and leave the next write on
  the same characteristic waiting until `operationTimeout`, although the
  device received it.
- Fixed (Android): a GATT call that throws no longer leaves its pending
  operation behind; a descriptor read or an RSSI read answered before the call
  returned no longer waits for its timeout.
- A characteristic or descriptor handle from an earlier connection now runs
  the discovery the new connection needs, also when its UUIDs are unique;
  before, it failed with `characteristicNotFound` until the app called
  `discoverServices`.
- README reorganized for pub.dev readers; no API change.
- Added support for devices that repeat a UUID (two services, two
  characteristics of a service, or two descriptors of a characteristic) on
  Android, iOS, macOS and the web: each handle reads, writes, subscribes to and
  receives only its own attribute. New `ShieldService.instanceId`,
  `ShieldCharacteristic.instanceId` and `serviceInstanceId`, and
  `ShieldDescriptor.instanceId` (informational, `null` where the platform gives
  none). A handle from an earlier connection is resolved again by its
  position.
- Behaviour change for such devices: `onValueReceived` of a characteristic no
  longer receives the values of another characteristic with the same UUID, and
  an operation no longer lands on the first attribute with the UUID. On Windows
  and Linux, an operation on an attribute whose path repeats a UUID (its
  service, its characteristic within the service, or its descriptor within the
  characteristic) now throws `unsupported` instead; a unique path works as
  before. Windows discovery keeps one service and characteristic per UUID, so
  there only a repeated descriptor is refused.
- Platform interface (additive): `supportsAttributeInstanceIds`, the
  `readValueOf`, `writeValueOf`, `setNotifiableOf`, `readDescriptorValueOf` and
  `writeDescriptorValueOf` operations taking a `BleAttributeRef`,
  `characteristicValues` and `updateAttributeValue`, all with a default that
  keeps an existing platform working; optional `instanceId` on `BleService`,
  `BleCharacteristic` and `BleDescriptor`.
- Fixed: the native "connected" event that follows `connect()` no longer
  counts as a new connection, which could throw away a discovery running
  across it.
- Added descriptors: `ShieldDevice.discoverServices(withDescriptors: true)`
  fills `ShieldCharacteristic.descriptors` with `ShieldDescriptor`s, which
  `read` and `write` under the global GATT lock. Writing the CCCD (0x2902)
  throws `invalidArgument`: use `setNotify`.
- Added `ShieldDevice.requestMtu`, which returns the MTU in use and publishes
  it on `mtu` (on iOS and macOS `mtu` now gets a value after it), and
  `ShieldDevice.readRssi` for a connected device (`unsupported` on Windows,
  the web and Linux).
- Fixed: when a client scanning without a filter stops and every remaining
  client has one, the native scan now restarts with their filters. Before,
  it stayed unfiltered, and Android delivers nothing unfiltered with the
  screen off.

## 0.8.0

- Added pairing: `ShieldDevice.pair`, `unpair`, `isPaired` and `pairingState`,
  and `pair`, `unpair` and `isPaired` on `BleShieldClient` (a client pairs and
  unpairs only devices it owns). Apple and the web have no pairing API: `pair`
  throws `unsupported` and `isPaired` returns null.
- New `ShieldErrorCode.pairingFailed`. An exhaustive `switch` over
  `ShieldErrorCode` needs the new case.
- Android: pairing now waits for a bond the peripheral already started instead
  of failing, and a second request no longer leaves the first one unanswered.

## 0.7.1

- Fixed: when the Bluetooth adapter leaves `on`, every connected device is now
  reported `disconnected` and auto-reconnect takes over, even if the OS never
  reports that drop (seen on macOS with two devices connected).

## 0.7.0

- Added `BleShield.namedClientsWantScan`: true while a named client wants
  the native scan (its scan runs, or its start waits for the scanner, and it
  is not paused). That is when the default client's `stopScan()` and
  `startScan()` leave the native scanner alone, so an app can use it to
  decide when to call `restartScan()`.
- iOS: when restoration is granted and the app already has Bluetooth
  permission, `configureRestoration` now resolves after the first adapter
  state (at most `adapterStateTimeout`), so `restoredDevices()` called right
  after it sees the peripherals iOS restored on a relaunch. Before, they
  arrived a few milliseconds later and the list came back empty. Without the
  permission it does not wait.
- Docs: iOS state restoration covers the UIScene lifecycle (Xcode 27). Both
  the `FlutterImplicitEngineDelegate` template and a `FlutterAppDelegate`
  that registers plugins at launch restore on iOS 27.

## 0.6.0

- Behaviour changes for named clients only (an app without `BleShield.client`
  sees none): `BleShieldClient.connect` and `claim` now refuse, with
  `ShieldErrorCode.notOwner`, a device the default client connected; and
  `ShieldErrorCode.cancelled` is also thrown by a client's connect that
  `pauseGatt(abortConnect: true)` aborted.
- Added `BleShield.restartScan()`, which stops and starts the native scanner
  for every client that scans without ending any session, so an app can
  recover a scanner that stopped delivering while a named client scans. On
  Android it waits within the 5-starts-per-30-seconds budget when a named
  client scans.
- Added `ShieldError.client`: for a failed scanner start, the name of the
  client whose scan asked for it.
- A named client's `connect` and `claim` now refuse, with
  `ShieldErrorCode.notOwner`, a device the default client connected in this
  session and has not disconnected, unless the client already owns it.
- Added `BleShieldClient.pauseGatt({abortConnect})`, `resumeGatt()` and
  `isGattPaused`: while a client is paused, its operations on the global GATT
  lock wait, so the default client's go first. With `abortConnect: true`, the
  client's connect holding the lock fails with `ShieldErrorCode.cancelled`.
  Without named clients the lock is the same FIFO as before.

## 0.5.0

- `ShieldErrorCode` gained `notOwner`; an exhaustive `switch` over it needs
  the new case.
- Added `BleShield.client(name)`, which returns a `BleShieldClient`, so
  independent modules of one app can share one `BleShield`. Each client has
  its own scan (its own service filter, results and stop) over a single
  native scan that uses the union of the filters, and on Android ble_shield
  keeps restarts within 5 scanner starts per 30 seconds. `pauseScan` and
  `resumeScan` let the app give one client priority. A client owns the
  devices it connects: ownership is shared, only the last owner disconnects,
  `disconnect` of a device the client does not own throws the new
  `ShieldErrorCode.notOwner`, and `systemDevices`/`restoredDevices` return
  only the client's own devices. Ownership can be persisted across launches
  with a `DeviceOwnershipStore`. Without named clients nothing changes.
- Linux (preview) through a separate package, `ble_shield_linux`, which an
  app adds only if it targets Linux, so `ble_shield` itself still resolves no
  `bluez` or `dbus`. It is not yet published. The README's *Platforms* table
  has a Linux column, including `turnOn`.
- Added `BleShieldPlatform.supportsEnableBluetooth` (default false). A platform
  package that turns the adapter on by itself (for example Linux over BlueZ)
  sets it, and `BleShield.turnOn()` then runs on that platform instead of
  throwing `unsupported`. Android is unchanged.
- Added `package:ble_shield/platform_interface.dart` and
  `registerBleShieldPlatform`, so a separate package (for example a Linux
  implementation) can provide the native platform from its `registerWith()`.
  `ShieldError.platform` carries the name such a platform reports (e.g.
  `linux`). `package:ble_shield/testing.dart` now re-exports the same surface.
- Windows (preview): a C++/WinRT native layer, central role only, with no new
  Dart dependency. Scan failures reach `scanErrors` and the negotiated MTU
  reaches `mtu`, as on Android. It builds and its native unit tests pass in
  CI, and it passed the hardware checklist once on a real Windows machine; it
  stays a preview until more machines have run it. The first build needs
  network access to fetch CppWinRT from NuGet. `ShieldError.platform` is
  `windows` for its errors.

## 0.4.2

- Fix: a characteristic value stream (and the scan, connection, pairing and
  availability streams) kept from an earlier call stopped delivering events
  once all its listeners had cancelled; later notifications on the same
  connection were dropped without an error. The streams now stay open.

## 0.4.1

- New runtime dependency `clock` (`^1.1.1`, already in every Flutter app
  through the SDK). Scan timestamps (`ScanResult.lastSeen`) and the
  `removeIfGone` pruning read `clock.now()`; outside tests it is
  `DateTime.now()`, so behavior does not change.

## 0.4.0

- Web is now a declared platform, on Web Bluetooth through `dart:js_interop`
  (no `flutter_web_bluetooth`, no `package:web`; `flutter_web_plugins` from
  the Flutter SDK). Web has no free scan: `startScan` throws `unsupported`.
- New `BleShield.requestDevice({withServices, optionalServices,
  optionalManufacturerData})`: opens the browser's Bluetooth chooser and
  returns the picked device as a `ScanResult`. Call it from a user gesture.
  It throws `unsupported` on every other platform.
- New `ShieldErrorCode.cancelled`, thrown when the user dismisses the
  chooser. If you `switch` over `ShieldErrorCode` without a default branch,
  add the case.
- On the web, remote ids are the browser's opaque, case-sensitive tokens and
  are kept verbatim; Android and Apple ids are still lower-cased.
  `ShieldError.platform` is `web` there.

## 0.3.0

- macOS is now a declared platform (10.15+), on the same shared Darwin
  sources as iOS. Apps need `NSBluetoothAlwaysUsageDescription` and the
  `com.apple.security.device.bluetooth` entitlement. State restoration is
  iOS-only: `configureRestoration` returns false on macOS. The README has a
  feature table per platform.
- The README has a Roadmap: Windows, Web and Linux are planned, and the
  package reaches 1.0.0 when that rollout is complete.

## 0.2.3

- Documentation only: the README covers installation, runtime permissions
  (requested by the app, not by ble_shield), the constructor options and their
  defaults, GATT timeouts and capability getters, scan result fields, and the
  MTU and scan caveats per platform. No code change.

## 0.2.2

- Android: `ShieldDevice.connectionParameters` now works in minified release
  builds. The plugin ships a consumer ProGuard rule that keeps the hidden
  `onConnectionUpdated` callback, which the code shrinker used to strip.

## 0.2.1

- Diagnostics (public API contract 3.1, additive):
  `BleShield.setNativeLogLevel(ShieldLogLevel)` turns on the native layer's
  logs in any build mode (the upstream debug-only guard is gone);
  `ShieldDevice.mtuNow`/`mtu` report the ATT MTU the platform negotiated,
  requested or not (Android on every negotiation, Apple on connect);
  `ShieldDevice.connectionParametersNow`/`connectionParameters` report the
  Android connection interval, latency and supervision timeout (Android 8+).
- Native: new `onMtuChanged` callback on the Pigeon callback channel.

## 0.2.0

First published version.

- ble_shield is now a Flutter plugin with its own native layer for Android and
  iOS, derived from universal_ble 3.2.0 (see `NOTICE` and
  `third_party/UPSTREAM.md`). The dependency on universal_ble and the path
  override to its fork are gone, and so are `bluez`, `dbus` and
  `flutter_web_bluetooth` from the resolution.
- Own native identity: Android package `io.github.tganzerli.ble_shield`,
  plugin class `BleShieldPlugin`, Pigeon channels `dev.flutter.pigeon.ble_shield.*`,
  iOS module `ble_shield`, own Android request codes. ble_shield can share an
  app with universal_ble or flutter_blue_plus.
- iOS: no `CBCentralManager` is created at plugin registration. State
  restoration is opt-in only through `configureRestoration`; there is no default
  identifier and no Info.plist key.
- iOS: the adapter state always comes from a real central manager, so the
  adapter stream keeps updating after the permission prompt.
- Breaking (tests only): `BleShield(platform:)` now takes a `BleShieldPlatform`
  from `package:ble_shield/testing.dart` and is `@visibleForTesting`.
- Peripheral (GATT server) mode is not included.
- Breaking: `scanWatchdog` is off by default, and when set it only adds
  `scanFailed` to `scanErrors`: the scan keeps running. It used to end the
  session after 30 s without adverts, which killed healthy filtered scans.
- Android: a scanner failure (`ScanCallback.onScanFailed`, or a failure
  starting the scan) now ends the scan session and is reported on `scanErrors`
  as `scanFailed`, with the platform code in `nativeCode`.
- Android: one GATT client per device. `connect` reuses a pending
  auto-connect or closes the previous client before opening a new one, so
  auto-reconnects and `systemDevices` adoption no longer leave orphan clients.
- `ShieldDevice.disconnect` takes `rearm` (default `true`, unchanged). With
  `rearm: false`, auto-reconnect is not re-armed (by the drop or by the adapter
  coming back on) until the device connects again or `setAutoReconnect` is
  called; `autoReconnect` stays on for drops of the next session.
- `adapterState` no longer emits a transient `unknown` on a new engine: until
  the platform answers for the first time, the first event is held back (up to
  the new `adapterStateTimeout`, default 3 s), then the cached state is
  delivered. `adapterStateNow` is unchanged.
- Breaking: a default `disconnect()` on a device that is not connected no
  longer cancels a reconnection armed by a drop, a retry or the adapter coming
  back on, while `autoReconnect` is on: the timer and a pending OS request are
  left alone and no native disconnect is issued. Use `disconnect(rearm: false)`,
  or turn `autoReconnect` off first, to stop it. A kick is still cancelled.

## 0.1.0-dev

Initial development version (not published).

- `BleShield` central with an inert constructor: adapter state cache with
  replay, `isSupported`, and a `turnOn` that never hangs.
- Scanning: aggregated results with `removeIfGone`, a scan state kept by
  ble_shield, `scanErrors`, and a watchdog for silently dead scanners.
- `ShieldDevice`: connect with a 35 s timeout (cancelled natively on timeout),
  GATT release on failure, `connectInProgress`, and a global GATT lock that
  covers connect.
- Auto-reconnect state machine (kick, drop, retry, adapter-on), whose failures
  are reported on `reconnectEvents` and never thrown.
- GATT: per-connection discovery, read, write (with response by default),
  `setNotify` choosing notify or indicate, and per-characteristic values.
- iOS restoration opt-in (`configureRestoration`), restored ids kept by an
  injectable store, and `systemDevices` with Dart-side filtering on Android.
- A single `ShieldError` type with typed codes.
