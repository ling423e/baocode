import 'dart:async';

import 'pi_locator.dart';
import 'pi_transport.dart';

/// What this machine's Pi says of itself: where it is, its version, and the
/// models it is set up for.
class PiProbeResult {
  const PiProbeResult({
    this.cli,
    this.version,
    this.models = const [],
    this.error,
  });

  final String? cli;
  final String? version;

  /// The names of its configured models.
  final List<String> models;

  final String? error;

  bool get installed => cli != null;
  bool get signedIn => models.isNotEmpty;
}

/// Finds Pi, asks its version, then starts it once for its model list
/// (a `--no-session --offline` process, closed at once).
Future<PiProbeResult> probePi({String? executable}) async {
  final PiCli cli;
  try {
    cli = await PiLocator.locate(executable: executable);
  } on PiUnavailable catch (error) {
    return PiProbeResult(error: error.message);
  }
  final version = await PiLocator.version(cli);
  if (version == null) {
    return PiProbeResult(
      cli: cli.executable,
      error: 'Pi is installed but does not run.',
    );
  }
  try {
    final transport = await startPi(
      PiLaunch(noSession: true, executable: cli.executable),
    );
    try {
      return PiProbeResult(
        cli: cli.executable,
        version: version,
        models: await _modelNames(transport),
      );
    } finally {
      transport.close();
    }
  } on Object catch (error) {
    return PiProbeResult(
      cli: cli.executable,
      version: version,
      error: '$error',
    );
  }
}

Future<List<String>> _modelNames(PiTransport transport) async {
  final answer = Completer<List<String>>();
  final subscription = transport.records.listen((record) {
    if (record['type'] != 'response' ||
        record['command'] != 'get_available_models' ||
        answer.isCompleted) {
      return;
    }
    final data = record['data'];
    final list = data is Map ? data['models'] : null;
    answer.complete([
      for (final raw in list as List? ?? const [])
        if (raw is Map && raw['name'] is String) raw['name'] as String,
    ]);
  });
  transport.write({'id': 'probe-models', 'type': 'get_available_models'});
  try {
    return await answer.future.timeout(const Duration(seconds: 10));
  } on TimeoutException {
    return const [];
  } finally {
    await subscription.cancel();
  }
}
