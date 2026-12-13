import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/services/api_services.dart';
import 'package:mobile/services/push/push_notifier.dart';

void main() {
  group('pending call', () {
    test('is read from the response', () {
      final call = PendingCall.fromResponse({
        'success': true,
        'data': {
          'call_id': 'c1',
          'caller_id': 'u-ava',
          'caller_display_name': 'Ava',
        },
      });
      expect(call?.id, 'c1');
      expect(call?.callerId, 'u-ava');
      expect(call?.callerName, 'Ava');
    });

    test('nothing ringing', () {
      expect(PendingCall.fromResponse({'success': true}), isNull);
      expect(PendingCall.fromResponse(null), isNull);
      expect(
        PendingCall.fromResponse({
          'data': {'call_id': '', 'caller_id': 'x'},
        }),
        isNull,
      );
    });
  });

  group('incoming call notification', () {
    test('names the caller when names are shown', () {
      final text = callNotificationText('Ava', showName: true);
      expect(text.title, 'Ava');
      expect(text.body, 'Incoming call · Tap to answer');
    });

    test("doesn't say who is calling when names are hidden", () {
      final text = callNotificationText('Ava', showName: false);
      expect(text.title, 'Incoming call');
      expect(text.body, isNot(contains('Ava')));
    });

    test('an unknown caller', () {
      expect(
        callNotificationText('', showName: true).title,
        'Incoming call',
      );
    });
  });

  group('a call in a group', () {
    test('is read from the pending call, with the group', () {
      final call = PendingCall.fromResponse({
        'data': {
          'call_id': 'c1',
          'caller_id': 'u1',
          'caller_display_name': 'Ava',
          'group_id': 'g1',
          'group_name': 'Weekend Trek',
        },
      });
      expect(call!.isGroup, isTrue);
      expect(call.groupId, 'g1');
      expect(call.groupName, 'Weekend Trek');
      expect(call.callerName, 'Ava');
    });

    test('a one-to-one call is not a group call', () {
      final call = PendingCall.fromResponse({
        'data': {'call_id': 'c1', 'caller_id': 'u1'},
      });
      expect(call!.isGroup, isFalse);
      expect(call.groupName, '');
      expect(
        PendingCall.fromResponse({
          'data': {'call_id': 'c1', 'caller_id': 'u1', 'group_id': ''},
        })!.isGroup,
        isFalse,
      );
    });

    test('a group whose name the server could not say is still a group', () {
      final call = PendingCall.fromResponse({
        'data': {'call_id': 'c1', 'caller_id': 'u1', 'group_id': 'g1'},
      });
      expect(call!.isGroup, isTrue);
      expect(call.groupName, '');
    });

    test('the notification names the group when names are shown', () {
      final text = groupCallNotificationText('Weekend Trek', showName: true);
      expect(text.title, 'Weekend Trek');
      expect(text.body, 'Group call · Tap to join');
    });

    test("doesn't say which group when names are hidden", () {
      final text = groupCallNotificationText('Weekend Trek', showName: false);
      expect(text.title, 'Group call');
      expect(text.title + text.body, isNot(contains('Trek')));
    });

    test('an unnamed group', () {
      expect(groupCallNotificationText('', showName: true).title, 'Group call');
    });
  });
}
