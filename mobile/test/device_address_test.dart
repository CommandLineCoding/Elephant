import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/services/signal/device_address.dart';

void main() {
  group('a device id', () {
    test('is main for the first device and d<number> for the others', () {
      expect(deviceIdFor(1), 'main');
      expect(deviceIdFor(2), 'd2');
      expect(deviceIdFor(255), 'd255');
    });

    test('goes back to its number', () {
      for (var n = 1; n <= 255; n++) {
        expect(deviceNumberOf(deviceIdFor(n)), n);
      }
    });

    test('is not made of anything else', () {
      for (final id in [
        '',
        'd',
        'd1',
        'd0',
        'd256',
        'd02',
        'd+2',
        'd-3',
        'D2',
        'd 2',
        'phone',
        'main2',
        'Main',
        'd2x',
      ]) {
        expect(deviceNumberOf(id), isNull, reason: id);
      }
    });
  });

  group('the key a session is saved under', () {
    test('is the name alone for the first device, as it always was', () {
      expect(storeKeyFor('user-1', 1), 'user-1');
    });

    test('adds the device for the others', () {
      expect(storeKeyFor('user-1', 2), 'user-1/2');
      expect(storeKeyFor('user-1', 5), 'user-1/5');
    });

    test('keeps one person\'s devices apart from each other', () {
      final keys = {for (var d = 1; d <= 5; d++) storeKeyFor('u', d)};
      expect(keys, hasLength(5));
    });

    test('says which device a saved key is for', () {
      expect(deviceOfStoreKey('u', 'u'), 1);
      expect(deviceOfStoreKey('u', 'u/3'), 3);
    });

    test('says nothing for another person\'s key', () {
      expect(deviceOfStoreKey('u', 'v'), isNull);
      expect(deviceOfStoreKey('u', 'v/3'), isNull);
      expect(deviceOfStoreKey('u', 'uu'), isNull);
      expect(deviceOfStoreKey('u', 'u/'), isNull);
      expect(deviceOfStoreKey('u', 'u/x'), isNull);
      expect(deviceOfStoreKey('u', 'u/1'), isNull); // device 1 has no suffix
    });
  });
}
