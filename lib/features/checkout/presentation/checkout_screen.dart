import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/network/connectivity_provider.dart';
import '../data/models/create_order_dto.dart';
import '../data/orders_repository.dart';
import '../data/models/payments_config.dart';
import 'widgets/rate_staleness_chip.dart';

/// Resultado de normalizar un pago mixto antes de enviarlo al servidor.
class NormalizedMixedPayment {
  final String paymentMethod;
  final List<PaymentSplit> pagos;

  const NormalizedMixedPayment({
    required this.paymentMethod,
    required this.pagos,
  });
}

/// Normaliza las partes de un pago mixto para que sumen exactamente [totalUsd]
/// (al centavo) y el servidor nunca rechace la orden por excedentes o redondeos.
///
/// Cuando el cajero recibe un excedente (vuelto en Bs.), el exceso se descuenta
/// primero de `EFECTIVO_BS`, luego `PAGOMOVIL`, luego `TERMINAL_POS`, luego
/// `EFECTIVO_USD` y por último cualquier otro método (desempatando por mayor
/// monto). Si al descontar queda una sola parte positiva, colapsa a un pago de
/// método único con `pagos` vacío (el servidor exige ≥2 partes cuando se envía
/// `pagos`).
NormalizedMixedPayment normalizeMixedPayments(
  List<PaymentSplit> rawSplits,
  double totalUsd,
) {
  if (rawSplits.isEmpty) {
    return const NormalizedMixedPayment(
      paymentMethod: 'EFECTIVO_USD',
      pagos: [],
    );
  }

  int toCents(double value) {
    final cents = (value * 100).round();
    return cents < 0 ? 0 : cents;
  }

  int priorityOf(String method) {
    return switch (method) {
      'EFECTIVO_BS' => 0,
      'PAGOMOVIL' => 1,
      'TERMINAL_POS' => 2,
      'EFECTIVO_USD' => 3,
      _ => 4,
    };
  }

  final totalCents = toCents(totalUsd);
  final entries = [
    for (var i = 0; i < rawSplits.length; i++)
      _SplitCents(i, rawSplits[i].method, toCents(rawSplits[i].amount)),
  ];

  final rawSumCents = entries.fold<int>(0, (sum, e) => sum + e.cents);
  var excessCents = rawSumCents - totalCents;

  if (excessCents > 0) {
    final byDeductionOrder = List<_SplitCents>.from(entries)
      ..sort((a, b) {
        final byPrio = priorityOf(a.method).compareTo(priorityOf(b.method));
        if (byPrio != 0) return byPrio;
        final byAmount = b.cents.compareTo(a.cents);
        if (byAmount != 0) return byAmount;
        return a.index.compareTo(b.index);
      });

    for (final entry in byDeductionOrder) {
      if (excessCents <= 0) break;
      final deduct = entry.cents < excessCents ? entry.cents : excessCents;
      entry.cents -= deduct;
      excessCents -= deduct;
    }
  } else if (excessCents < 0) {
    // Ajuste fino (típicamente -1 centavo por redondeo desde Bs.): se suma a
    // la parte de mayor monto para cuadrar exactamente con el total.
    final largest = entries.reduce((a, b) => b.cents > a.cents ? b : a);
    largest.cents += -excessCents;
  }

  final positive = entries.where((e) => e.cents > 0).toList();
  if (positive.isEmpty) {
    return NormalizedMixedPayment(
      paymentMethod: rawSplits.first.method,
      pagos: const [],
    );
  }
  if (positive.length == 1) {
    return NormalizedMixedPayment(
      paymentMethod: positive.single.method,
      pagos: const [],
    );
  }

  final mainMethod = positive.reduce((a, b) => b.cents > a.cents ? b : a).method;
  return NormalizedMixedPayment(
    paymentMethod: mainMethod,
    pagos: [
      for (final p in positive)
        PaymentSplit(method: p.method, amount: p.cents / 100.0),
    ],
  );
}

class _SplitCents {
  final int index;
  final String method;
  int cents;

  _SplitCents(this.index, this.method, this.cents);
}

class CheckoutScreen extends ConsumerStatefulWidget {
  final List<OrderItemIn> cartItems;
  final double subtotal;
  final double? currentRate;
  final Future<void> Function(CreateOrderIn orderPayload) onSubmitOrder;

  const CheckoutScreen({
    super.key,
    required this.cartItems,
    required this.subtotal,
    this.currentRate,
    required this.onSubmitOrder,
  });

  @override
  ConsumerState<CheckoutScreen> createState() => _CheckoutScreenState();
}

class _CheckoutScreenState extends ConsumerState<CheckoutScreen> {
  final _formKey = GlobalKey<FormState>();

  final _customerNameCtrl = TextEditingController();
  final _paymentRefCtrl = TextEditingController();
  final _couponCodeCtrl = TextEditingController();
  final _discountVolumenCtrl = TextEditingController();
  final _noteCtrl = TextEditingController();
  final _cashReceivedCtrl = TextEditingController();
  final _cashChangeUsdCtrl = TextEditingController();

  // Coupon state
  bool _isValidatingCoupon = false;
  double _couponDiscount = 0.0;
  String? _couponMessage;
  bool _isCouponValid = false;

  double? get _subtotalBs =>
      widget.currentRate != null ? widget.subtotal * widget.currentRate! : null;

  double? get _totalDiscountBs =>
      widget.currentRate != null ? _totalDiscount * widget.currentRate! : null;

  double? get _calculatedTotalBs =>
      widget.currentRate != null
          ? _calculatedTotal * widget.currentRate!
          : null;

  String _selectedDeliveryType = 'PICKUP';
  String _selectedPaymentMethod = 'PAGOMOVIL';
  bool _isSubmitting = false;

  /// Filas del pago mixto: método + monto en dólares (se muestran cuando el
  /// método elegido es MIXTO). El server exige ≥2 partes que sumen el total,
  /// igual que el formulario de ventas del panel.
  final List<_MixedPaymentRow> _mixedRows = [
    _MixedPaymentRow(method: 'EFECTIVO_USD'),
    _MixedPaymentRow(method: 'PAGOMOVIL'),
  ];

  /// Error de validación del pago mixto (se limpia al editar cualquier fila).
  String? _mixedError;

  /// Error de validación de los campos opcionales de Efectivo ($).
  String? _cashError;

  final List<Map<String, String>> _deliveryOptions = const [
    {'value': 'PICKUP', 'label': 'Retiro en Tienda (Pickup)'},
    {'value': 'DELIVERY', 'label': 'Delivery Local'},
    {'value': 'NACIONAL', 'label': 'Envío Nacional'},
  ];

  final List<Map<String, String>> _paymentOptions = const [
    {'value': 'PAGOMOVIL', 'label': 'PagoMóvil'},
    {'value': 'TERMINAL_POS', 'label': 'Terminal POS'},
    {'value': 'EFECTIVO_USD', 'label': 'Efectivo (\$)'},
    {'value': 'EFECTIVO_BS', 'label': 'Efectivo (Bs)'},
    {'value': 'BINANCE', 'label': 'Binance Pay'},
    {'value': 'PAYPAL', 'label': 'PayPal'},
    {'value': 'MIXTO', 'label': 'Pago mixto (varios métodos)'},
  ];

  /// Métodos que piden referencia de pago (en el mixto: si alguna parte los
  /// usa, el campo —opcional— se muestra igual).
  static const Set<String> _refMethods = {
    'PAGOMOVIL',
    'TERMINAL_POS',
    'BINANCE',
    'PAYPAL',
  };

  bool get _isMixedPayment => _selectedPaymentMethod == 'MIXTO';

  bool get _isCashUsd => _selectedPaymentMethod == 'EFECTIVO_USD';

  bool get _requiresRef => _isMixedPayment
      ? _mixedRows.any((row) => _refMethods.contains(row.method))
      : _refMethods.contains(_selectedPaymentMethod);

  double get _volumenDiscount =>
      double.tryParse(_discountVolumenCtrl.text) ?? 0.0;
  double get _totalDiscount => _volumenDiscount + _couponDiscount;
  double get _calculatedTotal =>
      (widget.subtotal - _totalDiscount).clamp(0.0, double.infinity);

  /// Descuentos rápidos expresados como fracción del subtotal.
  static const List<double> _quickDiscountFractions = [0.10, 0.20, 0.30];

  /// Aplica un descuento rápido del subtotal al campo "Desc. Volumen".
  void _applyQuickDiscount(double fraction) {
    final amount = widget.subtotal * fraction;
    _discountVolumenCtrl.text = amount.toStringAsFixed(2);
    setState(() {
      _mixedError = null;
      _cashError = null;
    });
  }

  /// Limpia el descuento por volumen introducido.
  void _clearVolumeDiscount() {
    _discountVolumenCtrl.clear();
    setState(() {
      _mixedError = null;
      _cashError = null;
    });
  }

  /// Fila de botones rápidos (10% / 20% / 30%) con el monto que aplican,
  /// más un botón para limpiar el descuento.
  Widget _buildQuickDiscountButtons() {
    final current = _volumenDiscount;

    Widget button(double fraction) {
      final amount = widget.subtotal * fraction;
      final selected = (current - amount).abs() < 0.005;
      final scheme = Theme.of(context).colorScheme;

      return OutlinedButton(
        onPressed: () => _applyQuickDiscount(fraction),
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(vertical: 8),
          backgroundColor: selected ? scheme.primaryContainer : null,
          foregroundColor:
              selected ? scheme.onPrimaryContainer : scheme.onSurface,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${(fraction * 100).toStringAsFixed(0)}%',
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 14,
              ),
            ),
            Text(
              '\$${amount.toStringAsFixed(2)}',
              style: const TextStyle(fontSize: 10),
            ),
          ],
        ),
      );
    }

    return Row(
      children: [
        for (final fraction in _quickDiscountFractions) ...[
          Expanded(child: button(fraction)),
          const SizedBox(width: 8),
        ],
        // Limpia el descuento actual. Se deshabilita si no hay nada que limpiar.
        OutlinedButton.icon(
          onPressed: current > 0 ? _clearVolumeDiscount : null,
          icon: const Icon(Icons.close, size: 16),
          label: const Text(
            'Limpiar',
            style: TextStyle(fontSize: 12),
          ),
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          ),
        ),
      ],
    );
  }

  // ── Pago mixto ─────────────────────────────────────────────────────

  double _rowAmount(_MixedPaymentRow row) =>
      double.tryParse(row.amountCtrl.text.trim().replaceAll(',', '.')) ?? 0.0;

  /// Métodos cuyo monto se expresa en Bolívares (Bs); el resto en dólares.
  static const Set<String> _bsMethods = {
    'EFECTIVO_BS',
    'PAGOMOVIL',
    'TERMINAL_POS',
  };

  bool _isBsMethod(String method) => _bsMethods.contains(method);

  /// Etiqueta del monto según la moneda del método (no pedir $ donde el
  /// cajero escribe Bs).
  String _mixedRowLabel(_MixedPaymentRow row) =>
      _isBsMethod(row.method) ? 'Monto (Bs)' : 'Monto (\$)';

  /// Convierte el monto escrito de una fila a SU EQUIVALENTE EN DÓLARES,
  /// usando la tasa del día para los métodos en Bs (los demás ya son USD).
  /// Todos los cálculos del mixto (suma, comparación con el total y elección
  /// del método de mayor monto) deben usar este valor, o se mezclan monedas
  /// y el reparto queda mal.
  double _rowToUsd(_MixedPaymentRow row) {
    final amount = _rowAmount(row);
    final rate = widget.currentRate;
    if (_isBsMethod(row.method)) {
      return (rate != null && rate > 0) ? amount / rate : 0.0;
    }
    return amount;
  }

  double get _mixedAssigned =>
      _mixedRows.fold(0.0, (sum, row) => sum + _rowToUsd(row));

  static double _round2(double value) => (value * 100).roundToDouble() / 100;

  /// Agrega una fila con lo que falta por asignar (como el panel).
  void _addMixedRow() {
    final falta = _round2(_calculatedTotal - _mixedAssigned);
    setState(() {
      _mixedRows.add(_MixedPaymentRow(
        method: 'EFECTIVO_USD',
        initialAmount: falta > 0 ? falta.toStringAsFixed(2) : '',
      ));
      _mixedError = null;
    });
  }

  void _removeMixedRow(_MixedPaymentRow row) {
    if (_mixedRows.length <= 2) return; // el server exige al menos dos
    setState(() {
      _mixedRows.remove(row);
      row.dispose();
      _mixedError = null;
    });
  }

  /// Reglas: ≥2 partes, cada monto > 0 y la suma —con Bs convertidos a USD
  /// con la tasa del día— debe cubrir al menos el total (tolerancia de $0.01).
  /// Si hay excedente se permite cobrar y se calcula el vuelto en Bs.
  /// Devuelve el mensaje o null si está bien.
  String? _validateMixedPayment() {
    if (_mixedRows.length < 2) {
      return 'Para un pago mixto agrega al menos dos métodos.';
    }
    final usesBs = _mixedRows.any((row) => _isBsMethod(row.method));
    final rate = widget.currentRate;
    if (usesBs && (rate == null || rate <= 0)) {
      return 'Para pagos en Bs falta la tasa de cambio del día.';
    }

    double suma = 0;
    for (final row in _mixedRows) {
      final texto = row.amountCtrl.text.trim().replaceAll(',', '.');
      final monto = texto.isEmpty ? null : double.tryParse(texto);
      if (monto == null) return 'Escribe cuánto se pagó con cada método.';
      if (monto <= 0) return 'Cada parte del pago debe ser mayor que cero.';
      suma += _rowToUsd(row);
    }
    suma = _round2(suma);
    final total = _calculatedTotal;
    if (suma < total - 0.01) {
      return 'El pago mixto suma \$${suma.toStringAsFixed(2)} y el total de '
          'la venta es \$${total.toStringAsFixed(2)}: ajusta los montos para '
          'que cubran el total.';
    }
    return null;
  }

  /// Banner reutilizable para mostrar el vuelto a retornar en Bs. (o USD si
  /// no hay tasa cargada).
  Widget _buildChangeBanner({
    required double vueltoUsd,
    required double? rate,
    double? vueltoBsOverride,
    String? detail,
  }) {
    final hasRate = rate != null && rate > 0;
    final bs = hasRate ? (vueltoBsOverride ?? _round2(vueltoUsd * rate)) : null;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFFE6F4EA),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.teal.shade200),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            hasRate
                ? 'Vuelto a retornar: Bs. ${bs!.toStringAsFixed(2)}'
                : 'Vuelto a retornar: \$${vueltoUsd.toStringAsFixed(2)} (sin tasa Bs.)',
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: Colors.teal,
            ),
          ),
          if (detail != null) ...[
            const SizedBox(height: 2),
            Text(
              detail,
              style: TextStyle(fontSize: 11, color: Colors.grey[700]),
            ),
          ],
        ],
      ),
    );
  }

  /// PayPal: el total (método único) o la suma de las partes PayPal del mixto.
  double? get _paypalAmount {
    if (_selectedPaymentMethod == 'PAYPAL') return _calculatedTotal;
    if (!_isMixedPayment) return null;
    double suma = 0;
    for (final row in _mixedRows) {
      if (row.method == 'PAYPAL') suma += _rowAmount(row);
    }
    return suma > 0 ? _round2(suma) : null;
  }

  /// Filas método + monto del pago mixto con el total asignado y vuelto en Bs.
  Widget _buildMixedPaymentSection() {
    final total = _calculatedTotal;
    final rawAssigned = _mixedAssigned;
    final asignado = _round2(rawAssigned);
    final cubreTotal = asignado >= total - 0.01;
    final rawExcessUsd = rawAssigned - total;
    final rate = widget.currentRate;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final row in _mixedRows) _buildMixedRow(row),
        Row(
          children: [
            TextButton.icon(
              onPressed: _addMixedRow,
              icon: const Icon(Icons.add, size: 16),
              label: const Text('Agregar método',
                  style: TextStyle(fontSize: 13)),
            ),
            const Spacer(),
            Text(
              'Asignado \$${asignado.toStringAsFixed(2)} de '
              '\$${total.toStringAsFixed(2)}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: cubreTotal ? Colors.teal : Colors.red,
              ),
            ),
          ],
        ),
        if (rawExcessUsd > 0.01) ...[
          const SizedBox(height: 8),
          _buildChangeBanner(
            vueltoUsd: _round2(rawExcessUsd),
            rate: rate,
            vueltoBsOverride: (rate != null && rate > 0)
                ? _round2(rawExcessUsd * rate)
                : null,
            detail:
                'Excedente: \$${_round2(rawExcessUsd).toStringAsFixed(2)} · '
                'Se enviará al servidor el monto exacto '
                '(\$${total.toStringAsFixed(2)}).',
          ),
        ],
      ],
    );
  }

  // ── Efectivo ($) opcional ──────────────────────────────────────────

  String _trimmedAmountText(TextEditingController ctrl) =>
      ctrl.text.trim().replaceAll(',', '.');

  double? _parseOptionalAmount(TextEditingController ctrl) {
    final text = _trimmedAmountText(ctrl);
    if (text.isEmpty) return null;
    return double.tryParse(text);
  }

  String? _validateCashUsd() {
    final receivedText = _trimmedAmountText(_cashReceivedCtrl);
    final changeText = _trimmedAmountText(_cashChangeUsdCtrl);
    if (receivedText.isEmpty && changeText.isEmpty) return null;

    if (receivedText.isEmpty) {
      return 'Indica el monto recibido en billetes para calcular el vuelto.';
    }
    final received = double.tryParse(receivedText);
    if (received == null) {
      return 'Escribe un monto válido para lo recibido en billetes.';
    }
    if (received <= 0) {
      return 'El monto recibido en billetes debe ser mayor que cero.';
    }

    final total = _calculatedTotal;
    if (received < total - 0.01) {
      return 'El monto recibido (\$${received.toStringAsFixed(2)}) es menor '
          'al total (\$${total.toStringAsFixed(2)}): falta '
          '\$${_round2(total - received).toStringAsFixed(2)}.';
    }

    final changeUsd = changeText.isEmpty ? 0.0 : double.tryParse(changeText);
    if (changeUsd == null || changeUsd < 0) {
      return 'Escribe un vuelto en billetes válido.';
    }

    final totalChangeUsd =
        _round2((received - total).clamp(0.0, double.infinity));
    if (changeUsd > totalChangeUsd + 0.01) {
      return 'El vuelto en billetes (\$${changeUsd.toStringAsFixed(2)}) '
          'supera el cambio total (\$${totalChangeUsd.toStringAsFixed(2)}).';
    }
    return null;
  }

  Widget _buildCashUsdSection() {
    final receivedText = _trimmedAmountText(_cashReceivedCtrl);
    final changeText = _trimmedAmountText(_cashChangeUsdCtrl);
    final hasAnyInput = receivedText.isNotEmpty || changeText.isNotEmpty;
    final received = _parseOptionalAmount(_cashReceivedCtrl);
    final changeParsed = _parseOptionalAmount(_cashChangeUsdCtrl);
    final total = _calculatedTotal;
    final rate = widget.currentRate;

    Widget? feedback;
    if (hasAnyInput) {
      String? inlineWarning;
      if (receivedText.isEmpty) {
        inlineWarning =
            'Indica el monto recibido en billetes para calcular el vuelto.';
      } else if (received == null) {
        inlineWarning = 'Escribe un monto válido para lo recibido en billetes.';
      } else if (received <= 0) {
        inlineWarning =
            'El monto recibido en billetes debe ser mayor que cero.';
      } else if (received < total - 0.01) {
        inlineWarning =
            'Falta \$${_round2(total - received).toStringAsFixed(2)} para '
            'cubrir el total (\$${total.toStringAsFixed(2)}).';
      } else if (changeText.isNotEmpty &&
          (changeParsed == null || changeParsed < 0)) {
        inlineWarning = 'Escribe un vuelto en billetes válido.';
      } else {
        final changeUsd = changeParsed ?? 0.0;
        final totalChangeUsd = (received - total).clamp(0.0, double.infinity);
        final totalChangeRounded = _round2(totalChangeUsd);
        if (changeUsd > totalChangeRounded + 0.01) {
          inlineWarning =
              'El vuelto en billetes (\$${changeUsd.toStringAsFixed(2)}) '
              'supera el cambio total '
              '(\$${totalChangeRounded.toStringAsFixed(2)}).';
        } else {
          final rawVueltoUsd =
              (received - total - changeUsd).clamp(0.0, double.infinity);
          if (rawVueltoUsd > 0.01) {
            final vueltoRounded = _round2(rawVueltoUsd);
            final detail = changeUsd > 0
                ? 'Cambio total: \$${totalChangeRounded.toStringAsFixed(2)} · '
                    'En billetes: \$${changeUsd.toStringAsFixed(2)} · '
                    'Restante: \$${vueltoRounded.toStringAsFixed(2)}'
                : 'Cambio total: \$${totalChangeRounded.toStringAsFixed(2)}';
            feedback = _buildChangeBanner(
              vueltoUsd: vueltoRounded,
              rate: rate,
              vueltoBsOverride: (rate != null && rate > 0)
                  ? _round2(rawVueltoUsd * rate)
                  : null,
              detail: detail,
            );
          } else if (totalChangeRounded > 0.01) {
            feedback = Text(
              'Cambio cubierto en billetes '
              '(\$${changeUsd.toStringAsFixed(2)}). Sin vuelto pendiente en Bs.',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Colors.teal,
              ),
            );
          } else {
            feedback = const Text(
              'Pago exacto, sin vuelto pendiente.',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Colors.teal,
              ),
            );
          }
        }
      }

      if (inlineWarning != null && _cashError == null) {
        feedback = Text(
          inlineWarning,
          style: const TextStyle(fontSize: 12, color: Colors.red),
        );
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Control de efectivo (opcional)',
          style: TextStyle(fontSize: 12, color: Colors.grey[700]),
        ),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (context, constraints) {
            final isNarrow = constraints.maxWidth < 380;
            final receivedField = TextFormField(
              key: const ValueKey('cash_usd_received'),
              controller: _cashReceivedCtrl,
              onTapOutside: (_) =>
                  FocusManager.instance.primaryFocus?.unfocus(),
              textInputAction: TextInputAction.next,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d*')),
              ],
              decoration: const InputDecoration(
                labelText: 'Recibido en billetes (\$)',
                hintText: 'Opcional',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onChanged: (_) => setState(() => _cashError = null),
            );

            final changeField = TextFormField(
              key: const ValueKey('cash_usd_change'),
              controller: _cashChangeUsdCtrl,
              onTapOutside: (_) =>
                  FocusManager.instance.primaryFocus?.unfocus(),
              textInputAction: TextInputAction.done,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d*')),
              ],
              decoration: const InputDecoration(
                labelText: 'Vuelto en billetes (\$)',
                hintText: '0.00',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onChanged: (_) => setState(() => _cashError = null),
            );

            if (isNarrow) {
              return Column(
                children: [
                  receivedField,
                  const SizedBox(height: 8),
                  changeField,
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: receivedField),
                const SizedBox(width: 8),
                Expanded(child: changeField),
              ],
            );
          },
        ),
        if (feedback != null) ...[
          const SizedBox(height: 8),
          feedback,
        ],
      ],
    );
  }

  Widget _buildMixedRow(_MixedPaymentRow row) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Expanded(
            flex: 5,
            child: DropdownButtonFormField<String>(
              key: ValueKey('mixed_method_${row.id}'),
              initialValue: row.method,
              isExpanded: true,
              items: _paymentOptions
                  .where((e) => e['value'] != 'MIXTO')
                  .map((e) => DropdownMenuItem(
                        value: e['value'],
                        child: Text(e['label']!,
                            overflow: TextOverflow.ellipsis),
                      ))
                  .toList(),
              onChanged: (v) => setState(() {
                row.method = v!;
                _mixedError = null;
              }),
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 4,
            child: TextFormField(
              key: ValueKey('mixed_amount_${row.id}'),
              controller: row.amountCtrl,
              onTapOutside: (_) =>
                  FocusManager.instance.primaryFocus?.unfocus(),
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'^\d*\.?\d*')),
              ],
              decoration: InputDecoration(
                labelText: _mixedRowLabel(row),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              onChanged: (_) => setState(() => _mixedError = null),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            onPressed: _mixedRows.length <= 2
                ? null
                : () => _removeMixedRow(row),
            icon: const Icon(Icons.close, size: 18),
            tooltip: 'Quitar este método',
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }

  /// "El cliente envía por PayPal $X (incluye la comisión)": lo mismo que
  /// muestra el panel, con la comisión de GET /payments/config.
  Widget _buildPaypalCommissionNote() {
    final amount = _paypalAmount;
    final config = ref
        .watch(paymentsConfigProvider)
        .maybeWhen(data: (c) => c, orElse: () => null);
    if (amount == null || config == null) return const SizedBox.shrink();

    final gross = config.paypalGross(amount);
    final pct = config.paypalCommissionPct;
    final pctTexto =
        pct == pct.roundToDouble() ? pct.round().toString() : '$pct';
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF4D6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'El cliente envía por PayPal \$${gross.toStringAsFixed(2)}',
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          Text(
            'incluye la comisión $pctTexto% + '
            '\$${config.paypalCommissionFixed.toStringAsFixed(2)}',
            style: TextStyle(fontSize: 11, color: Colors.grey[700]),
          ),
        ],
      ),
    );
  }

  Future<void> _validateCoupon() async {
    final code = _couponCodeCtrl.text.trim();
    if (code.isEmpty) return;

    FocusScope.of(context).unfocus();

    setState(() {
      _isValidatingCoupon = true;
      _couponMessage = null;
    });

    try {
      final ordersRepo = ref.read(ordersRepositoryProvider);
      final result = await ordersRepo.validateCoupon(
        code: code,
        cartTotal: widget.subtotal,
      );

      setState(() {
        _isCouponValid = result.valid;
        _couponMessage = result.message;
        _couponDiscount = result.valid ? result.discountAmount : 0.0;
        _mixedError = null;
        _cashError = null;
      });
    } catch (e) {
      setState(() {
        _isCouponValid = false;
        _couponMessage = e.toString().replaceAll('Exception: ', '');
        _couponDiscount = 0.0;
        _mixedError = null;
        _cashError = null;
      });
    } finally {
      if (mounted) {
        setState(() => _isValidatingCoupon = false);
      }
    }
  }

  Future<void> _submit() async {
    FocusScope.of(context).unfocus();
    if (!_formKey.currentState!.validate()) return;

    // Pago mixto: las partes deben cubrir al menos el total ANTES de encolar;
    // cualquier excedente se descuenta para enviar el monto exacto al server.
    String paymentMethod = _selectedPaymentMethod;
    List<PaymentSplit> pagos = const [];
    if (_isMixedPayment) {
      final error = _validateMixedPayment();
      if (error != null) {
        setState(() => _mixedError = error);
        return;
      }
      final rawSplits = [
        for (final row in _mixedRows)
          PaymentSplit(method: row.method, amount: _rowToUsd(row)),
      ];
      final normalized = normalizeMixedPayments(rawSplits, _calculatedTotal);
      paymentMethod = normalized.paymentMethod;
      pagos = normalized.pagos;
    } else if (_isCashUsd) {
      final error = _validateCashUsd();
      if (error != null) {
        setState(() => _cashError = error);
        return;
      }
    }

    setState(() {
      _isSubmitting = true;
      _mixedError = null;
      _cashError = null;
    });

    // Sin nombre (o solo espacios): el POS cobra igual y manda un valor
    // estable que el server también respeta.
    final nombre = _customerNameCtrl.text.trim();

    final payload = CreateOrderIn(
      customerName: nombre.isEmpty ? 'Cliente Anonimo' : nombre,
      deliveryType: _selectedDeliveryType,
      paymentMethod: paymentMethod,
      paymentRef: _paymentRefCtrl.text.trim(),
      couponCode: _couponCodeCtrl.text.trim(),
      discountVolumen: _volumenDiscount,
      note: _noteCtrl.text.trim(),
      items: widget.cartItems,
      pagos: pagos,
    );

    try {
      await widget.onSubmitOrder(payload);
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  @override
  void dispose() {
    _customerNameCtrl.dispose();
    _paymentRefCtrl.dispose();
    _couponCodeCtrl.dispose();
    _discountVolumenCtrl.dispose();
    _noteCtrl.dispose();
    _cashReceivedCtrl.dispose();
    _cashChangeUsdCtrl.dispose();
    for (final row in _mixedRows) {
      row.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Sin cupones offline (decisión de producto): el server valida el
    // cupón al crear la orden y sin red no hay forma de verificarlo.
    final isOffline =
        ref.watch(connectivityProvider) == ConnectivityState.offline;

    return Scaffold(
      // El inset del teclado se aplica UNA sola vez, en el `Padding` de
      // `showModalBottomSheet` (ver `PosScreen.openCheckoutModal`): la hoja
      // modal está anclada al borde inferior, así que necesita crecer para
      // quedar por encima del teclado.
      //
      // Si además este `Scaffold` lo descontara, se contaría dos veces y
      // quedaría un área en blanco del tamaño del teclado tapando los campos.
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        title: const Text('Completar Cobro'),
      ),
      body: SafeArea(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => FocusScope.of(context).unfocus(),
          child: Center(
            // Constrain width so it looks good on tablets / wide screens.
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Form(
                key: _formKey,
                child: ListView(
                  // Padding fijo: el teclado NO se cuenta aquí. El inset se
                  // aplica una sola vez en el `Padding` de
                  // `showModalBottomSheet` (ver `PosScreen.openCheckoutModal`),
                  // y la lista hace scroll para mantener visible el campo
                  // enfocado.
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  children: [
                    // ── Datos del Cliente ─────────────────────────────
                    const Text(
                      'Datos del Cliente',
                      style:
                          TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    const SizedBox(height: 8),
                    TextFormField(
                      controller: _customerNameCtrl,
                      onTapOutside: (_) =>
                          FocusManager.instance.primaryFocus?.unfocus(),
                      textInputAction: TextInputAction.next,
                      textCapitalization: TextCapitalization.words,
                      // Opcional: sin nombre el pedido se envía como
                      // "Cliente Anonimo" (lo decide el checkout y, como
                      // respaldo, el server).
                      decoration: const InputDecoration(
                        labelText: 'Nombre del cliente',
                        hintText: 'Cliente Anonimo',
                        border: OutlineInputBorder(),
                        prefixIcon: Icon(Icons.person),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // ── Método de Entrega ─────────────────────────────
                    const Text(
                      'Método de Entrega',
                      style:
                          TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    const SizedBox(height: 8),
                    DropdownButtonFormField<String>(
                      initialValue: _selectedDeliveryType,
                      isExpanded: true,
                      items: _deliveryOptions
                          .map((e) => DropdownMenuItem(
                                value: e['value'],
                                child: Text(
                                  e['label']!,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ))
                          .toList(),
                      onChanged: (v) =>
                          setState(() => _selectedDeliveryType = v!),
                      decoration: const InputDecoration(
                        border: OutlineInputBorder(),
                        prefixIcon: Icon(Icons.local_shipping),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // ── Método de Pago ────────────────────────────────
                    const Text(
                      'Método de Pago',
                      style:
                          TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    const SizedBox(height: 8),
                    DropdownButtonFormField<String>(
                      initialValue: _selectedPaymentMethod,
                      isExpanded: true,
                      items: _paymentOptions
                          .map((e) => DropdownMenuItem(
                                value: e['value'],
                                child: Text(
                                  e['label']!,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ))
                          .toList(),
                      onChanged: (v) => setState(() {
                        _selectedPaymentMethod = v!;
                        _mixedError = null;
                        _cashError = null;
                      }),
                      decoration: const InputDecoration(
                        border: OutlineInputBorder(),
                        prefixIcon: Icon(Icons.payment),
                      ),
                    ),

                    // ── Pago mixto (varios métodos) ───────────────────
                    if (_isMixedPayment) ...[
                      const SizedBox(height: 12),
                      _buildMixedPaymentSection(),
                      if (_mixedError != null) ...[
                        const SizedBox(height: 6),
                        Text(
                          _mixedError!,
                          style:
                              const TextStyle(fontSize: 12, color: Colors.red),
                        ),
                      ],
                    ],

                    // ── Efectivo ($) opcional ─────────────────────────
                    if (_isCashUsd) ...[
                      const SizedBox(height: 12),
                      _buildCashUsdSection(),
                      if (_cashError != null) ...[
                        const SizedBox(height: 6),
                        Text(
                          _cashError!,
                          style:
                              const TextStyle(fontSize: 12, color: Colors.red),
                        ),
                      ],
                    ],

                    // ── Comisión de PayPal (solo informativa) ─────────
                    _buildPaypalCommissionNote(),

                    const SizedBox(height: 12),

                    // ── Referencia (si aplica) ────────────────────────
                    if (_requiresRef) ...[
                      TextFormField(
                        controller: _paymentRefCtrl,
                        onTapOutside: (_) =>
                            FocusManager.instance.primaryFocus?.unfocus(),
                        textInputAction: TextInputAction.next,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText:
                              'Número de Referencia de Pago (Opcional)',
                          border: OutlineInputBorder(),
                          prefixIcon: Icon(Icons.numbers),
                        ),
                      ),
                      const SizedBox(height: 16),
                    ],

                    // ── Descuentos y Notas ────────────────────────────
                    const Text(
                      'Descuentos y Notas',
                      style:
                          TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    const SizedBox(height: 8),

                    // Coupon + Volumen discount.
                    // Use a LayoutBuilder so on very narrow screens they
                    // stack vertically instead of cramping.
                    LayoutBuilder(
                      builder: (context, constraints) {
                        final isNarrow = constraints.maxWidth < 380;

                        final couponField = Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: TextFormField(
                                    controller: _couponCodeCtrl,
                                    onTapOutside: (_) => FocusManager
                                        .instance.primaryFocus?.unfocus(),
                                    enabled: !isOffline,
                                    textInputAction: TextInputAction.done,
                                    textCapitalization:
                                        TextCapitalization.characters,
                                    onFieldSubmitted: (_) => _validateCoupon(),
                                    decoration: InputDecoration(
                                      labelText: 'Cupón (Opcional)',
                                      hintText: isOffline
                                          ? 'Requiere conexión'
                                          : null,
                                      border: const OutlineInputBorder(),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                IconButton.filledTonal(
                                  onPressed: (isOffline || _isValidatingCoupon)
                                      ? null
                                      : _validateCoupon,
                                  icon: _isValidatingCoupon
                                      ? const SizedBox(
                                          width: 18,
                                          height: 18,
                                          child: CircularProgressIndicator(
                                              strokeWidth: 2),
                                        )
                                      : const Icon(Icons.check),
                                  tooltip: isOffline
                                      ? 'Los cupones requieren conexión'
                                      : 'Validar Cupón',
                                ),
                              ],
                            ),
                            if (isOffline)
                              const Padding(
                                padding: EdgeInsets.only(top: 4),
                                child: Text(
                                  'Los cupones requieren conexión a internet.',
                                  style: TextStyle(
                                      fontSize: 11, color: Colors.orange),
                                ),
                              ),
                            if (_couponMessage != null) ...[
                              const SizedBox(height: 4),
                              Text(
                                _couponMessage!,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: _isCouponValid
                                      ? Colors.green
                                      : Colors.red,
                                ),
                              ),
                            ],
                          ],
                        );

                        final volumeField = TextFormField(
                          controller: _discountVolumenCtrl,
                          onTapOutside: (_) =>
                              FocusManager.instance.primaryFocus?.unfocus(),
                          textInputAction: TextInputAction.done,
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          inputFormatters: [
                            FilteringTextInputFormatter.allow(
                                RegExp(r'^\d*\.?\d*')),
                          ],
                          decoration: const InputDecoration(
                            labelText: 'Desc. Volumen (\$)',
                            // "0.0" es solo un ejemplo (hint), no texto real:
                            // el campo arranca vacío para que el usuario pueda
                            // escribir su valor de inmediato sin borrar nada.
                            hintText: '0.0',
                            border: OutlineInputBorder(),
                          ),
                          // Al enfocar se selecciona todo el contenido para
                          // poder sobrescribirlo escribiendo directamente.
                          onTap: () => _discountVolumenCtrl.selection =
                              const TextSelection(
                                baseOffset: 0,
                                extentOffset: 9999,
                              ),
                          onChanged: (_) => setState(() {
                            _mixedError = null;
                            _cashError = null;
                          }),
                        );

                        // Campo + botones rápidos de descuento por volumen.
                        final volumeSection = Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            volumeField,
                            const SizedBox(height: 6),
                            _buildQuickDiscountButtons(),
                          ],
                        );

                        if (isNarrow) {
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              couponField,
                              const SizedBox(height: 12),
                              volumeSection,
                            ],
                          );
                        }

                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: couponField),
                            const SizedBox(width: 8),
                            Expanded(child: volumeSection),
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 12),

                    TextFormField(
                      controller: _noteCtrl,
                      onTapOutside: (_) =>
                          FocusManager.instance.primaryFocus?.unfocus(),
                      maxLines: 2,
                      textInputAction: TextInputAction.done,
                      onFieldSubmitted: (_) =>
                          FocusScope.of(context).unfocus(),
                      decoration: const InputDecoration(
                        labelText: 'Nota (Opcional)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 24),

                    // ── Resumen de Montos ─────────────────────────────
                    Card(
                      elevation: 0,
                      color: Theme.of(context).colorScheme.surfaceContainerHighest,
                      child: Padding(
                        padding: const EdgeInsets.all(16.0),
                        child: Column(
                          children: [
                            // Subtotal
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Text('Subtotal:'),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    Text(
                                        '\$${widget.subtotal.toStringAsFixed(2)}'),
                                    if (_subtotalBs != null)
                                      Text(
                                        'Bs ${_subtotalBs!.toStringAsFixed(2)}',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: Colors.grey[600],
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ),

                            // Descuento
                            if (_totalDiscount > 0) ...[
                              const SizedBox(height: 4),
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  const Text('Descuento Total:'),
                                  Column(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Text(
                                        '-\$${_totalDiscount.toStringAsFixed(2)}',
                                        style: const TextStyle(
                                            color: Colors.green),
                                      ),
                                      if (_totalDiscountBs != null)
                                        Text(
                                          '-Bs ${_totalDiscountBs!.toStringAsFixed(2)}',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: Colors.green[400],
                                          ),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ],

                            const Divider(height: 20),

                            // Total
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Text(
                                  'TOTAL A PAGAR:',
                                  style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 16),
                                ),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    Text(
                                      '\$${_calculatedTotal.toStringAsFixed(2)}',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 18,
                                        color: Colors.indigo,
                                      ),
                                    ),
                                    if (_calculatedTotalBs != null)
                                      Text(
                                        'Bs ${_calculatedTotalBs!.toStringAsFixed(2)}',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 16,
                                          color: Colors.teal,
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Center(child: RateStalenessChip()),

                    const SizedBox(height: 20),

                    // ── Botón Generar Orden ───────────────────────────
                    SizedBox(
                      height: 50,
                      child: ElevatedButton(
                        onPressed: _isSubmitting ? null : _submit,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.indigo,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                        child: _isSubmitting
                            ? const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                  color: Colors.white,
                                  strokeWidth: 2.5,
                                ),
                              )
                            : const Text(
                                'PROCESAR ORDEN',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                      ),
                    ),

                    // A little breathing room at the very bottom.
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Fila del selector de pago mixto: un método + el monto pagado con él.
class _MixedPaymentRow {
  static int _seq = 0;

  /// Identidad estable: los widgets se keyean por `id` para que al quitar
  /// una fila los dropdowns y campos conserven su estado.
  final int id = _seq++;

  String method;
  final TextEditingController amountCtrl;

  _MixedPaymentRow({required this.method, String initialAmount = ''})
      : amountCtrl = TextEditingController(text: initialAmount);

  void dispose() => amountCtrl.dispose();
}