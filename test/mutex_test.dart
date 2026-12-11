import 'dart:async';

import 'package:ble_shield/src/mutex.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/helpers.dart';

void main() {
  late GattMutex mutex;
  late List<String> order;

  setUp(() {
    mutex = GattMutex();
    order = [];
  });

  Future<void> op(String name, {bool Function()? held, Future<void>? gate}) =>
      mutex.protect(() async {
        order.add('$name+');
        if (gate != null) await gate;
        order.add('$name-');
      }, held: held);

  test('without held operations the order is FIFO, one at a time', () async {
    await Future.wait([op('a'), op('b'), op('c')]);
    expect(order, ['a+', 'a-', 'b+', 'b-', 'c+', 'c-']);
    expect(mutex.pending, 0);
  });

  test('a held operation keeps its place; the ones behind it go first',
      () async {
    var paused = true;
    final gate = Completer<void>();
    final first = op('first', gate: gate.future);
    final held1 = op('held1', held: () => paused);
    final next = op('next');
    final held2 = op('held2', held: () => paused);
    expect(mutex.pending, 4);
    gate.complete();
    await Future.wait([first, next]);
    await settle();
    expect(order, ['first+', 'first-', 'next+', 'next-']);
    expect(mutex.pending, 2, reason: 'held operations still count');

    paused = false;
    mutex.reevaluate();
    await Future.wait([held1, held2]);
    expect(order.skip(4), ['held1+', 'held1-', 'held2+', 'held2-']);
    expect(mutex.pending, 0);
  });

  test('the test is asked at dispatch, so a pause catches a queued operation',
      () async {
    var paused = false;
    final gate = Completer<void>();
    final first = op('first', gate: gate.future);
    final queued = op('queued', held: () => paused);
    final other = op('other');
    paused = true; // after queueing
    gate.complete();
    await Future.wait([first, other]);
    await settle();
    expect(order, ['first+', 'first-', 'other+', 'other-']);
    paused = false;
    mutex.reevaluate();
    await queued;
    expect(order.last, 'queued-');
  });

  test('an operation holding the lock finishes when it becomes held', () async {
    var paused = false;
    final gate = Completer<void>();
    final running = op('running', held: () => paused, gate: gate.future);
    final next = op('next');
    await settle();
    paused = true;
    gate.complete();
    await Future.wait([running, next]);
    expect(order, ['running+', 'running-', 'next+', 'next-']);
  });

  test('reevaluate while the lock is held waits for the release', () async {
    final gate = Completer<void>();
    final first = op('first', gate: gate.future);
    final second = op('second');
    await settle();
    mutex.reevaluate();
    await settle();
    expect(order, ['first+']);
    gate.complete();
    await Future.wait([first, second]);
    expect(order, ['first+', 'first-', 'second+', 'second-']);
  });

  test('a ticket is granted when the lock is handed over, before the body',
      () async {
    final gate = Completer<void>();
    final first = op('first', gate: gate.future);
    final ticket = GattTicket();
    var grantedInBody = false;
    final second = mutex.protect(() async {
      grantedInBody = ticket.granted;
    }, ticket: ticket);
    await settle();
    expect(ticket.granted, isFalse);
    gate.complete();
    await first;
    expect(ticket.granted, isTrue);
    await second;
    expect(grantedInBody, isTrue);
  });

  test('withdraw fails a waiting operation without running it', () async {
    var paused = true;
    final gate = Completer<void>();
    final first = op('first', gate: gate.future);
    final ticket = GattTicket();
    final held = mutex.protect(() async => order.add('withdrawn'),
        held: () => paused, ticket: ticket);
    final next = op('next');
    final failed = expectLater(held, throwsStateError);
    expect(mutex.withdraw(ticket, StateError('gone')), isTrue);
    await failed;
    expect(mutex.withdraw(ticket, StateError('again')), isFalse);
    gate.complete();
    await Future.wait([first, next]);
    paused = false;
    mutex.reevaluate();
    await settle();
    expect(order, ['first+', 'first-', 'next+', 'next-']);
    expect(mutex.pending, 0);
  });

  test('withdrawDevice fails the waiting operations of one device only',
      () async {
    var paused = true;
    final gate = Completer<void>();
    final running = mutex.protect(() async {
      order.add('x-running+');
      await gate.future;
      order.add('x-running-');
    }, ticket: GattTicket(device: 'x'));
    Future<void> on(String device, String name) =>
        mutex.protect(() async => order.add(name),
            held: () => paused, ticket: GattTicket(device: device));
    final x1 = on('x', 'x1');
    final y1 = on('y', 'y1');
    final x2 = on('x', 'x2');
    final plain = op('plain');
    final failed = Future.wait([
      expectLater(x1, throwsStateError),
      expectLater(x2, throwsStateError),
    ]);
    var built = 0;
    expect(
        mutex.withdrawDevice('x', () {
          built++;
          return StateError('gone');
        }),
        2);
    await failed;
    expect(built, 2, reason: 'one error per operation');
    expect(mutex.withdrawDevice('x', () => StateError('again')), 0);
    gate.complete();
    await Future.wait([running, plain]);
    paused = false;
    mutex.reevaluate();
    await y1;
    expect(order, ['x-running+', 'x-running-', 'plain+', 'plain-', 'y1']);
    expect(mutex.pending, 0);
  });

  test('a failing operation releases the lock', () async {
    final failing = mutex.protect<void>(() async => throw StateError('x'));
    final next = op('next');
    await expectLater(failing, throwsStateError);
    await next;
    expect(order, ['next+', 'next-']);
    expect(mutex.pending, 0);
  });
}
