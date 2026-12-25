import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:mobile/services/proxy_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile/core/constants.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/components.dart';
import 'package:mobile/widgets/ui/feedback.dart';
import 'package:mobile/widgets/ui/surfaces.dart';

/// Lets the user point the app at a self-hosted Elephant server before
/// signing in. Returns once the sheet closes.
Future<void> showServerSettingsSheet(BuildContext context) {
  return showSheet(
    context,
    title: 'Server',
    builder: (_) => const _ServerSettingsForm(),
  );
}

class _ServerSettingsForm extends StatefulWidget {
  const _ServerSettingsForm();

  @override
  State<_ServerSettingsForm> createState() => _ServerSettingsFormState();
}

enum _Health { unknown, checking, up, dbDown, unreachable }

class _ServerSettingsFormState extends State<_ServerSettingsForm> {
  late final TextEditingController _host = TextEditingController(
    text: Env.host,
  );
  late final TextEditingController _port = TextEditingController(
    text: Env.port,
  );
  late bool _tls = Env.useTls;

  /// Set once the user flips the switch; until then it follows the port.
  bool _tlsChosen = false;
  _Health _health = _Health.unknown;

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    super.dispose();
  }

  /// Port 80 almost always means no TLS, so follow the port until the user
  /// chooses. Uses the whole port, so typing 8080 doesn't stop at "80".
  void _onPortChanged(String port) {
    setState(() {
      if (!_tlsChosen) _tls = port != '80';
      _health = _Health.unknown;
    });
  }

  Future<void> _test() async {
    final host = _host.text.trim().isEmpty
        ? Env.defaultHost
        : _host.text.trim();
    final port = _port.text.trim().isEmpty
        ? Env.defaultPort
        : _port.text.trim();
    setState(() => _health = _Health.checking);
    try {
      final url = Env.buildUrl(
        host: host,
        port: port,
        tls: _tls,
        path: '/api/health',
      );
      final dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 6),
          receiveTimeout: const Duration(seconds: 6),
        ),
      );
      final client = ProxySettings.instance.httpClient();
      if (client != null) {
        dio.httpClientAdapter = IOHttpClientAdapter(
          createHttpClient: () => client,
        );
      }
      final res = await dio.get(url);
      final up = res.data is Map && res.data['data']?['postgres'] == 'up';
      setState(() => _health = up ? _Health.up : _Health.dbDown);
    } on DioException catch (e) {
      setState(
        () => _health = e.response?.statusCode == 500
            ? _Health.dbDown
            : _Health.unreachable,
      );
    } catch (_) {
      setState(() => _health = _Health.unreachable);
    }
  }

  Future<void> _save({bool reset = false}) async {
    final navigator = Navigator.of(context);
    await Env.updateConfig(
      reset ? '' : _host.text,
      reset ? '' : _port.text,
      tls: reset || _tls,
    );
    navigator.pop();
    if (mounted) {
      showSnack(
        context,
        reset
            ? 'Using Elephant Cloud'
            : 'Server set to ${Env.host}:${Env.port}',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(Insets.xl, 0, Insets.xl, Insets.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Connect to Elephant Cloud or your own self-hosted server.',
            style: context.text.bodyMedium?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Insets.xl),
          TextField(
            controller: _host,
            keyboardType: TextInputType.url,
            autocorrect: false,
            onChanged: (_) => setState(() => _health = _Health.unknown),
            decoration: const InputDecoration(
              labelText: 'Host',
              hintText: Env.defaultHost,
              prefixIcon: Icon(Icons.language_rounded),
            ),
          ),
          const SizedBox(height: Insets.md),
          TextField(
            controller: _port,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            onChanged: _onPortChanged,
            decoration: const InputDecoration(
              labelText: 'Port',
              hintText: Env.defaultPort,
              prefixIcon: Icon(Icons.numbers_rounded),
            ),
          ),
          const SizedBox(height: Insets.md),
          Panel(
            borderRadius: BorderRadius.circular(Radii.md),
            child: Material(
              type: MaterialType.transparency,
              child: SwitchListTile(
                value: _tls,
                onChanged: (value) => setState(() {
                  _tls = value;
                  _tlsChosen = true;
                  _health = _Health.unknown;
                }),
                title: const Text('Use HTTPS/WSS'),
                subtitle: Text(
                  _tls
                      ? 'Traffic to the server is encrypted with TLS.'
                      : 'Your password and session travel unencrypted. Only use this on a network you trust.',
                ),
              ),
            ),
          ),
          const SizedBox(height: Insets.lg),
          Row(
            children: [
              Expanded(child: _HealthIndicator(health: _health)),
              TextButton.icon(
                onPressed: _health == _Health.checking ? null : _test,
                icon: const Icon(Icons.wifi_tethering_rounded, size: 18),
                label: const Text('Test'),
              ),
            ],
          ),
          const SizedBox(height: Insets.lg),
          PrimaryButton(label: 'Save', onPressed: _save),
          const SizedBox(height: Insets.sm),
          TextButton(
            onPressed: () => _save(reset: true),
            child: const Text('Use Elephant Cloud'),
          ),
        ],
      ),
    );
  }
}

class _HealthIndicator extends StatelessWidget {
  final _Health health;

  const _HealthIndicator({required this.health});

  @override
  Widget build(BuildContext context) {
    switch (health) {
      case _Health.unknown:
        return Text(
          'Not tested',
          style: context.text.bodySmall?.copyWith(
            color: context.colors.onSurfaceVariant,
          ),
        );
      case _Health.checking:
        return const Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        );
      case _Health.up:
        return Align(
          alignment: Alignment.centerLeft,
          child: TagPill(
            'Server is healthy',
            color: context.tokens.success,
            icon: Icons.check_rounded,
          ),
        );
      case _Health.dbDown:
        return Align(
          alignment: Alignment.centerLeft,
          child: TagPill(
            'Database unreachable',
            color: context.tokens.warning,
            icon: Icons.warning_amber_rounded,
          ),
        );
      case _Health.unreachable:
        return Align(
          alignment: Alignment.centerLeft,
          child: TagPill(
            'Can\'t reach server',
            color: context.colors.error,
            icon: Icons.close_rounded,
          ),
        );
    }
  }
}
