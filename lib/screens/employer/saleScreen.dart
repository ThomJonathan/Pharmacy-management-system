import 'dart:async';
import 'package:flutter/material.dart';
import 'package:pdf/pdf.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../appPrefs.dart';
import '../../appUser.dart';
import '../../core/quantityUnit.dart';
import '../../widgets/employeeShell.dart';
import 'employeeUi.dart';
import 'receipt.dart';
import 'saleRepo.dart';
import 'stockRepo.dart';

/// Items currently in the sale cart (for the sign-out warning in Settings).
final saleCartCount = ValueNotifier<int>(0);

// ============================================================================
// SALE TAB — counter sales in five steps on one screen:
//   1 find items (search + category; no-stock greyed out)
//   2 cart (steppers capped at availability)
//   3 sale type (retail/wholesale re-prices every line)
//   4 customer (optional; required for credit; add on the spot)
//   5 payment (cash/change, or credit part-payment through the ledger)
//
// One create_sale call records everything atomically — a short sale is
// cancelled whole with a plain message, never half-saved. Receipts are PDF
// (80mm / 58mm / A5) with Print + Share + New sale. Reprints from Today's
// sales never show cash/change (not stored). Cashiers and managers sell;
// stock controllers get a notice; an admin picks a branch first.
// Lives in the shell's IndexedStack: nav bars stay visible throughout.
// ============================================================================

class _Line {
  final SaleItem item;
  double qty;
  String unitName; // unit the cashier picked (base unit by default)
  _Line({required this.item, required this.qty, required this.unitName});
}

class SaleScreen extends StatefulWidget {
  final AppUser user;
  final String branchName;
  const SaleScreen({super.key, required this.user, required this.branchName});

  @override
  State<SaleScreen> createState() => _SaleScreenState();
}

class _SaleScreenState extends State<SaleScreen> {
  final _repo = SaleRepository();
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  final _cashCtrl = TextEditingController();
  final _partCtrl = TextEditingController();

  List<ReportBranchLite> _branches = [];
  String? _adminBranchId;
  List<String> _categories = [];
  String _search = '';
  String? _category;
  List<SaleItem> _items = [];
  bool _itemsLoading = true;
  String? _itemsError;

  final Map<String, _Line> _cart = {};
  String _saleType = 'retail'; // retail | wholesale
  SaleCustomer? _customer;
  String _method = 'cash'; // cash | airtel_money | tnm_mpamba | card | credit
  String _partMethod = 'cash';

  bool _processing = false;
  String? _formError;
  bool _historyMode = false;
  List<TodaySale> _today = [];
  bool _historyLoading = false;

  bool _loadedOnce = false;
  bool _wasSelected = false;

  bool get _isStock => widget.user.role == 'stock_controller';
  bool get _isAdmin => widget.user.role == 'admin';

  /// The branch this sale belongs to (admin picks one first).
  String? get _branchId => widget.user.branchId ?? _adminBranchId;

  String get _branchLabel {
    if (widget.user.branchId != null) return widget.branchName;
    if (_adminBranchId == null) return 'Choose a branch';
    return _branches
        .where((b) => b.id == _adminBranchId)
        .map((b) => b.name)
        .join();
  }

  @override
  void initState() {
    super.initState();
    stockChanged.addListener(_onStockChanged);
    _init();
  }

  @override
  void dispose() {
    stockChanged.removeListener(_onStockChanged);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _cashCtrl.dispose();
    _partCtrl.dispose();
    super.dispose();
  }

  void _onStockChanged() {
    if (mounted && _loadedOnce) _refreshAll(silent: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final selected = EmployeeShellScope.of(context)?.selectedIndex == 1;
    if (selected && !_wasSelected && _loadedOnce) _refreshAll(silent: true);
    _wasSelected = selected;
  }

  Future<void> _init() async {
    if (_isAdmin) {
      try {
        _branches = await _repo.fetchBranches();
      } catch (_) {}
    }
    try {
      _categories = await _repo.fetchCategories();
    } catch (_) {}
    try {
      _saleType = await EmpPrefs.defaultSaleType();
    } catch (_) {}
    if (!mounted) return;
    setState(() {});
    await _refreshAll();
    _loadedOnce = true;
  }

  Future<void> _refreshAll({bool silent = false}) async {
    await Future.wait([
      _searchItems(silent: silent),
      _loadHistory(silent: true),
    ]);
  }

  Future<void> _searchItems({bool silent = false}) async {
    final bid = _branchId;
    if (bid == null) {
      setState(() {
        _items = [];
        _itemsLoading = false;
        _itemsError = null;
      });
      return;
    }
    if (!silent) {
      setState(() {
        _itemsLoading = true;
        _itemsError = null;
      });
    }
    try {
      final res = await _repo
          .searchItems(branchId: bid, query: _search, category: _category)
          .timeout(const Duration(seconds: 20));
      if (!mounted) return;
      setState(() {
        _items = res;
        _itemsLoading = false;
        _itemsError = null;
      });
    } catch (e) {
      if (!mounted) return;
      debugPrint('Sale items failed to load: $e');
      setState(() {
        _itemsLoading = false;
        _itemsError = _itemsErrorText(e);
      });
    }
  }

  /// The sale list used to fail silently: any RLS/schema/network error just
  /// left an empty list and the UI said "No items". Show the real reason so
  /// it can be fixed instead of looking like an empty catalogue.
  String _itemsErrorText(Object e) {
    if (e is TimeoutException) {
      return 'Loading items took too long. Check your connection and try again.';
    }
    if (e is SaleException) return e.message;
    if (e is PostgrestException) {
      final msg = e.message.trim();
      return msg.isEmpty ? 'Could not load items.' : msg;
    }
    return e.toString();
  }

  Future<void> _loadHistory({bool silent = false}) async {
    final bid = _branchId;
    if (bid == null) return;
    if (!silent) setState(() => _historyLoading = true);
    try {
      final res = await _repo.todaySales(branchId: bid);
      if (!mounted) return;
      setState(() {
        _today = res;
        _historyLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _historyLoading = false);
    }
  }

  // ---- Cart --------------------------------------------------------------------

  /// Price per base unit for the current sale type.
  double _basePriceOf(SaleItem item) =>
      _saleType == 'wholesale' ? item.wholesale : item.retail;

  /// Price per [line.unitName] (the unit the cashier picked).
  double _priceOf(_Line line) {
    final base = _basePriceOf(line.item);
    return base * factorFor(line.unitName, line.item.unit, line.item.units);
  }

  double get _total {
    var t = 0.0;
    for (final l in _cart.values) {
      t += l.qty * _priceOf(l);
    }
    return t;
  }

  int get _count => _cart.length;

  void _add(SaleItem item) {
    if (!item.inStock) return;
    _showQtySheet(item);
  }

  /// Opens a sheet to pick a unit and quantity before adding to cart.
  /// The step is in base units; in a bigger unit it becomes step / factor.
  void _showQtySheet(SaleItem item) {
    final baseUnit = item.unit;
    final stepInBase = item.quantityStep > 0 ? item.quantityStep : 1.0;
    String selectedUnit = baseUnit;
    double factor = 1.0;
    final qtyCtrl = TextEditingController(text: fmtQty(stepInBase));

    double stepInUnit() => stepInBase / factor;
    double maxInUnit() => item.available / factor;

    _showSaleSheet<bool>(
      context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final qty = double.tryParse(qtyCtrl.text.trim()) ?? 0;
          final price = _saleType == 'wholesale'
              ? item.wholesalePriceFor(selectedUnit)
              : item.priceFor(selectedUnit);
          final total = qty * price;
          final step = stepInUnit();
          final isValidStep = onStep(qty, step);
          final overMax = qty > maxInUnit();
          return EmpSheetFrame(
            title: item.name,
            subtitle: 'Pick a unit and quantity to sell.',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Unit', style: empSans(12.5, weight: FontWeight.w600, color: empMuted)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final u in item.sellableUnits)
                      EmpFilterPill(
                        label: u,
                        selected: selectedUnit == u,
                        onTap: () => setSheet(() {
                          final oldFactor = factor;
                          selectedUnit = u;
                          factor = factorFor(u, baseUnit, item.units);
                          final cur = double.tryParse(qtyCtrl.text.trim()) ?? 0;
                          if (cur > 0) {
                            final curInBase = cur * oldFactor;
                            final newInUnit = curInBase / factor;
                            final max = maxInUnit();
                            final clamped = newInUnit > max ? max : newInUnit;
                            qtyCtrl.text = fmtQty(clamped);
                          } else {
                            qtyCtrl.text = fmtQty(stepInUnit());
                          }
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: qtyCtrl,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  style: empSans(15, color: empInk),
                  onChanged: (_) => setSheet(() {}),
                  decoration: empField('Quantity').copyWith(
                    suffixText: selectedUnit,
                    suffixStyle: empSans(12, color: empMuted),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Step: ${fmtQty(step)} $selectedUnit',
                        style: empSans(12, color: empMuted),
                      ),
                    ),
                    Text(
                      'Max: ${fmtQty(maxInUnit())} $selectedUnit',
                      style: empSans(12, color: empMuted),
                    ),
                  ],
                ),
                if (!isValidStep && qty > 0) ...[
                  const SizedBox(height: 6),
                  Text(
                    'Must be in steps of ${fmtQty(step)} $selectedUnit.',
                    style: empSans(12, color: empDanger),
                  ),
                ],
                if (overMax) ...[
                  const SizedBox(height: 6),
                  Text(
                    'Only ${fmtQty(maxInUnit())} $selectedUnit available.',
                    style: empSans(12, color: empDanger),
                  ),
                ],
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  decoration: BoxDecoration(
                    color: empSurface,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${empMk(price)} × ${fmtQty(qty)}',
                          style: empSans(13, color: empInk),
                        ),
                      ),
                      Text(
                        empMk(total),
                        style: empMono(17, weight: FontWeight.w700, color: empPrimary),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: (qty > 0 && isValidStep && !overMax)
                      ? () {
                          final line = _cart[item.itemId];
                          if (line != null) {
                            final existingInBase =
                                line.qty * factorFor(line.unitName, baseUnit, item.units);
                            final addedInBase = qty * factor;
                            final totalInBase = existingInBase + addedInBase;
                            if (totalInBase > item.available) {
                              setSheet(() {});
                              empToast(
                                context,
                                'Only ${fmtQty(maxInUnit())} $selectedUnit available for ${item.name}.',
                                error: true,
                              );
                              return;
                            }
                            Navigator.of(ctx).pop(true);
                            setState(() {
                              line.unitName = selectedUnit;
                              line.qty = totalInBase / factor;
                            });
                          } else {
                            Navigator.of(ctx).pop(true);
                            setState(() {
                              _cart[item.itemId] = _Line(
                                item: item,
                                qty: qty,
                                unitName: selectedUnit,
                              );
                            });
                          }
                        }
                      : null,
                  style: empPrimaryButton(),
                  child: const Text('Add to sale'),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  void _bump(String id, double delta) {
    final line = _cart[id];
    if (line == null) return;
    // Step is in base units; convert to the line's unit for the +/- buttons.
    final stepInBase = line.item.quantityStep > 0 ? line.item.quantityStep : 1.0;
    final factor = factorFor(line.unitName, line.item.unit, line.item.units);
    final stepInUnit = stepInBase / factor;
    final bumpStep = stepInUnit < 0.1 ? 1.0 : stepInUnit;
    final next = roundQty(line.qty + delta * bumpStep);
    if (next <= 0) {
      setState(() => _cart.remove(id));
      return;
    }
    if (next * factor > line.item.available) {
      empToast(
        context,
        'Only ${fmtQty(line.item.available / factor)} ${line.unitName} available.',
        error: true,
      );
      return;
    }
    setState(() => line.qty = next);
  }

  void _setQty(String id, double qty) {
    final line = _cart[id];
    if (line == null) return;
    final factor = factorFor(line.unitName, line.item.unit, line.item.units);
    if (qty <= 0) {
      setState(() => _cart.remove(id));
      return;
    }
    if (qty * factor > line.item.available) {
      empToast(
        context,
        'Only ${fmtQty(line.item.available / factor)} ${line.unitName} available for ${line.item.name}.',
        error: true,
      );
      setState(() => line.qty = line.item.available / factor);
      return;
    }
    setState(() => line.qty = qty);
  }

  void _changeUnit(String id, String newUnitName) {
    final line = _cart[id];
    if (line == null) return;
    final oldFactor = factorFor(line.unitName, line.item.unit, line.item.units);
    final newFactor = factorFor(newUnitName, line.item.unit, line.item.units);
    // Convert qty to the new unit, clamped to availability
    final qtyInBase = line.qty * oldFactor;
    final maxInBase = line.item.available;
    final clampedBase = qtyInBase > maxInBase ? maxInBase : qtyInBase;
    setState(() {
      line.unitName = newUnitName;
      line.qty = clampedBase / newFactor;
    });
  }

  Future<void> _clearCart({VoidCallback? onChanged}) async {
    if (_cart.isEmpty &&
        _customer == null &&
        _cashCtrl.text.isEmpty &&
        _partCtrl.text.isEmpty) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear this sale?'),
        content: const Text(
          'All items and sale details entered so far will be removed.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Keep sale'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear sale'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _cart.clear();
      _customer = null;
      _cashCtrl.clear();
      _partCtrl.clear();
      _method = 'cash';
      _partMethod = 'cash';
      _formError = null;
    });
    onChanged?.call();
  }

  // ---- Checkout ------------------------------------------------------------------

  double? get _cashReceived => double.tryParse(_cashCtrl.text.trim());
  double? get _partAmount => _partCtrl.text.trim().isEmpty
      ? 0
      : double.tryParse(_partCtrl.text.trim());

  Future<void> _complete({bool fromSheet = false}) async {
    setState(() => _formError = null);
    final bid = _branchId;
    if (bid == null) {
      setState(() => _formError = 'Choose a branch first.');
      return;
    }
    if (_cart.isEmpty) {
      setState(() => _formError = 'The cart is empty — add an item first.');
      return;
    }
    for (final l in _cart.values) {
      final factor = factorFor(l.unitName, l.item.unit, l.item.units);
      final stepInBase = l.item.quantityStep > 0 ? l.item.quantityStep : 1.0;
      final stepInUnit = stepInBase / factor;
      if (!onStep(l.qty, stepInUnit)) {
        setState(() => _formError =
            '${l.item.name} must be sold in steps of ${fmtQty(stepInUnit)} ${l.unitName}.');
        return;
      }
    }
    if (_method == 'credit' && _customer == null) {
      setState(
        () => _formError = 'Credit sales need a customer. Add one below.',
      );
      return;
    }
    double? cashGiven;
    if (_method == 'cash') {
      cashGiven = _cashReceived;
      if (cashGiven == null || cashGiven < _total) {
        setState(
          () => _formError =
              'Cash received must cover the total of ${empMk(_total)}.',
        );
        return;
      }
    }
    double part = 0;
    if (_method == 'credit') {
      final p = _partAmount;
      if (p == null || p < 0 || p > _total) {
        setState(
          () => _formError =
              'Part-payment must be between 0 and ${empMk(_total)}.',
        );
        return;
      }
      part = p;
    }

    setState(() => _processing = true);
    final saleTotal = _total;
    final cashGivenForReceipt = _method == 'cash' ? cashGiven : null;
    final changeForReceipt = (_method == 'cash' && cashGiven != null)
        ? cashGiven - saleTotal
        : null;
    try {
      final receipt = await _repo.createSale(
        branchId: bid,
        lines: [
          for (final l in _cart.values)
            {
              'item_id': l.item.itemId,
              'quantity': roundQty(
                l.qty * factorFor(l.unitName, l.item.unit, l.item.units),
              ),
              'unit': l.unitName,
            },
        ],
        saleType: _saleType,
        method: _method,
        customerId: _customer?.id,
        partPayment: _method == 'credit' ? part : null,
        partMethod: _method == 'credit' && part > 0 ? _partMethod : null,
      );
      if (!mounted) return;
      setState(() {
        _processing = false;
        _cart.clear();
        _customer = null;
        _cashCtrl.clear();
        _partCtrl.clear();
        _formError = null;
      });
      await _refreshAll(silent: true);
      if (!mounted) return;
      // Coming from the mobile cart sheet: close it first so the receipt
      // opens cleanly (State.context stays valid — only the sheet pops).
      if (fromSheet) Navigator.of(context).pop();
      await _openReceipt(
        receipt,
        cashReceived: cashGivenForReceipt,
        change: changeForReceipt,
        isReprint: false,
      );
    } on SaleException catch (e) {
      if (mounted) setState(() => _processing = false);
      if (mounted) setState(() => _formError = e.message);
    } catch (e) {
      if (mounted) {
        setState(() {
          _processing = false;
          _formError = e.toString();
        });
      }
    }
  }

  Future<void> _openReceipt(
    Map<String, dynamic> receipt, {
    double? cashReceived,
    double? change,
    required bool isReprint,
  }) async {
    var paper = 'roll80';
    var auto = false;
    try {
      paper = await EmpPrefs.paperSize();
      auto = await EmpPrefs.autoPrint();
    } catch (_) {}
    if (!mounted) return;
    // A completed sale changes branch stock — tell the other tabs.
    if (!isReprint) stockChanged.value++;
    await _showSaleSheet(
      context,
      builder: (_) => _ReceiptSheet(
        receipt: receipt,
        cashReceived: isReprint ? null : cashReceived,
        change: isReprint ? null : change,
        initialFormat: paper,
        autoPrint: auto && !isReprint,
        onNewSale: () => Navigator.of(context).pop(),
      ),
    );
  }

  Future<void> _reprint(TodaySale s) async {
    try {
      final receipt = await _repo.getReceipt(s.id);
      if (!mounted) return;
      await _openReceipt(receipt, isReprint: true);
    } on SaleException catch (e) {
      if (mounted) empToast(context, e.message, error: true);
    }
  }

  Future<void> _pickCustomer() async {
    final bid = _branchId;
    if (bid == null) return;
    final picked = await _showSaleSheet<SaleCustomer>(
      context,
      builder: (_) => _CustomerSheet(repo: _repo, branchId: bid),
    );
    if (picked != null && mounted) setState(() => _customer = picked);
  }

  // ---- Build -----------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    // Keep the sign-out warning in Settings honest.
    saleCartCount.value = _cart.isEmpty ? 0 : _count;
    return Scaffold(
      backgroundColor: empBg,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, c) {
            final wide = c.maxWidth >= empWideBreakpoint;
            final showBar =
                !wide &&
                !_isStock &&
                !_historyMode &&
                _cart.isNotEmpty &&
                _branchId != null;
            return Stack(
              children: [
                SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                    wide ? 32 : 18,
                    wide ? 28 : 14,
                    wide ? 32 : 18,
                    24,
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1080),
                      child: _body(wide),
                    ),
                  ),
                ),
                if (showBar)
                  Positioned(
                    left: 18,
                    right: 18,
                    bottom: 12,
                    child: _cartBar(),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _cartBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: empPrimary,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '$_count ${_count == 1 ? 'item' : 'items'}',
                  style: empSans(12, color: Colors.white70),
                ),
                Text(
                  empMk(_total),
                  style: empMono(
                    17,
                    weight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
          FilledButton(
            onPressed: _openCartSheet,
            style: FilledButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: empPrimary,
              minimumSize: const Size(0, 46),
              textStyle: empSans(14, weight: FontWeight.w700),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(4),
              ),
            ),
            child: const Text('View cart'),
          ),
        ],
      ),
    );
  }

  Future<void> _openCartSheet() async {
    await _showSaleSheet<void>(
      context,
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheet) => EmpSheetFrame(
          title: 'Cart',
          subtitle: _branchLabel,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _checkoutCard(
                true,
                inSheet: true,
                onChanged: () => setSheet(() {}),
              ),
              const SizedBox(height: 10),
              SizedBox(
                height: 54,
                child: FilledButton(
                  onPressed: _processing
                      ? null
                      : () async {
                          await _complete(fromSheet: true);
                          setSheet(() {});
                        },
                  style: empPrimaryButton(height: 54),
                  child: _processing
                      ? const SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : Text('Complete sale · ${empMk(_total)}'),
                ),
              ),
              if (_formError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _formError!,
                  style: empSans(
                    12.5,
                    weight: FontWeight.w600,
                    color: empDanger,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Widget _body(bool wide) {
    if (_isStock) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border.all(color: empBorder),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Sales are handled at the counter',
              style: empSans(15, weight: FontWeight.w700, color: empInk),
            ),
            const SizedBox(height: 4),
            Text(
              'Your role records stock, not sales. Head to the Stock tab to receive deliveries.',
              style: empSans(13, color: empMuted),
            ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _header(wide),
        const SizedBox(height: 14),
        if (_isAdmin) ...[_adminBranchCard(), const SizedBox(height: 14)],
        if (_historyMode)
          _HistoryBlock(
            sales: _today,
            loading: _historyLoading,
            onTap: _reprint,
            onRefresh: () => _loadHistory(),
          )
        else if (wide)
          _desktop()
        else
          _mobileSearch(),
      ],
    );
  }

  Widget _header(bool wide) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _historyMode ? 'Today’s sales' : 'New sale',
                style: empSans(22, weight: FontWeight.w700, color: empInk),
              ),
              const SizedBox(height: 2),
              Text(_branchLabel, style: empSans(12.5, color: empMuted)),
            ],
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: empSurface,
            border: Border.all(color: empBorder),
            borderRadius: BorderRadius.circular(4),
          ),
          padding: const EdgeInsets.all(3),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _modeTab(
                'Sell',
                !_historyMode,
                () => setState(() => _historyMode = false),
              ),
              _modeTab('History', _historyMode, () {
                setState(() => _historyMode = true);
                _loadHistory();
              }),
            ],
          ),
        ),
      ],
    );
  }

  Widget _modeTab(String label, bool active, VoidCallback onTap) {
    return Material(
      color: active ? empPrimary : Colors.transparent,
      borderRadius: BorderRadius.circular(4),
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Text(
            label,
            style: empSans(
              13,
              weight: FontWeight.w600,
              color: active ? Colors.white : empMuted,
            ),
          ),
        ),
      ),
    );
  }

  Widget _adminBranchCard() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        border: Border.all(color: empBorder),
        borderRadius: BorderRadius.circular(4),
        color: Colors.white,
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: _adminBranchId,
          isExpanded: true,
          hint: Text(
            'Choose a branch to sell from',
            style: empSans(13.5, color: empMuted),
          ),
          style: empSans(14, color: empInk),
          items: [
            for (final b in _branches)
              DropdownMenuItem(value: b.id, child: Text(b.name)),
          ],
          onChanged: (v) {
            setState(() => _adminBranchId = v);
            _refreshAll();
          },
        ),
      ),
    );
  }

  // ---- Desktop: two panels -----------------------------------------------------------

  Widget _desktop() {
    final selling = _branchId != null;
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 3,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _searchRow(autofocus: true),
                const SizedBox(height: 10),
                _categoryChips(),
                const SizedBox(height: 10),
                _resultsList(),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            flex: 2,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: SingleChildScrollView(child: _checkoutCard(selling)),
                ),
                const SizedBox(height: 10),
                _completeButton(selling),
                if (_formError != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    _formError!,
                    style: empSans(
                      12.5,
                      weight: FontWeight.w600,
                      color: empDanger,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ---- Mobile: search + results, cart behind a bottom bar ------------------------------

  Widget _mobileSearch() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _searchRow(autofocus: false),
        const SizedBox(height: 10),
        _categoryChips(),
        const SizedBox(height: 10),
        _resultsList(),
        // Bottom cart bar reserves space so content isn't hidden behind it.
        SizedBox(height: _cart.isEmpty ? 8 : 76),
      ],
    );
  }

  // ---- Shared pieces ---------------------------------------------------------------------

  Widget _searchRow({required bool autofocus}) {
    return TextField(
      controller: _searchCtrl,
      focusNode: _searchFocus,
      autofocus: autofocus,
      onChanged: (v) {
        setState(() => _search = v);
        _searchItems(silent: true);
      },
      style: empSans(15, color: empInk),
      textInputAction: TextInputAction.search,
      decoration: empField('Search items…').copyWith(
        prefixIcon: const Icon(Icons.search, size: 22, color: empMuted),
        suffixIcon: _search.isEmpty
            ? null
            : IconButton(
                icon: const Icon(Icons.clear, size: 18, color: empMuted),
                onPressed: () {
                  _searchCtrl.clear();
                  setState(() => _search = '');
                  _searchItems(silent: true);
                },
              ),
      ),
    );
  }

  Widget _categoryChips() {
    if (_categories.isEmpty) return const SizedBox.shrink();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          EmpFilterPill(
            label: 'All',
            selected: _category == null,
            onTap: () {
              setState(() => _category = null);
              _searchItems(silent: true);
            },
          ),
          const SizedBox(width: 8),
          for (final c in _categories) ...[
            EmpFilterPill(
              label: c,
              selected: _category == c,
              onTap: () {
                setState(() => _category = _category == c ? null : c);
                _searchItems(silent: true);
              },
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }

  Widget _resultsList() {
    if (_branchId == null) {
      return const EmpEmpty(
        icon: Icons.storefront_outlined,
        title: 'Choose a branch',
        message: 'Select a branch above to start selling.',
      );
    }
    if (_itemsLoading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 40),
        child: Center(child: CircularProgressIndicator(color: empPrimary)),
      );
    }
    if (_itemsError != null) {
      return EmpEmpty(
        icon: Icons.cloud_off_outlined,
        title: 'Could not load items',
        message: _itemsError!,
        action: OutlinedButton.icon(
          onPressed: () => _searchItems(),
          icon: const Icon(Icons.refresh, size: 17),
          label: const Text('Try again'),
          style: OutlinedButton.styleFrom(
            foregroundColor: empPrimary,
            side: const BorderSide(color: empBorder),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return EmpEmpty(
        icon: Icons.search_off_outlined,
        title: 'No items found',
        message: _search.trim().isEmpty
            ? 'No items with stock at this branch yet.'
            : 'No items found for “${_search.trim()}”.',
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: empBorder),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        children: List.generate(_items.length, (i) {
          final item = _items[i];
          final isLast = i == _items.length - 1;
          return _ItemRow(
            item: item,
            price: _saleType == 'wholesale' ? item.wholesale : item.retail,
            saleType: _saleType,
            isLast: isLast,
            onAdd: () => _add(item),
          );
        }),
      ),
    );
  }

  /// Right panel (desktop) / cart sheet content (mobile).
  Widget _checkoutCard(
    bool selling, {
    bool inSheet = false,
    VoidCallback? onChanged,
  }) {
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Cart ($_count ${_count == 1 ? 'item' : 'items'})',
                style: empSans(15, weight: FontWeight.w700, color: empInk),
              ),
            ),
            if (_cart.isNotEmpty)
              TextButton.icon(
                onPressed: _processing
                    ? null
                    : () => _clearCart(onChanged: onChanged),
                icon: const Icon(Icons.delete_outline, size: 17),
                label: const Text('Clear'),
                style: TextButton.styleFrom(foregroundColor: empDanger),
              ),
          ],
        ),
        const SizedBox(height: 10),
        if (_cart.isEmpty)
          Text(
            'Tap + on an item to add it.',
            style: empSans(13, color: empMuted),
          )
        else
          for (final l in _cart.values)
            _CartLineRow(
              key: ValueKey(l.item.itemId),
              line: l,
              price: _priceOf(l),
              onBump: (id, delta) {
                _bump(id, delta);
                onChanged?.call();
              },
              onSet: (id, qty) {
                _setQty(id, qty);
                onChanged?.call();
              },
              onUnitChanged: (id, unitName) {
                _changeUnit(id, unitName);
                onChanged?.call();
              },
            ),
        const Divider(height: 20, color: empBorder),
        Text(
          'Sale type',
          style: empSans(12.5, weight: FontWeight.w600, color: empMuted),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: _typeTab(
                'Retail',
                _saleType == 'retail',
                () => setState(() => _saleType = 'retail'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _typeTab(
                'Wholesale',
                _saleType == 'wholesale',
                () => setState(() => _saleType = 'wholesale'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        _CustomerBlock(
          customer: _customer,
          required: _method == 'credit',
          onPick: _pickCustomer,
          onClear: () => setState(() => _customer = null),
        ),
        const SizedBox(height: 14),
        _PaymentBlock(
          method: _method,
          onMethod: (m) => setState(() => _method = m),
          cashCtrl: _cashCtrl,
          total: _total,
          partCtrl: _partCtrl,
          partMethod: _partMethod,
          onPartMethod: (m) => setState(() => _partMethod = m),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: Text(
                'Total',
                style: empSans(15, weight: FontWeight.w700, color: empInk),
              ),
            ),
            Text(
              empMk(_total),
              style: empMono(19, weight: FontWeight.w700, color: empPrimary),
            ),
          ],
        ),
        if (!selling)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Choose a branch to enable checkout.',
              style: empSans(12, color: empMuted),
            ),
          ),
      ],
    );
    if (inSheet) return content;
    return EmpCard(child: content);
  }

  Widget _typeTab(String label, bool active, VoidCallback onTap) {
    return Material(
      color: active ? empPrimaryTint : Colors.transparent,
      borderRadius: BorderRadius.circular(4),
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: active ? empPrimary : empBorder,
              width: 1,
            ),
          ),
          child: Center(
            child: Text(
              label,
              style: empSans(
                13.5,
                weight: FontWeight.w600,
                color: active ? empPrimary : empMuted,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _completeButton(bool selling) {
    return SizedBox(
      height: 44,
      child: FilledButton(
        onPressed: (!selling || _processing || _cart.isEmpty)
            ? null
            : _complete,
        style: empPrimaryButton(height: 44),
        child: _processing
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
            : Text('Complete sale · ${empMk(_total)}'),
      ),
    );
  }
}

// ============================================================================
// ITEM ROW (greyed out when there is nothing sellable)
// ============================================================================

class _ItemRow extends StatelessWidget {
  final SaleItem item;
  final double price;
  final String saleType;
  final bool isLast;
  final VoidCallback onAdd;
  const _ItemRow({
    required this.item,
    required this.price,
    required this.saleType,
    required this.isLast,
    required this.onAdd,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = item.inStock;
    return Opacity(
      opacity: enabled ? 1 : 0.5,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          border: isLast ? null : const Border(bottom: BorderSide(color: empBorder)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.name,
                    style: empSans(
                      13.5,
                      weight: FontWeight.w600,
                      color: enabled ? empInk : empMuted,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    enabled
                        ? '${empMk(price)}${saleType == 'wholesale' ? ' wholesale' : ''} · ${empQty(item.available)} ${item.unit} available'
                        : 'Out of stock',
                    style: empSans(12, color: enabled ? empMuted : empDanger),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 34,
              height: 34,
              child: FilledButton(
                onPressed: enabled ? onAdd : null,
                style: FilledButton.styleFrom(
                  backgroundColor: empPrimary,
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: empBorder,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4),
                  ),
                  padding: EdgeInsets.zero,
                ),
                child: const Icon(Icons.add, size: 20),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// CART LINE
// ============================================================================

class _CartLineRow extends StatefulWidget {
  final _Line line;
  final double price;
  final void Function(String id, double delta) onBump;
  final void Function(String id, double qty) onSet;
  final void Function(String id, String unitName) onUnitChanged;
  const _CartLineRow({
    super.key,
    required this.line,
    required this.price,
    required this.onBump,
    required this.onSet,
    required this.onUnitChanged,
  });

  @override
  State<_CartLineRow> createState() => _CartLineRowState();
}

class _CartLineRowState extends State<_CartLineRow> {
  late final TextEditingController _qtyCtrl;
  late final FocusNode _qtyFocus;

  @override
  void initState() {
    super.initState();
    _qtyCtrl = TextEditingController(text: fmtQty(widget.line.qty));
    _qtyFocus = FocusNode();
    _qtyFocus.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(covariant _CartLineRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Keep the field in sync when +/- buttons (or clamping) change qty,
    // but don't stomp on what the user is actively typing.
    final current = fmtQty(widget.line.qty);
    if (!_qtyFocus.hasFocus && _qtyCtrl.text != current) {
      _qtyCtrl.text = current;
    }
  }

  @override
  void dispose() {
    _qtyFocus.removeListener(_onFocusChange);
    _qtyFocus.dispose();
    _qtyCtrl.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    if (!_qtyFocus.hasFocus) _commit();
  }

  void _commit() {
    final raw = _qtyCtrl.text.trim();
    final parsed = double.tryParse(raw);
    if (parsed == null) {
      // Invalid input — revert to the real qty.
      _qtyCtrl.text = fmtQty(widget.line.qty);
      return;
    }
    if (parsed != widget.line.qty) {
      widget.onSet(widget.line.item.itemId, parsed);
    } else {
      // Normalise formatting (e.g. "02" -> "2").
      final formatted = fmtQty(widget.line.qty);
      if (_qtyCtrl.text != formatted) _qtyCtrl.text = formatted;
    }
  }

  @override
  Widget build(BuildContext context) {
    final line = widget.line;
    final factor = factorFor(line.unitName, line.item.unit, line.item.units);
    final stepInBase = line.item.quantityStep > 0 ? line.item.quantityStep : 1;
    final stepInUnit = stepInBase / factor;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      line.item.name,
                      style: empSans(13.5, weight: FontWeight.w600, color: empInk),
                    ),
                    Text(
                      '${empMk(widget.price)} ${line.unitName} · ${empMk(line.qty * widget.price)}',
                      style: empSans(12, color: empMuted),
                    ),
                  ],
                ),
              ),
              // Unit picker (only shown when the item has extra units)
              if (line.item.sellableUnits.length > 1)
                PopupMenuButton<String>(
                  tooltip: 'Change unit',
                  itemBuilder: (_) => [
                    for (final u in line.item.sellableUnits)
                      PopupMenuItem(
                        value: u,
                        child: Text(u, style: empSans(13)),
                      ),
                  ],
                  onSelected: (u) {
                    if (u == line.unitName) return;
                    // Convert the current qty to the new unit
                    final newFactor = factorFor(u, line.item.unit, line.item.units);
                    final newQty = line.qty * factor / newFactor;
                    // Round to the new unit's step
                    final newStep = stepInBase / newFactor;
                    final rounded = (newQty / newStep).roundToDouble() * newStep;
                    widget.onUnitChanged(line.item.itemId, u);
                    // Update the text field to match
                    _qtyCtrl.text = fmtQty(rounded);
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      border: Border.all(color: empBorder),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(line.unitName, style: empSans(12, color: empInk)),
                        const Icon(Icons.arrow_drop_down, size: 16, color: empMuted),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Container(
                decoration: BoxDecoration(
                  border: Border.all(color: empBorder),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.remove, size: 17),
                      color: empPrimary,
                      onPressed: () => widget.onBump(line.item.itemId, -1),
                      visualDensity: VisualDensity.compact,
                    ),
                    SizedBox(
                      width: 68,
                      child: Center(
                        child: TextField(
                          controller: _qtyCtrl,
                          focusNode: _qtyFocus,
                          textAlign: TextAlign.center,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          textInputAction: TextInputAction.done,
                          style: empMono(
                            13.5,
                            weight: FontWeight.w700,
                            color: empInk,
                          ),
                          decoration: const InputDecoration(
                            border: InputBorder.none,
                            isDense: true,
                            contentPadding: EdgeInsets.symmetric(vertical: 6),
                          ),
                          onSubmitted: (_) => _commit(),
                          onTap: () => _qtyCtrl.selection = TextSelection(
                            baseOffset: 0,
                            extentOffset: _qtyCtrl.text.length,
                          ),
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.add, size: 17),
                      color: empPrimary,
                      onPressed: () => widget.onBump(line.item.itemId, 1),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                'step ${fmtQty(stepInUnit)}',
                style: empSans(11, color: empMuted),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// CUSTOMER BLOCK
// ============================================================================

class _CustomerBlock extends StatelessWidget {
  final SaleCustomer? customer;
  final bool required;
  final VoidCallback onPick;
  final VoidCallback onClear;
  const _CustomerBlock({
    required this.customer,
    required this.required,
    required this.onPick,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Customer${required ? ' (required for credit)' : ' (optional)'}',
          style: empSans(12.5, weight: FontWeight.w600, color: empMuted),
        ),
        const SizedBox(height: 6),
        if (customer == null)
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: onPick,
              style: OutlinedButton.styleFrom(
                foregroundColor: empPrimary,
                minimumSize: const Size(0, 44),
                side: const BorderSide(color: empBorder),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
              icon: const Icon(Icons.person_add_outlined, size: 18),
              label: const Text('Add customer'),
            ),
          )
        else
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: empPrimaryTint,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        customer!.name,
                        style: empSans(
                          13.5,
                          weight: FontWeight.w700,
                          color: empPrimary,
                        ),
                      ),
                      if (customer!.balance > 0)
                        Text(
                          'Owes ${empMk(customer!.balance)}',
                          style: empSans(11.5, color: empPrimary),
                        ),
                    ],
                  ),
                ),
                TextButton(
                  onPressed: onPick,
                  child: Text(
                    'Change',
                    style: empSans(
                      12.5,
                      weight: FontWeight.w600,
                      color: empPrimary,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, size: 17, color: empPrimary),
                  onPressed: onClear,
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _CustomerSheet extends StatefulWidget {
  final SaleRepository repo;
  final String branchId;
  const _CustomerSheet({required this.repo, required this.branchId});

  @override
  State<_CustomerSheet> createState() => _CustomerSheetState();
}

class _CustomerSheetState extends State<_CustomerSheet> {
  final _searchCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  List<SaleCustomer> _results = [];
  bool _searching = false;
  bool _adding = false;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _nameCtrl.dispose();
    _phoneCtrl.dispose();
    super.dispose();
  }

  Future<void> _search(String q) async {
    setState(() => _searching = true);
    try {
      final res = await widget.repo.searchCustomers(
        branchId: widget.branchId,
        query: q,
      );
      if (!mounted) return;
      if (_searchCtrl.text != q) return;
      setState(() {
        _results = res;
        _searching = false;
      });
    } catch (_) {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _create() async {
    if (_nameCtrl.text.trim().isEmpty) {
      setState(() => _error = 'Enter the customer’s name.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final c = await widget.repo.createCustomer(
        branchId: widget.branchId,
        name: _nameCtrl.text,
        phone: _phoneCtrl.text,
      );
      if (mounted) Navigator.of(context).pop(c);
    } on SaleException catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return EmpSheetFrame(
      title: 'Customer',
      subtitle: 'Search, or add a new one on the spot.',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _searchCtrl,
            onChanged: _search,
            style: empSans(14, color: empInk),
            decoration: empField('Search name…').copyWith(
              prefixIcon: const Icon(Icons.search, size: 20, color: empMuted),
            ),
          ),
          const SizedBox(height: 8),
          if (_searching)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 10),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: empPrimary,
                  ),
                ),
              ),
            )
          else
            for (final c in _results)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  c.name,
                  style: empSans(14, weight: FontWeight.w600, color: empInk),
                ),
                subtitle: Text(
                  '${c.phone.isEmpty ? 'no phone' : c.phone}${c.balance > 0 ? ' · owes ${empMk(c.balance)}' : ''}',
                  style: empSans(12, color: empMuted),
                ),
                trailing: const Icon(Icons.chevron_right, color: empMuted),
                onTap: () => Navigator.of(context).pop(c),
              ),
          TextButton.icon(
            onPressed: () => setState(() => _adding = !_adding),
            icon: Icon(_adding ? Icons.remove : Icons.add, size: 17),
            label: Text(
              _adding ? 'Hide new-customer form' : 'New customer',
              style: empSans(13, weight: FontWeight.w600, color: empPrimary),
            ),
          ),
          if (_adding) ...[
            TextField(
              controller: _nameCtrl,
              style: empSans(14, color: empInk),
              decoration: empField('Full name'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _phoneCtrl,
              keyboardType: TextInputType.phone,
              style: empSans(14, color: empInk),
              decoration: empField('Phone (optional)'),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: empSans(12.5, weight: FontWeight.w600, color: empDanger),
              ),
            ],
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _saving ? null : _create,
              style: empPrimaryButton(height: 46),
              child: _saving
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Text('Save customer'),
            ),
          ],
        ],
      ),
    );
  }
}

// ============================================================================
// PAYMENT BLOCK
// ============================================================================

class _PaymentBlock extends StatelessWidget {
  final String method;
  final ValueChanged<String> onMethod;
  final TextEditingController cashCtrl;
  final double total;
  final TextEditingController partCtrl;
  final String partMethod;
  final ValueChanged<String> onPartMethod;
  const _PaymentBlock({
    required this.method,
    required this.onMethod,
    required this.cashCtrl,
    required this.total,
    required this.partCtrl,
    required this.partMethod,
    required this.onPartMethod,
  });

  @override
  Widget build(BuildContext context) {
    const methods = [
      ('cash', 'Cash', Icons.payments_outlined),
      ('airtel_money', 'Airtel Money', Icons.smartphone_outlined),
      ('tnm_mpamba', 'TNM Mpamba', Icons.smartphone_outlined),
      ('card', 'Card', Icons.credit_card_outlined),
      ('credit', 'Credit', Icons.book_outlined),
    ];
    final cashGiven = double.tryParse(cashCtrl.text.trim());
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Payment',
          style: empSans(12.5, weight: FontWeight.w600, color: empMuted),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (v, label, icon) in methods)
              EmpFilterPill(
                label: label,
                icon: icon,
                selected: method == v,
                onTap: () => onMethod(v),
              ),
          ],
        ),
        if (method == 'cash') ...[
          const SizedBox(height: 10),
          TextField(
            controller: cashCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: empSans(15, color: empInk),
            onChanged: (_) => (context as Element).markNeedsBuild(),
            decoration: empField('Cash received (MK)'),
          ),
          if (cashGiven != null && cashGiven >= total) ...[
            const SizedBox(height: 6),
            Text(
              'Change: ${empMk(cashGiven - total)}',
              style: empSans(13.5, weight: FontWeight.w700, color: empSuccess),
            ),
          ],
        ],
        if (method == 'credit') ...[
          const SizedBox(height: 10),
          TextField(
            controller: partCtrl,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            style: empSans(14, color: empInk),
            onChanged: (_) => (context as Element).markNeedsBuild(),
            decoration: empField(
              'Part-payment now (optional)',
              hint: '0 if nothing paid',
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            children: [
              for (final (v, label) in [
                ('cash', 'Cash'),
                ('airtel_money', 'Airtel Money'),
                ('tnm_mpamba', 'TNM Mpamba'),
                ('card', 'Card'),
              ])
                EmpFilterPill(
                  label: label,
                  selected: partMethod == v,
                  onTap: () => onPartMethod(v),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

// ============================================================================
// TODAY'S SALES (history toggle + reprints)
// ============================================================================

class _HistoryBlock extends StatelessWidget {
  final List<TodaySale> sales;
  final bool loading;
  final ValueChanged<TodaySale> onTap;
  final VoidCallback onRefresh;
  const _HistoryBlock({
    required this.sales,
    required this.loading,
    required this.onTap,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 40),
        child: Center(child: CircularProgressIndicator(color: empPrimary)),
      );
    }
    if (sales.isEmpty) {
      return const EmpEmpty(
        icon: Icons.receipt_long_outlined,
        message: 'No sales recorded at this branch today yet.',
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: empBorder),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        children: List.generate(sales.length, (i) {
          final s = sales[i];
          var time = '';
          try {
            final d = DateTime.parse(s.time).toLocal();
            time =
                '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
          } catch (_) {}
          return Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: () => onTap(s),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 11,
                ),
                decoration: BoxDecoration(
                  border: i == sales.length - 1
                      ? null
                      : const Border(bottom: BorderSide(color: empBorder)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.receipt,
                            style: empSans(
                              13,
                              weight: FontWeight.w600,
                              color: empInk,
                            ),
                          ),
                          Text(
                            '$time · ${_methodName(s.method)}',
                            style: empSans(11.5, color: empMuted),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      empMk(s.total),
                      style: empMono(
                        13,
                        weight: FontWeight.w700,
                        color: empInk,
                      ),
                    ),
                    const SizedBox(width: 4),
                    const Icon(Icons.chevron_right, size: 17, color: empMuted),
                  ],
                ),
              ),
            ),
          );
        }),
      ),
    );
  }

  String _methodName(String m) {
    switch (m) {
      case 'airtel_money':
        return 'Airtel Money';
      case 'tnm_mpamba':
        return 'TNM Mpamba';
      case 'mobile_money':
        return 'Mobile money';
      case 'credit':
        return 'Credit';
      case 'card':
        return 'Card';
      default:
        return 'Cash';
    }
  }
}

// ============================================================================
// RECEIPT SHEET (dialog on desktop, full-screen sheet on mobile)
// ============================================================================

Future<T?> _showSaleSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
}) {
  final wide = MediaQuery.of(context).size.width >= empWideBreakpoint;
  if (wide) {
    return showDialog<T>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: SingleChildScrollView(child: builder(ctx)),
        ),
      ),
    );
  }
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.92,
      minChildSize: 0.5,
      builder: (_, ctrl) => Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(6)),
        ),
        child: SingleChildScrollView(controller: ctrl, child: builder(ctx)),
      ),
    ),
  );
}

class _ReceiptSheet extends StatefulWidget {
  final Map<String, dynamic> receipt;
  final double? cashReceived;
  final double? change;
  final String initialFormat;
  final bool autoPrint;
  final VoidCallback onNewSale;
  const _ReceiptSheet({
    required this.receipt,
    required this.cashReceived,
    required this.change,
    this.initialFormat = 'roll80',
    this.autoPrint = false,
    required this.onNewSale,
  });

  @override
  State<_ReceiptSheet> createState() => _ReceiptSheetState();
}

class _ReceiptSheetState extends State<_ReceiptSheet> {
  late String _format = widget.initialFormat;
  bool _busy = false;
  bool _autoDone = false;

  @override
  void initState() {
    super.initState();
    if (widget.autoPrint) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_autoDone) {
          _autoDone = true;
          _print();
        }
      });
    }
  }

  PdfPageFormat get _pageFormat {
    switch (_format) {
      case 'roll57':
        return PdfPageFormat.roll57;
      case 'a5':
        return PdfPageFormat.a5;
      default:
        return PdfPageFormat.roll80;
    }
  }

  Future<void> _print() async {
    setState(() => _busy = true);
    try {
      await ReceiptService.printReceipt(
        widget.receipt,
        format: _pageFormat,
        cashReceived: widget.cashReceived,
        change: widget.change,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _share() async {
    setState(() => _busy = true);
    try {
      await ReceiptService.shareReceipt(
        widget.receipt,
        format: _pageFormat,
        cashReceived: widget.cashReceived,
        change: widget.change,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.receipt;
    final items = ((r['items'] as List?) ?? []).cast<Map<String, dynamic>>();
    final total = ((r['total_amount'] as num?) ?? 0).toDouble();
    final paid = ((r['amount_paid'] as num?) ?? 0).toDouble();
    final due = ((r['balance_due'] as num?) ?? 0).toDouble();
    final method = (r['payment_method'] as String?) ?? '';
    final methodLabel = switch (method) {
      'airtel_money' => 'Airtel Money',
      'tnm_mpamba' => 'TNM Mpamba',
      'mobile_money' => 'Mobile money',
      'credit' => 'Credit',
      'card' => 'Card',
      _ => 'Cash',
    };
    final body = Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        12,
        24,
        MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: empBorder,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              const Icon(Icons.check_circle, size: 26, color: empSuccess),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Sale complete',
                      style: empSans(
                        18,
                        weight: FontWeight.w700,
                        color: empInk,
                      ),
                    ),
                    Text(
                      'Receipt ${r['receipt_number'] ?? ''}',
                      style: empSans(13, color: empMuted),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 20, color: empMuted),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: empBg,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Column(
              children: [
                for (final it in items)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${it['name']} × ${it['quantity']}',
                            style: empSans(13, color: empInk),
                          ),
                        ),
                        Text(
                          empMk((it['subtotal'] as num).toDouble()),
                          style: empMono(
                            13,
                            weight: FontWeight.w600,
                            color: empInk,
                          ),
                        ),
                      ],
                    ),
                  ),
                const Divider(color: empBorder),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Total',
                        style: empSans(
                          14,
                          weight: FontWeight.w700,
                          color: empInk,
                        ),
                      ),
                    ),
                    Text(
                      empMk(total),
                      style: empMono(
                        16,
                        weight: FontWeight.w700,
                        color: empPrimary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Paid ($methodLabel)',
                        style: empSans(12.5, color: empMuted),
                      ),
                    ),
                    Text(empMk(paid), style: empMono(12.5, color: empMuted)),
                  ],
                ),
                if (due > 0)
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Balance owing',
                          style: empSans(
                            12.5,
                            weight: FontWeight.w700,
                            color: empDanger,
                          ),
                        ),
                      ),
                      Text(
                        empMk(due),
                        style: empMono(
                          12.5,
                          weight: FontWeight.w700,
                          color: empDanger,
                        ),
                      ),
                    ],
                  ),
                if (widget.cashReceived != null) ...[
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Cash received',
                          style: empSans(12.5, color: empMuted),
                        ),
                      ),
                      Text(
                        empMk(widget.cashReceived!),
                        style: empMono(12.5, color: empMuted),
                      ),
                    ],
                  ),
                ],
                if (widget.change != null && widget.change! > 0)
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Change',
                          style: empSans(
                            12.5,
                            weight: FontWeight.w700,
                            color: empSuccess,
                          ),
                        ),
                      ),
                      Text(
                        empMk(widget.change!),
                        style: empMono(
                          12.5,
                          weight: FontWeight.w700,
                          color: empSuccess,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Paper size',
            style: empSans(12.5, weight: FontWeight.w600, color: empMuted),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              _formatChip('80mm receipt', 'roll80'),
              const SizedBox(width: 8),
              _formatChip('58mm receipt', 'roll57'),
              const SizedBox(width: 8),
              _formatChip('A5 paper', 'a5'),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _print,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: empPrimary,
                    minimumSize: const Size(0, 50),
                    side: const BorderSide(color: empBorder),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  icon: const Icon(Icons.print_outlined, size: 19),
                  label: const Text('Print'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : _share,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: empPrimary,
                    minimumSize: const Size(0, 50),
                    side: const BorderSide(color: empBorder),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(4),
                    ),
                  ),
                  icon: const Icon(Icons.share_outlined, size: 19),
                  label: const Text('Share'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 52,
            child: FilledButton(
              onPressed: widget.onNewSale,
              style: empPrimaryButton(height: 52),
              child: const Text('New sale'),
            ),
          ),
        ],
      ),
    );
    // Desktop dialog already scrolls; mobile sheet scrolls via its own view.
    if (MediaQuery.of(context).size.width >= empWideBreakpoint) return body;
    return SafeArea(child: body);
  }

  Widget _formatChip(String label, String value) {
    return EmpFilterPill(
      label: label,
      selected: _format == value,
      onTap: () => setState(() => _format = value),
    );
  }
}
