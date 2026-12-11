part of 'ble_shield.dart';

/// A peripheral. Obtained from [BleShield.device]; the same instance is
/// returned for the same remote id until [dispose].
class ShieldDevice {
  ShieldDevice._(this._shield, this.remoteId);

  final BleShield _shield;

  /// Lower-case canonical id: MAC on Android, CoreBluetooth UUID on Apple.
  final String remoteId;

  final ValueStream<ConnectionState> _state =
      ValueStream<ConnectionState>(ConnectionState.disconnected);

  bool _disposed = false;
  bool _connecting = false;

  /// Bumped by [disconnect] and [dispose]; a direct connect that sees it
  /// change gives up.
  int _connectGeneration = 0;

  /// The client whose [BleShieldClient.connect] runs [_connect]; null for the
  /// default client.
  String? _connectClient;

  /// The running [_connect]'s place in the GATT lock: granted once the lock
  /// is handed to it; withdrawn by [disconnect] and [dispose] while it waits.
  GattTicket? _connectTicket;

  /// The [_connectGeneration] a [BleShieldClient.pauseGatt] with
  /// `abortConnect` set, and the client that asked: a connect it cancels fails
  /// with [ShieldErrorCode.cancelled] instead of [ShieldErrorCode.connectFailed].
  int? _pauseAbortGeneration;
  String? _pauseAbortClient;

  /// Error details of the last disconnection event (native status).
  BleConnectionChange? _lastFailure;

  // ------------------------------------------------------------------ state

  /// Synchronous and coherent with [connectionState].
  bool get isConnected => _state.value == ConnectionState.connected;

  /// Delivers the current state to every new subscriber, then changes.
  Stream<ConnectionState> get connectionState => _state.stream;

  // ------------------------------------------------------------ diagnostics

  final ValueStream<int?> _mtu = ValueStream<int?>(null);
  final ValueStream<ShieldConnectionParameters?> _connectionParameters =
      ValueStream<ShieldConnectionParameters?>(null);

  /// ATT MTU of the current connection, as the platform reported it: Android
  /// on every negotiation (Android 14+ negotiates on its own after
  /// connecting), Apple on connect, Windows on connect and on every change
  /// (the first value can still be 23). `null` until the platform reports one,
  /// and again after a disconnection. A link the OS already had may keep an
  /// MTU that was never reported to this process.
  int? get mtuNow => _mtu.value;

  /// [mtuNow] to every new subscriber, then changes.
  Stream<int?> get mtu => _mtu.stream;

  /// Connection parameters of the current link, when the Android controller
  /// reports them (API 26+, on each update). Always `null` on Apple and on
  /// older Android; `null` again after a disconnection.
  ShieldConnectionParameters? get connectionParametersNow =>
      _connectionParameters.value;

  /// [connectionParametersNow] to every new subscriber, then changes.
  Stream<ShieldConnectionParameters?> get connectionParameters =>
      _connectionParameters.stream;

  void _setMtu(int mtu) {
    if (!_disposed) _mtu.set(mtu);
  }

  void _setConnectionParameters(ShieldConnectionParameters parameters) {
    if (!_disposed) _connectionParameters.set(parameters);
  }

  /// A connect started by ble_shield is running or pending.
  bool get _initiatedByShield => _connecting || _attemptPending;

  /// The link is this engine's own: connected, with its GATT client attached
  /// (not only seen through [BleShield.systemDevices]).
  bool get _ownsLink => isConnected && !_needsOwnConnect;

  /// Connected per the OS, but this engine has no GATT client yet
  /// ([BleShield.systemDevices]).
  bool _needsOwnConnect = false;

  void _markSystemConnected({required bool needsOwnConnect}) {
    _needsOwnConnect = needsOwnConnect;
    _setConnected(true);
  }

  void _onConnectionChange(BleConnectionChange change) {
    if (_disposed) return;
    if (!change.isConnected) {
      _forgetConnection();
      _needsOwnConnect = false;
    }
    if (!change.isConnected && change.error != null) _lastFailure = change;
    final wasConnected = isConnected;
    // The native "connected" event may arrive after connect() already marked
    // the link: it is the same connection, so the epoch must not move (a
    // discovery running across it would be thrown away).
    if (change.isConnected && wasConnected) return;
    _setConnected(change.isConnected);
    if (!change.isConnected && wasConnected) _onDropped();
  }

  /// The adapter left `on`: reports the drop of a link the OS may stay silent
  /// about. Its own event, before or after, changes nothing.
  void _onAdapterLost() {
    if (_disposed) return;
    // A client of an earlier link may survive natively, even when the OS did
    // report the drop (Android keeps the autoConnect one). Released before the
    // next connect: nothing answers while the adapter is gone.
    if (_connectionEpoch > 0) _needsRelease = true;
    if (!isConnected) return;
    _onConnectionChange(
        BleConnectionChange(deviceId: remoteId, isConnected: false));
  }

  void _setConnected(bool connected) {
    _state.set(
        connected ? ConnectionState.connected : ConnectionState.disconnected);
    if (connected) _onConnected();
  }

  void _onConnected() {
    _connectionEpoch++;
    _attemptPending = false;
    _needsRelease = false;
    _rearmSuspended = false; // a new session: its drops re-arm again
    _cancelArmed(ReconnectSkipReason.superseded);
  }

  void _onDropped() {
    if (_autoReconnect && !_rearmSuspended) {
      _arm(ReconnectOrigin.drop);
    } else {
      _releaseHeldIfOrphaned();
    }
  }

  /// Drops the default client's mark ([BleShield._defaultHeld]) once nothing
  /// can bring the link back to it: no link, no connect in flight, no pending
  /// OS request and no reconnection that would arm.
  void _releaseHeldIfOrphaned() {
    // A disposed instance must not clear the mark of the device that replaced
    // it under the same id.
    if (_disposed) return;
    if (isConnected || _connecting || _attemptPending || _armTimer != null) {
      return;
    }
    if (_autoReconnect && !_rearmSuspended) return;
    _shield._defaultHeld.remove(remoteId);
  }

  // ---------------------------------------------------------------- pairing

  Future<void>? _pairing;

  /// Android, Windows and Linux. Apple and the web have no pairing API.
  bool get _canPair {
    if (kIsWeb && _shield._targetPlatformOverride == null) return false;
    final target = _shield._target;
    return target == TargetPlatform.android ||
        target == TargetPlatform.windows ||
        target == TargetPlatform.linux;
  }

  /// Pairs (bonds) with the device, completing at once when it already is.
  /// Call it with the app in the foreground: the system may ask the user.
  ///
  /// Android, Windows and Linux. Elsewhere it throws
  /// [ShieldErrorCode.unsupported]: Apple and browsers pair on their own when
  /// an encrypted characteristic is accessed.
  ///
  /// Throws [ShieldErrorCode.pairingFailed] when the pairing fails or is
  /// declined, and [ShieldErrorCode.operationTimeout] after [timeout] (the
  /// system may still finish it). Calls made while one runs share its outcome
  /// and its timeout.
  ///
  /// Does not take the global GATT lock and is not held by
  /// [BleShieldClient.pauseGatt], since it may wait for the user.
  Future<void> pair({Duration timeout = const Duration(seconds: 60)}) {
    _checkAlive();
    if (!_canPair) {
      return Future.error(const ShieldError(
          ShieldErrorCode.unsupported, 'this platform has no pairing API'));
    }
    return _pairing ??= _pair(timeout).whenComplete(() => _pairing = null);
  }

  Future<void> _pair(Duration timeout) async {
    try {
      _shield._start();
      await BleShieldNative.pair(remoteId, timeout: timeout);
    } catch (e) {
      throw _shield._map(e, ShieldOperation.pair);
    }
  }

  /// Removes the pairing; does nothing when there is none.
  ///
  /// On Android the system removes it asynchronously and reports no failure:
  /// follow [pairingState] to know it is gone. It may also drop the
  /// connection.
  ///
  /// On iOS 18+ it only removes an accessory authorized through
  /// AccessorySetupKit ([ShieldErrorCode.deviceNotFound] for another device).
  /// On older iOS, macOS and the web it throws
  /// [ShieldErrorCode.unsupported]; the user forgets the device in the system
  /// or browser settings.
  Future<void> unpair() async {
    _checkAlive();
    try {
      _shield._start();
      if (_canPair && await isPaired() == false) return;
      await BleShieldNative.unpair(remoteId, timeout: _shield.gattTimeout);
      // Android reports the removal itself. No re-read here: BlueZ forgets
      // the device on removal, so asking about it again would fail.
      if (_canPair && _shield._target != TargetPlatform.android) {
        BleShieldNative.reportUnpaired(remoteId,
            always: _shield._target == TargetPlatform.windows);
      }
    } catch (e) {
      throw _shield._map(e, ShieldOperation.other);
    }
  }

  /// Whether the system holds a pairing with the device. Null where the
  /// platform cannot tell (Apple and the web).
  Future<bool?> isPaired() async {
    _checkAlive();
    if (!_canPair) return null;
    try {
      _shield._start();
      return await BleShieldNative.isPaired(remoteId,
          timeout: _shield.gattTimeout);
    } catch (e) {
      throw _shield._map(e, ShieldOperation.other);
    }
  }

  /// Pairing changes reported while listening; no current value (read it with
  /// [isPaired]). A failed or declined pairing emits false. On Windows only
  /// the changes made through [pair] and [unpair] are reported. Nothing is
  /// emitted on Apple and the web.
  Stream<bool> get pairingState {
    _checkAlive();
    _shield._start();
    return BleShieldNative.pairingStateStream(remoteId);
  }

  // ------------------------------------------------------------------- GATT

  /// Bumped on every connection; discovery results of an older one are
  /// never cached.
  int _connectionEpoch = 0;
  List<ShieldService>? _services;

  /// Whether [_services] carries descriptors.
  bool _servicesHaveDescriptors = false;

  /// Service UUIDs of the last discovery, kept across connections; only used
  /// to filter [BleShield.systemDevices].
  Set<String> _lastKnownServices = const {};
  Future<List<ShieldService>>? _discovering;
  Future<List<ShieldService>>? _discoveringWithDescriptors;
  final Set<String> _notifying = {};

  void _forgetConnection() {
    _services = null;
    _servicesHaveDescriptors = false;
    _discovering = null;
    _discoveringWithDescriptors = null;
    _notifying.clear();
    _mtu.set(null);
    _connectionParameters.set(null);
  }

  /// Services of the current connection. The first call of every connection
  /// runs a real native discovery; later calls return its result until the
  /// device disconnects. Concurrent calls share one discovery.
  ///
  /// With [withDescriptors], each [ShieldCharacteristic.descriptors] is
  /// filled. Discovering descriptors costs one more exchange per
  /// characteristic on iOS/macOS, so it is opt-in. A call with
  /// [withDescriptors] after a discovery without them runs a new native
  /// discovery, whose result is returned from then on; characteristics
  /// returned earlier keep their empty [ShieldCharacteristic.descriptors].
  Future<List<ShieldService>> discoverServices({
    Duration? timeout,
    bool withDescriptors = false,
  }) {
    _checkAlive();
    if (!isConnected) {
      return Future.error(ShieldError(
          ShieldErrorCode.notConnected, '$remoteId is not connected'));
    }
    final cached = _services;
    if (cached != null && (_servicesHaveDescriptors || !withDescriptors)) {
      return Future.value(cached);
    }
    if (withDescriptors) {
      return _discoveringWithDescriptors ??=
          _discover(timeout, withDescriptors: true);
    }
    // A discovery with descriptors in flight also answers this call.
    return _discoveringWithDescriptors ??
        (_discovering ??= _discover(timeout, withDescriptors: false));
  }

  Future<List<ShieldService>> _discover(
    Duration? timeout, {
    required bool withDescriptors,
  }) {
    final epoch = _connectionEpoch;
    final t = timeout ?? _shield.gattTimeout;
    return _gatt(
      ShieldOperation.discover,
      () => BleShieldNative.discoverServices(remoteId,
          withDescriptors: withDescriptors, timeout: t),
    ).then((native) {
      final servicePositions = _ordinals(native, (s) => canonicalUuid(s.uuid));
      final services = List<ShieldService>.unmodifiable([
        for (var i = 0; i < native.length; i++)
          _shieldService(native[i], servicePositions[i], epoch,
              withDescriptors: withDescriptors),
      ]);
      _lastKnownServices = {for (final s in services) s.uuid};
      // A discovery without descriptors never replaces one with them.
      if (epoch == _connectionEpoch &&
          isConnected &&
          (withDescriptors || !_servicesHaveDescriptors)) {
        _services = services;
        _servicesHaveDescriptors = withDescriptors;
      }
      return services;
    }).whenComplete(() {
      if (epoch != _connectionEpoch) return;
      if (withDescriptors) {
        _discoveringWithDescriptors = null;
      } else {
        _discovering = null;
      }
    });
  }

  ShieldService _shieldService(
    BleService native,
    ({int ordinal, bool repeated}) position,
    int epoch, {
    required bool withDescriptors,
  }) {
    final serviceUuid = canonicalUuid(native.uuid);
    final characteristics = native.characteristics;
    final positions = _ordinals(characteristics, (c) => canonicalUuid(c.uuid));
    return ShieldService._(
      serviceUuid,
      List.unmodifiable([
        for (var i = 0; i < characteristics.length; i++)
          ShieldCharacteristic._(
            this,
            serviceUuid,
            canonicalUuid(characteristics[i].uuid),
            characteristics[i].properties,
            descriptors: withDescriptors
                ? characteristics[i].descriptors.map((d) =>
                    (uuid: canonicalUuid(d.uuid), instanceId: d.instanceId))
                : const [],
            instanceId: characteristics[i].instanceId,
            serviceInstanceId: native.instanceId,
            serviceOrdinal: position.ordinal,
            ordinal: positions[i].ordinal,
            ambiguous: position.repeated || positions[i].repeated,
            epoch: epoch,
          ),
      ]),
      instanceId: native.instanceId,
    );
  }

  /// The characteristic of the current connection in the position of
  /// [handle] (same UUIDs, same place among the attributes sharing them), or
  /// `null` when this connection has no discovery or no such attribute.
  ShieldCharacteristic? _match(ShieldCharacteristic handle) {
    final services = _services;
    if (services == null) return null;
    final sameService =
        services.where((s) => s.uuid == handle.serviceUuid).toList();
    if (handle._serviceOrdinal >= sameService.length) return null;
    final same = sameService[handle._serviceOrdinal]
        .characteristics
        .where((c) => c.uuid == handle.uuid)
        .toList();
    return handle._ordinal < same.length ? same[handle._ordinal] : null;
  }

  /// Asks for an ATT MTU of [desired] (23 to 517) and returns the MTU in
  /// use, which may differ. Runs under the global GATT lock.
  ///
  /// Android negotiates. iOS, macOS and Windows negotiate on their own and
  /// return the current MTU. Web throws [ShieldErrorCode.unsupported]. The
  /// result is also published on [mtu]. Concurrent calls run one after the
  /// other, like every GATT operation.
  Future<int> requestMtu(int desired, {Duration? timeout}) async {
    _checkAlive();
    if (desired < 23 || desired > 517) {
      throw ShieldError(ShieldErrorCode.invalidArgument,
          'MTU must be between 23 and 517, got $desired');
    }
    final epoch = _connectionEpoch;
    final t = timeout ?? _shield.gattTimeout;
    final result = await _gatt(
      ShieldOperation.mtu,
      () => BleShieldNative.requestMtu(remoteId, desired, timeout: t),
    );
    if (epoch == _connectionEpoch && isConnected) _setMtu(result);
    return result;
  }

  /// RSSI of the current connection, in dBm. Runs under the global GATT
  /// lock. Throws [ShieldErrorCode.unsupported] on Windows and Web.
  Future<int> readRssi({Duration? timeout}) {
    final t = timeout ?? _shield.gattTimeout;
    return _gatt(
      ShieldOperation.rssi,
      () => BleShieldNative.readRssi(remoteId, timeout: t),
    );
  }

  /// Runs a GATT operation under the global lock, on a connected
  /// device, mapping every error.
  Future<T> _gatt<T>(ShieldOperation op, Future<T> Function() body) async {
    _checkAlive();
    if (!isConnected) {
      throw ShieldError(
          ShieldErrorCode.notConnected, '$remoteId is not connected');
    }
    return _shield._mutex.protect(() async {
      _checkAlive(); // disposed after the lock was handed over
      if (!isConnected) {
        throw ShieldError(
            ShieldErrorCode.notConnected, '$remoteId is not connected');
      }
      try {
        return await body();
      } catch (e) {
        throw _shield._map(e, op);
      }
    },
        held: () => _shield._gattHeld(remoteId),
        // Failed with its device when a paused client gives it up.
        ticket: GattTicket(device: remoteId));
  }

  // ------------------------------------------------------------ connection

  ConnectionPlatformConfig get _connectionConfig => ConnectionPlatformConfig(
        android: AndroidConnectionOptions(
            closeGattOnDetach: _shield.closeGattOnDetach),
      );

  /// Direct connection. Completes connected or throws [ShieldError].
  ///
  /// - [ShieldErrorCode.connectInProgress] if a `connect` for this device is
  ///   already running or waiting; nothing is queued.
  /// - [ShieldErrorCode.connectTimeout] after [timeout]; the native attempt is
  ///   cancelled with a disconnect.
  /// - Any failure releases the native GATT client.
  ///
  /// Runs under the global GATT lock, so it waits for and blocks the GATT
  /// operations of every other device.
  Future<void> connect({
    Duration timeout = const Duration(seconds: 35),
  }) =>
      _connect(timeout);

  /// [connect]; [client] names the [BleShieldClient] that connects, null for
  /// the default client. A connect of the default client marks the device as
  /// the default client's for this session, so named clients cannot take it
  /// ([BleShield._defaultHeld]). A named client's connect waits while that
  /// client's GATT is paused ([BleShieldClient.pauseGatt]).
  Future<void> _connect(Duration timeout, {String? client}) async {
    _checkAlive();
    if (_connecting) {
      throw ShieldError(
        ShieldErrorCode.connectInProgress,
        'connect already in progress for $remoteId',
      );
    }
    // Before any await, so a named client's connect or claim that resumes
    // while this one runs already sees it.
    final marked = client == null && _shield._defaultHeld.add(remoteId);
    if (marked) _shield._mutex.reevaluate();
    if (isConnected && !_needsOwnConnect) return;
    _connecting = true;
    _connectClient = client;
    final done = Completer<void>();
    _connectFuture = done.future;
    final generation = _connectGeneration;
    final ticket = _connectTicket = GattTicket();
    try {
      _shield._start();
      await _shield._mutex.protect(() async {
        if (generation != _connectGeneration || _disposed) {
          throw _cancelledConnect();
        }
        if (isConnected && !_needsOwnConnect) return;
        await _connectLocked(timeout, generation);
      },
          ticket: ticket,
          held: client == null
              ? null
              : () => _shield._gattPaused.contains(client));
    } catch (_) {
      if (marked && !isConnected && !_disposed) {
        _shield._defaultHeld.remove(remoteId);
      }
      rethrow;
    } finally {
      _connecting = false;
      _connectClient = null;
      _connectTicket = null;
      _connectFuture = null;
      done.complete();
      _releaseHeldIfOrphaned();
    }
  }

  /// Completes (never with an error) when the running [connect] ends; null
  /// when none runs. Lets a second client wait for it instead of failing with
  /// [ShieldErrorCode.connectInProgress].
  Future<void>? _connectFuture;

  /// Native connect; caller holds the GATT lock.
  Future<void> _connectLocked(Duration timeout, int generation) async {
    if (_needsRelease) {
      await _releaseStale();
      if (generation != _connectGeneration) throw _cancelledConnect();
    }
    _lastFailure = null;
    try {
      await BleShieldNative.connect(
        remoteId,
        timeout: timeout,
        platformConfig: _connectionConfig,
      );
    } on TimeoutException {
      await _releaseNative();
      throw ShieldError(
        ShieldErrorCode.connectTimeout,
        'no connection to $remoteId within $timeout',
        platform: _shield._platformName,
      );
    } catch (e) {
      await _releaseNative();
      if (generation != _connectGeneration) throw _cancelledConnect();
      throw _shield._map(e, ShieldOperation.connect,
          nativeCode: _lastFailure?.nativeErrorCode);
    }
    _needsOwnConnect = false;
    _setConnected(true);
  }

  /// The error of a connect that [disconnect], [dispose] or a
  /// [BleShieldClient.pauseGatt] with `abortConnect` cancelled.
  ShieldError _cancelledConnect() => _connectGeneration == _pauseAbortGeneration
      ? ShieldError(
          ShieldErrorCode.cancelled,
          'connect to $remoteId aborted by pauseGatt of client '
          '"$_pauseAbortClient"',
          client: _pauseAbortClient,
        )
      : const ShieldError(
          ShieldErrorCode.connectFailed,
          'connect cancelled by disconnect',
        );

  /// Aborts the running connect of [client] once the GATT lock was handed to
  /// it, as [disconnect] aborts a connect, without touching reconnection or
  /// the default client's mark. Returns when that connect has ended; null
  /// when there is none to abort (a connect that only waits is left held).
  Future<void>? _abortConnectOf(String client) {
    if (!_connecting || _connectClient != client) return null;
    if (_connectTicket?.granted != true) return null;
    final running = _connectFuture;
    _pauseAbortGeneration = ++_connectGeneration;
    _pauseAbortClient = client;
    unawaited(_releaseNative());
    return running;
  }

  /// Takes [client]'s [_connect] out of the GATT queue while it still waits
  /// (a [BleShieldClient.disconnect] or `dispose` that leaves other owners):
  /// it fails with [ShieldErrorCode.connectFailed], and a client that joined
  /// it runs its own connect.
  void _withdrawConnectOf(String client) {
    final ticket = _connectTicket;
    if (ticket == null || _connectClient != client) return;
    _shield._mutex.withdraw(
      ticket,
      ShieldError(
        ShieldErrorCode.connectFailed,
        'connect of $remoteId cancelled by client "$client"',
      ),
    );
  }

  /// Fails at once a [_connect] still waiting for the GATT lock (held by a
  /// pause or behind other operations), after [_connectGeneration] moved.
  void _withdrawWaitingConnect() {
    final ticket = _connectTicket;
    if (ticket != null) _shield._mutex.withdraw(ticket, _cancelledConnect());
  }

  /// Cancels a native attempt and releases the GATT client. Never throws.
  Future<void> _releaseNative() async {
    try {
      await BleShieldNative.disconnect(remoteId,
          timeout: _shield.releaseTimeout);
    } catch (_) {
      // The native layer already swallows and logs disconnect failures.
    }
  }

  /// Releases what [_needsRelease] marked, before a connect.
  Future<void> _releaseStale() async {
    _needsRelease = false;
    await _releaseNative();
    // With no client left, Android answers the disconnect before it posts the
    // event, which would then end the next connect. One more round trip lets
    // the event arrive first.
    try {
      await BleShieldNative.getConnectionState(remoteId);
    } catch (_) {
      // Only the ordering matters.
    }
  }

  /// Commanded disconnection; also releases the native GATT client.
  ///
  /// Cancels an armed or pending auto-reconnect attempt first, except in
  /// one case: with the default [rearm], on a device that is not connected and
  /// has no `connect` in flight, while [autoReconnect] is on, an attempt armed
  /// by a drop, a retry or the adapter coming back on is left alone. Nothing is
  /// cancelled and no native disconnect is issued, so the reconnection of that
  /// link loss survives. To stop it, pass `rearm: false` or turn
  /// [autoReconnect] off first. A drop not yet reported to the app counts as
  /// connected.
  ///
  /// On a connected device, if [autoReconnect] stays on, the drop this causes
  /// re-arms reconnection, unless [rearm] is false: then nothing arms
  /// reconnection (not the drop, not the adapter coming back on) until the
  /// device connects again by any path, or until [setAutoReconnect] is called.
  /// [autoReconnect] stays on, so a drop of the next session re-arms as usual.
  /// No timer is involved: the next connection is up to the app. A later
  /// `disconnect()` with the default [rearm] does not lift the suspension. If
  /// the disconnect throws and the device is still connected, there is no
  /// suspension: that session's drops re-arm, including a late drop of this
  /// same disconnect after a timeout (retry it if needed).
  ///
  /// A `connect` in flight is cancelled at once (it does not wait behind the
  /// GATT lock) and fails with [ShieldErrorCode.connectFailed].
  Future<void> disconnect({
    Duration timeout = const Duration(seconds: 35),
    bool rearm = true,
  }) async {
    _checkAlive();
    // No session to end, and the default keeps reconnection: leave the
    // attempt of the link loss alone (no cancel, no native disconnect).
    if (rearm && _keepsLinkLossAttempt()) return;
    // The session ends: named clients may take the device again.
    final wasHeld = _shield._defaultHeld.remove(remoteId);
    _connectGeneration++;
    // Before any await, so the drop this causes already sees it.
    if (!rearm) _rearmSuspended = true;
    _beforeDisconnect();
    _shield._start();
    if (_connecting) {
      // Abort the attempt that holds (or waits for) the lock.
      _withdrawWaitingConnect();
      await _releaseNative();
      return;
    }
    try {
      await _shield._mutex.protect(() async {
        try {
          await BleShieldNative.disconnect(remoteId, timeout: timeout);
        } catch (e) {
          throw _shield._map(e, ShieldOperation.disconnect);
        }
      });
      if (isConnected) {
        throw ShieldError(
          ShieldErrorCode.operationTimeout,
          '$remoteId still connected $timeout after disconnect',
          platform: _shield._platformName,
        );
      }
    } catch (_) {
      // The session survived: its real drops must still re-arm.
      if (!rearm && isConnected) _rearmSuspended = false;
      if (wasHeld && isConnected && _shield._defaultHeld.add(remoteId)) {
        _shield._mutex.reevaluate();
      }
      rethrow;
    }
  }

  static const _linkLossOrigins = {
    ReconnectOrigin.drop,
    ReconnectOrigin.retry,
    ReconnectOrigin.adapterOn,
  };

  /// A default `disconnect()` on a device with no link must not cancel the
  /// reconnection a link loss armed.
  bool _keepsLinkLossAttempt() {
    if (isConnected || _connecting || !_autoReconnect) return false;
    if (_armTimer != null) return _linkLossOrigins.contains(_armOrigin);
    if (_attemptPending) return _linkLossOrigins.contains(_pendingOrigin);
    return false;
  }

  void _beforeDisconnect() {
    _cancelArmed(ReconnectSkipReason.superseded);
    // The native disconnect that follows also cancels a pending request.
    _attemptGeneration++;
    _attemptPending = false;
    _needsRelease = false;
  }

  // ----------------------------------------------------------- reconnection

  bool _autoReconnect = false;
  Duration _reconnectDelay = const Duration(seconds: 3);
  Timer? _armTimer;
  ReconnectOrigin _armOrigin = ReconnectOrigin.kick;

  /// A reconnection request was handed to the OS and has not resolved.
  bool _attemptPending = false;

  /// Origin of the request pending in the OS (valid while [_attemptPending]).
  ReconnectOrigin _pendingOrigin = ReconnectOrigin.kick;

  /// A pending request or a link was forgotten (adapter lost) and may still
  /// exist natively; release it before connecting again.
  bool _needsRelease = false;
  int _attemptGeneration = 0;

  /// Set by `disconnect(rearm: false)`: nothing arms reconnection until the
  /// next connection or an explicit [setAutoReconnect].
  bool _rearmSuspended = false;

  final StreamController<ReconnectEvent> _reconnectEvents =
      StreamController<ReconnectEvent>.broadcast();

  /// Whether ble_shield keeps this device reconnecting.
  bool get autoReconnect => _autoReconnect;

  /// Every armed attempt: fired, skipped (with reason) or failed. For logs.
  Stream<ReconnectEvent> get reconnectEvents => _reconnectEvents.stream;

  /// Turns reconnection kept by ble_shield on or off.
  ///
  /// Enabled on a disconnected device, including one that never connected,
  /// an attempt is armed after [delay] (the "kick"); after every drop
  /// (connected → disconnected) another is armed. When the delay ends the
  /// attempt is skipped if meanwhile the device connected, received
  /// [disconnect], was disposed, had this turned off, or the adapter is not
  /// `on`. A failed attempt is reported on [reconnectEvents], never thrown,
  /// and re-armed. When the adapter comes back on, a disconnected device is
  /// re-armed too.
  ///
  /// The attempt is a pending OS request with no timeout: Android uses
  /// `autoConnect`; Apple uses a plain CoreBluetooth connect, which does not
  /// expire, re-issued by ble_shield after each drop (iOS 17+ hides drops of
  /// `autoConnect` peripherals from the app). It is issued under the GATT
  /// lock but does not hold it while pending.
  ///
  /// Turning it off cancels an armed attempt but leaves a pending OS request
  /// alone; [disconnect] cancels that (with this off, a `disconnect()` always
  /// does).
  ///
  /// After `disconnect(rearm: false)` no attempt is armed until the next
  /// connection or until this is called again; calling it lifts that
  /// suspension (and, enabled on a disconnected device, kicks as above).
  void setAutoReconnect(
    bool enabled, {
    Duration delay = const Duration(seconds: 3),
  }) {
    _checkAlive();
    _reconnectDelay = delay;
    _rearmSuspended = false; // explicit request from the app
    if (!enabled) {
      _autoReconnect = false;
      _cancelArmed(ReconnectSkipReason.disabled);
      // A pending OS request may still bring the link back: the mark then
      // stays until the request ends.
      _releaseHeldIfOrphaned();
      return;
    }
    _autoReconnect = true;
    _shield._start();
    if (!isConnected && _armTimer == null && !_attemptPending) {
      _arm(ReconnectOrigin.kick);
    }
  }

  void _arm(ReconnectOrigin origin) {
    if (_disposed) return;
    _armTimer?.cancel();
    _armOrigin = origin;
    _armTimer = Timer(_reconnectDelay, _fire);
  }

  void _cancelArmed(ReconnectSkipReason reason) {
    final timer = _armTimer;
    if (timer == null) return;
    timer.cancel();
    _armTimer = null;
    _emit(ReconnectEvent(remoteId, ReconnectOutcome.skipped, _armOrigin,
        skipReason: reason));
  }

  void _emit(ReconnectEvent event) {
    if (!_reconnectEvents.isClosed) _reconnectEvents.add(event);
  }

  void _fire() {
    _armTimer = null;
    final origin = _armOrigin;
    ReconnectSkipReason? skip;
    if (!_autoReconnect) {
      skip = ReconnectSkipReason.disabled;
    } else if (isConnected || _connecting || _attemptPending) {
      skip = ReconnectSkipReason.superseded;
    } else if (_shield._adapter.value != AdapterState.on) {
      skip = ReconnectSkipReason.adapterOff;
    }
    if (skip != null) {
      _emit(ReconnectEvent(remoteId, ReconnectOutcome.skipped, origin,
          skipReason: skip));
      return;
    }
    _emit(ReconnectEvent(remoteId, ReconnectOutcome.fired, origin));
    unawaited(_attempt(origin));
  }

  Future<void> _attempt(ReconnectOrigin origin) async {
    _attemptPending = true;
    _pendingOrigin = origin;
    final generation = ++_attemptGeneration;
    final outcome = Completer<Object?>(); // null = connected
    try {
      if (_needsRelease) await _releaseStale();
      await _shield._mutex.protect(() async {
        if (generation != _attemptGeneration || _disposed) return;
        // The request is issued synchronously by the native layer; the lock is
        // released without waiting for it to resolve.
        unawaited(BleShieldNative.connect(
          remoteId,
          timeout: _shield.pendingConnectWindow,
          autoConnect: _shield._isAndroid,
          platformConfig: _connectionConfig,
        ).then((_) => outcome.complete(null),
            onError: (Object e) => outcome.complete(e)));
      }, held: () => _shield._gattHeld(remoteId));
    } catch (e) {
      if (!outcome.isCompleted) outcome.complete(e);
    }
    if (!outcome.isCompleted && generation != _attemptGeneration) return;
    final error = await outcome.future;
    if (error == null) return; // connected; state came through the listener
    if (error is TimeoutException) return; // still pending in the OS
    if (generation != _attemptGeneration || _disposed) return; // superseded
    _attemptPending = false;
    _emit(ReconnectEvent(remoteId, ReconnectOutcome.failed, origin,
        error: _shield._map(error, ShieldOperation.connect,
            nativeCode: _lastFailure?.nativeErrorCode)));
    await _releaseNative();
    if (_autoReconnect && !isConnected && !_disposed && _armTimer == null) {
      _arm(ReconnectOrigin.retry);
    }
    _releaseHeldIfOrphaned();
  }

  /// Called by [BleShield] on adapter transitions.
  void _onAdapterChanged(bool on) {
    if (_disposed) return;
    if (!on) {
      if (_attemptPending) {
        _attemptPending = false;
        _needsRelease = true;
        _attemptGeneration++;
        _releaseHeldIfOrphaned();
      }
      return;
    }
    if (_autoReconnect &&
        !_rearmSuspended &&
        !isConnected &&
        _armTimer == null &&
        !_attemptPending) {
      _arm(ReconnectOrigin.adapterOn);
    }
  }

  // -------------------------------------------------------------- lifecycle

  void _checkAlive() {
    if (_disposed) {
      throw ShieldError(
        ShieldErrorCode.invalidArgument,
        'device $remoteId was disposed',
      );
    }
  }

  /// Releases this instance; [BleShield.device] returns a new one afterwards.
  /// Does not disconnect: call [disconnect] first if needed.
  ///
  /// GATT operations of this device still waiting for the lock (held by a
  /// pause or behind other operations) fail as disposed
  /// ([ShieldErrorCode.invalidArgument]) and never reach the device; the one
  /// running finishes. A [disconnect] already queued still runs.
  Future<void> dispose() async {
    if (_disposed) return;
    _connectGeneration++;
    _withdrawWaitingConnect();
    // Its GATT operations still waiting would run for a device that is gone.
    _shield._mutex.withdrawDevice(
      remoteId,
      () => ShieldError(
        ShieldErrorCode.invalidArgument,
        'device $remoteId was disposed',
      ),
    );
    _onDispose();
    _disposed = true;
    _shield._devices.remove(remoteId);
    _shield._defaultHeld.remove(remoteId);
    await _state.close();
    await _mtu.close();
    await _connectionParameters.close();
  }

  void _onDispose() {
    _cancelArmed(ReconnectSkipReason.disposed);
    _attemptGeneration++;
    if (_attemptPending || _needsRelease) {
      _attemptPending = false;
      _needsRelease = false;
      unawaited(_releaseNative());
    }
    unawaited(_reconnectEvents.close());
  }

  @override
  String toString() => 'ShieldDevice($remoteId, ${_state.value.name})';
}
