// End to end: registers gadgets on a virtual controller and talks to them
// from the host side with usb_host, all on one Linux machine.
//
// Needs root, configfs and the dummy_hcd module:
//
//   sudo modprobe dummy_hcd libcomposite
//   sudo dart test test/gadget_test.dart
//
// Skipped when no `dummy_udc` controller is present.
@TestOn('linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:usb_gadget/usb_gadget.dart';
import 'package:usb_host/usb_host.dart' as host;

const _id = Id(vendor: 0x1209, product: 0x0001); // pid.codes test ID

Future<Udc?> _dummyUdc() async {
  try {
    return (await udcs())
        .where((u) => u.name.startsWith('dummy_udc'))
        .firstOrNull;
  } on GadgetException {
    return null;
  }
}

/// Registers [functions] on [udc] and opens the device from the host side.
Future<(Gadget, host.Device)> _connect(
  Udc udc,
  List<GadgetFunction> functions,
) async {
  final gadget = Gadget(
    id: _id,
    strings: {
      .enUS: const GadgetStrings(
        manufacturer: 'usb_gadget',
        product: 'Test',
        serialNumber: 'T1',
      ),
    },
    configs: [Config(description: 'Test', functions: functions)],
  );
  await gadget.bind(udc);
  addTearDown(gadget.remove);
  await gadget.udc?.awaitState(
    .configured,
    timeout: const Duration(seconds: 10),
  );
  return (gadget, await _openDevice());
}

/// Opens the test gadget from the host side, once the host sees it.
Future<host.Device> _openDevice() async {
  final usb = await host.Usb.initialize();
  final selector = host.DeviceSelector(
    vendorId: _id.vendor,
    productId: _id.product,
  );
  for (var attempt = 0; attempt < 50; attempt++) {
    if (await usb.findDevice([selector]) case final info?) {
      return info.open();
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError('the host never saw the gadget');
}

/// Runs [body], skipping the test if the kernel lacks the function driver.
Future<void> _needsDriver(Future<void> Function() body) async {
  try {
    await body();
  } on GadgetException catch (e) {
    if (e.kind == .unsupported || e.kind == .notFound) {
      markTestSkipped('function driver unavailable: $e');
      return;
    }
    rethrow;
  }
}

/// Creates a gadget the way Android does: `g1`, with the configuration `b.1`
/// and its functions linked as `f1`, `f2`.
Directory _androidGadget(Udc udc) {
  final g1 = Directory('/sys/kernel/config/usb_gadget/g1')..createSync();
  for (final path in [
    'strings/0x409',
    'configs/b.1',
    'configs/b.1/strings/0x409',
    'functions/acm.gs0',
    'functions/acm.gs1',
  ]) {
    Directory('${g1.path}/$path').createSync();
  }
  for (final (path, value) in _androidAttributes) {
    File('${g1.path}/$path').writeAsStringSync(value);
  }
  for (final (link, function) in [('f1', 'acm.gs1'), ('f2', 'acm.gs0')]) {
    Link('${g1.path}/configs/b.1/$link')
        .createSync('${g1.path}/functions/$function');
  }
  File('${g1.path}/UDC').writeAsStringSync(udc.name);
  addTearDown(() async {
    for (final gadget in await RegisteredGadget.all()) {
      if (gadget.name == 'g1') await gadget.remove();
    }
  });
  return g1;
}

const _androidAttributes = [
  ('idVendor', '0x22d9'),
  ('idProduct', '0x2765'),
  ('strings/0x409/manufacturer', 'OnePlus'),
  ('strings/0x409/product', 'Phone'),
  ('configs/b.1/MaxPower', '500'),
  ('configs/b.1/strings/0x409/configuration', 'mtp_adb'),
];

void _expectAndroidGadget(Directory g1, Udc udc) {
  String read(String path) =>
      File('${g1.path}/$path').readAsStringSync().trim();
  for (final (path, value) in _androidAttributes) {
    expect(read(path), value, reason: path);
  }
  expect(read('UDC'), udc.name);
  expect(
    {
      for (final link in Directory(
        '${g1.path}/configs/b.1',
      ).listSync(followLinks: false).whereType<Link>())
        link.path.split('/').last: link
            .resolveSymbolicLinksSync()
            .split('/')
            .last,
    },
    {'f1': 'acm.gs1', 'f2': 'acm.gs0'},
  );
  expect(
    Directory('${g1.path}/functions')
        .listSync()
        .map((function) => function.path.split('/').last),
    unorderedEquals(['acm.gs0', 'acm.gs1']),
  );
}

void main() async {
  final udc = await _dummyUdc();
  final skip = udc == null
      ? 'no dummy_udc controller (sudo modprobe dummy_hcd)'
      : false;

  group('kernel functions', skip: skip, () {
    test(
      'serial: the host reads the descriptors the gadget declared',
      () async {
        await _needsDriver(() async {
          final serial = SerialFunction();
          final (_, device) = await _connect(udc!, [serial]);
          expect(device.deviceDescriptor.id, _id);
          expect(serial.state, FunctionState.bound);
          expect(File(serial.devicePath).existsSync(), isTrue);
          final classes = device.activeConfiguration().altSettings.map(
            (a) => a.class_.type,
          );
          expect(classes, contains(ClassType.comm));
        });
      },
    );

    test('hid: report descriptor and input reports', () async {
      const reportDescriptor = [
        0x06,
        0x00,
        0xFF,
        0x09,
        0x01,
        0xA1,
        0x01,
        0x15,
        0x00,
        0x26,
        0xFF,
        0x00,
        0x75,
        0x08,
        0x95,
        0x04,
        0x09,
        0x01,
        0x81,
        0x02,
        0xC0,
      ];
      await _needsDriver(() async {
        final hid = HidFunction(
          reportDescriptor: reportDescriptor,
          reportLength: 4,
          noOutEndpoint: true,
        );
        final (_, device) = await _connect(udc!, [hid]);
        final interface = await device.detachAndClaimInterface(0);
        final read = await interface.controlIn(
          ControlIn(
            type: .standard,
            recipient: .interface,
            request: 0x06,
            value: 0x2200,
            length: reportDescriptor.length,
          ),
        );
        expect(read, reportDescriptor);

        final endpoint = interface.descriptor!.endpoints.single;
        final reports = interface.endpointIn(endpoint.address.value);
        hid.sendReport([1, 2, 3, 4]);
        expect(
          await reports.transfer(
            length: 4,
            timeout: const Duration(seconds: 2),
          ),
          [1, 2, 3, 4],
        );
      });
    });

    test('net: the gadget gets a network interface', () async {
      await _needsDriver(() async {
        final net = NetFunction(.ncm, deviceAddress: [0x02, 0, 0, 0, 0, 1]);
        await _connect(udc!, [net]);
        expect(net.interfaceName, isNotEmpty);
        expect(net.deviceAddress, [0x02, 0, 0, 0, 0, 1]);
      });
    });

    test('mass storage: serves a disk image', () async {
      final dir = await Directory.systemTemp.createTemp('usb_gadget');
      addTearDown(() => dir.delete(recursive: true));
      final image = File('${dir.path}/disk.img');
      await image.writeAsBytes(Uint8List(1024 * 1024));
      await _needsDriver(() async {
        final storage = MassStorageFunction([Lun(image.path)]);
        final (_, device) = await _connect(udc!, [storage]);
        final alt = device.activeConfiguration().altSettings.single;
        expect(alt.class_.type, ClassType.massStorage);
        expect(
          alt.endpoints.map((e) => e.transferType),
          everyElement(TransferType.bulk),
        );
      });
    });
  });

  group('custom function', skip: skip, () {
    late _Echo echo;
    late host.Interface interface;

    setUp(() async {
      echo = _Echo();
      final (_, device) = await _connect(udc!, [echo]);
      await echo.awaitState(.enabled, timeout: const Duration(seconds: 5));
      interface = await device.claimInterface(0);
    });

    test('bulk data comes back', () async {
      for (final size in [1, 100, 4000]) {
        final payload = Uint8List.fromList([
          for (var i = 0; i < size; i++) i & 0xFF,
        ]);
        expect(await _roundTrip(interface, payload), payload);
      }
    });

    test('vendor control requests reach onSetup and are answered', () async {
      await interface.controlOut(
        const ControlOut(
          type: .vendor,
          recipient: .interface,
          request: 1,
          data: [9, 8, 7],
        ),
      );
      final read = await interface.controlIn(
        const ControlIn(
          type: .vendor,
          recipient: .interface,
          request: 1,
          length: 64,
        ),
      );
      expect(read, [9, 8, 7]);
    });

    test('requests onSetup leaves unanswered stall', () async {
      await expectLater(
        interface.controlIn(
          const ControlIn(
            type: .vendor,
            recipient: .interface,
            request: 2,
            length: 8,
          ),
        ),
        throwsA(
          isA<host.UsbException>().having(
            (e) => e.kind,
            'kind',
            host.UsbErrorKind.transferStall,
          ),
        ),
      );
    });

    test('a late answer fails promptly instead of hanging', () async {
      await expectLater(
        interface.controlIn(
          const ControlIn(
            type: .vendor,
            recipient: .interface,
            request: 3,
            length: 8,
          ),
          timeout: const Duration(seconds: 8),
        ),
        throwsA(
          isA<host.UsbException>().having(
            (e) => e.kind,
            'kind',
            host.UsbErrorKind.transferStall,
          ),
        ),
      );
      final error = await echo.lateAnswer.future.timeout(
        const Duration(seconds: 5),
      );
      expect(
        error,
        isA<GadgetException>().having(
          (e) => e.kind,
          'kind',
          GadgetErrorKind.timedOut,
        ),
      );
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('onSetup can look up interface numbers without blocking', () async {
      final watch = Stopwatch()..start();
      final read = await interface.controlIn(
        const ControlIn(
          type: .vendor,
          recipient: .interface,
          request: 4,
          length: 1,
        ),
      );
      expect(read, [0]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('answers are truncated to the length the host asked for', () async {
      final read = await interface.controlIn(
        const ControlIn(
          type: .vendor,
          recipient: .interface,
          request: 5,
          length: 4,
        ),
      );
      expect(read, [0, 1, 2, 3]);
    });

    test('a request can only be answered once', () async {
      await interface.controlIn(
        const ControlIn(
          type: .vendor,
          recipient: .interface,
          request: 6,
          length: 1,
        ),
      );
      expect(
        await echo.secondAnswer.future.timeout(const Duration(seconds: 2)),
        isA<StateError>(),
      );
    });

    test('endpoint queries answer while a stream waits for data', () async {
      expect(
        await echo.epOut.maxPacketSize.timeout(const Duration(seconds: 1)),
        greaterThan(0),
      );
      expect(
        await echo.epOut.address.timeout(const Duration(seconds: 1)),
        greaterThan(0),
      );
    });

    test('one stream at a time', () {
      expect(() => echo.epOut.read(), throwsStateError);
    });
  });

  group('borrowed gadget', skip: skip, () {
    late Directory temp;
    late String backup;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('usb_gadget');
      backup = '${temp.path}/g1';
    });
    tearDown(() => temp.deleteSync(recursive: true));

    test('works in place of the other, which is then given back', () async {
      final g1 = _androidGadget(udc!);
      final echo = _Echo();
      final gadget = Gadget(
        id: _id,
        strings: {
          .enUS: const GadgetStrings(
            manufacturer: 'usb_gadget',
            product: 'Test',
            serialNumber: 'T1',
          ),
        },
        configs: [
          Config(description: 'Test', functions: [echo]),
        ],
      );
      await gadget.borrow('g1', backup: backup, udc: udc);
      addTearDown(gadget.remove);
      expect(File(backup).existsSync(), isTrue);

      await echo.awaitState(.enabled, timeout: const Duration(seconds: 10));
      final device = await _openDevice();
      expect(device.activeConfiguration().altSettings, hasLength(1));
      final interface = await device.claimInterface(0);
      final payload = Uint8List.fromList([1, 2, 3]);
      expect(await _roundTrip(interface, payload), payload);

      await gadget.remove();
      _expectAndroidGadget(g1, udc);
      expect(File(backup).existsSync(), isFalse);
    });

    test('is given back after the borrower is killed', () async {
      final g1 = _androidGadget(udc!);
      final borrower = await Process.start(Platform.resolvedExecutable, [
        'run',
        'test/borrower.dart',
        backup,
        udc.name,
      ]);
      addTearDown(() => borrower.kill(.sigkill));
      final errors = borrower.stderr.transform(systemEncoding.decoder).join();
      final borrowed = await borrower.stdout
          .transform(systemEncoding.decoder)
          .any((output) => output.contains('borrowed'));
      if (!borrowed) fail('not borrowed: ${await errors}');
      final pid = int.parse(File('$backup.pid').readAsStringSync());
      Process.killPid(pid, .sigkill);
      await borrower.exitCode;
      expect(File('${g1.path}/idVendor').readAsStringSync().trim(), '0x1209');

      expect(await Gadget.restoreBorrowed(backup), isTrue);
      _expectAndroidGadget(g1, udc);
      expect(await Gadget.restoreBorrowed(backup), isFalse);
    });

    test('is given back if it had no configuration', () async {
      final g1 = Directory('/sys/kernel/config/usb_gadget/g1')..createSync();
      addTearDown(() async {
        for (final gadget in await RegisteredGadget.all()) {
          if (gadget.name == 'g1') await gadget.remove();
        }
      });
      List<FileSystemEntity> entries(String name) =>
          Directory('${g1.path}/$name').listSync();

      // Twice: what the first leaves would be in the way of the second.
      for (var i = 0; i < 2; i++) {
        final echo = _Echo();
        final gadget = Gadget(
          id: _id,
          configs: [
            Config(description: 'Test', functions: [echo]),
          ],
        );
        addTearDown(gadget.remove);
        await gadget.borrow('g1', backup: backup, udc: udc);
        await echo.awaitState(.enabled, timeout: const Duration(seconds: 10));
        expect(entries('configs'), hasLength(1));

        await gadget.remove();
        expect(entries('configs'), isEmpty);
        expect(entries('functions'), isEmpty);
        expect(File(backup).existsSync(), isFalse);
      }
    });

    test('is left as it was if it cannot be borrowed', () async {
      final g1 = _androidGadget(udc!);
      final gadget = Gadget(
        id: _id,
        osDescriptor: const OsDescriptor(),
        configs: [
          Config(functions: [_Echo()]),
        ],
      );
      await expectLater(
        gadget.borrow('g1', backup: backup, udc: udc),
        throwsA(
          isA<GadgetException>().having(
            (e) => e.kind,
            'kind',
            GadgetErrorKind.invalidInput,
          ),
        ),
      );
      _expectAndroidGadget(g1, udc);
    });
  });

  group('custom function lifecycle', skip: skip, () {
    test('a paused stream holds the host off', () async {
      final function = CustomFunction(
        queueLength: 2,
        interfaces: const [
          CustomInterface(
            class_: .vendorSpecific(0, 0),
            endpoints: [EndpointTemplate(address: .out(.ep1), config: .bulk())],
          ),
        ],
      );
      final (_, device) = await _connect(udc!, [function]);
      await function.awaitState(.enabled, timeout: const Duration(seconds: 5));
      final interface = await device.claimInterface(0);
      final out = interface.endpointOut(
        interface.descriptor!.endpoints.single.address.value,
      );

      final received = <List<int>>[];
      final subscription =
          function.endpointOut(.ep1).stream(chunkSize: 512).listen(received.add)
            ..pause();
      addTearDown(subscription.cancel);
      // Paused before reading anything: no buffer is queued, so the host's
      // transfer is NAKed until it times out.
      await expectLater(
        out.transfer(
          data: [1, 2, 3],
          timeout: const Duration(milliseconds: 500),
        ),
        throwsA(isA<host.UsbException>()),
      );
      subscription.resume();
      await out.transfer(data: [4, 5, 6], timeout: const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(received, [
        [4, 5, 6],
      ]);
    });

    test('a function can be registered again after removal', () async {
      final echo = _Echo();
      for (var round = 0; round < 2; round++) {
        final (gadget, device) = await _connect(udc!, [echo]);
        await echo.awaitState(.enabled, timeout: const Duration(seconds: 5));
        final interface = await device.claimInterface(0);
        expect(await _roundTrip(interface, [round, 1, 2]), [round, 1, 2]);
        await gadget.remove();
        await echo.awaitState(.removed, timeout: const Duration(seconds: 2));
        await Future<void>.delayed(
          const Duration(milliseconds: 500),
        ); // let the host see it go
      }
    }, timeout: const Timeout(Duration(seconds: 40)));

    test('HidFunctionFs answers the HID requests and sends reports', () async {
      const reportDescriptor = [
        0x06,
        0x00,
        0xFF,
        0x09,
        0x01,
        0xA1,
        0x01,
        0x15,
        0x00,
        0x26,
        0xFF,
        0x00, //
        0x75, 0x08, 0x95, 0x04, 0x09, 0x01, 0x81, 0x02, 0xC0,
      ];
      final hid = HidFunctionFs(
        config: const .inputOnly(maxPacketSize: 4),
        reportDescriptor: reportDescriptor,
      );
      final (_, device) = await _connect(udc!, [hid]);
      await hid.awaitState(.enabled, timeout: const Duration(seconds: 5));
      final interface = await device.detachAndClaimInterface(0);
      final read = await interface.controlIn(
        ControlIn(
          type: .standard,
          recipient: .interface,
          request: 0x06,
          value: 0x2200,
          length: reportDescriptor.length,
        ),
      );
      expect(read, reportDescriptor);
      await interface.controlOut(
        const ControlOut(
          type: .class_,
          recipient: .interface,
          request: 0x0A,
          value: 0x0400,
        ),
      );
      expect(
        await interface.controlIn(
          const ControlIn(
            type: .class_,
            recipient: .interface,
            request: 0x02,
            length: 1,
          ),
        ),
        [4],
      );

      final reports = interface.endpointIn(
        interface.descriptor!.endpoints.single.address.value,
      );
      await hid.epIn.write([1, 2, 3, 4]);
      expect(
        await reports.transfer(length: 4, timeout: const Duration(seconds: 2)),
        [1, 2, 3, 4],
      );
    });

    test('a long-running onEnable does not hold up control requests', () async {
      final pad = _Pad();
      final (gadget, device) = await _connect(udc!, [pad]);
      await pad.awaitState(.enabled, timeout: const Duration(seconds: 5));
      final interface = await device.detachAndClaimInterface(0);
      final reports = interface.endpointIn(
        interface.descriptor!.endpoints.single.address.value,
      );
      expect(
        await reports.transfer(length: 4, timeout: const Duration(seconds: 2)),
        hasLength(4),
      );

      // onEnable is still sending; requests are answered meanwhile.
      Future<List<int>> getProtocol() => interface.controlIn(
        const ControlIn(
          type: .class_,
          recipient: .interface,
          request: 0x03,
          length: 1,
        ),
      );
      expect(await getProtocol(), [1]);
      await interface.controlOut(
        const ControlOut(type: .class_, recipient: .interface, request: 0x0B),
      );
      expect(pad.bootProtocol, isTrue);
      expect(await getProtocol(), [0]);
      // An invalid report type stalls instead of throwing.
      await expectLater(
        interface.controlIn(
          const ControlIn(
            type: .class_,
            recipient: .interface,
            request: 0x01,
            length: 4,
          ),
        ),
        throwsA(anything),
      );
      expect(pad.errors, isEmpty);

      await gadget.remove();
      await pad.sending!.timeout(const Duration(seconds: 2));
    });
  });
}

/// A HID function that sends reports from onEnable until disabled.
final class _Pad() extends HidFunctionFs {
  this
    : super(
        config: const .inputOnly(maxPacketSize: 4),
        reportDescriptor: const [
          0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01, 0x15, 0x00, 0x26, //
          0xFF, 0x00, 0x75, 0x08, 0x95, 0x04, 0x09, 0x01, 0x81, 0x02, 0xC0,
        ],
      );

  Future<void>? sending;
  final errors = <Object>[];

  @override
  void onEnable() => sending = epIn.writeWhile(
    condition: () => state == .enabled,
    data: () => [1, 2, 3, 4],
    interval: const Duration(milliseconds: 10),
  );

  @override
  List<int> onGetReport(HidReportType type, int reportId) => [1, 2, 3, 4];

  @override
  void onError(Object error, StackTrace stack) => errors.add(error);
}

/// Sends [payload] out and reads the echo back.
Future<List<int>> _roundTrip(
  host.Interface interface,
  List<int> payload,
) async {
  final alt = interface.descriptor!;
  final out = interface.endpointOut(
    alt.endpoints.firstWhere((e) => e.direction == .out).address.value,
  );
  final in_ = interface.endpointIn(
    alt.endpoints.firstWhere((e) => e.direction == .in_).address.value,
  );
  try {
    await out.transfer(data: payload);
    return await in_.transfer(
      length: 16_384,
      timeout: const Duration(seconds: 2),
    );
  } finally {
    out.dispose();
    in_.dispose();
  }
}

/// The test function: echoes bulk data, and answers vendor requests by
/// number (1 store/load, 2 left unanswered, 3 answered too late, 4 own
/// interface number, 5 oversized answer, 6 answered twice).
class _Echo() extends CustomFunction {
  this
    : super(
        interfaces: const [
          CustomInterface(
            class_: .vendorSpecific(0, 0),
            name: 'echo',
            endpoints: [
              EndpointTemplate(address: .in_(.ep1), config: .bulk()),
              EndpointTemplate(address: .out(.ep2), config: .bulk()),
            ],
          ),
        ],
      );

  late final epIn = endpointIn(.ep1);
  late final epOut = endpointOut(.ep2);
  final lateAnswer = Completer<Object>();
  final secondAnswer = Completer<Object>();
  var _stored = <int>[];

  @override
  void onEnable() => epOut.stream().asyncMap(epIn.writeAndFlush).listen(null);

  @override
  Future<void> onSetup(ControlRequest request) async {
    switch (request) {
      case final ControlOutRequest r when r.setup.request == 1:
        _stored = await r.receive();
      case final ControlInRequest r when r.setup.request == 1:
        await r.send(_stored);
      case final ControlInRequest r when r.setup.request == 3:
        await Future<void>.delayed(const Duration(seconds: 5));
        try {
          await r.send([1]);
        } on Object catch (e) {
          lateAnswer.complete(e);
        }
      case final ControlInRequest r when r.setup.request == 4:
        await r.send([interfaceNumber(0)]);
      case final ControlInRequest r when r.setup.request == 5:
        await r.send(List.generate(10, (i) => i));
      case final ControlInRequest r when r.setup.request == 6:
        await r.send([1]);
        try {
          await r.send([2]);
        } on Object catch (e) {
          secondAnswer.complete(e);
        }
      default:
    }
  }
}
