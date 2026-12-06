import 'pi_transport.dart';

/// Pi runs as a local process: the browser cannot start it.
Future<PiTransport> startPi(PiLaunch launch) => throw const PiUnavailable(
  'Pi runs as a local process; the browser cannot start it.',
);
