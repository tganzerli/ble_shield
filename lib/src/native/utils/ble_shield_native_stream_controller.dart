import 'dart:async';

/// Lazily created broadcast StreamController.
///
/// The underlying controller is created on first use and stays open when the
/// last listener cancels, so a [Stream] obtained earlier keeps delivering to
/// new listeners. A broadcast stream with no listener drops events, so an
/// idle controller holds nothing. [initialEvent] runs every time the stream
/// goes from no listener to one. Only an explicit [close] ends it.
class BleShieldNativeStreamController<T> {
  Future<T> Function()? initialEvent;
  BleShieldNativeStreamController({this.initialEvent});

  StreamController<T>? _streamController;

  Stream<T> get stream {
    _setupStreamIfRequired();
    return _streamController!.stream;
  }

  bool get isClosed => _streamController?.isClosed ?? true;

  void add(T data) => _streamController?.add(data);

  void addError(Object error) => _streamController?.addError(error);

  void close() {
    _streamController?.close();
    _streamController = null;
  }

  void _setupStreamIfRequired() {
    if (_streamController != null) return;

    _streamController = StreamController.broadcast(
      onListen: () async {
        try {
          T? event = await initialEvent?.call();
          if (event != null) add(event);
        } catch (_) {}
      },
    );
  }
}
