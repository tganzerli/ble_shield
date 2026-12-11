import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import 'errors.dart';
import 'mutex.dart';
import 'native/native.dart';
import 'native/utils/device_id.dart';
import 'platform.dart';
import 'types.dart';
import 'uuid.dart';
import 'value_stream.dart';

part 'client.dart';
part 'device.dart';
part 'gatt.dart';

/// The BLE central. Create one per Flutter engine.
///
/// The constructor does not touch the native layer: nothing native happens until
/// the first API call or [configureRestoration]. This lets a dependency
/// injector build it eagerly without creating the iOS central manager before
/// restoration is configured.
class BleShield {
  BleShield({
    @visibleForTesting BleShieldPlatform? platform,
    TargetPlatform? targetPlatform,
    this.canTurnOn = true,
    this.turnOnTimeout = const Duration(seconds: 30),
    this.scanWatchdog,
    this.closeGattOnDetach = true,
    this.releaseTimeout = const Duration(seconds: 5),
    this.pendingConnectWindow = const Duration(days: 1),
    this.gattTimeout = const Duration(seconds: 10),
    this.adapterStateTimeout = const Duration(seconds: 3),
    RestorationConfigurator? restorationConfigurator,
    RestoredIdStore? restoredIdStore,
    DeviceOwnershipStore? ownershipStore,
  })  : _platformOverride = platform,
        _targetPlatformOverride = targetPlatform,
        _configurator = restorationConfigurator,
        _restoredStore = restoredIdStore ?? InMemoryRestoredIdStore(),
        _ownershipStore = ownershipStore ?? InMemoryDeviceOwnershipStore();

  final BleShieldPlatform? _platformOverride;
  final TargetPlatform? _targetPlatformOverride;
  final RestorationConfigurator? _configurator;
  final RestoredIdStore _restoredStore;
  final DeviceOwnershipStore _ownershipStore;

  /// False makes [turnOn] fail at once with [ShieldErrorCode.unsupported]
  /// instead of waiting for [turnOnTimeout]: for engines without a foreground
  /// Activity (e.g. an Android background service).
  final bool canTurnOn;

  /// Upper bound for [turnOn]. The native layer's `enableBluetooth` never
  /// completes without an Activity.
  final Duration turnOnTimeout;

  /// Opt-in warning for a scan that hears nothing. While scanning, each
  /// window of this length without an advertisement adds a
  /// [ShieldErrorCode.scanFailed] to [scanErrors]. It only warns: the session
  /// keeps running, [isScanningNow] stays true and the native scan is not
  /// stopped, so a healthy filtered scan waiting for a device that is
  /// connected or advertises in bursts is never ended. The caller decides
  /// whether to restart. `null` (the default) disables it.
  ///
  /// A real scanner failure does not depend on it: Android's
  /// `ScanCallback.onScanFailed` (and a failure starting the scan), or the
  /// Windows advertisement watcher stopping with an error, ends the session
  /// and reports [ShieldErrorCode.scanFailed] with the platform code in
  /// [ShieldError.nativeCode]. Apple has no scan-failure callback.
  final Duration? scanWatchdog;

  /// Android: close GATT clients when this engine detaches, so a dead engine
  /// leaves no client registered in the stack.
  final bool closeGattOnDetach;

  /// Bound for the internal disconnect that cancels a failed or timed-out
  /// connect.
  final Duration releaseTimeout;

  /// Dart-side bound the native layer requires for a reconnection request. When
  /// it passes, ble_shield stops waiting but the OS request stays pending.
  final Duration pendingConnectWindow;

  /// Default bound for discovery, read and write.
  final Duration gattTimeout;

  /// How long a subscriber to [adapterState] waits for the platform's first
  /// answer before receiving the cached state (possibly
  /// [AdapterState.unknown]). The wait is a [Timer] started on first use and
  /// cancelled by the platform's first answer or by [dispose].
  final Duration adapterStateTimeout;

  // ---------------------------------------------------------------- platform

  TargetPlatform get _target =>
      _targetPlatformOverride ?? defaultTargetPlatform;

  bool get _isAndroid => !kIsWeb && _target == TargetPlatform.android;

  bool get _isIOS => !kIsWeb && _target == TargetPlatform.iOS;

  /// The name the platform reports (e.g. `linux` from a registered one), else
  /// `android` | `apple` | `windows` | `web` | null, attached to native errors.
  String? get _platformName {
    final override = _platformOverride;
    final reported =
        override != null ? override.platformName : BleShieldNative.platformName;
    return reported ??
        switch (_target) {
          _ when kIsWeb && _targetPlatformOverride == null => 'web',
          TargetPlatform.android => 'android',
          TargetPlatform.iOS || TargetPlatform.macOS => 'apple',
          TargetPlatform.windows => 'windows',
          _ => null,
        };
  }

  /// A registered platform that turns the adapter on by itself (e.g. Linux).
  bool get _platformEnablesBluetooth {
    final override = _platformOverride;
    return override != null
        ? override.supportsEnableBluetooth
        : BleShieldNative.supportsEnableBluetooth;
  }

  /// The form ble_shield emits and keys device ids by: lower case for the
  /// case-insensitive addresses of Android and Windows (MAC) and Apple
  /// (CoreBluetooth UUID), verbatim for the opaque, case-sensitive ids of Web
  /// Bluetooth.
  /// Follows this engine's platform without installing it, so a call that
  /// only reads ids (e.g. [forgetRestoredId]) takes no native callback slot.
  /// The native layer keys by its single static platform, so engines with
  /// different id rules in one isolate are not supported (they already share
  /// the native callbacks).
  String _canonicalId(String remoteId) {
    final id = remoteId.trim();
    final platform = _platformOverride;
    return platform == null
        ? BleShieldNative.canonicalDeviceId(id)
        : DeviceId.of(id, isAddress: platform.hasAddressDeviceIds).canonical;
  }

  ShieldError _map(Object e, ShieldOperation op, {int? nativeCode}) =>
      mapShieldError(e,
          op: op, platform: _platformName, nativeCode: nativeCode);

  // -------------------------------------------------------------- lifecycle

  bool _installed = false;
  StreamSubscription<AvailabilityState>? _adapterSub;

  /// Installs listeners. Makes no native call.
  void _install() {
    if (_installed) return;
    _installed = true;
    final platform = _platformOverride;
    if (platform != null) BleShieldNative.setInstance(platform);
    // ble_shield serializes GATT itself, including connect, which
    // the native layer's queue does not cover. Its queue would only add a second
    // ordering, so it runs commands directly and just applies timeouts.
    BleShieldNative.queueType = QueueType.none;
    // Global listener: device state, and restored peripherals that have no
    // ShieldDevice yet. ble_shield owns this native callback slot.
    BleShieldNative.onConnectionChange = _onConnectionChange;
    // Diagnostics, routed to devices this engine already handed out. An event
    // for an unknown id is dropped: the value comes back on the next change.
    BleShieldNative.onMtuChange =
        (id, mtu) => _devices[_canonicalId(id)]?._setMtu(mtu);
    BleShieldNative.onConnectionParametersChange = (update) {
      if (!update.isSuccess) return;
      _devices[_canonicalId(update.deviceId)]?._setConnectionParameters(
        ShieldConnectionParameters(
          interval: Duration(microseconds: update.interval * 1250),
          latency: update.latency,
          supervisionTimeout:
              Duration(milliseconds: update.supervisionTimeout * 10),
        ),
      );
    };
  }

  /// Sets the verbosity of the native layer's own logs (logcat tag
  /// `BleShieldNative` on Android, stdout on Apple, and `dart:developer` for
  /// its Dart half), in any build mode. The
  /// default is [ShieldLogLevel.none]. `debug` shows each MTU and
  /// connection-parameter change; `verbose` adds a line per notification, so
  /// do not leave it on in production.
  ///
  /// Process-wide (every engine shares the native layer). Makes no other
  /// native call and does not create the iOS central.
  Future<void> setNativeLogLevel(ShieldLogLevel level) async {
    _install();
    await BleShieldNative.setLogLevel(switch (level) {
      ShieldLogLevel.none => BleLogLevel.none,
      ShieldLogLevel.error => BleLogLevel.error,
      ShieldLogLevel.warning => BleLogLevel.warning,
      ShieldLogLevel.info => BleLogLevel.info,
      ShieldLogLevel.debug => BleLogLevel.debug,
      ShieldLogLevel.verbose => BleLogLevel.verbose,
    });
  }

  void _onConnectionChange(BleConnectionChange change) {
    final id = _canonicalId(change.deviceId);
    final device = _devices[id];
    if (change.isConnected) {
      _knownConnected.add(id);
      // Connected without a connect from ble_shield: restored by the OS
      // (iOS state restoration) or a request that survived elsewhere. The
      // same link reported again (events are not deduplicated) is not one.
      if (device == null || !(device._initiatedByShield || device._ownsLink)) {
        _markRestored(id);
      }
    } else {
      _knownConnected.remove(id);
    }
    device?._onConnectionChange(change);
  }

  // ------------------------------------------------------------ restoration

  /// Ids reported connected by the platform (any source) since start.
  final Set<String> _knownConnected = {};
  final Set<String> _restored = {};
  bool _restoredLoaded = false;

  /// Opts this engine's central into iOS state restoration.
  ///
  /// Call it before any other API of this instance, from the engine that
  /// should own restoration; the app must declare the `bluetooth-central`
  /// background mode. Restoration is opt-in only: no other engine restores,
  /// and there is no default identifier. It installs ble_shield's connection listener
  /// first, so a peripheral restored while the manager is created is not
  /// lost, then calls `BleShieldNativeDarwinCentral.configureRestoration`.
  ///
  /// When restoration is granted and the app already has Bluetooth
  /// permission, the returned future completes only after the platform's
  /// first adapter state, or after [adapterStateTimeout]. iOS
  /// hands over the restored peripherals before that state, so
  /// [restoredDevices] called next already sees them on a relaunch.
  ///
  /// Returns that call's result: false when restoration was not granted, and
  /// always false (without native calls) on platforms other than iOS.
  Future<bool> configureRestoration(String identifier) async {
    _install();
    if (!_isIOS) return false;
    bool granted;
    try {
      granted = await (_configurator ??
          BleShieldNativeDarwinCentral.configureRestoration)(identifier);
    } catch (e) {
      throw _map(e, ShieldOperation.other);
    }
    _start();
    // iOS calls willRestoreState before the first centralManagerDidUpdateState,
    // and Dart receives them in that order: once the adapter answered, the
    // restored ids are in. Without Bluetooth permission there is nothing to
    // restore, and iOS holds that first state until the user answers the
    // permission prompt, so do not wait then.
    if (granted && await _hasBluetoothPermission()) await _adapterFirst.future;
    return granted;
  }

  Future<bool> _hasBluetoothPermission() async {
    try {
      return await BleShieldNative.hasPermissions();
    } catch (_) {
      return false;
    }
  }

  void _markRestored(String id) {
    if (!_restored.add(id)) return;
    unawaited(_persistRestored());
  }

  Future<void> _persistRestored() async {
    try {
      await _restoredStore.save({..._restored});
    } catch (_) {
      // Persistence is best effort; the in-memory set stays authoritative.
    }
  }

  Future<void> _loadRestored() async {
    if (_restoredLoaded) return;
    _restoredLoaded = true;
    try {
      _restored.addAll((await _restoredStore.load()).map(_canonicalId));
    } catch (_) {
      // Unreadable store: start from what this process saw.
    }
  }

  /// Ids of peripherals the platform reported connected without a connect
  /// from ble_shield, as known to this process. Includes persisted ids
  /// once [restoredDevices] ran.
  Set<String> get restoredIds => Set.unmodifiable(_restored);

  /// Restored peripherals of this and earlier launches (persisted through the
  /// [RestoredIdStore]), each with its current connection state queried from
  /// the platform. A disconnected one is returned too: turn
  /// [ShieldDevice.setAutoReconnect] on to bring it back.
  Future<List<ShieldDevice>> restoredDevices() => _restoredDevices();

  Future<List<ShieldDevice>> _restoredDevices(
      [bool Function(String id)? where]) async {
    _start();
    await _loadRestored();
    final result = <ShieldDevice>[];
    for (final id in _restored.toList()) {
      if (where != null && !where(id)) continue;
      final device = this.device(id);
      var connected = device.isConnected;
      if (!connected) {
        try {
          connected = await BleShieldNative.getConnectionState(id,
                  timeout: gattTimeout) ==
              BleConnectionState.connected;
        } catch (_) {
          connected = false;
        }
        // Apple re-adopts restored peripherals natively, so they are usable;
        // elsewhere this engine still has to attach its own GATT client.
        if (connected) device._markSystemConnected(needsOwnConnect: !_isIOS);
      }
      result.add(device);
    }
    return result;
  }

  /// Removes [remoteId] from the restored ids and the store.
  Future<void> forgetRestoredId(String remoteId) async {
    await _loadRestored();
    if (_restored.remove(_canonicalId(remoteId))) {
      await _persistRestored();
    }
  }

  // ----------------------------------------------------------------- system

  /// Services seen in advertisements, per device, across scan sessions.
  final Map<String, Set<String>> _advertisedServices = {};

  /// Devices the OS reports connected (by any app) that offer one of
  /// [withServices]. Not filtered by owner.
  ///
  /// They come back with [ShieldDevice.isConnected] true. This engine has no
  /// GATT client for them yet: call [ShieldDevice.connect], which attaches
  /// one at once because the link already exists.
  ///
  /// Android: [withServices] is not passed to the platform, because
  /// the native layer then connects to every device to discover its services.
  /// The native layer reports no services there, so the filter uses
  /// what ble_shield knows (advertised and previously discovered services)
  /// and keeps devices whose services are unknown.
  Future<List<ShieldDevice>> systemDevices({
    required List<String> withServices,
  }) async {
    final wanted = withServices.map(canonicalUuid).toSet();
    _start();
    final List<BleDevice> found;
    try {
      found = await _mutex.protect(() => BleShieldNative.getSystemDevices(
            withServices: _isAndroid ? null : wanted.toList(),
            timeout: gattTimeout,
          ));
    } catch (e) {
      throw _map(e, ShieldOperation.other);
    }
    final result = <ShieldDevice>[];
    for (final d in found) {
      final id = _canonicalId(d.deviceId);
      if (_isAndroid && wanted.isNotEmpty) {
        final known = <String>{
          for (final u in d.services) BleUuidParser.stringOrNull(u) ?? u,
          ...?_advertisedServices[id],
          ...?_devices[id]?._lastKnownServices,
        };
        if (known.isNotEmpty && !known.any(wanted.contains)) continue;
      }
      final device = this.device(id);
      if (!device.isConnected || device._needsOwnConnect) {
        device._markSystemConnected(needsOwnConnect: true);
      }
      result.add(device);
    }
    return result;
  }

  /// Installs listeners and starts tracking the adapter (first native call).
  void _start() {
    _install();
    if (_adapterSub != null) return;
    _adapterSub = BleShieldNative.availabilityStream.listen(
      (s) {
        // Cache first, so a subscriber released below reads the real state.
        _onAdapter(_mapAdapter(s));
        _markAdapterAnswered();
      },
      onError: (Object _) {},
    );
    _adapterTimer = Timer(adapterStateTimeout, _markAdapterAnswered);
  }

  // ---------------------------------------------------------------- adapter

  final ValueStream<AdapterState> _adapter =
      ValueStream<AdapterState>(AdapterState.unknown);

  /// The platform answered once, or [adapterStateTimeout] ran out. A one-shot
  /// event, not a value: a first answer equal to the seed (`unknown`) changes
  /// nothing in the deduplicating [_adapter].
  bool _adapterAnswered = false;
  final Completer<void> _adapterFirst = Completer<void>();
  Timer? _adapterTimer;

  void _markAdapterAnswered() {
    if (_adapterAnswered) return;
    _adapterAnswered = true;
    _adapterTimer?.cancel();
    _adapterFirst.complete();
  }

  static AdapterState _mapAdapter(AvailabilityState s) => switch (s) {
        AvailabilityState.unknown => AdapterState.unknown,
        AvailabilityState.resetting => AdapterState.resetting,
        AvailabilityState.unsupported => AdapterState.unsupported,
        AvailabilityState.unauthorized => AdapterState.unauthorized,
        AvailabilityState.poweredOff => AdapterState.off,
        AvailabilityState.poweredOn => AdapterState.on,
      };

  void _onAdapter(AdapterState state) {
    final wasOn = _adapter.value == AdapterState.on;
    _adapter.set(state);
    final isOn = state == AdapterState.on;
    // `unknown` is the manager's start-up state on Apple, not a loss.
    final lost = state != AdapterState.on && state != AdapterState.unknown;
    if (lost) {
      // No link survives the adapter, and the OS does not report every drop.
      _knownConnected.clear();
      for (final d in _devices.values.toList()) {
        d._onAdapterLost();
      }
    }
    if (wasOn != isOn && (isOn || state != AdapterState.unknown)) {
      for (final d in _devices.values.toList()) {
        d._onAdapterChanged(isOn);
      }
    }
    if (lost && _anyLeaseActive) {
      _failScan(ShieldError(
        ShieldErrorCode.adapterOff,
        'adapter left "on" (${state.name}) during scan',
      ));
    }
  }

  /// Last known adapter state; [AdapterState.unknown] until the platform
  /// answers. Reading it starts adapter tracking.
  AdapterState get adapterStateNow {
    _start();
    return _adapter.value;
  }

  /// Delivers the current state to every new subscriber, then changes.
  ///
  /// Until the platform answers for the first time, the first event is held
  /// back, so a new engine does not report a transient [AdapterState.unknown]
  /// before the real state. If the platform does not answer within
  /// [adapterStateTimeout], the cached state is delivered.
  Stream<AdapterState> get adapterState {
    _start();
    if (_adapterAnswered) return _adapter.stream;
    return Stream<AdapterState>.multi((controller) {
      StreamSubscription<AdapterState>? sub;
      var cancelled = false;
      _adapterFirst.future.then((_) {
        if (cancelled) return;
        sub = _adapter.stream.listen(controller.add, onDone: controller.close);
      });
      controller.onCancel = () {
        cancelled = true;
        return sub?.cancel();
      };
    });
  }

  /// False only when the platform reports no Bluetooth LE support. Waits up
  /// to [wait] for a first definite adapter state.
  Future<bool> isSupported({Duration wait = const Duration(seconds: 3)}) async {
    _start();
    bool definite(AdapterState s) =>
        s != AdapterState.unknown && s != AdapterState.resetting;
    var state = _adapter.value;
    if (!definite(state)) {
      state = await _adapter.stream
          .firstWhere(definite)
          .timeout(wait, onTimeout: () => _adapter.value);
    }
    return state != AdapterState.unsupported;
  }

  /// Asks the OS to turn Bluetooth on: Android with an Activity, and a
  /// registered platform that reports
  /// `BleShieldPlatform.supportsEnableBluetooth` (e.g. Linux over BlueZ).
  ///
  /// Throws [ShieldErrorCode.unsupported] on Apple, Windows, Web and when
  /// [canTurnOn] is false, [ShieldErrorCode.operationTimeout] when the OS
  /// does not answer within [turnOnTimeout], and [ShieldErrorCode.adapterOff]
  /// when the user or the OS declines. Never hangs.
  Future<void> turnOn() async {
    if (!_isAndroid && !_platformEnablesBluetooth) {
      throw const ShieldError(
        ShieldErrorCode.unsupported,
        'turnOn is not available on this platform',
      );
    }
    if (!canTurnOn) {
      throw const ShieldError(
        ShieldErrorCode.unsupported,
        'turnOn is disabled for this instance (canTurnOn is false)',
      );
    }
    _start();
    if (_adapter.value == AdapterState.on) return;
    bool accepted;
    try {
      accepted = await BleShieldNative.enableBluetooth(timeout: turnOnTimeout);
    } on TimeoutException {
      throw ShieldError(
        ShieldErrorCode.operationTimeout,
        'enableBluetooth did not answer within $turnOnTimeout '
        '(no foreground Activity?)',
      );
    } catch (e) {
      throw _map(e, ShieldOperation.adapter);
    }
    if (!accepted) {
      throw const ShieldError(
        ShieldErrorCode.adapterOff,
        'the request to turn Bluetooth on was declined',
      );
    }
  }

  // ------------------------------------------------------------------- scan

  final ValueStream<bool> _scanning = ValueStream<bool>(false);
  final ValueStream<List<ScanResult>> _results =
      ValueStream<List<ScanResult>>(const [], distinct: false);
  final Map<String, ScanResult> _seen = {};
  final StreamController<ShieldError> _scanErrors =
      StreamController<ShieldError>.broadcast();
  StreamSubscription<BleDevice>? _scanSub;
  ShieldError? _pendingScanFailure;
  Timer? _watchdogTimer;

  /// The lease behind [startScan]/[stopScan] (the implicit default client).
  /// It reuses the fields above, so a single client behaves as before.
  late final _ScanLease _defaultLease = _ScanLease(
    null,
    scanning: _scanning,
    results: _results,
    seen: _seen,
    errors: _scanErrors,
  );

  // The one native scan every lease shares.
  bool _nativeRunning = false;
  bool _nativeStarting = false;
  Set<String> _nativeServices = const {};
  ScanMode _nativeMode = ScanMode.lowPower;

  /// Times of the recent native starts, for the Android start budget.
  final List<DateTime> _nativeStarts = [];

  /// Android refuses more than this many scanner starts per [_startWindow];
  /// the native SafeScanner then delays the start silently.
  static const _startsPerWindow = 5;
  static const _startWindow = Duration(seconds: 30);
  static const _startMargin = Duration(seconds: 2);

  Future<void>? _scanTail;

  Iterable<_ScanLease> get _leases sync* {
    yield _defaultLease;
    for (final c in _clients.values) {
      yield c._lease;
    }
  }

  /// Any lease whose session is running (started, not stopped or failed).
  bool get _anyLeaseActive => _leases.any((l) => l.active);

  /// A named client's lease wants the native scan (starting or active, not
  /// paused). Only then do the start budget and the shared stop apply.
  bool get _namedWantsScan => _clients.values.any((c) => c._lease.wants);

  /// Scan state kept by ble_shield and reconciled with the native scanner: it
  /// turns false on [stopScan], on a start failure, on a native scanner
  /// failure and when the adapter leaves `on`. It never trusts a native flag.
  /// The [scanWatchdog] warning does not change it.
  bool get isScanningNow => _scanning.value;

  /// Whether a named client wants the native scan: its scan runs, or its
  /// start is waiting for the native scanner (on Android, within the start
  /// budget), and it is not paused. While this is true, [stopScan] and
  /// [startScan] on the default client do not touch the native scanner; to
  /// restart it, call [restartScan]. Always false without named clients.
  bool get namedClientsWantScan => _namedWantsScan;

  /// Delivers the current value to every new subscriber, then changes.
  Stream<bool> get isScanning => _scanning.stream;

  /// Aggregated list, one entry per device, re-emitted on every advertisement.
  /// Delivers the current list to every new subscriber. Cleared by
  /// [startScan]; kept after [stopScan].
  Stream<List<ScanResult>> get scanResults => _results.stream;

  /// Asynchronous scan failures: start failures, native scanner
  /// failures, [scanWatchdog] warnings and the adapter turning off mid-scan.
  /// Never delivered through [scanResults]. The native scanner is shared, so
  /// this carries the failures caused by any client's scan.
  Stream<ShieldError> get scanErrors => _scanErrors.stream;

  /// Starts scanning.
  ///
  /// Throws [ShieldErrorCode.scanAlreadyStarted] when a scan is running. A
  /// native start failure is thrown to the caller, also emitted on
  /// [scanErrors], and leaves the native scanner stopped.
  ///
  /// With [removeIfGone], devices not seen for that long leave the list.
  ///
  /// This is the scan of the default client. Named clients
  /// ([BleShield.client]) scan alongside it on the same native scan.
  Future<void> startScan({
    List<String> withServices = const [],
    ScanMode mode = ScanMode.lowPower,
    Duration? removeIfGone,
  }) =>
      _startLease(_defaultLease, withServices, mode, removeIfGone);

  /// Stops scanning. Idempotent and always sent to the native scanner, even
  /// when ble_shield believes it is already stopped. Never throws: a
  /// native failure goes to [scanErrors].
  ///
  /// While a named client still scans, only the default client's scan stops
  /// and the native scanner keeps running for it.
  Future<void> stopScan() async {
    _endLease(_defaultLease);
    if (!_namedWantsScan) {
      _nativeRunning = false;
      await _stopNativeScan();
      return;
    }
    await _reconcileSoon();
  }

  /// Stops and starts the native scanner again for every client that scans,
  /// without ending any session: [isScanningNow] stays true and the result
  /// lists are kept. For an app that restarts the scanner to recover from a
  /// scanner that stopped delivering without reporting a failure (seen on
  /// Android): while a named client scans, [stopScan] then [startScan] only
  /// end and start the default client's session and do not touch the native
  /// scanner.
  ///
  /// Does nothing when no client wants the scan (none scans, or every scan is
  /// paused), and when a native start is already running (it is a fresh
  /// start). Repeated calls coalesce. On Android, while a named client scans,
  /// the start waits within the budget of 5 starts per 30 seconds, like any
  /// other start. A start failure is thrown, also emitted on [scanErrors],
  /// and ends every session, as for [startScan].
  Future<void> restartScan() async {
    if (!_leases.any((l) => l.wants)) return;
    // A restart already on its way (stopping or starting) is a fresh start.
    final running = _restarting;
    if (running != null) return running;
    if (_nativeStarting) {
      await _scanTail;
      return;
    }
    final restart = _restart();
    _restarting = restart;
    try {
      await restart;
    } finally {
      if (identical(_restarting, restart)) _restarting = null;
    }
  }

  /// The [restartScan] in progress, joined by the calls made meanwhile.
  Future<void>? _restarting;

  Future<void> _restart() async {
    _restartRequested = true;
    try {
      await _serialScan(_reconcileScan);
    } catch (e) {
      final error = e is ShieldError ? e : _map(e, ShieldOperation.scan);
      _failScan(error, alwaysEmit: true);
      throw error;
    }
    final early = _pendingScanFailure;
    if (early != null) {
      _pendingScanFailure = null;
      _failScan(early);
    }
  }

  /// Set by [restartScan]: the next reconciliation stops and starts the
  /// native scanner even when the running scan covers every lease.
  bool _restartRequested = false;

  /// [error] with [ShieldError.client] set to [client].
  static ShieldError _requestedBy(ShieldError error, String? client) =>
      client == null || error.client != null
          ? error
          : ShieldError(
              error.code,
              error.message,
              platform: error.platform,
              nativeCode: error.nativeCode,
              client: client,
            );

  Future<void> _startLease(
    _ScanLease lease,
    List<String> withServices,
    ScanMode mode,
    Duration? removeIfGone,
  ) async {
    if (lease.active || lease.starting) {
      throw const ShieldError(
        ShieldErrorCode.scanAlreadyStarted,
        'a scan is already running',
      );
    }
    final services = withServices.map(canonicalUuid).toSet();
    _start();
    lease.starting = true;
    final generation = ++lease.generation;
    _scanSub ??= BleShieldNative.scanStream.listen(
      _onAdvertisement,
      onError: _onScanStreamError,
    );
    lease.seen.clear();
    lease.results.set(const []);
    lease.services = services;
    lease.mode = mode;
    lease.removeIfGone = removeIfGone;
    _wakeBudget(); // a reconciliation waiting for the budget includes it now
    try {
      await _serialScan(_reconcileScan);
    } catch (e) {
      final error = _requestedBy(
          e is ShieldError ? e : _map(e, ShieldOperation.scan), lease.name);
      _emitScanError(error); // while still starting, so this lease hears it
      lease.starting = false;
      // The native scanner is stopped: every other session ends with it.
      for (final other in _leases.where((l) => l.active).toList()) {
        _endLease(other);
      }
      await _stopNativeScan();
      throw error;
    }
    // A named lease stopped while it waited: nothing to start.
    if (lease.name != null && generation != lease.generation) return;
    lease.starting = false;
    lease.active = true;
    lease.scanning.set(true);
    final early = _pendingScanFailure;
    if (early != null) {
      // The native scanner failed before startScan returned.
      _pendingScanFailure = null;
      _failScan(early);
      return;
    }
    _armWatchdog();
    if (removeIfGone != null) {
      final ms = (removeIfGone.inMilliseconds ~/ 4).clamp(50, 1000);
      lease.pruneTimer =
          Timer.periodic(Duration(milliseconds: ms), (_) => _prune(lease));
    }
  }

  /// Ends a named lease's session and lets the native scan follow.
  Future<void> _stopLease(_ScanLease lease) async {
    lease.generation++;
    lease.starting = false;
    _endLease(lease);
    await _reconcileSoon();
  }

  /// [requester]: the named client whose change (a resume) may start the
  /// native scanner, reported on a start failure ([ShieldError.client]).
  Future<void> _reconcileQuietly({String? requester}) async {
    try {
      await _serialScan(_reconcileScan);
    } catch (e) {
      final error = _requestedBy(
          e is ShieldError ? e : _map(e, ShieldOperation.scan), requester);
      _failScan(error, alwaysEmit: true);
    }
    final early = _pendingScanFailure;
    if (early != null) {
      _pendingScanFailure = null;
      _failScan(early);
    }
  }

  /// Runs [op] after the scan operations queued before it. When nothing is
  /// queued it runs at once, so a single client's native call is not
  /// deferred.
  Future<T> _serialScan<T>(Future<T> Function() op) {
    final previous = _scanTail;
    final run = previous == null
        ? op()
        : previous.then((_) => op(), onError: (Object _) => op());
    final tail = run.then<void>((_) {}, onError: (Object _) {});
    _scanTail = tail;
    tail.then((_) {
      if (identical(_scanTail, tail)) _scanTail = null;
    });
    return run;
  }

  static int _modeRank(ScanMode m) => switch (m) {
        ScanMode.lowPower => 0,
        ScanMode.balanced => 1,
        ScanMode.lowLatency => 2,
      };

  /// Brings the native scan in line with the leases that want it: stopped
  /// when none does; started, or restarted when the union of their filters
  /// or their most aggressive mode grew, or when an unfiltered scan is
  /// running and every lease has a filter again. A narrower filtered union
  /// keeps the running scan: ble_shield filters each lease in Dart, and a
  /// restart would spend one of Android's scanner starts. Throws the native
  /// start failure.
  Future<void> _reconcileScan() async {
    List<_ScanLease> wanting;
    while (true) {
      wanting = _leases.where((l) => l.wants).toList();
      if (wanting.isEmpty) {
        _restartRequested = false;
        if (_nativeRunning) {
          _nativeRunning = false;
          await _stopNativeScan();
        }
        return;
      }
      if (_nativeRunning && _covers(wanting) && !_restartRequested) return;
      final wait = _namedWantsScan ? _startBudgetWait() : Duration.zero;
      if (wait <= Duration.zero) break;
      // Wait for the budget, or for a change (a stop, a pause, a new lease)
      // that _wakeBudget signals: then decide again from the new leases.
      final wake = _budgetWake = Completer<void>();
      final timer = Timer(wait, () {
        if (!wake.isCompleted) wake.complete();
      });
      await wake.future;
      timer.cancel();
      if (identical(_budgetWake, wake)) _budgetWake = null;
    }
    final services = _unionOf(wanting);
    final mode = wanting
        .map((l) => l.mode)
        .reduce((a, b) => _modeRank(a) >= _modeRank(b) ? a : b);
    _restartRequested = false; // this start is the restart
    if (_nativeRunning) {
      _nativeRunning = false;
      await _stopNativeScan();
    }
    _nativeStarting = true;
    _pendingScanFailure = null;
    _nativeStarts.add(clock.now());
    if (_nativeStarts.length > _startsPerWindow) _nativeStarts.removeAt(0);
    try {
      await BleShieldNative.startScan(
        scanFilter: ScanFilter(withServices: services.toList()),
        platformConfig: PlatformConfig(
          android: AndroidOptions(
              scanMode: switch (mode) {
            ScanMode.lowPower => AndroidScanMode.lowPower,
            ScanMode.balanced => AndroidScanMode.balanced,
            ScanMode.lowLatency => AndroidScanMode.lowLatency,
          }),
        ),
      );
    } catch (e) {
      _nativeStarting = false;
      throw _map(e, ShieldOperation.scan);
    }
    _nativeStarting = false;
    _nativeRunning = true;
    _nativeServices = services;
    _nativeMode = mode;
  }

  /// No filter on any lease means no native filter at all.
  static Set<String> _unionOf(List<_ScanLease> leases) =>
      leases.any((l) => l.services.isEmpty)
          ? const {}
          : {for (final l in leases) ...l.services};

  bool _covers(List<_ScanLease> wanting) {
    final union = _unionOf(wanting);
    // An unfiltered native scan is not a superset of a filtered one: Android
    // delivers nothing unfiltered with the screen off, iOS nothing in the
    // background. Once every lease has a filter again, restart with it.
    final filterCovers = _nativeServices.isEmpty
        ? union.isEmpty
        : union.isNotEmpty && _nativeServices.containsAll(union);
    final modeCovers =
        wanting.every((l) => _modeRank(_nativeMode) >= _modeRank(l.mode));
    return filterCovers && modeCovers;
  }

  /// Android only (the caller checks that a named client scans): how long a
  /// start must wait to stay within [_startsPerWindow] per [_startWindow],
  /// with the margin the native SafeScanner uses, so its silent delay never
  /// kicks in.
  Duration _startBudgetWait() {
    if (!_isAndroid || _nativeStarts.length < _startsPerWindow) {
      return Duration.zero;
    }
    final oldest = _nativeStarts[_nativeStarts.length - _startsPerWindow];
    return oldest.add(_startWindow + _startMargin).difference(clock.now());
  }

  /// Set while a reconciliation waits for the start budget.
  Completer<void>? _budgetWake;

  void _wakeBudget() {
    final wake = _budgetWake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  /// For a stop or a pause, which never needs a start: wakes a
  /// reconciliation waiting for the budget, which then decides again with
  /// this change, instead of queueing behind its wait. Waits for the queue
  /// only when no budget wait can be in it: off Android, or once no named
  /// client wants the scan (a queued reconciliation may start waiting later).
  Future<void> _reconcileSoon() {
    final mayWait = _budgetWake != null || (_isAndroid && _namedWantsScan);
    _wakeBudget();
    final done = _reconcileQuietly();
    if (!mayWait) return done;
    unawaited(done);
    return Future<void>.value();
  }

  /// Web only: opens the browser's Bluetooth chooser and returns the device
  /// the user picked. Web Bluetooth has no free scan, so this is how a device
  /// becomes known there; connect it with `device(result.remoteId)`.
  ///
  /// Call it from a user gesture (e.g. a button's `onPressed`) in a secure
  /// context (HTTPS or localhost): the browser rejects it otherwise. List
  /// every service you will use in [withServices] (which also filters the
  /// chooser) or [optionalServices]: the browser blocks GATT access to the
  /// others. [optionalManufacturerData] lists the company ids whose
  /// manufacturer data the page may read.
  ///
  /// Throws [ShieldErrorCode.cancelled] when the user dismisses the chooser,
  /// [ShieldErrorCode.unauthorized] without a user gesture,
  /// [ShieldErrorCode.deviceNotFound] when the browser finds no device, and
  /// [ShieldErrorCode.unsupported] on every platform other than the web, in
  /// browsers without Web Bluetooth and outside a secure context (where the
  /// browser does not expose it). Does not touch the scan session.
  Future<ScanResult> requestDevice({
    List<String> withServices = const [],
    List<String> optionalServices = const [],
    List<int> optionalManufacturerData = const [],
  }) async {
    final services = withServices.map(canonicalUuid).toList();
    final optional = optionalServices.map(canonicalUuid).toList();
    _install();
    final BleDevice d;
    try {
      // Only the web options are passed: without `apple`, the Android and
      // Darwin channel throws notSupported without calling the plugin.
      d = await BleShieldNative.requestDevice(
        scanFilter: ScanFilter(withServices: services),
        platformConfig: PickerPlatformConfig(
          web: WebOptions(
            optionalServices: optional,
            optionalManufacturerData: optionalManufacturerData,
          ),
        ),
      );
    } catch (e) {
      throw _map(e, ShieldOperation.picker);
    }
    return _scanResultOf(d);
  }

  ScanResult _scanResultOf(BleDevice d) => ScanResult(
        remoteId: _canonicalId(d.deviceId),
        name: (d.rawName ?? d.name ?? '').trim(),
        rssi: d.rssi ?? -127,
        connectable: d.connectable ?? true,
        manufacturerData: {
          for (final m in d.manufacturerDataList)
            m.companyId: m.payload.toList(),
        },
        serviceUuids: [
          for (final u in d.services) BleUuidParser.stringOrNull(u) ?? u,
        ],
        serviceData: {
          for (final e in d.serviceData.entries) e.key: e.value.toList(),
        },
        lastSeen: clock.now(),
      );

  void _onAdvertisement(BleDevice d) {
    if (!_leases.any((l) => l.delivering)) return;
    final id = _canonicalId(d.deviceId);
    final result = _scanResultOf(d);
    if (d.services.isNotEmpty) {
      (_advertisedServices[id] ??= {}).addAll(result.serviceUuids);
    }
    for (final lease in _leases.where((l) => l.delivering).toList()) {
      if (!lease.matches(result, _nativeServices)) continue;
      lease.seen[id] = result;
      lease.results.set(List.unmodifiable(lease.seen.values));
    }
    _armWatchdog();
  }

  /// A native scanner failure (Pigeon `onScanFailed`) arrives as an error on
  /// the scan stream. During a native start it is held until the start
  /// returns.
  void _onScanStreamError(Object e) {
    final error = _map(e, ShieldOperation.scan);
    if (_nativeStarting) {
      _pendingScanFailure ??= error;
      return;
    }
    _failScan(error);
  }

  /// Warns, never ends the session: re-armed after every window.
  void _armWatchdog() {
    _watchdogTimer?.cancel();
    final window = scanWatchdog;
    if (window == null || !_leases.any((l) => l.delivering)) return;
    _watchdogTimer = Timer(window, () {
      if (!_leases.any((l) => l.delivering)) return;
      _emitScanError(ShieldError(
        ShieldErrorCode.scanFailed,
        'no advertisement within $window (scan kept running)',
      ));
      _armWatchdog();
    });
  }

  void _prune(_ScanLease lease) {
    final window = lease.removeIfGone;
    if (window == null) return;
    final limit = clock.now().subtract(window);
    final before = lease.seen.length;
    lease.seen.removeWhere((_, r) => r.lastSeen.isBefore(limit));
    if (lease.seen.length != before) {
      lease.results.set(List.unmodifiable(lease.seen.values));
    }
  }

  /// Ends every session, reports [error] and leaves the native scanner
  /// stopped: the scanner is shared, so one failure ends every client's scan.
  void _failScan(ShieldError error, {bool alwaysEmit = false}) {
    if (!_anyLeaseActive) {
      if (alwaysEmit) _emitScanError(error);
      return;
    }
    final listening = _listeningLeases();
    for (final lease in _leases.toList()) {
      _endLease(lease);
    }
    _emitScanError(error, to: listening);
    _nativeRunning = false;
    unawaited(_stopNativeScan());
  }

  void _endLease(_ScanLease lease) {
    lease.active = false;
    lease.scanning.set(false);
    lease.pruneTimer?.cancel();
    lease.pruneTimer = null;
    if (!_anyLeaseActive) {
      _watchdogTimer?.cancel();
      _watchdogTimer = null;
    }
  }

  Future<void> _stopNativeScan() async {
    try {
      _install();
      await BleShieldNative.stopScan();
    } catch (e) {
      _emitScanError(_map(e, ShieldOperation.scan));
    }
  }

  /// Scan errors belong to the shared scanner: the default client's
  /// [scanErrors] always gets them, a named client's while it scans.
  void _emitScanError(ShieldError error, {List<_ScanLease>? to}) {
    if (!_scanErrors.isClosed) _scanErrors.add(error);
    for (final lease in to ?? _listeningLeases()) {
      if (!lease.errors.isClosed) lease.errors.add(error);
    }
  }

  /// The named leases that hear scan errors now: those that scan or start.
  List<_ScanLease> _listeningLeases() => [
        for (final c in _clients.values)
          if (c._lease.active || c._lease.starting) c._lease,
      ];

  // ---------------------------------------------------------------- clients

  final Map<String, BleShieldClient> _clients = {};

  /// The client named [name], created on first use: the same instance for the
  /// same name until its [BleShieldClient.dispose]. Each client has its own
  /// scan and owns the devices it connects; they all share this instance's
  /// native scan, adapter and links. The rest of this class is the implicit
  /// default client, which sees and controls everything, as before.
  ///
  /// Throws [ShieldErrorCode.invalidArgument] for an empty [name]. While a
  /// [BleShieldClient.dispose] of that name runs, returns the client being
  /// disposed, which refuses new work; ask again once the dispose completed.
  BleShieldClient client(String name) {
    if (name.isEmpty) {
      throw const ShieldError(
        ShieldErrorCode.invalidArgument,
        'a client name must not be empty',
      );
    }
    _install();
    return _clients.putIfAbsent(name, () => BleShieldClient._(this, name));
  }

  /// The live named clients, in creation order.
  List<BleShieldClient> get clients => List.unmodifiable(_clients.values);

  /// Devices the default client connected in this session and has not
  /// disconnected (canonical ids). Named clients cannot take them
  /// ([BleShieldClient.connect], [BleShieldClient.claim]). Kept while
  /// something can bring the link back (auto-reconnect armed, a pending OS
  /// request, a connect in flight); never persisted.
  final Set<String> _defaultHeld = {};

  /// Names of the clients whose GATT operations wait
  /// ([BleShieldClient.pauseGatt]).
  final Set<String> _gattPaused = {};

  /// Whether a waiting GATT operation on [id] is held by a pause: the device
  /// has owners, all of them named and paused, and the default client did
  /// not connect it. A device of no client, of the default client or of a
  /// client still running is never held.
  bool _gattHeld(String id) {
    if (_gattPaused.isEmpty || _defaultHeld.contains(id)) return false;
    final owners = _owners[id];
    return owners != null &&
        owners.isNotEmpty &&
        owners.every(_gattPaused.contains);
  }

  /// Device id -> names of the clients that own it. Kept across drops, so
  /// auto-reconnect and restoration hand a device back to its owners.
  final Map<String, Set<String>> _owners = {};

  /// The one load of the store: every caller awaits the same future, so no
  /// ownership call runs (or saves) before the persisted owners are merged.
  Future<void>? _ownersLoad;

  /// Saves run one after another, so an older snapshot never lands last.
  Future<void> _ownersSave = Future<void>.value();

  Future<void> _loadOwners() => _ownersLoad ??= () async {
        try {
          final stored = await _ownershipStore.load();
          for (final e in stored.entries) {
            (_owners[_canonicalId(e.key)] ??= {}).addAll(e.value);
          }
        } catch (_) {
          // Unreadable store: start from what this process saw.
        }
      }();

  void _persistOwners() {
    final snapshot = {
      for (final e in _owners.entries)
        if (e.value.isNotEmpty) e.key: {...e.value},
    };
    _ownersSave = _ownersSave.then((_) async {
      try {
        await _ownershipStore.save(snapshot);
      } catch (_) {
        // Persistence is best effort; the in-memory map stays authoritative.
      }
    });
  }

  bool _addOwner(String id, String name) {
    final added = (_owners[id] ??= {}).add(name);
    if (added) {
      _persistOwners();
      _mutex.reevaluate();
    }
    return added;
  }

  /// Removes [name] from [id]'s owners; returns how many owners remain.
  ///
  /// When this frees a device a pause held (its last owner gave it up), the
  /// device's held GATT operations fail with [ShieldErrorCode.cancelled]
  /// instead of running: they were asked for a client that is gone.
  int _removeOwner(String id, String name) {
    final owners = _owners[id];
    if (owners == null) return 0;
    final wasHeld = _gattHeld(id);
    if (owners.remove(name)) {
      if (owners.isEmpty) _owners.remove(id);
      _persistOwners();
      if (wasHeld && !_gattHeld(id)) {
        // Before reevaluate, so none of them is handed the lock.
        _mutex.withdrawDevice(
          id,
          () => ShieldError(
            ShieldErrorCode.cancelled,
            'held operation on $id cancelled: client "$name" gave up the '
            'device while its GATT was paused',
            client: name,
          ),
        );
      }
      _mutex.reevaluate();
    }
    return owners.length;
  }

  // ---------------------------------------------------------------- devices

  final GattMutex _mutex = GattMutex();
  final Map<String, ShieldDevice> _devices = {};

  /// The device with [remoteId] (any case). Same instance until its
  /// [ShieldDevice.dispose]. Makes no native call.
  ShieldDevice device(String remoteId) {
    _install();
    final id = _canonicalId(remoteId);
    return _devices.putIfAbsent(id, () {
      final device = ShieldDevice._(this, id);
      // A connection reported before the device existed (e.g. restoration).
      if (_knownConnected.contains(id)) device._setConnected(true);
      return device;
    });
  }

  // -------------------------------------------------------------- disposal

  /// Stops listening to the native layer. The instance is unusable afterwards.
  /// Named clients are released without touching their devices' links.
  /// GATT operations still waiting for the lock, held or not, fail as
  /// disposed ([ShieldErrorCode.invalidArgument]) and never reach a device;
  /// the one running finishes. A disconnect already queued still runs.
  Future<void> dispose() async {
    for (final lease in _leases.toList()) {
      _endLease(lease);
    }
    // Every device is disposed before anything awaits (the synchronous part of
    // ShieldDevice.dispose takes its waiting operations out), so none of them
    // is handed the lock while the teardown yields; only then do the pauses go.
    final devices = [for (final d in _devices.values.toList()) d.dispose()];
    for (final c in _clients.values.toList()) {
      c._disposed = true;
      await c._lease.close();
    }
    _clients.clear();
    _gattPaused.clear();
    _mutex.reevaluate();
    await Future.wait(devices);
    _defaultHeld.clear();
    await _scanSub?.cancel();
    await _adapterSub?.cancel();
    _markAdapterAnswered(); // release subscribers still waiting
    await _adapter.close();
    await _scanning.close();
    await _results.close();
    await _scanErrors.close();
  }
}
