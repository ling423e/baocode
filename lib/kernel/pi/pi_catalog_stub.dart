import '../../chat/chat_models.dart';
import '../agent_kernel.dart';

/// The browser has no sessions of its own to list.
SessionCatalog createPiCatalog() => const _NoSessions();

Future<List<(String, ChatItem)>> readPiHistory(String path) async => const [];

class _NoSessions implements SessionCatalog {
  const _NoSessions();

  @override
  Future<List<ProjectRecord>> projects() async => const [];

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => const [];

  @override
  Future<void> delete(String id) async {}
}
