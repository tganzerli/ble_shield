part of 'ble_shield.dart';

/// One client's scan session over the native scan every client shares.
class _ScanLease {
  _ScanLease(
    this.name, {
    ValueStream<bool>? scanning,
    ValueStream<List<ScanResult>>? results,
    Map<String, ScanResult>? seen,
    StreamController<ShieldError>? errors,
  })  : scanning = scanning ?? ValueStream<bool>(false),
        results =
            results ?? ValueStream<List<ScanResult>>(const [], distinct: false),
        seen = seen ?? {},
        errors = errors ?? StreamController<ShieldError>.broadcast();

  /// Null for the default client (the [BleShield] API itself).
  final String? name;
  final ValueStream<bool> scanning;
  final ValueStream<List<ScanResult>> results;
  final Map<String, ScanResult> seen;
  final StreamController<ShieldError> errors;

  /// Canonical service UUIDs; empty means every device.
  Set<String> services = const {};
  ScanMode mode = ScanMode.lowPower;
  Duration? removeIfGone;

  /// The session runs: started and neither stopped nor failed.
  bool active = false;

  /// A start is waiting for the native scan.
  bool starting = false;

  /// Out of the native scan's union and of delivery; the session survives.
  bool paused = false;

  /// Bumped by a stop, so a start that waited does not revive the session.
  int generation = 0;
  Timer? pruneTimer;

  /// Counts toward the native scan's filter union and mode.
  bool get wants => (active || starting) && !paused;

  /// Gets advertisements.
  bool get delivering => active && !paused;

  /// Re-applies this lease's filter in Dart, since the native scan runs with
  /// the union of every lease. When the native filter is exactly this lease's
  /// own, the platform already filtered for it, so the result is kept as is
  /// (a single client sees what it saw before).
  bool matches(ScanResult r, Set<String> nativeServices) =>
      services.isEmpty ||
      setEquals(services, nativeServices) ||
      r.serviceUuids.any(services.contains);

  Future<void> close() async {
    pruneTimer?.cancel();
    pruneTimer = null;
    await scanning.close();
    await results.close();
    await errors.close();
  }
}

/// A named user of a [BleShield], for apps where independent modules share
/// one BLE stack. Obtained from [BleShield.client].
///
/// Each client has its own scan: it registers its own service filter, gets
/// only the devices that match it, and [stopScan] ends only its own scan.
/// ble_shield runs a single native scan with the union of every client's
/// filter and, on Android, keeps its restarts within the platform's limit of
/// 5 scanner starts per 30 seconds.
///
/// Each client owns the devices it connects. Ownership is shared: two clients
/// may own the same device, which stays connected until the last owner
/// disconnects. [disconnect] refuses a device the client does not own, and
/// [systemDevices] and [restoredDevices] return only the client's own.
/// Ownership survives link losses and, with a [DeviceOwnershipStore],
/// relaunches.
///
/// The [ShieldDevice] objects are shared by every client. A client keeps its
/// ownership guarantees only while it disconnects through [disconnect], not
/// [ShieldDevice.disconnect], which the default client uses and which checks
/// no owner. The default client (the [BleShield] API itself) is not an owner
/// and sees every device, as before.
class BleShieldClient {
  BleShieldClient._(this._shield, this.name) : _lease = _ScanLease(name);

  final BleShield _shield;
  final _ScanLease _lease;
  bool _disposed = false;

  /// The name given to [BleShield.client].
  final String name;

  void _checkAlive() {
    if (_disposed) {
      throw ShieldError(
        ShieldErrorCode.invalidArgument,
        'client "$name" was disposed',
      );
    }
  }

  // ------------------------------------------------------------------- scan

  /// This client's scan session: true from a successful [startScan] until
  /// [stopScan], a start failure, a native scanner failure or the adapter
  /// leaving `on`. Stays true while paused.
  bool get isScanningNow => _lease.scanning.value;

  /// Delivers the current value to every new subscriber, then changes.
  Stream<bool> get isScanning => _lease.scanning.stream;

  /// This client's aggregated list, one entry per matching device. Delivers
  /// the current list to every new subscriber. Cleared by [startScan]; kept
  /// after [stopScan] and while paused.
  Stream<List<ScanResult>> get scanResults => _lease.results.stream;

  /// Failures of the shared native scanner while this client scans: start
  /// failures, native scanner failures, `scanWatchdog` warnings and the
  /// adapter turning off. A failure of the native scanner ends every client's
  /// scan.
  Stream<ShieldError> get scanErrors => _lease.errors.stream;

  /// Whether [pauseScan] holds this client's scan.
  bool get isScanPaused => _lease.paused;

  /// Starts this client's scan. Other clients' scans keep running.
  ///
  /// Completes once the native scan covers [withServices] (empty: every
  /// device). On Android that may wait until a scanner start fits the
  /// platform's budget, up to about 32 seconds. Throws
  /// [ShieldErrorCode.scanAlreadyStarted] when this client already scans; a
  /// native start failure is thrown and emitted on [scanErrors].
  Future<void> startScan({
    List<String> withServices = const [],
    ScanMode mode = ScanMode.lowPower,
    Duration? removeIfGone,
  }) async {
    _checkAlive();
    return _shield._startLease(_lease, withServices, mode, removeIfGone);
  }

  /// Ends this client's scan only; the native scan stops when no client
  /// scans. Idempotent; never throws.
  Future<void> stopScan() async {
    if (_disposed) return;
    await _shield._stopLease(_lease);
  }

  /// Takes this client out of the native scan without ending its session, so
  /// a higher-priority client (for example during a firmware update) has the
  /// radio to itself. The list is kept and no advertisement is delivered
  /// until [resumeScan]. The priority policy is the app's.
  ///
  /// The pause holds until [resumeScan], across [stopScan] and [startScan]:
  /// a scan started while paused has a session ([isScanningNow] true) but
  /// takes no part in the native scan. Never waits for the start budget.
  void pauseScan() {
    _checkAlive();
    if (_lease.paused) return;
    _lease.paused = true;
    unawaited(_shield._reconcileSoon());
  }

  /// Puts a paused scan back into the native scan, within the start budget.
  Future<void> resumeScan() async {
    _checkAlive();
    if (!_lease.paused) return;
    _lease.paused = false;
    if (_lease.active || _lease.starting) {
      _shield._wakeBudget();
      await _shield._reconcileQuietly(requester: name);
    }
  }

  // ------------------------------------------------------------------ gatt

  /// Whether [pauseGatt] holds this client's GATT operations.
  bool get isGattPaused => _shield._gattPaused.contains(name);

  /// Holds this client's operations on the global GATT lock, so the default
  /// client has the radio to itself (for example during a firmware update or
  /// a memory read). The priority policy is the app's.
  ///
  /// Takes effect before the first `await`, and for operations already
  /// waiting. A held operation keeps its place in the queue and runs after
  /// [resumeGatt]; the wait does not count toward its timeout. The operation
  /// holding the lock finishes. Held:
  ///
  /// - this client's [connect];
  /// - reads, writes, notification changes, discovery and auto-reconnect
  ///   attempts of a device whose owners are all named clients that are
  ///   paused, and that the default client has not connected (a device of
  ///   the default client and of this client counts as the default
  ///   client's). These are held whoever calls them, the default client
  ///   included.
  ///
  /// Never held: disconnections and [BleShield.systemDevices].
  ///
  /// When this client's [disconnect] or [dispose] leaves a held device with
  /// no owner, the device's held reads, writes, notification changes,
  /// discoveries and descriptor, MTU and RSSI calls fail with
  /// [ShieldErrorCode.cancelled] ([ShieldError.client] names this client)
  /// and never reach it. With other owners left, nothing changes. A held
  /// auto-reconnect attempt is not failed: it follows
  /// [ShieldDevice.disconnect], so a [disconnect] with the default `rearm` of
  /// a device that dropped lets the attempt of that link loss run.
  ///
  /// A held [connect] still runs for its device: until [resumeGatt], the
  /// default client's [ShieldDevice.connect] of that device throws
  /// [ShieldErrorCode.connectInProgress] and another client's [connect] joins
  /// it. While it still waits for the lock, this client's [disconnect] or
  /// [dispose], or [ShieldDevice.disconnect], fails it at once with
  /// [ShieldErrorCode.connectFailed]; a client that joined it and still owns
  /// the device then runs its own connect. A connect the lock was already
  /// handed to runs on (use `abortConnect`).
  ///
  /// With [abortConnect], a [connect] of this client that holds the lock is
  /// aborted as [ShieldDevice.disconnect] aborts a connect, without touching
  /// reconnection: it fails with [ShieldErrorCode.cancelled] and
  /// [ShieldError.client] set to this client, and the client does not become
  /// an owner. Connect again after [resumeGatt]. A connect that only waits is
  /// held, not aborted; one the lock was already handed to counts as holding
  /// it. The future completes when the aborted connect has ended (at once
  /// when there is none); it never throws.
  ///
  /// The pause holds until [resumeGatt] or the end of [dispose]. Calling it again
  /// changes nothing, except that [abortConnect] still aborts.
  Future<void> pauseGatt({bool abortConnect = false}) async {
    _checkAlive();
    _shield._gattPaused.add(name);
    if (!abortConnect) return;
    final aborted = <Future<void>>[
      for (final device in _shield._devices.values.toList())
        if (device._abortConnectOf(name) case final running?) running,
    ];
    await Future.wait(aborted);
  }

  /// Lets this client's held GATT operations run again, in the order they
  /// came. Idempotent.
  Future<void> resumeGatt() async {
    _checkAlive();
    _resumeGatt();
  }

  void _resumeGatt() {
    if (_shield._gattPaused.remove(name)) _shield._mutex.reevaluate();
  }

  // ------------------------------------------------------------- ownership

  /// Ids of the devices this client owns. Includes persisted ownership once
  /// an asynchronous ownership call of any client ran.
  Set<String> get ownedIds => {
        for (final e in _shield._owners.entries)
          if (e.value.contains(name)) e.key,
      };

  /// Whether this client owns [remoteId] (any case).
  bool owns(String remoteId) => _ownsId(_shield._canonicalId(remoteId));

  bool _ownsId(String id) => _shield._owners[id]?.contains(name) ?? false;

  /// Connects [remoteId] and makes this client one of its owners.
  ///
  /// A device already connected with a GATT client needs no native call. A
  /// connect another client is running is awaited rather than failing with
  /// [ShieldErrorCode.connectInProgress]. Fails like [ShieldDevice.connect];
  /// on a failure that leaves no link, this client does not become an owner.
  ///
  /// Throws [ShieldErrorCode.notOwner] for a device the default client
  /// connected in this session (with [ShieldDevice.connect]) and has not
  /// disconnected, unless this client already owns it. A drop keeps the
  /// device the default client's while its auto-reconnect is on.
  Future<ShieldDevice> connect(
    String remoteId, {
    Duration timeout = const Duration(seconds: 35),
  }) async {
    _checkAlive();
    final device = _shield.device(remoteId);
    final id = device.remoteId;
    await _shield._loadOwners();
    _checkNotDefaultHeld(id); // no await before _addOwner
    final added = _shield._addOwner(id, name);
    try {
      for (var running = device._connectFuture;
          running != null;
          running = device._connectFuture) {
        await running;
      }
      // A disconnect or dispose of this client while it waited ends it here,
      // so it neither connects nor hands back a device it no longer owns.
      if (_disposed || !_ownsId(id)) {
        throw ShieldError(
          ShieldErrorCode.connectFailed,
          'connect of $id cancelled by client "$name"',
        );
      }
      if (!device.isConnected || device._needsOwnConnect) {
        await device._connect(timeout, client: name);
      }
    } catch (_) {
      if (added && !device.isConnected) _shield._removeOwner(id, name);
      rethrow;
    }
    return device;
  }

  /// Gives up this client's ownership of [remoteId]. The last owner
  /// disconnects the device with [ShieldDevice.disconnect] ([timeout] and
  /// [rearm] as there); while other clients own it, the link stays and no
  /// native call is made.
  ///
  /// Throws [ShieldErrorCode.notOwner] when this client does not own it. If
  /// the disconnect fails and the device is still connected, the client keeps
  /// its ownership.
  ///
  /// While this client is paused ([pauseGatt]) and is the last owner, the
  /// device's held GATT operations fail with [ShieldErrorCode.cancelled]
  /// ([ShieldError.client] names this client) and never reach the device,
  /// even if the disconnect then fails and the client keeps its ownership.
  /// Auto-reconnect attempts are not among them (see [pauseGatt]).
  Future<void> disconnect(
    String remoteId, {
    Duration timeout = const Duration(seconds: 35),
    bool rearm = true,
  }) async {
    _checkAlive();
    final id = _shield._canonicalId(remoteId);
    await _shield._loadOwners();
    _checkOwns(id);
    // This client's own connect still waiting for the lock ends here, even
    // when other owners keep the device.
    _shield._devices[id]?._withdrawConnectOf(name);
    if (_shield._removeOwner(id, name) > 0) return;
    final device = _shield.device(id);
    try {
      await device.disconnect(timeout: timeout, rearm: rearm);
    } catch (_) {
      if (device.isConnected) _shield._addOwner(id, name);
      rethrow;
    }
  }

  void _checkOwns(String id) {
    if (!_ownsId(id)) {
      throw ShieldError(
        ShieldErrorCode.notOwner,
        'client "$name" does not own $id',
      );
    }
  }

  /// [ShieldDevice.pair] on a device this client owns; throws
  /// [ShieldErrorCode.notOwner] otherwise.
  Future<void> pair(
    String remoteId, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final device = await _owned(remoteId);
    await device.pair(timeout: timeout);
  }

  /// [ShieldDevice.unpair] on a device this client owns; throws
  /// [ShieldErrorCode.notOwner] otherwise. The pairing belongs to the system,
  /// so other owners of the device lose it too.
  Future<void> unpair(String remoteId) async {
    final device = await _owned(remoteId);
    await device.unpair();
  }

  /// [ShieldDevice.isPaired]. Needs no ownership.
  Future<bool?> isPaired(String remoteId) async {
    _checkAlive();
    return _shield.device(remoteId).isPaired();
  }

  Future<ShieldDevice> _owned(String remoteId) async {
    _checkAlive();
    final id = _shield._canonicalId(remoteId);
    await _shield._loadOwners();
    _checkOwns(id);
    return _shield.device(id);
  }

  /// Makes this client an owner of [remoteId] without connecting: for a
  /// device restored by the OS or connected outside ble_shield, which no
  /// client owns yet and which only the default client sees.
  ///
  /// Throws [ShieldErrorCode.notOwner] for a device the default client
  /// connected in this session and has not disconnected, as [connect] does.
  Future<void> claim(String remoteId) async {
    _checkAlive();
    final id = _shield._canonicalId(remoteId);
    await _shield._loadOwners();
    _checkNotDefaultHeld(id);
    _shield._addOwner(id, name);
  }

  void _checkNotDefaultHeld(String id) {
    if (_shield._defaultHeld.contains(id) && !_ownsId(id)) {
      throw ShieldError(
        ShieldErrorCode.notOwner,
        'client "$name" cannot take $id: the default client connected it',
      );
    }
  }

  /// [BleShield.systemDevices], keeping only the devices this client owns.
  Future<List<ShieldDevice>> systemDevices({
    required List<String> withServices,
  }) async {
    _checkAlive();
    final all = await _shield.systemDevices(withServices: withServices);
    await _shield._loadOwners();
    return [
      for (final d in all)
        if (_ownsId(d.remoteId)) d,
    ];
  }

  /// [BleShield.restoredDevices], keeping only the devices this client owns.
  /// A restored device no client owns is returned only by
  /// [BleShield.restoredDevices]; adopt it with [claim].
  Future<List<ShieldDevice>> restoredDevices() async {
    _checkAlive();
    await _shield._loadOwners();
    return _shield._restoredDevices(_ownsId);
  }

  // -------------------------------------------------------------- disposal

  /// Ends this client's scan, gives up its ownerships and disconnects (with
  /// `rearm: false`) the devices it was the last owner of. The persisted
  /// ownership of this client is dropped too. [BleShield.client] with the
  /// same name returns a new client afterwards.
  ///
  /// A pause ([pauseGatt]) ends after the ownerships: the held GATT operations
  /// of a device this client leaves with no owner fail with
  /// [ShieldErrorCode.cancelled] and never reach the device, and a device
  /// left to other owners that are all paused stays held.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    // Its connects still waiting would run for a client that is gone.
    for (final device in _shield._devices.values.toList()) {
      device._withdrawConnectOf(name);
    }
    // The pause outlives the ownerships: a device this client leaves with
    // no owner fails its held operations instead of running them.
    try {
      await _shield._stopLease(_lease);
      await _shield._loadOwners();
      for (final id in ownedIds.toList()) {
        if (_shield._removeOwner(id, name) > 0) continue;
        final device = _shield._devices[id];
        if (device == null) continue;
        try {
          await device.disconnect(rearm: false);
        } catch (_) {
          // Best effort: the client is gone either way.
        }
      }
    } finally {
      _resumeGatt();
    }
    // Only now, so a new client with this name cannot have its ownership
    // taken by the loop above.
    if (identical(_shield._clients[name], this)) _shield._clients.remove(name);
    await _lease.close();
  }

  @override
  String toString() => 'BleShieldClient($name)';
}
