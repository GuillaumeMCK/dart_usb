# usb_gadget

[![Apache 2.0 license](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)

Turn a Linux device with a USB device controller (UDC) into a USB
peripheral: keyboard, storage, network adapter, serial port, sound card,
camera, or your own protocol implemented in Dart.

It bridges the Rust [usb-gadget](https://github.com/surban/usb-gadget) crate
with [flutter_rust_bridge](https://cjycode.com/flutter_rust_bridge/) and Dart
build hooks: configfs setup and FunctionFS I/O (with the kernel's
asynchronous I/O, several transfers in flight) run in Rust, while gadgets,
functions and control requests are plain Dart. USB types and descriptors
come from [`usb_models`](../usb_models) (re-exported), shared with the
host-side [`usb_host`](../usb_host).

Boards with a UDC include the Raspberry Pi 4/5 and Zero 2 W; most PCs have
none. Linux's `dummy_hcd` module adds a virtual one for testing.

## Requirements

- Linux with configfs gadget support (`CONFIG_USB_CONFIGFS`), run as root.
- A Rust toolchain ([rustup](https://rustup.rs)): the build hook compiles the
  bridge on first build. No C libraries are needed.

```sh
sudo modprobe libcomposite
sudo mount -t configfs none /sys/kernel/config  # if not already mounted
```

### Running as root

Build as yourself with [`dart build cli`](https://dart.dev/tools/dart-build)
and run only the result as root. `sudo dart run` fails: build hooks only see
a few variables, `PATH` and `HOME` among them
([hooks](https://dart.dev/tools/hooks)), and sudo resets both, so the hook
can't find your `rustup`.

```sh
dart build cli -t bin/my_gadget.dart -o build/my_gadget
sudo build/my_gadget/bundle/bin/my_gadget
```

## Kernel functions

The kernel implements the function; you configure it, and subclass it to
add your own behaviour:

```dart
import 'dart:typed_data';

import 'package:usb_gadget/usb_gadget.dart';

class Keyboard extends HidFunction {
  Keyboard() : super(reportDescriptor: keyboardReportDescriptor, reportLength: 8, subClass: 1, protocol: 1);

  void sendKey(int keyCode) => this
    ..sendReport(Uint8List(8)..[2] = keyCode)
    ..sendReport(Uint8List(8));
}

Future<void> main() async {
  final keyboard = Keyboard();
  final gadget = Gadget(
    id: const Id(vendor: 0x1209, product: 0x0001),
    strings: {.enUS: const GadgetStrings(manufacturer: 'ACME', product: 'Keyboard')},
    configs: [Config(description: 'Keyboard', functions: [keyboard])],
  );

  try {
    await gadget.bind(); // the default controller
    await gadget.udc?.awaitState(.configured);
    keyboard.sendKey(0x0B); // h
  } finally {
    await gadget.remove();
  }
}
```

| Function | Class | Kernel option |
| --- | --- | --- |
| HID | `HidFunction` | `CONFIG_USB_CONFIGFS_F_HID` |
| Mass storage | `MassStorageFunction` | `CONFIG_USB_CONFIGFS_MASS_STORAGE` |
| Network (ECM, EEM, NCM, RNDIS) | `NetFunction` | `CONFIG_USB_CONFIGFS_{ECM,ECM_SUBSET,EEM,NCM,RNDIS}` |
| Serial (ACM, generic) | `SerialFunction` | `CONFIG_USB_CONFIGFS_{ACM,SERIAL}` |
| MIDI | `MidiFunction` | `CONFIG_USB_CONFIGFS_F_MIDI` |
| Printer | `PrinterFunction` | `CONFIG_USB_CONFIGFS_F_PRINTER` |
| Audio (UAC1, UAC2) | `AudioFunction.uac1` / `.uac2` | `CONFIG_USB_CONFIGFS_F_UAC{1,2}` |
| Video (UVC) | `VideoFunction` | `CONFIG_USB_CONFIGFS_F_UVC` |
| Loopback, source/sink | `LoopbackFunction`, `SourceSinkFunction` | `CONFIG_USB_ZERO` |
| Any other driver | `OtherFunction` | |

## Custom functions

A `CustomFunction` is implemented in Dart through FunctionFS
(`CONFIG_USB_CONFIGFS_F_FS`). Declare its interfaces with `usb_models`'
`EndpointTemplate`s, then override the hooks you need:

```dart
class Echo extends CustomFunction {
  Echo()
    : super(
        interfaces: const [
          CustomInterface(
            class_: .vendorSpecific(0, 0),
            endpoints: [
              EndpointTemplate(address: .in_(.ep1), config: .bulk()),
              EndpointTemplate(address: .out(.ep2), config: .bulk()),
            ],
          ),
        ],
      );

  late final epIn = endpointIn(.ep1);
  late final epOut = endpointOut(.ep2);

  @override
  void onEnable() => epOut.stream().listen(epIn.write);

  @override
  Future<void> onSetup(ControlRequest request) async {
    switch (request) {
      case final ControlInRequest r when r.setup.type == .vendor:
        await r.send([1, 2, 3]);
      default: // unanswered requests are stalled
    }
  }
}
```

- **Hooks:** `onBind`, `onUnbind`, `onEnable`, `onDisable`, `onSuspend`,
  `onResume` and `onSetup`, plain or `async`. Events arrive in order;
  lifecycle hooks are started and not awaited, so `onEnable` can keep
  sending until the host disables the function. `onSetup` is awaited.
  Errors from any hook go to `onError` (by default the zone's uncaught
  error handler). `state` and `awaitState(.enabled)` follow the lifecycle.
- **Control requests** are answered once with `send`, `receive`, `ack` or
  `halt`; `send` truncates to the length the host asked for. A request
  still unanswered when `onSetup` completes is stalled, and unanswered ones
  are stalled after 4.5 seconds anyway. `interfaceNumber(i)` doesn't
  block, so `onSetup` can check `setup.index` against it.
- **Endpoints:** `epIn.write` queues data (`flush` waits for it),
  `epIn.writeWhile` sends periodically, `epOut.read` reads one transfer,
  `epOut.stream()` keeps buffers queued. Start streams in `onEnable`; they
  end when the host disables the function, and pausing one holds the host
  off instead of buffering in Dart.
- **`HidFunctionFs`** is a ready-made HID custom function: it answers the
  HID class requests and calls `onGetReport`, `onSetReport`, `onSetIdle`
  and `onSetProtocol`. `interfaceProtocol` is `bInterfaceProtocol`
  (1 keyboard, 2 mouse); `bootProtocol` is what the host selected. See [the gamepad example](example/bin/gamepad.dart).
- **Registering again** after `remove()` starts the function afresh;
  registering a gadget that is already registered throws `StateError`.

## Examples

See [example/](example): a keyboard, a gamepad implemented as a custom
function, a USB drive, and a bulk echo gadget with a `usb_host` host program.
The examples are a package of their own; on the board:

```sh
cd example
dart build cli -t bin/pong.dart -o build/pong
sudo build/pong/bundle/bin/pong
```

Then, on the computer it's plugged into, `dart run bin/ping.dart`.

## Testing

`test/models_test.dart` runs anywhere. `test/native_test.dart` loads the
native library on any Linux machine. `test/gadget_test.dart` registers
gadgets on the virtual `dummy_hcd` controller and talks to them with
`usb_host`; it needs root and a kernel with `dummy_hcd`, which most
distributions (Raspberry Pi OS included) don't ship. CI runs it as root in a
[virtme-ng](https://github.com/arighi/virtme-ng) VM with its own kernel
([workflow](../../.github/workflows/usb_gadget.yml)). To do the same on a
Linux x86-64 machine:

```sh
tool/ci/build-kernel.sh                       # once
dart test test/models_test.dart               # builds the native code
tool/ci/vm-run.sh dart test test/gadget_test.dart
```

On a board, test against a real host with the [examples](example).

## Regenerating the bindings

The Rust API lives in `rust/src/api`. Regenerate the Dart side with
`flutter_rust_bridge_codegen generate`. The crate only builds for Linux, so
on another OS point cargo at a Linux target, with a C cross-compiler for
that target (used by a dependency's build script):

```sh
CARGO_BUILD_TARGET=aarch64-unknown-linux-gnu \
CC_aarch64_unknown_linux_gnu=<linux cross C compiler> \
  flutter_rust_bridge_codegen generate
```

## Android

The bridge builds for Android: usb-gadget 1.3 only compiles for
`target_os = "linux"`, so `rust/vendor/usb-gadget` carries a copy patched to
accept Android too (see its `ANDROID.patch.md`). Running a Dart program on a
rooted phone is untested.

## Credits

- [usb-gadget](https://github.com/surban/usb-gadget) by Sebastian Urban, which
  does the work underneath.
- [python-functionfs](https://github.com/vpelletier/python-functionfs)
- [Linux USB gadget API](https://www.kernel.org/doc/html/latest/driver-api/usb/gadget.html)
