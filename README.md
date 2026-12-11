# ble_shield

[![pub package](https://img.shields.io/pub/v/ble_shield.svg)](https://pub.dev/packages/ble_shield)
[![pub points](https://img.shields.io/pub/points/ble_shield)](https://pub.dev/packages/ble_shield/score)
[![license: BSD-3-Clause](https://img.shields.io/badge/license-BSD--3--Clause-blue.svg)](LICENSE)
![platforms](https://img.shields.io/badge/platforms-Android%20%7C%20iOS%20%7C%20macOS%20%7C%20Windows%20%7C%20Web-informational)

**Bluetooth Low Energy for Flutter apps that have to keep working: for hours, in
the background, through drops and adapter resets.**

Most BLE plugins hand you the radio and leave the hard parts to you: the scan
that silently stops, the `connect` that never returns, two writes that collide,
the reconnection loop that throws into your zone. ble_shield is a BLE central
that takes care of those parts, so your app code stays short and your devices
stay connected.

```dart
final ble = BleShield();
final device = ble.device('AA:BB:CC:DD:EE:FF');

await device.connect();          // bounded by a timeout, cleaned up on failure
device.setAutoReconnect(true);   // comes back by itself after every drop
```

## Why ble_shield

| What usually goes wrong | What ble_shield does |
|---|---|
| A listener that subscribes late misses the adapter or connection state. | State is cached in Dart and replayed to every subscriber. |
| The scan stops delivering and nobody notices. | Native scanner failures are reported on `scanErrors`, an optional watchdog warns when nothing arrives, and `restartScan()` recovers it. |
| The scan list grows forever, one event per advertisement. | One entry per device, re-emitted as a list, with `removeIfGone` to drop devices that went away. |
| `connect` hangs, or a failed attempt leaves a GATT client behind. | `connect` has a timeout (35 s by default) that cancels the native attempt and releases the GATT client on any failure. |
| Two operations hit the radio at the same time. | Every GATT operation of every device, `connect` included, runs under one lock. |
| Reconnection logic is hand-written and throws at random. | A managed auto-reconnect that re-arms after every drop and reports on `reconnectEvents`, never into your zone. |
| Every platform fails with a different exception. | One `ShieldError` with typed codes. No raw plugin exception escapes. |

And also: one GATT client per device on Android, even across reconnections;
discovery that is real on every new connection and cached within it; pairing;
descriptors; MTU and RSSI; several independent modules sharing one radio; and
opt-in iOS state restoration.

**It plays well with others.** ble_shield ships its own native layer, with its
own Android package, classes, Pigeon channels and iOS module, and depends on no
other BLE package (no `bluez`, `dbus`, `flutter_web_bluetooth` or
`package:web`). It can live in the same app as `flutter_blue_plus` or
`universal_ble`.

## Platforms

| Android | iOS | macOS | Windows | Web | Linux |
|:---:|:---:|:---:|:---:|:---:|:---:|
| API 21+ | 13.1+ | 10.15+ | 10+ (preview) | Web Bluetooth browsers | preview, separate package |

The full feature matrix is in [Platform support](#platform-support).

## Contents

- [Getting started](#getting-started): install, permissions, your first device
- Guides: [Scanning](#scanning) ·
  [Connecting and talking to a device](#connecting-and-talking-to-a-device) ·
  [Staying connected](#staying-connected) · [Handling errors](#handling-errors) ·
  [Pairing](#pairing) · [Several modules in one app](#several-modules-in-one-app) ·
  [iOS state restoration](#ios-state-restoration) · [Android notes](#android-notes) ·
  [Diagnostics](#diagnostics) · [Testing your app](#testing-your-app)
- [API reference](#api-reference)
- [Platform support](#platform-support) · [Roadmap](#roadmap) ·
  [Implementing a platform](#implementing-a-platform-in-another-package)
- [Third-party code](#third-party-code) · [License](#license)

---

## Getting started

### 1. Install

```sh
flutter pub add ble_shield
```

### 2. Declare and request permissions

ble_shield does **not** request runtime permissions and has no API for them.
Declare what each platform needs, then request the permissions in your app (for
example with `permission_handler`) before scanning or connecting.

**Android** (`AndroidManifest.xml`): `BLUETOOTH_SCAN` and `BLUETOOTH_CONNECT`
on API 31+, and `ACCESS_FINE_LOCATION` for scanning on API 30 and below.

```xml
<uses-permission android:name="android.permission.BLUETOOTH_SCAN"
    android:usesPermissionFlags="neverForLocation" />
<uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION"
    android:maxSdkVersion="30" />
```

**iOS** (`Info.plist`): `NSBluetoothAlwaysUsageDescription`. The system prompt
appears on the first central call, not in the `BleShield()` constructor.

**macOS**: `NSBluetoothAlwaysUsageDescription` in `Info.plist`, and the
Bluetooth entitlement in both `DebugProfile.entitlements` and
`Release.entitlements`. Without it, the App Sandbox blocks Bluetooth.

```xml
<key>com.apple.security.device.bluetooth</key>
<true/>
```

**Windows**: nothing to declare. Windows 10 or later with a Bluetooth LE
adapter. The first build needs network access: it downloads `nuget.exe` (if it
is not on `PATH`) and the `Microsoft.Windows.CppWinRT` package.

**Web**: nothing to declare. Web Bluetooth needs a secure context (HTTPS, or
`localhost`, which `flutter run -d chrome` uses) and a browser that ships it:
Chromium-based browsers (Chrome, Edge, Opera) on desktop and Android. Safari and
Firefox do not.

**Linux** (`ble_shield_linux`): nothing to declare in the app. The machine needs
BlueZ (`bluetoothd`) running and a Bluetooth LE adapter.

### 3. Find, connect and listen

```dart
import 'package:ble_shield/ble_shield.dart';

// One instance per Flutter engine. The constructor makes no plugin call,
// so it is safe in an eager dependency injector.
final ble = BleShield();

// 1. Watch the adapter. Every subscriber gets the current state first.
ble.adapterState.listen((state) => print('adapter: $state'));

// 2. Scan. scanResults is one entry per device, re-emitted as a list.
ble.scanResults.listen((devices) => print('${devices.length} devices'));
ble.scanErrors.listen((e) => print('scan problem: $e')); // restart if needed
await ble.startScan(
  withServices: ['180d'], // heart rate
  removeIfGone: const Duration(seconds: 10),
);

// 3. Connect. Times out after 35 s and cleans up on failure.
final device = ble.device('AA:BB:CC:DD:EE:FF');
await device.connect();

// 4. Discover and subscribe.
final services = await device.discoverServices();
final heartRate = services
    .expand((s) => s.characteristics)
    .firstWhere((c) => c.canNotify);
heartRate.onValueReceived.listen((bytes) => print('hr: $bytes'));
await heartRate.setNotify(true);

// 5. Stay connected: re-armed 3 s after every drop.
device.setAutoReconnect(true);
device.reconnectEvents.listen(print);
```

On the **web** there is no free scan: the user picks the device in the
browser's chooser, opened from a user gesture.

```dart
onPressed: () async {
  final picked = await ble.requestDevice(withServices: ['180d']);
  await ble.device(picked.remoteId).connect();
}
```

List in `requestDevice` every service you will use: the page may only use the
services it listed there.

`example/` holds a complete app.

---

## Guides

### Scanning

```dart
await ble.startScan(
  withServices: ['180d'],
  mode: ScanMode.balanced, // Android only; lowPower by default
  removeIfGone: const Duration(seconds: 10),
);
```

- `scanResults` emits the **whole list**, one `ScanResult` per device, on every
  advertisement. On iOS one discovery may arrive as two emissions a fraction of
  a millisecond apart (the advertisement and its scan response), so work you
  start on each emission should be idempotent.
- `isScanning` is a state ble_shield keeps itself, not a native flag.
- `scanErrors` reports start failures, native scanner failures (Android
  `onScanFailed`, the Windows watcher stopping with an error; both end the
  scan) and the adapter turning off mid-scan.
- `scanWatchdog: Duration(...)` in the constructor adds a warning on
  `scanErrors` when no advertisement arrives in that window. It never ends the
  scan.
- `restartScan()` stops and starts the native scanner, keeping the sessions and
  results: use it when a scanner stopped delivering without reporting a failure.
- `stopScan()` is idempotent and never throws.
- `systemDevices(withServices: [...])` lists devices already connected at the
  OS level; call `connect()` on them to attach this engine's GATT client.

### Connecting and talking to a device

`ble.device(id)` returns the same `ShieldDevice` for an id until you dispose
it. Ids are accepted in any case, except on the web, where they are
case-sensitive tokens: keep them as they come.

```dart
await device.connect(timeout: const Duration(seconds: 20));
device.connectionState.listen(print); // replays the current state

final services = await device.discoverServices();
final c = services.expand((s) => s.characteristics).first;

if (c.canRead) print(await c.read());
if (c.canWrite) await c.write([0x01], withoutResponse: true);
```

- A second `connect` while one runs throws `connectInProgress`; nothing is
  queued.
- `discoverServices()` runs a real discovery on the first call of each
  connection and returns the cache until the connection ends.
- `read`, `write` and discovery are bounded by `gattTimeout` (10 s) unless you
  pass `timeout`; `setNotify` by 15 s.
- `setNotify(true)` picks notify or indicate for you. `onValueReceived` only
  carries values of this device and characteristic.
- **Descriptors** are opt-in, because they cost one more exchange per
  characteristic on iOS and macOS:
  `discoverServices(withDescriptors: true)` fills each characteristic's
  `descriptors`, which `read` and `write` under the same lock. Writing the
  Client Characteristic Configuration descriptor (0x2902) throws
  `invalidArgument`: subscribe with `setNotify`.
- A write longer than 512 bytes, the longest value an attribute holds, throws
  `invalidArgument` before it reaches the device.
- A handle kept from an earlier connection still works after a reconnection:
  its next operation runs the discovery the new connection needs.
- **MTU and RSSI**: `requestMtu(247)` returns the MTU in use (Android
  negotiates; the other platforms return the current one), and `readRssi()`
  returns the signal of the current connection in dBm.
- A device may repeat a UUID (two services, two characteristics or two
  descriptors). Each handle stays its own attribute, see
  [Attributes that share a UUID](#attributes-that-share-a-uuid).

### Staying connected

```dart
device.setAutoReconnect(true); // delay: 3 s by default
device.reconnectEvents.listen((e) => print('${e.outcome} ${e.origin}'));
```

`setAutoReconnect(true)` on a disconnected device, even one that never
connected, arms an attempt after `delay`. Each drop arms another, and so does
the adapter coming back on. A failed attempt is reported as `failed` and
re-armed. When the delay ends, the attempt is skipped if, meanwhile, the device
connected, `disconnect` was called, the device was disposed, auto-reconnect was
turned off or the adapter is not `on`.

When the adapter leaves `on` (`unknown` aside), every connected device is reported
`disconnected`, even if the OS never reports the drop, and reconnection takes
over. A GATT operation already running on such a device may still wait for
`gattTimeout`.

The attempt is a pending OS request with no timeout:

- **Android:** a native `autoConnect` request. It survives the screen being off
  while a foreground service runs, and does not hold the GATT lock while
  pending.
- **Apple:** a plain CoreBluetooth connect, which never expires on its own,
  issued again after each drop. ble_shield does not use `autoConnect` there, because on iOS 17+ it hides drops from the
  app.

**Disconnecting.** `disconnect()` with auto-reconnect on re-arms through the
drop it causes. Pick what you mean:

| You want | Call |
|---|---|
| Disconnect for good | `setAutoReconnect(false)`, then `disconnect()` |
| End this session, keep reconnecting after future drops | `disconnect(rearm: false)` |
| Clean up after the link was lost, and let it reconnect | `disconnect()` |

With `rearm: false`, nothing arms reconnection (not the drop, not the adapter
coming back on) until the device connects again by any path (`connect`, a
pending attempt, `systemDevices`) or `setAutoReconnect` is called.
`autoReconnect` stays `true`, so a drop in the next session re-arms as usual.
There is no timer: when to connect again is up to the app.

A `disconnect()` on a device that already dropped leaves the reconnection of
that drop alone: with the default `rearm: true`, auto-reconnect on, the device
not connected and no `connect` in flight, an attempt armed by a drop, a retry
or the adapter coming back on is not cancelled, and no native disconnect is
issued. A typical case is a session that fails because the link was lost,
followed by the app's own cleanup `disconnect()`. To stop that reconnection,
pass `rearm: false` or turn auto-reconnect off first. A kick
(`setAutoReconnect(true)` on a device that never dropped) is still cancelled.

### Handling errors

Every failure is a `ShieldError(code, message, platform, nativeCode, client)`:

```dart
try {
  await device.connect();
} on ShieldError catch (e) {
  switch (e.code) {
    case ShieldErrorCode.connectTimeout:
      // the native attempt was cancelled; try again later
      break;
    case ShieldErrorCode.adapterOff:
      // ask the user to turn Bluetooth on
      break;
    default:
      // keep a default branch: codes are added in minor versions
      print(e);
  }
}
```

| Code | When |
|---|---|
| `adapterOff` | The adapter is off or became unavailable mid-operation, or `turnOn()` was declined. |
| `notConnected`, `deviceNotFound` | The operation needs a connected device, or the OS does not know the device. |
| `connectInProgress`, `connectTimeout`, `connectFailed` | A connect is already running, timed out, or failed. |
| `scanAlreadyStarted`, `scanFailed` | A scan is already running; the scan failed to start, the native scanner failed, or the `scanWatchdog` heard nothing. |
| `characteristicNotFound` | The service or characteristic is not on the device. |
| `operationTimeout`, `gattFailed` | A GATT operation timed out, or failed. |
| `unsupported` | The platform does not have this feature. |
| `unauthorized` | Bluetooth permission is missing (on the web, also a chooser opened without a user gesture). |
| `invalidArgument` | For example a malformed UUID, a write to the 0x2902 descriptor, or a value over 512 bytes. |
| `cancelled` | The user dismissed the browser's chooser, `pauseGatt(abortConnect: true)` aborted a client's connect, or a paused client's `disconnect`/`dispose` left a held device with no owner and its held operations were dropped. |
| `notOwner` | A client disconnected, paired or unpaired a device it does not own, or tried to take a device the default client connected. |
| `pairingFailed` | Pairing failed or was declined. |
| `unknown` | Anything else. |

`platform` is `android`, `apple`, `windows`, `web`, or the name a registered
platform reports (such as `linux`). `client` names the named client whose
operation failed, when there is one. Asynchronous failures go
to `scanErrors` and `reconnectEvents`; nothing goes to the zone.

### Pairing

```dart
if (await device.isPaired() == false) {
  await device.pair(); // app in the foreground: the system may ask the user
}
```

| Member | Android, Windows, Linux | iOS, macOS, Web |
|---|---|---|
| `pair({timeout})` | Pairs; throws `pairingFailed` when it fails or is declined, `operationTimeout` after `timeout` (60 s). | Throws `unsupported`; the system pairs when an encrypted characteristic is accessed. |
| `isPaired()` | `true` or `false`. | `null`. |
| `unpair()` | Removes the pairing, if any. Android does it asynchronously, reports no failure and may drop the connection. | iOS 18+: removes AccessorySetupKit accessories only (`deviceNotFound` for another device). Older iOS, macOS and Web: throws `unsupported`. |
| `pairingState` | Changes while listening (Windows: only those made by `pair` and `unpair`). | Emits nothing. |

Pairing does not take the GATT lock.

### Several modules in one app

When independent parts of one app need BLE, give each its own **client** of
the same `BleShield` instead of creating several instances: the native
callbacks are shared, so there is one instance per engine.

```dart
final heartRate = ble.client('heart_rate');
await heartRate.startScan(withServices: ['180d']);
heartRate.scanResults.listen(show);         // only its own matches
final strap = await heartRate.connect(id);  // heartRate now owns it
await heartRate.disconnect(id);             // the last owner disconnects
```

- **One native scan.** ble_shield scans once with the union of every client's
  filter and gives each client only its own matches. A client's stop ends only
  its own scan.
- **Shared ownership.** A device stays connected until its last owner
  disconnects. Ownership survives link losses, and a `DeviceOwnershipStore`
  passed to `BleShield(ownershipStore: ...)` keeps it across launches.
- **Priorities.** Every GATT operation runs under one lock. To give the default
  client the radio (for example during a firmware update), pause the others:

  ```dart
  await heartRate.pauseGatt(abortConnect: true);
  // ... the default client's operations no longer wait for heartRate ...
  await heartRate.resumeGatt();
  ```

  `pauseScan()` and `resumeScan()` do the same for the scan.

The rest of the `BleShield` API is the default client, unchanged. The full
rules are in the [`BleShieldClient` reference](#bleshieldclient).

### iOS state restoration

iOS can relaunch your app in the background when a connected peripheral sends
data. ble_shield supports it **opt-in only**: nothing restores until one engine
claims an identifier (in an app with a UI engine and a background engine,
typically the background one).

1. Add the background mode to `ios/Runner/Info.plist`:

   ```xml
   <key>UIBackgroundModes</key>
   <array>
     <string>bluetooth-central</string>
   </array>
   ```

2. Claim restoration from `main()`, before `runApp` and **before any other
   ble_shield call** on that engine. iOS relaunches a restoring app in the
   background without a scene (the UIScene lifecycle is required by Xcode 27),
   so this code must not live in a screen:

   ```dart
   Future<void> main() async {
     WidgetsFlutterBinding.ensureInitialized();
     final ble = BleShield(restoredIdStore: MyStore());
     await ble.configureRestoration('com.example.app.central');
     for (final d in await ble.restoredDevices()) {
       d.setAutoReconnect(true); // restored but already dropped → reconnect
     }
     runApp(MyApp(ble: ble));
   }
   ```

3. Keep the restored ids across launches if you need them: the default
   `InMemoryRestoredIdStore` lives only as long as the process. ble_shield ships
   no storage plugin; implement `RestoredIdStore` over your own storage.

`configureRestoration` installs ble_shield's connection listener first and
then creates the central manager, so a peripheral restored during creation is
not lost. It returns `false` when restoration was not granted:
another live engine owns the identifier, the central manager already existed,
or the background mode is missing. It always returns `false` off iOS. When
restoration is granted and the app already has Bluetooth permission, it
resolves after the first adapter state (at most `adapterStateTimeout`): iOS
hands over the restored peripherals just before that state, so
`restoredDevices()` right after it sees them. Without the
permission it does not wait, so a first launch is not held behind the prompt.

**App delegate.** Two designs run `main()` on that relaunch, both checked on
iOS 27.2.1 by killing the app and letting a peripheral notification relaunch
it. The first is the `FlutterImplicitEngineDelegate` template that
`flutter create` generates (and `example/` uses); it needs no change. The second
registers plugins at launch, on the engine `FlutterAppDelegate` creates:

```swift
@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
```

The example app claims restoration from a button, to show the call; it does not
restore on a relaunch.

### Android notes

- `autoConnect` reconnection requests are only as durable as the process. Run a
  foreground service if they must survive the app going to the background.
- `turnOn()` needs a foreground Activity. In background engines, construct the
  instance with `canTurnOn: false` to get an immediate `unsupported` error
  instead of a timeout.
- `closeGattOnDetach` (default `true`) closes this engine's GATT clients when
  the engine detaches.
- `systemDevices` filters by service in Dart, using the services ble_shield has
  seen advertised or discovered, because the native layer would otherwise
  connect to every device to discover them. Devices whose services are unknown
  are kept.
- Minified release builds need no ProGuard rule from the app: the plugin ships
  its own consumer rules.

### Diagnostics

For a slow or unstable link, see what the link negotiated and turn on the
native layer's own logs, in any build mode:

```dart
await ble.setNativeLogLevel(ShieldLogLevel.debug); // default: none

device.mtu.listen((mtu) => log('mtu=$mtu'));
device.connectionParameters.listen((p) => log('params=$p'));
```

- `setNativeLogLevel` is process-wide. Native logs go to logcat (tag
  `BleShieldNative`) on Android and to stdout on Apple; the Dart half of the
  native layer logs through `dart:developer` (`BleShieldNative:*`). No log
  reaches a Dart stream. `debug`
  shows each MTU and connection-parameter change; `verbose` adds a line per
  notification, so do not leave it on in production. It makes no other native
  call and does not create the iOS central.
- `mtuNow` / `mtu`: the ATT MTU the platform reported, `null` until it reports
  one and again after a disconnection. Android reports every negotiation,
  including the one Android 14+ makes on its own after connecting. Apple
  reports it on connect, where it may still be the default 23, and again when
  a later GATT callback finds it changed; on an iPhone it was the negotiated
  value by the end of the service discovery. `null` means "unknown", not 23: a link
  the OS already had may keep an MTU that was never reported, and on Android an
  MTU exchange started by the peripheral may also go unreported. ble_shield
  does not request an MTU itself.
- `connectionParametersNow` / `connectionParameters`: interval, latency and
  supervision timeout, when the Android controller reports them (Android 8+,
  on each update), in debug and in minified release builds alike. Always `null` on Apple and older Android.

### Testing your app

`BleShield(platform: ...)` takes a fake native platform, built on the types
exported by `package:ble_shield/testing.dart`. Extend `BleShieldPlatform` with
the behaviour your test needs, and your app's BLE code runs without a radio.
This is how ble_shield tests itself (`test/support/fake_platform.dart` in the
repository is a complete example).

---

## API reference

### Configuration

All options are constructor parameters of `BleShield`:

| Option | Default | Meaning |
|---|---|---|
| `canTurnOn` | `true` | `false` makes `turnOn()` fail at once with `unsupported` (for background engines). |
| `turnOnTimeout` | 30 s | Bound for `turnOn()`. |
| `scanWatchdog` | `null` (off) | Warns on `scanErrors` when no advertisement arrives within this window. It never ends the scan. |
| `closeGattOnDetach` | `true` | Closes this engine's GATT clients when the engine detaches (Android). |
| `releaseTimeout` | 5 s | Bound for the internal disconnect that cancels a failed or timed-out connect. |
| `pendingConnectWindow` | 1 day | Dart-side bound for a reconnection request. When it passes, ble_shield stops waiting; the OS request stays pending. |
| `gattTimeout` | 10 s | Default bound for discovery, read and write. |
| `adapterStateTimeout` | 3 s | How long a new `adapterState` subscriber waits for the platform's first answer. |
| `restoredIdStore` | in memory | Storage for iOS restored ids, see [iOS state restoration](#ios-state-restoration). |
| `ownershipStore` | in memory | Storage for named clients' device ownership, see [Several modules in one app](#several-modules-in-one-app). |

### BleShield

| Member | Behaviour |
|---|---|
| `BleShield({...})` | Makes no plugin call. Safe in eager dependency injectors. |
| `adapterStateNow`, `adapterState` | Cached `AdapterState` (`unknown`, `resetting`, `unsupported`, `unauthorized`, `off`, `on`); the stream replays the current value. On a new engine its first event waits for the platform's first answer (up to `adapterStateTimeout`), so it never starts with a transient `unknown`. |
| `isSupported({wait})` | False only when the platform reports no BLE. |
| `turnOn()` | Android with an Activity, or a platform package that turns the adapter on by itself (`supportsEnableBluetooth`). Throws `unsupported` elsewhere or with `canTurnOn: false`, `adapterOff` when declined, `operationTimeout` after `turnOnTimeout`. Never hangs. |
| `startScan({withServices, mode, removeIfGone})` | Throws `unsupported` on the web (use `requestDevice`) and `scanAlreadyStarted` during a scan. Start failures are thrown and also emitted on `scanErrors`, and the native scan is stopped. `mode` (`lowPower` by default, `balanced`, `lowLatency`) applies to Android only. |
| `stopScan()` | Idempotent and never throws. Without a named client scanning it is always sent to the native scanner, even when ble_shield believes it is already stopped; while one scans, only the default client's scan stops. |
| `restartScan()` | Stops and starts the native scanner for every client that scans, keeping their sessions and results. Does nothing when none scans. |
| `namedClientsWantScan` | True while a named client's scan runs or its start waits for the native scanner, and it is not paused. While true, the default client's `stopScan()` and `startScan()` leave the native scanner alone. |
| `requestDevice({withServices, optionalServices, optionalManufacturerData})` | Web only: opens the browser's Bluetooth chooser and returns the picked device as a `ScanResult` (`rssi` -127). Call it from a user gesture and list every service you will use (`withServices` also filters the chooser). Throws `cancelled` when the user dismisses the chooser, `unauthorized` without a user gesture, `deviceNotFound`, and `unsupported` on other platforms, in browsers without Web Bluetooth and outside a secure context. Does not touch the scan. |
| `isScanningNow`, `isScanning` | Scan state kept by ble_shield, not a native flag. |
| `scanResults` | Aggregated `List<ScanResult>`, re-emitted on every advertisement. |
| `scanErrors` | Start failures, native scanner failures (both also end the scan), adapter turning off mid-scan, and the opt-in `scanWatchdog` warning. |
| `systemDevices({required withServices})` | Devices connected at OS level. Call `connect()` on them to attach this engine's GATT client. |
| `device(remoteId)` | Same `ShieldDevice` per id until it is disposed. Case-insensitive on Android, Windows, Linux and Apple; verbatim on the web. |
| `client(name)`, `clients` | Named clients, see [`BleShieldClient`](#bleshieldclient). |
| `configureRestoration(id)` | See [iOS state restoration](#ios-state-restoration). |
| `restoredIds`, `restoredDevices()`, `forgetRestoredId(id)` | Peripherals the OS reported connected without a connect from ble_shield. |
| `setNativeLogLevel(level)` | See [Diagnostics](#diagnostics). |
| `dispose()` | Stops listening. GATT operations (reads, writes, notification changes, discoveries, descriptor, MTU and RSSI calls) still waiting for the lock, held or not, fail as disposed (`invalidArgument`) and never reach a device; the one running finishes. A disconnect already queued still runs. |

### BleShieldClient

| Member | Behaviour |
|---|---|
| `shield.client(name)`, `shield.clients` | The same client per name until its `dispose()`. The rest of the `BleShield` API is the default client, unchanged. |
| `startScan`, `stopScan`, `scanResults`, `isScanning`, `scanErrors` | The client's own scan. ble_shield runs one native scan with the union of every client's filter and filters each client's results; a stop ends only that client's scan. A client without a filter makes the native scan unfiltered; when it stops and every remaining client has a filter, the native scan restarts with them (Android delivers nothing unfiltered with the screen off). On Android a client's `startScan` may wait (up to about 32 s) so that the scanner never starts more than 5 times in 30 s. A native scanner failure ends every client's scan. |
| `pauseScan()`, `resumeScan()` | Take the client out of the native scan and back, keeping its session: the hook for an app's priority policy. |
| `connect(id)`, `disconnect(id)` | The client becomes an owner. Ownership is shared: a second client's `connect` makes no native call, and the link stays until the last owner disconnects. `disconnect` of a device the client does not own throws `notOwner`. |
| `claim(id)`, `owns(id)`, `ownedIds` | Adopt a restored or system device without connecting; query ownership. |
| `connect(id)`, `claim(id)` on a default-client device | Refused with `notOwner` while the default client holds the device: it connected it with `ShieldDevice.connect` in this session and has not disconnected it. A drop keeps the device the default client's while its auto-reconnect is on. A client that already owned the device keeps it. |
| `pauseGatt({abortConnect})`, `resumeGatt()`, `isGattPaused` | Hold the client's operations on the global GATT lock so the default client has the radio to itself. See below. |
| `systemDevices`, `restoredDevices` | Only the client's own devices. A restored device no client owns is returned by `shield.restoredDevices()` only. |
| `pair(id)`, `unpair(id)`, `isPaired(id)` | See [Pairing](#pairing). `pair` and `unpair` of a device the client does not own throw `notOwner`. |
| `dispose()` | Resumes the client's GATT, ends the scan, gives up ownership and disconnects the devices the client was the last owner of. |

`ShieldDevice` objects are shared between clients: disconnect through the
client to keep the ownership checks. A failed scanner start carries, in
`ShieldError.client`, the name of the client whose scan asked for it (null for
the default client).

While a client's GATT is paused, its `connect` waits, and so do the reads,
writes, notification changes, discoveries and auto-reconnect attempts of a
device whose owners are all paused named clients and that the default client
has not connected. A device the default client also has is never held. Held
operations keep their place and run after `resumeGatt()`; the wait does not
count toward their timeout. The operation holding the lock finishes, and
disconnections are never held. With `abortConnect: true`, the client's
`connect` that holds the lock is aborted (it fails with `cancelled`,
`ShieldError.client` naming the client, and the client does not become an
owner); connect again after resuming. The default client operating a device
held this way waits too. A held `connect` still counts as running for its
device: the default client's `connect` of it throws `connectInProgress`, and
`disconnect` fails it at once. When a paused client's `disconnect` or
`dispose` leaves a held device with no owner, its held GATT operations fail
with `cancelled` (`ShieldError.client` naming the client) and never reach the
device; a device left to other paused owners stays held. A held auto-reconnect
attempt is not failed: a `disconnect` with the default `rearm` of a device that
dropped lets the attempt of that link loss run, as `ShieldDevice.disconnect`
does (use `rearm: false` to stop it). `dispose` ends the
pause only after giving up the ownerships. Pairing does not take the GATT lock
and `pauseGatt` does not hold it.

### ShieldDevice

| Member | Behaviour |
|---|---|
| `isConnected`, `connectionState` | Synchronous and coherent; the stream replays the current state. |
| `connect({timeout = 35 s})` | Throws `connectInProgress` if one is already running (nothing is queued), and `connectTimeout` after the timeout (the native attempt is cancelled). Any failure releases the GATT client. Runs under the global GATT lock. |
| `disconnect({timeout = 35 s, rearm = true})` | Cancels an armed reconnection first, except, by default, one armed by a link loss on a device that is already disconnected. Cancels an in-flight `connect` at once. `rearm: false` ends the session without re-arming auto-reconnect until the next connection. See [Staying connected](#staying-connected). |
| `setAutoReconnect(enabled, {delay = 3 s})`, `autoReconnect` | See [Staying connected](#staying-connected). |
| `reconnectEvents` | `ReconnectEvent(outcome: fired/skipped/failed, origin, reason)`. |
| `discoverServices({timeout, withDescriptors = false})` | Real discovery on the first call of each connection, cached until it ends. `timeout` defaults to `gattTimeout`. With `withDescriptors`, each characteristic's `descriptors` is filled. Asking for descriptors after a discovery without them runs one more discovery. |
| `requestMtu(desired, {timeout})` | Asks for an ATT MTU (23 to 517) and returns the one in use, also published on `mtu`. Android negotiates; iOS, macOS, Windows and Linux return the current MTU. Runs under the global GATT lock. |
| `readRssi({timeout})` | RSSI of the current connection, in dBm. Runs under the global GATT lock. |
| `isPaired()`, `pair()`, `unpair()`, `pairingState` | See [Pairing](#pairing). |
| `mtuNow`, `mtu`; `connectionParametersNow`, `connectionParameters` | See [Diagnostics](#diagnostics). |
| `dispose()` | Cancels an armed attempt and releases a pending OS request. It does not disconnect. The device's GATT operations (reads, writes, notification changes, discoveries, descriptor, MTU and RSSI calls) still waiting for the lock fail as disposed (`invalidArgument`) and never reach it; the one running finishes. A disconnect already queued still runs. |

### ShieldCharacteristic and ShieldDescriptor

`ShieldCharacteristic` has:

- properties: `canRead`, `canWrite` (`canWriteWithResponse` or
  `canWriteWithoutResponse`), `canNotify` (`supportsNotify` or
  `supportsIndicate`) and `isNotifying`;
- `read({timeout})` and `write(value, {withoutResponse = false, timeout})`, both
  bounded by `gattTimeout` unless `timeout` is given; `write` takes at most 512
  bytes (`invalidArgument` above);
- `setNotify(enabled, {timeout = 15 s})`, which picks notify or indicate;
- `onValueReceived`, for this device and characteristic only;
- `descriptors`, filled by `discoverServices(withDescriptors: true)`.

`ShieldDescriptor` has `uuid`, `characteristicUuid`, `serviceUuid`,
`read({timeout})` and `write(value, {timeout})`, under the same lock and
timeout as a characteristic. Writing the Client Characteristic Configuration
descriptor (0x2902) throws `invalidArgument`: subscribe with `setNotify`,
which keeps `isNotifying` right. A descriptor `write` also takes at most 512
bytes.

A characteristic or descriptor handle from an earlier connection works after a
reconnection: when the new connection has not discovered its services yet, the
handle's next operation runs that discovery first (with descriptors, for a
descriptor handle), then addresses the same attribute.

### Attributes that share a UUID

A device may repeat a UUID: two services, two characteristics of a service, or
two descriptors of a characteristic. Each handle stays its own attribute:
`read`, `write`, `setNotify`, `isNotifying` and `onValueReceived` of one never
reach or receive from the other. `ShieldService.instanceId`,
`ShieldCharacteristic.instanceId` (and `serviceInstanceId`) and
`ShieldDescriptor.instanceId` expose the id the platform gave each attribute in
the current connection; they are informational, `null` where the platform gives
none, and may change between connections. A handle from an earlier connection
keeps its position among the attributes that share its UUIDs and is resolved
again on the next operation.

Windows and Linux cannot tell such attributes apart: there, an operation on an
attribute whose path repeats (its service UUID, its characteristic UUID within
the service, or its descriptor UUID within the characteristic) throws
`unsupported`, and attributes with a unique path work as before. Windows
discovery also keeps only one service or characteristic per UUID, so there only
a repeated descriptor is refused; a repeated service or characteristic stays
hidden.

### ScanResult

| Field | Content |
|---|---|
| `remoteId` | Lower-case id: MAC address on Android, Windows and Linux, CoreBluetooth UUID on Apple. |
| `name` | Name reported for the advertisement, empty if none. |
| `rssi` | Signal strength; -127 when the platform reported none. |
| `connectable` | `true` unless the platform said otherwise. |
| `manufacturerData` | Company id → payload, without the two company id bytes. |
| `serviceUuids`, `serviceData` | Advertised services and their data, canonical UUIDs. |
| `lastSeen` | When the scanner last saw the device. |

### UUIDs and ids

UUIDs are accepted as 16, 32 or 128 bits and emitted as canonical 128-bit
lower-case strings; `canonicalUuid(uuid)` gives the same form for your own
constants. Remote ids are emitted in lower case on Android, Windows and Linux
(MAC) and Apple (CoreBluetooth UUID), and accepted in any case. On the web they
are the browser's opaque, case-sensitive tokens, emitted and matched verbatim:
keep them as they come.

---

## Platform support

| | Android | iOS | macOS | Windows | Web | Linux (`ble_shield_linux`) |
|---|---|---|---|---|---|---|
| Scan (`startScan`) | ✓ | ✓ | ✓ | ✓ | — (`requestDevice`) | ✓ |
| Browser chooser (`requestDevice`) | — | — | — | — | ✓ | — |
| Connect, GATT, notifications | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Descriptors | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Attributes that share a UUID | ✓ | ✓ | ✓ | — | ✓ | — |
| `systemDevices` | ✓ | ✓ | ✓ | ✓ | — | ✓ |
| `mtu` | ✓ | ✓ | ✓ | ✓ | — | ✓ |
| `requestMtu` | negotiates | current | current | current | — | current |
| `readRssi` | ✓ | ✓ | ✓ | — | — | — |
| Pairing (`pair`) | ✓ | — | — | ✓ | — | ✓ |
| `connectionParameters` | 8.0+ | — | — | — | — | — |
| `turnOn` | ✓ | — | — | — | — | ✓ |
| State restoration | — | ✓ (opt-in) | — | — | — | — |

Where a feature is missing, `turnOn`, `startScan` (web), `requestDevice`
(outside the web), `systemDevices` (web), `requestMtu` (web), `readRssi`
(Windows, web, Linux) and an operation on an attribute whose path repeats a
UUID (Windows, Linux) throw `ShieldErrorCode.unsupported`;
`configureRestoration` returns `false`, and `mtu` and `connectionParameters`
stay `null`. Both CocoaPods and Swift Package Manager builds are supported;
iOS and macOS share the Darwin sources.

**Windows** (C++/WinRT) is a preview: the plugin builds and its native unit tests pass in
CI on every change, and it passed the full hardware checklist once on a real
Windows machine. It stays a preview until more devices and machines have run
it.

**Linux** comes from a separate package, `ble_shield_linux` (BlueZ over
D-Bus), which an app adds next to `ble_shield` only if it targets Linux, so
other apps never resolve `bluez` or `dbus`. `turnOn()` powers the adapter
through BlueZ; when polkit or rfkill refuse it, it throws `adapterOff`. It is a
preview: its tests run against an in-memory BlueZ and its example builds in
CI, but it has not yet been validated on hardware nor published on pub.dev.

## Roadmap

ble_shield is growing toward every platform its native layer can reach. A
platform is declared only once the example app builds and runs on it, and none
may add a dependency that clashes with common Linux or web packages (`bluez`,
`dbus`, `flutter_web_bluetooth`).

| Platform | Status |
|---|---|
| Android | Available since 0.2.0 |
| iOS | Available since 0.2.0 |
| macOS | Available since 0.3.0 |
| Web | Available since 0.4.0, on Web Bluetooth through `dart:js_interop` |
| Windows | Preview since 0.5.0, C++/WinRT, no new Dart dependency |
| Linux | Preview, unreleased: the optional `ble_shield_linux` package; hardware validation and pub.dev release pending |

When this rollout is complete, ble_shield moves to **1.0.0**. No dates are
promised.

### Implementing a platform in another package

A platform ble_shield does not ship (such as Linux) can live in its own
package, which apps add only if they target it. The package declares itself an
implementation of ble_shield and registers its platform before the app runs:

```yaml
# pubspec.yaml of the implementation package
flutter:
  plugin:
    implements: ble_shield
    platforms:
      linux:
        dartPluginClass: BleShieldLinux
```

```dart
import 'package:ble_shield/platform_interface.dart';

class BleShieldLinux extends BleShieldPlatform {
  static void registerWith() => registerBleShieldPlatform(BleShieldLinux());

  @override
  String? get platformName => 'linux'; // shown in ShieldError.platform

  @override
  bool get supportsEnableBluetooth => true; // enables BleShield.turnOn()

  // ... the abstract members, pushing events through the update* methods.
}
```

Extend `BleShieldPlatform`; do not implement it, because the base class holds
the stream state the engine reads. Override `supportsEnableBluetooth` only if
`enableBluetooth` turns the adapter on without a user prompt; `turnOn()` then
runs on that platform, and a `false` from `enableBluetooth` becomes
`adapterOff`. A platform that tells attributes sharing a UUID apart reports
`instanceId` on the discovered `BleService`, `BleCharacteristic` and
`BleDescriptor`, overrides `supportsAttributeInstanceIds` and the `…Of`
operations (which take a `BleAttributeRef`), and emits values with
`updateAttributeValue`. Without them, the UUID operations are used.
`platform_interface.dart` is part of the versioned public contract.

### Running the package's tests

```sh
flutter test
```

The tests drive a fake native platform (`test/support/fake_platform.dart`).
They prove the Dart behaviour, not the behaviour of the radios. The native
layer's own tests live in `test/native/` (Dart) and `android/src/test/`
(Kotlin, run with
`cd example/android && ./gradlew :ble_shield:testDebugUnitTest`).

## Third-party code

The native layer (`android/`, `darwin/`, `windows/`, `pigeon/`, `lib/src/native/`,
`test/native/`) is derived from
[universal_ble](https://pub.dev/packages/universal_ble) 3.2.0, Copyright (c)
2024, Navideck Labs OÜ, distributed under the BSD 3-Clause License. Its notice
is in [NOTICE](NOTICE) and the full licence in
[third_party/universal_ble/LICENSE](third_party/universal_ble/LICENSE). How it
is imported, renamed and patched is recorded in
[third_party/UPSTREAM.md](third_party/UPSTREAM.md). ble_shield does not depend
on universal_ble, and is not affiliated with or endorsed by its authors.

## License

BSD 3-Clause. See [LICENSE](LICENSE).
