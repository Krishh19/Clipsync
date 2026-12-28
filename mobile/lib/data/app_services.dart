import '../services/events_service.dart';
import '../services/transfer_service.dart';
import 'db.dart';
import 'secure_store.dart';

/// Shared lazy singletons so every screen uses one SQLite connection,
/// one Keystore cache, one WebSocket event stream, and one transfer queue.
class AppServices {
  AppServices._();

  static SecureStore? _secureStore;
  static AppDatabase? _database;
  static TransferService? _transferService;
  static EventsService? _eventsService;

  static SecureStore get secureStore => _secureStore ??= SecureStore();
  static AppDatabase get database => _database ??= AppDatabase();
  static TransferService get transferService => _transferService ??=
      TransferService(secureStore: secureStore, database: database);
  static EventsService get eventsService => _eventsService ??=
      EventsService(secureStore: secureStore, database: database);
}

String formatBytesCompact(int bytes) {
  if (bytes >= 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  if (bytes >= 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '$bytes B';
}
