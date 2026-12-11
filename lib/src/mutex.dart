import 'dart:async';

/// FIFO async lock. One instance per [BleShield] serializes every GATT
/// operation of every device, connect included.
///
/// An operation may carry a `held` test, asked each time the lock is free and
/// the operation is next in line. While it answers true the operation keeps
/// its place in the queue and the ones behind it go first
/// (`BleShieldClient.pauseGatt`). Without held operations the order is plain
/// FIFO.
class GattMutex {
  final List<GattTicket> _queue = [];
  bool _locked = false;

  /// Operations holding or waiting for the lock, held ones included.
  int get pending => _queue.length + (_locked ? 1 : 0);

  /// Runs [body] under the lock. [ticket] tells the caller when the lock is
  /// handed to it ([GattTicket.granted], set synchronously, before [body]
  /// runs) and lets it [withdraw] the operation while it waits.
  Future<T> protect<T>(
    Future<T> Function() body, {
    bool Function()? held,
    GattTicket? ticket,
  }) {
    final t = ticket ?? GattTicket();
    t._held = held;
    _queue.add(t);
    _dispatch();
    return t._turn.future.then((_) async {
      try {
        return await body();
      } finally {
        _locked = false;
        _dispatch();
      }
    });
  }

  /// Takes a waiting operation out of the queue: its [protect] fails with
  /// [error] and its body never runs. False when it already has the lock or
  /// is not queued.
  bool withdraw(GattTicket ticket, Object error) {
    if (!_queue.remove(ticket)) return false;
    ticket._turn.completeError(error);
    return true;
  }

  /// Takes out every waiting operation of [device] (see [GattTicket.device]):
  /// their [protect] fails with the error [error] builds and their bodies
  /// never run. The operation holding the lock is not in the queue and
  /// finishes. Returns how many were taken out.
  int withdrawDevice(String device, Object Function() error) {
    final out = [
      for (final t in _queue)
        if (t.device == device) t,
    ];
    for (final t in out) {
      _queue.remove(t);
      t._turn.completeError(error());
    }
    return out.length;
  }

  /// Asks the held operations again. Call it when something they depend on
  /// changed (a client resumed, a device changed owners).
  void reevaluate() => _dispatch();

  void _dispatch() {
    if (_locked) return;
    for (var i = 0; i < _queue.length; i++) {
      final ticket = _queue[i];
      if (ticket._held?.call() ?? false) continue;
      _queue.removeAt(i);
      _locked = true;
      ticket.granted = true;
      ticket._turn.complete();
      return;
    }
  }
}

/// One operation's place in a [GattMutex].
class GattTicket {
  GattTicket({this.device});

  /// The device this operation works on, for [GattMutex.withdrawDevice].
  /// Null for an operation that is not taken out with its device's.
  final String? device;

  /// The lock was handed to this operation (its body may not have run yet).
  bool granted = false;

  bool Function()? _held;
  final Completer<void> _turn = Completer<void>();
}
