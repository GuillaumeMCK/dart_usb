import 'dart:async';
import 'dart:io';

import 'package:usb_gadget/usb_gadget.dart';

/// Borrows `g1` until killed, for gadget_test.dart.
Future<void> main(List<String> args) async {
  final [backup, udc] = args;
  final gadget = Gadget(
    id: const Id(vendor: 0x1209, product: 0x0001),
    configs: [
      Config(
        functions: [
          HidFunctionFs(
            name: 'borrower',
            reportDescriptor: const [
              0x06,
              0x00,
              0xFF,
              0x09,
              0x01,
              0xA1,
              0x01,
              0xC0,
            ],
            config: const .inputOnly(),
          ),
        ],
      ),
    ],
  );
  await gadget.borrow(
    'g1',
    backup: backup,
    udc: (await udcs()).firstWhere((controller) => controller.name == udc),
  );
  File('$backup.pid').writeAsStringSync('$pid');
  stdout.writeln('borrowed');
  await Completer<void>().future;
}
