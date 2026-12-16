import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/device_notice.dart';
import 'package:mobile/core/message_payload.dart';

void main() {
  group('the added-a-device notice', () {
    test('goes back to the devices it was made from', () {
      final content = deviceAddedContent([2, 3]);
      final payload = MessagePayload.split(content).payload;
      expect(payload?.kind, deviceAddedKind);
      expect(deviceAddedOf(payload), [2, 3]);
    });

    test('says who added how many', () {
      expect(
        deviceAddedText('Asha', 1),
        'Asha added a device. Check their safety number.',
      );
      expect(
        deviceAddedText('Asha', 2),
        'Asha added 2 devices. Check their safety number.',
      );
      expect(
        MessagePayload.split(deviceAddedContent([4])).text,
        'A device was added. Check the safety number.',
      );
      expect(
        MessagePayload.split(deviceAddedContent([4, 5])).text,
        '2 devices were added. Check the safety number.',
      );
    });

    test('is not any other message', () {
      expect(deviceAddedOf(null), isNull);
      final other = MessagePayload.split(
        MessagePayload.encode('timer', {'seconds': 60}, text: 'x'),
      ).payload;
      expect(deviceAddedOf(other), isNull);
      // Even one that happens to carry a list of devices.
      final lookalike = MessagePayload.split(
        MessagePayload.encode('timer', {
          'seconds': 60,
          'devices': [2],
        }, text: 'x'),
      ).payload;
      expect(deviceAddedOf(lookalike), isNull);
    });

    test('ignores device numbers that make no sense', () {
      final content = MessagePayload.encode(deviceAddedKind, {
        'devices': [2, 0, 256, 'x', 3],
      }, text: 'x');
      expect(deviceAddedOf(MessagePayload.split(content).payload), [2, 3]);
      final bad = MessagePayload.encode(deviceAddedKind, {
        'devices': 'nope',
      }, text: 'x');
      expect(deviceAddedOf(MessagePayload.split(bad).payload), isNull);
    });
  });

  group('what was known before the list was fetched', () {
    test('is the list that was kept', () {
      expect(devicesKnownBefore(listed: [1, 2], hasFirstSession: true), [1, 2]);
      expect(devicesKnownBefore(listed: [2], hasFirstSession: false), [2]);
    });

    test('is the first device for a contact with a session and no list', () {
      expect(devicesKnownBefore(listed: null, hasFirstSession: true), [1]);
    });

    test('is nothing for a contact met now, so nothing is "added"', () {
      final before = devicesKnownBefore(listed: null, hasFirstSession: false);
      expect(before, isNull);
      expect(devicesAdded(before, [1, 2, 3]), isNull);
    });
  });

  group('which devices were added', () {
    test('are the new ones, lowest first', () {
      expect(devicesAdded([1, 2], [1, 2, 4, 3]), [3, 4]);
      expect(devicesAdded([1], [1]), isEmpty);
    });

    test('are none when the first list was never known', () {
      expect(devicesAdded(null, [1, 2]), isNull);
    });

    test('are none when devices were only removed', () {
      expect(devicesAdded([1, 2, 3], [1, 3]), isEmpty);
    });

    test('do not repeat', () {
      expect(devicesAdded([1], [1, 2, 2]), [2]);
    });
  });

  group('which devices were removed', () {
    test('are the ones no longer listed, lowest first', () {
      expect(devicesRemoved([1, 2, 3], [1]), [2, 3]);
      expect(devicesRemoved([3, 2, 1], [2]), [1, 3]);
    });

    test('are none when the list only grew', () {
      expect(devicesRemoved([1], [1, 2]), isEmpty);
      expect(devicesRemoved([1, 2], [1, 2]), isEmpty);
    });

    test('are unknown when there was no list before', () {
      expect(devicesRemoved(null, [1]), isNull);
    });
  });

  group('whether a contact counts as verified', () {
    test('when every device was checked', () {
      final r = verificationOf(
        serverVerified: true,
        devices: [1, 2],
        verified: {1, 2},
      );
      expect(r.verified, isTrue);
      expect(r.unverified, isEmpty);
    });

    test('not when a device was added after it was checked', () {
      final r = verificationOf(
        serverVerified: true,
        devices: [1, 2],
        verified: {1},
      );
      expect(r.verified, isFalse);
      expect(r.unverified, [2]);
    });

    test('not when the server says it was not, whatever was checked', () {
      final r = verificationOf(
        serverVerified: false,
        devices: [1],
        verified: {1},
      );
      expect(r.verified, isFalse);
      expect(r.unverified, isEmpty);
    });

    test('someone verified before devices existed is device 1', () {
      expect(
        verificationOf(
          serverVerified: true,
          devices: [1],
          verified: null,
        ).verified,
        isTrue,
      );
      final r = verificationOf(
        serverVerified: true,
        devices: [1, 2],
        verified: null,
      );
      expect(r.verified, isFalse);
      expect(r.unverified, [2]);
    });

    test('a device that was removed no longer matters', () {
      expect(
        verificationOf(
          serverVerified: true,
          devices: [2],
          verified: {1, 2},
        ).verified,
        isTrue,
      );
    });

    test('a contact never verified has no device added since a check', () {
      final r = verificationOf(
        serverVerified: false,
        devices: [1, 2],
        verified: null,
      );
      expect(r.verified, isFalse);
      expect(r.unverified, isEmpty);
    });

    test('lists every unchecked device, lowest first', () {
      expect(
        verificationOf(
          serverVerified: true,
          devices: [5, 3, 1],
          verified: {1},
        ).unverified,
        [3, 5],
      );
    });
  });
}
