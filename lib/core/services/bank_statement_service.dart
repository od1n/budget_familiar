import 'dart:convert';
import 'dart:typed_data';

import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/local/app_database.dart';
import 'exchange_rate_service.dart';
import 'supabase_service.dart';

final _log = Logger();

/// Convierte un error técnico en un mensaje claro para el usuario.
String _friendlyError(Object e) {
  final s = e.toString();
  if (s.contains('SocketException') ||
      s.contains('Failed host lookup') ||
      s.contains('AuthRetryableFetchException') ||
      s.contains('ClientException') ||
      s.contains('Connection') ||
      s.contains('TimeoutException') ||
      s.contains('timed out')) {
    return 'Sin conexión con el servidor. Revisa tu internet e inténtalo de nuevo.';
  }
  return 'No se pudo leer el estado de cuenta. Inténtalo de nuevo.';
}

// ── Modelo de un movimiento tal como lo devuelve la IA ────────────────────────

class AiStatementMovement {
  const AiStatementMovement({
    required this.amount,
    required this.type,
    this.date,
    this.description,
    this.currency,
    this.categoryHint,
    this.reference,
  });

  final double amount; // siempre positivo
  final String type; // 'expense' | 'income'
  final DateTime? date;
  final String? description;
  final String? currency; // 'VES' | 'USD' | ...
  final String? categoryHint;
  final String? reference;

  static AiStatementMovement? fromJson(Map<String, dynamic> j) {
    final rawAmount = j['amount'];
    double? amount;
    if (rawAmount is num) {
      amount = rawAmount.toDouble();
    } else if (rawAmount is String) {
      amount = double.tryParse(rawAmount.replaceAll(',', '.'));
    }
    if (amount == null) return null;
    amount = amount.abs();

    DateTime? date;
    final d = j['date'];
    if (d is String && d.isNotEmpty) date = DateTime.tryParse(d);

    var type = (j['type'] as String?)?.toLowerCase().trim();
    if (type != 'income') type = 'expense';

    return AiStatementMovement(
      amount: amount,
      type: type!,
      date: date,
      description: (j['description'] as String?)?.trim(),
      currency: (j['currency'] as String?)?.toUpperCase().trim(),
      categoryHint: (j['category_hint'] as String?)?.toLowerCase().trim(),
      reference: (j['reference'] as String?)?.trim(),
    );
  }
}

class StatementParseResult {
  const StatementParseResult({this.movements = const [], this.bank, this.error});
  final List<AiStatementMovement> movements;
  final String? bank;
  final String? error;
  bool get isSuccess => error == null;
}

// ── Servicio: llama la Edge Function quick-api (feature statement_parse) ───────

class BankStatementService {
  BankStatementService._();
  static final BankStatementService instance = BankStatementService._();

  static const _functionName = 'quick-api';

  Future<StatementParseResult> parse({
    required Uint8List fileBytes,
    required String mimeType, // 'application/pdf' | 'image/jpeg' | 'image/png'
    String? byokKey,
  }) async {
    try {
      final b64 = base64Encode(fileBytes);
      final body = <String, dynamic>{
        'feature': 'statement_parse',
        'file_base64': b64,
        'mime_type': mimeType,
        if (byokKey != null) 'byok_key': byokKey,
      };

      final response = await supabase.functions.invoke(_functionName, body: body);

      if (response.status == 403) {
        return const StatementParseResult(error: 'pro_required');
      }
      if (response.status == 429) {
        final msg = (response.data as Map?)?['message'] as String? ??
            'Límite mensual alcanzado.';
        return StatementParseResult(error: msg);
      }
      if (response.status != 200) {
        return StatementParseResult(
          error: (response.data as Map?)?['message'] as String? ??
              'Error del servidor.',
        );
      }

      final result = (response.data as Map)['result'] as Map<String, dynamic>;
      final rawList = result['movements'] as List<dynamic>? ?? [];
      final movements = rawList
          .whereType<Map<String, dynamic>>()
          .map(AiStatementMovement.fromJson)
          .whereType<AiStatementMovement>()
          .toList();
      return StatementParseResult(
        movements: movements,
        bank: result['bank'] as String?,
      );
    } catch (e) {
      _log.w('BankStatementService.parse error: $e');
      return StatementParseResult(error: _friendlyError(e));
    }
  }
}

// ── Estado de cruce de un movimiento contra lo ya cargado ─────────────────────

enum MatchKind {
  matched, // ya cargado (coincidencia clara)
  possible, // posible coincidencia — el usuario confirma
  none, // no cargado
}

/// Item editable del estado de cuenta (lo que la pantalla de revisión muestra).
class StatementItem {
  StatementItem(this.source)
      : amount = source.amount,
        type = source.type,
        date = source.date ?? DateTime.now(),
        description = source.description,
        currencyCode = source.currency == 'VES' || source.currency == 'USD'
            ? source.currency!
            : (source.currency == null ? 'VES' : source.currency!),
        categoryHint = source.categoryHint,
        reference = source.reference;

  final AiStatementMovement source;

  // Campos editables
  double amount;
  String type; // 'expense' | 'income'
  DateTime date;
  String? description;
  String currencyCode;
  String? categoryHint;
  String? reference;
  String? categoryId;

  // Resultado del cruce
  MatchKind match = MatchKind.none;
  String? matchedExistingId;
  String? matchedExistingLabel; // p.ej. "Ya tienes Bs. 500 el 12/05"

  /// Se incluye al guardar. Los ya-cargados y los ignorados arrancan en false.
  bool include = true;

  /// El usuario lo marcó como "ignorar siempre".
  bool ignoredAlways = false;

  /// Resolución de una "posible coincidencia":
  /// - [dismissed]: el usuario dijo "es el mismo" → no se carga ni se muestra.
  /// - [treatAsNew]: el usuario dijo "es otro" → se edita y carga como nuevo.
  bool dismissed = false;
  bool treatAsNew = false;
}

// ── Lógica de cruce (±N días + tolerancia de monto, comparando en USD o nativo) ─

double? _toUsd(double amt, String cur, VesRates r) {
  switch (cur) {
    case 'USD':
      return amt;
    case 'EUR':
      return r.usdPerEur > 0 ? amt * r.usdPerEur : null;
    case 'VES':
      return r.parallel > 0 ? amt / r.parallel : null;
    default:
      // Otra moneda cotizada en Bs. → tasa paralela como mejor aproximación.
      return r.parallel > 0 ? amt / r.parallel : null;
  }
}

double _relDiff(double a, double b) {
  final denom = [a.abs(), b.abs(), 0.01].reduce((x, y) => x > y ? x : y);
  return (a - b).abs() / denom;
}

/// Marca cada [item] como matched / possible / none contra [existing].
/// [windowDays] es la ventana de fecha; tolerancias: tight=claro, loose=posible.
void reconcileStatement({
  required List<StatementItem> items,
  required List<TransactionsTableData> existing,
  required VesRates rates,
  int windowDays = 3,
  double tight = 0.015,
  double loose = 0.12,
}) {
  // Para no asignar la misma transacción existente a dos movimientos.
  final claimed = <String>{};

  // Procesar primero los que calzan más justo: ordenar por fecha estabiliza.
  for (final it in items) {
    TransactionsTableData? best;
    double bestDiff = double.infinity;

    for (final c in existing) {
      if (c.type != it.type) continue;
      if (claimed.contains(c.id)) continue;
      final dayDiff = c.date.difference(it.date).inDays.abs();
      if (dayDiff > windowDays) continue;

      double diff;
      if (c.currencyCode == it.currencyCode) {
        diff = _relDiff(it.amount, c.amount);
      } else {
        final aUsd = _toUsd(it.amount, it.currencyCode, rates);
        final cUsd =
            c.amountUsdEquivalent ?? _toUsd(c.amount, c.currencyCode, rates);
        if (aUsd == null || cUsd == null) continue;
        diff = _relDiff(aUsd, cUsd);
      }
      if (diff < bestDiff) {
        bestDiff = diff;
        best = c;
      }
    }

    if (best != null && bestDiff <= loose) {
      it.matchedExistingId = best.id;
      final sym = best.currencyCode == 'VES'
          ? 'Bs.'
          : best.currencyCode == 'USD'
              ? '\$'
              : best.currencyCode;
      it.matchedExistingLabel =
          '$sym ${best.amount.toStringAsFixed(2)} · ${best.date.day}/${best.date.month}';
      if (bestDiff <= tight) {
        it.match = MatchKind.matched;
        it.include = false; // ya cargado → no re-cargar
        claimed.add(best.id);
      } else {
        it.match = MatchKind.possible;
        // posible → el usuario decide; por defecto no lo incluimos
        it.include = false;
      }
    } else {
      it.match = MatchKind.none;
    }
  }
}

// ── Lista "ignorar siempre" (comisiones, IGTF, etc.) en SharedPreferences ─────

const _kIgnoreKey = 'stmt_ignore_sigs_v1';

String normalizeDesc(String? desc) {
  if (desc == null) return '';
  final lower = desc.toLowerCase();
  final letters = lower.replaceAll(RegExp(r'[^a-záéíóúñ ]'), ' ');
  final collapsed = letters.replaceAll(RegExp(r'\s+'), ' ').trim();
  return collapsed.length > 40 ? collapsed.substring(0, 40) : collapsed;
}

Future<Set<String>> loadIgnoreSignatures() async {
  final prefs = await SharedPreferences.getInstance();
  return (prefs.getStringList(_kIgnoreKey) ?? const []).toSet();
}

Future<void> addIgnoreSignature(String desc) async {
  final sig = normalizeDesc(desc);
  if (sig.isEmpty) return;
  final prefs = await SharedPreferences.getInstance();
  final current = (prefs.getStringList(_kIgnoreKey) ?? const <String>[]).toSet();
  current.add(sig);
  await prefs.setStringList(_kIgnoreKey, current.toList());
}
