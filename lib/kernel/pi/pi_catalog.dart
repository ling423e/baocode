import '../../chat/chat_models.dart';
import '../agent_kernel.dart';
import 'pi_catalog_stub.dart'
    if (dart.library.io) 'pi_catalog_io.dart'
    as platform;

/// Pi's kept sessions on this machine (none in the browser).
SessionCatalog createPiCatalog() => platform.createPiCatalog();

/// The active branch of a kept session, oldest first: its item id and what
/// it shows. Empty in the browser.
Future<List<(String, ChatItem)>> readPiHistory(String path) =>
    platform.readPiHistory(path);
