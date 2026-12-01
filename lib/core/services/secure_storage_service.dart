import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// [LocalStorage] para móvil (Android/iOS) que guarda la sesión de Supabase en
/// almacenamiento cifrado por el sistema operativo:
/// - Android: EncryptedSharedPreferences respaldado por Android Keystore.
/// - iOS: Keychain.
///
/// Reemplaza el almacenamiento por defecto de supabase_flutter, que en la v2
/// guarda la sesión (access + refresh token) en SharedPreferences EN TEXTO PLANO.
/// Así el refresh token deja de ser legible en un dispositivo con root o en un
/// respaldo del teléfono.
class SecureStorageAdapter extends LocalStorage {
  static const _sessionKey = 'supabase.session.secure';

  final FlutterSecureStorage _storage = const FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
  );

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> hasAccessToken() async =>
      (await _storage.read(key: _sessionKey)) != null;

  @override
  Future<String?> accessToken() async => _storage.read(key: _sessionKey);

  @override
  Future<void> persistSession(String persistSessionString) =>
      _storage.write(key: _sessionKey, value: persistSessionString);

  @override
  Future<void> removePersistedSession() => _storage.delete(key: _sessionKey);
}
