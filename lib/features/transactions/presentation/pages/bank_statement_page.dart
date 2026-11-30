import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_selector/file_selector.dart';
import 'package:intl/intl.dart';

import '../../../../l10n/app_localizations.dart';
import '../../../../core/constants/app_colors.dart';
import '../../../../core/constants/app_spacing.dart';
import '../../../../core/utils/category_utils.dart';
import '../../../../core/services/bank_statement_service.dart';
import '../../../../core/services/ai_proxy_service.dart';
import '../../../../core/services/exchange_rate_service.dart';
import '../../../../data/local/app_database.dart';
import '../../../family/providers/family_provider.dart';
import '../../../settings/providers/ocr_settings_provider.dart';
import '../../../subscription/presentation/pages/paywall_page.dart';
import '../../../subscription/providers/subscription_provider.dart';
import '../../providers/transactions_provider.dart';

/// Cuántas lecturas de estado de cuenta permite el plan Pro al mes.
const kStatementMonthlyLimit = 30;

/// Punto de entrada: valida Pro, deja elegir un PDF (o imagen) del estado de
/// cuenta y abre la pantalla de conciliación. Funciona en escritorio y móvil
/// (file_selector soporta ambos).
Future<void> launchBankStatement(BuildContext context, WidgetRef ref) async {
  if (!ref.read(isPremiumProvider)) {
    await Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute(builder: (_) => const PaywallPage()),
    );
    return;
  }

  const group = XTypeGroup(
    label: 'Estado de cuenta',
    extensions: ['pdf', 'jpg', 'jpeg', 'png'],
  );
  final file = await openFile(acceptedTypeGroups: [group]);
  if (file == null || !context.mounted) return;

  final bytes = await file.readAsBytes();
  final lower = file.name.toLowerCase();
  final mime = lower.endsWith('.pdf')
      ? 'application/pdf'
      : lower.endsWith('.png')
          ? 'image/png'
          : 'image/jpeg';

  if (!context.mounted) return;
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => BankStatementPage(
        bytes: bytes,
        mime: mime,
        fileName: file.name,
      ),
    ),
  );
}

class BankStatementPage extends ConsumerStatefulWidget {
  const BankStatementPage({
    super.key,
    required this.bytes,
    required this.mime,
    required this.fileName,
  });

  final Uint8List bytes;
  final String mime;
  final String fileName;

  @override
  ConsumerState<BankStatementPage> createState() => _BankStatementPageState();
}

class _BankStatementPageState extends ConsumerState<BankStatementPage> {
  bool _processing = true;
  bool _saving = false;
  String? _error;
  List<CategoriesTableData> _cats = [];
  final List<StatementItem> _items = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    final db = ref.read(appDatabaseProvider);
    final groupId = ref.read(activeGroupIdProvider);
    _cats = await db.categoriesDao.getCategoriesForGroup(groupId);

    // BYOK sólo para Gemini configurado; si no, se usa la key del desarrollador.
    final settings = ref.read(ocrSettingsProvider);
    final byok = (settings.isConfigured && settings.backend == OcrBackend.gemini)
        ? settings.geminiApiKey
        : null;

    // Confirmación de cuota (sólo con key del desarrollador).
    if (byok == null) {
      final used =
          await AiProxyService.instance.getUsageThisMonth('statement_parse');
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: Text(S.of(context).stmtConfirmTitle),
          content:
              Text(S.of(context).stmtConfirmBody(used, kStatementMonthlyLimit)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, false),
              child: Text(S.of(context).cancelButton),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogCtx, true),
              child: Text(S.of(context).batchContinue),
            ),
          ],
        ),
      );
      if (go != true) {
        if (mounted) Navigator.of(context).pop();
        return;
      }
    }

    final res = await BankStatementService.instance.parse(
      fileBytes: widget.bytes,
      mimeType: widget.mime,
      byokKey: byok,
    );

    if (res.error == 'pro_required') {
      if (!mounted) return;
      Navigator.of(context).pop();
      await Navigator.of(context, rootNavigator: true).push<void>(
        MaterialPageRoute(builder: (_) => const PaywallPage()),
      );
      return;
    }
    if (res.error != null) {
      if (mounted) setState(() {
        _processing = false;
        _error = res.error;
      });
      return;
    }

    _items
      ..clear()
      ..addAll(res.movements.map(StatementItem.new));

    if (_items.isNotEmpty) {
      // Ventana: desde (fecha mínima - 3) hasta (fecha máxima + 3).
      final dates = _items.map((i) => i.date).toList()..sort();
      final start = dates.first.subtract(const Duration(days: 3));
      final end = dates.last.add(const Duration(days: 4)); // +3 días inclusivo
      final existing = await db.transactionsDao.getInDateRange(
        groupId: groupId,
        start: DateTime(start.year, start.month, start.day),
        end: DateTime(end.year, end.month, end.day),
      );
      final rates = ref.read(vesRatesProvider).valueOrNull ?? VesRates.empty;
      reconcileStatement(items: _items, existing: existing, rates: rates);

      // Preseleccionar categoría por la pista de la IA (validando que exista).
      for (final it in _items) {
        final id = sysCategoryIdForHint(it.categoryHint, it.type);
        if (id != null && _cats.any((c) => c.id == id)) {
          it.categoryId = id;
        }
      }

      // Aplicar lista "ignorar siempre" a los no cargados.
      final ignores = await loadIgnoreSignatures();
      if (ignores.isNotEmpty) {
        for (final it in _items) {
          if (it.match == MatchKind.none &&
              ignores.contains(normalizeDesc(it.description))) {
            it.ignoredAlways = true;
            it.include = false;
          }
        }
      }
    }

    if (mounted) setState(() => _processing = false);
  }

  // ── Guardado de los seleccionados ────────────────────────────────────────

  List<StatementItem> get _toSave => _items
      .where((i) => i.include && !i.dismissed && i.amount > 0)
      .toList();

  int get _selectedCount => _toSave.length;

  Future<void> _saveSelected() async {
    final toSave = _toSave;
    if (toSave.isEmpty) return;
    setState(() => _saving = true);
    final notifier = ref.read(transactionNotifierProvider.notifier);
    var saved = 0;
    for (final it in toSave) {
      final ok = await notifier.save(
        type: it.type,
        amount: it.amount,
        currencyCode: it.currencyCode,
        date: it.date,
        categoryId: it.categoryId,
        description: (it.description?.trim().isEmpty ?? true)
            ? null
            : it.description!.trim(),
        amountUsdEquivalent: null, // el notifier calcula el USD con la tasa
        accountId: null,
      );
      if (ok) saved++;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(S.of(context).stmtAddedCount(saved))),
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    if (_processing) {
      return Scaffold(
        appBar: AppBar(title: Text(s.stmtReviewTitle)),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: AppSpacing.md),
              Text(s.stmtProcessing),
              const SizedBox(height: AppSpacing.xs),
              Text(widget.fileName,
                  style: const TextStyle(
                      fontSize: 12, color: AppColors.textSecondary)),
            ],
          ),
        ),
      );
    }

    if (_error != null) {
      return Scaffold(
        appBar: AppBar(title: Text(s.stmtReviewTitle)),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline,
                    size: 48, color: AppColors.expense),
                const SizedBox(height: AppSpacing.md),
                Text(_error!, textAlign: TextAlign.center),
              ],
            ),
          ),
        ),
      );
    }

    final possible = _items
        .where((i) => i.match == MatchKind.possible && !i.dismissed && !i.treatAsNew)
        .toList();
    final news = _items
        .where((i) =>
            i.match == MatchKind.none || (i.match == MatchKind.possible && i.treatAsNew))
        .toList();
    final loaded = _items.where((i) => i.match == MatchKind.matched).toList();

    if (_items.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: Text(s.stmtReviewTitle)),
        body: Center(child: Text(s.stmtNoMovements)),
      );
    }

    return Scaffold(
      appBar: AppBar(title: Text(s.stmtReviewTitle)),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            color: AppColors.surfaceVariant,
            padding: const EdgeInsets.all(AppSpacing.sm),
            child: Text(
              s.stmtSummary(_items.length, loaded.length, possible.length),
              style: const TextStyle(fontSize: 12),
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(AppSpacing.md),
              children: [
                if (possible.isNotEmpty) ...[
                  _SectionHeader(
                      title: s.stmtSectionPossible, count: possible.length),
                  ...possible.map((it) => _PossibleCard(
                        item: it,
                        onChanged: () => setState(() {}),
                      )),
                  const SizedBox(height: AppSpacing.md),
                ],
                if (news.isNotEmpty) ...[
                  _SectionHeader(title: s.stmtSectionNew, count: news.length),
                  ...news.map((it) => _EditableCard(
                        item: it,
                        cats: _cats,
                        onChanged: () => setState(() {}),
                        onIgnoreAlways: () async {
                          await addIgnoreSignature(it.description ?? '');
                          it.ignoredAlways = true;
                          it.include = false;
                          if (mounted) setState(() {});
                        },
                      )),
                  const SizedBox(height: AppSpacing.md),
                ],
                if (loaded.isNotEmpty) ...[
                  _SectionHeader(
                      title: s.stmtSectionLoaded, count: loaded.length),
                  ...loaded.map((it) => _LoadedCard(item: it)),
                ],
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: FilledButton(
            onPressed:
                (_saving || _selectedCount == 0) ? null : _saveSelected,
            child: Text(_saving
                ? S.of(context).batchSaving
                : S.of(context).stmtAddSelected(_selectedCount)),
          ),
        ),
      ),
    );
  }
}

// ── Encabezado de sección ─────────────────────────────────────────────────────

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, required this.count});
  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm, top: AppSpacing.xs),
      child: Text(
        '$title ($count)',
        style: Theme.of(context)
            .textTheme
            .titleSmall
            ?.copyWith(fontWeight: FontWeight.bold),
      ),
    );
  }
}

// ── Tarjeta: posible coincidencia ─────────────────────────────────────────────

class _PossibleCard extends StatelessWidget {
  const _PossibleCard({required this.item, required this.onChanged});
  final StatementItem item;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final sym = item.currencyCode == 'VES' ? 'Bs.' : '\$';
    return Card(
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      color: AppColors.warningLight,
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${item.type == 'income' ? '+' : '-'}$sym ${item.amount.toStringAsFixed(2)} · '
              '${DateFormat('d MMM', 'es').format(item.date)}',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            if (item.description != null && item.description!.isNotEmpty)
              Text(item.description!,
                  maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 4),
            Text(
              s.stmtPossiblePrefix(item.matchedExistingLabel ?? ''),
              style: const TextStyle(
                  fontSize: 12, color: AppColors.textSecondary),
            ),
            const SizedBox(height: AppSpacing.xs),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () {
                      item.dismissed = true;
                      onChanged();
                    },
                    child: Text(s.stmtSame),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: FilledButton(
                    onPressed: () {
                      item.treatAsNew = true;
                      item.include = true;
                      onChanged();
                    },
                    child: Text(s.stmtDifferent),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ── Tarjeta: ya cargado (solo lectura) ────────────────────────────────────────

class _LoadedCard extends StatelessWidget {
  const _LoadedCard({required this.item});
  final StatementItem item;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final sym = item.currencyCode == 'VES' ? 'Bs.' : '\$';
    return Card(
      margin: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: ListTile(
        dense: true,
        leading: const Icon(Icons.check_circle, color: AppColors.income),
        title: Text(
          '${item.type == 'income' ? '+' : '-'}$sym ${item.amount.toStringAsFixed(2)}',
          style: const TextStyle(fontSize: 13),
        ),
        subtitle: Text(
          item.description ?? '',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 11),
        ),
        trailing: Text(
          s.stmtMatchedBadge,
          style: const TextStyle(fontSize: 11, color: AppColors.income),
        ),
      ),
    );
  }
}

// ── Tarjeta: movimiento editable (no cargado o "es otro") ─────────────────────

class _EditableCard extends StatelessWidget {
  const _EditableCard({
    required this.item,
    required this.cats,
    required this.onChanged,
    required this.onIgnoreAlways,
  });

  final StatementItem item;
  final List<CategoriesTableData> cats;
  final VoidCallback onChanged;
  final VoidCallback onIgnoreAlways;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    if (item.ignoredAlways) {
      return Card(
        margin: const EdgeInsets.only(bottom: AppSpacing.xs),
        child: ListTile(
          dense: true,
          leading: const Icon(Icons.block, color: AppColors.textSecondary),
          title: Text(item.description ?? '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12)),
          trailing: Text(s.stmtIgnored,
              style: const TextStyle(fontSize: 11)),
        ),
      );
    }

    return Card(
      margin: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Checkbox(
                  value: item.include,
                  onChanged: (v) {
                    item.include = v ?? false;
                    onChanged();
                  },
                ),
                Expanded(
                  child: TextFormField(
                    initialValue: item.amount.toStringAsFixed(2),
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(
                        labelText: s.amountLabel, isDense: true),
                    onChanged: (v) {
                      item.amount =
                          double.tryParse(v.replaceAll(',', '.')) ?? item.amount;
                      onChanged();
                    },
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                _CurrencyToggle(item: item, onChanged: onChanged),
              ],
            ),
            Row(
              children: [
                _TypeToggle(item: item, onChanged: onChanged),
                const Spacer(),
                TextButton.icon(
                  icon: const Icon(Icons.calendar_today_outlined, size: 16),
                  label: Text(DateFormat('d MMM yyyy', 'es').format(item.date)),
                  onPressed: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: item.date,
                      firstDate: DateTime(2020),
                      lastDate: DateTime(2100),
                    );
                    if (picked != null) {
                      item.date = picked;
                      onChanged();
                    }
                  },
                ),
              ],
            ),
            DropdownButtonFormField<String?>(
              initialValue:
                  cats.any((c) => c.id == item.categoryId) ? item.categoryId : null,
              isExpanded: true,
              decoration:
                  InputDecoration(labelText: s.categoryLabel, isDense: true),
              items: [
                DropdownMenuItem<String?>(
                  value: null,
                  child: Text(s.batchNoCategory),
                ),
                ...cats.map((c) => DropdownMenuItem<String?>(
                      value: c.id,
                      child: Text(categoryDisplayName(context, c.id, c.name)),
                    )),
              ],
              onChanged: (v) {
                item.categoryId = v;
                onChanged();
              },
            ),
            TextFormField(
              initialValue: item.description ?? '',
              decoration: InputDecoration(
                  labelText: s.descriptionOptional, isDense: true),
              onChanged: (v) => item.description = v,
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                icon: const Icon(Icons.block, size: 16),
                label: Text(s.stmtIgnoreAlways),
                onPressed: onIgnoreAlways,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CurrencyToggle extends StatelessWidget {
  const _CurrencyToggle({required this.item, required this.onChanged});
  final StatementItem item;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    return SegmentedButton<String>(
      segments: const [
        ButtonSegment(value: 'USD', label: Text('USD')),
        ButtonSegment(value: 'VES', label: Text('Bs.')),
      ],
      selected: {item.currencyCode == 'VES' ? 'VES' : 'USD'},
      showSelectedIcon: false,
      onSelectionChanged: (s) {
        item.currencyCode = s.first;
        onChanged();
      },
    );
  }
}

class _TypeToggle extends StatelessWidget {
  const _TypeToggle({required this.item, required this.onChanged});
  final StatementItem item;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    return SegmentedButton<String>(
      segments: [
        ButtonSegment(
            value: 'expense', label: Text(S.of(context).expenseTypeButton)),
        ButtonSegment(
            value: 'income', label: Text(S.of(context).incomeTypeButton)),
      ],
      selected: {item.type == 'income' ? 'income' : 'expense'},
      showSelectedIcon: false,
      onSelectionChanged: (s) {
        item.type = s.first;
        onChanged();
      },
    );
  }
}
