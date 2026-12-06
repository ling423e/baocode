import 'package:bao_remote/client.dart' show RemoteProcess;

import '../../remote/remote_location.dart';
import '../../remote/ssh_host.dart' show SshHosts;
import 'pi_transport.dart';

/// Starts Pi for [launch]: on this machine, or on the host its cwd is on.
Future<PiTransport> startPiOnHost(PiLaunch launch) {
  final host = RemoteLocation.hostOf(launch.cwd ?? '');
  if (host == null) return startPi(launch);
  return _startRemote(launch, host);
}

Future<PiTransport> _startRemote(PiLaunch launch, String host) async {
  final arguments = [
    '--mode',
    'rpc',
    if (launch.noSession)
      '--no-session'
    else if (launch.sessionPath case final path?) ...[
      '--session',
      path,
    ],
    if (launch.sessionDir case final dir?) ...['--session-dir', dir],
  ];
  try {
    final client = await SshHosts.instance[host].ready;
    final process = await client.start(
      'pi',
      arguments,
      cwd: RemoteLocation.pathOf(launch.cwd ?? ''),
      environment: launch.environment,
      login: true,
    );
    return PiProcessTransport(_RemoteChild(process));
  } on Object catch (error) {
    throw PiUnavailable(
      'Pi could not start on ${RemoteLocation.hostName(host)}.',
      detail: '$error',
    );
  }
}

class _RemoteChild implements PiChild {
  _RemoteChild(this._process);

  final RemoteProcess _process;

  @override
  Stream<List<int>> get stdout => _process.stdout;

  @override
  Stream<List<int>> get stderr => _process.stderr;

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  void write(List<int> bytes) => _process.write(bytes);

  @override
  Future<void> closeStdin() => _process.closeStdin();

  @override
  void kill({bool force = false}) => _process.kill(force: force);
}
