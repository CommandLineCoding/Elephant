import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/services/signal/device_directory.dart';
import 'package:mobile/services/signal/own_device.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('the device directory', () {
    test('knows nothing about someone it was never told about', () async {
      expect(await DeviceDirectory().devicesOf('alice'), isNull);
    });

    test(
      'remembers a person\'s devices, lowest first, without repeats',
      () async {
        final dir = DeviceDirectory();
        await dir.remember('alice', [3, 1, 2, 3]);
        expect(await dir.devicesOf('alice'), [1, 2, 3]);
      },
    );

    test('keeps what it learned across a restart', () async {
      await DeviceDirectory().remember('alice', [1, 2]);
      expect(await DeviceDirectory().devicesOf('alice'), [1, 2]);
    });

    test('treats a user id in any letter case as the same person', () async {
      final dir = DeviceDirectory();
      await dir.remember('ALICE-1', [1, 2]);
      expect(await dir.devicesOf('alice-1'), [1, 2]);
    });

    test('replaces a list when told a new one', () async {
      final dir = DeviceDirectory();
      await dir.remember('alice', [1]);
      await dir.remember('alice', [1, 2]);
      expect(await dir.devicesOf('alice'), [1, 2]);
    });

    test('keeps people apart', () async {
      final dir = DeviceDirectory();
      await dir.remember('alice', [1, 2]);
      await dir.remember('bob', [1]);
      expect(await dir.devicesOf('bob'), [1]);
      expect(await dir.devicesOf('alice'), [1, 2]);
    });

    test('can forget one person or everyone', () async {
      final dir = DeviceDirectory();
      await dir.remember('alice', [1, 2]);
      await dir.remember('bob', [1]);
      await dir.forget('alice');
      expect(await dir.devicesOf('alice'), isNull);
      expect(await dir.devicesOf('bob'), [1]);
      await dir.clear();
      expect(await dir.devicesOf('bob'), isNull);
      expect(await DeviceDirectory().devicesOf('bob'), isNull);
    });

    test('asks again rather than fail on saved data it can\'t read', () async {
      SharedPreferences.setMockInitialValues({'device_directory': 'not json'});
      expect(await DeviceDirectory().devicesOf('alice'), isNull);
    });
  });

  group('this device\'s own number', () {
    test('is 1 for a phone that was never linked', () async {
      final own = OwnDevice();
      expect(await own.number(), 1);
      expect(await own.id(), 'main');
    });

    test('is the number it was given, kept across a restart', () async {
      await OwnDevice().set(3);
      final again = OwnDevice();
      expect(await again.number(), 3);
      expect(await again.id(), 'd3');
    });

    test('goes back to 1 when reset', () async {
      final own = OwnDevice();
      await own.set(4);
      await own.reset();
      expect(await own.number(), 1);
      expect(await OwnDevice().number(), 1);
    });

    test('is 1 if what was saved makes no sense', () async {
      for (final bad in [0, -1, 256, 1000]) {
        SharedPreferences.setMockInitialValues({'device_number': bad});
        expect(await OwnDevice().number(), 1, reason: '$bad');
      }
    });
  });
}
