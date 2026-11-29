import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:naavis_pos/core/db/app_database.dart';
import 'package:naavis_pos/core/db/app_providers.dart';
import 'package:naavis_pos/features/checkout/data/models/create_order_dto.dart';
import 'package:naavis_pos/features/checkout/data/models/payments_config.dart';
import 'package:naavis_pos/features/checkout/presentation/checkout_screen.dart';

/// Config de comisión falsa (la misma del panel: 5.4% + $0.30).
class _FakePaymentsConfig extends PaymentsConfigNotifier {
  @override
  Future<PaymentsConfig> build() async => const PaymentsConfig(
        paypalCommissionPct: 5.4,
        paypalCommissionFixed: 0.30,
      );
}

void main() {
  late AppDatabase db;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    // DB en memoria por test: evita los avisos de drift por abrir la real.
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() => db.close());

  // ── DTO ────────────────────────────────────────────────────────────

  group('CreateOrderIn pagos', () {
    CreateOrderIn buildDto({List<PaymentSplit> pagos = const []}) =>
        CreateOrderIn(
          customerName: 'Ana',
          deliveryType: 'PICKUP',
          paymentMethod: 'PAGOMOVIL',
          items: [OrderItemIn(variationId: 1, quantity: 2)],
          pagos: pagos,
        );

    test('sin mixto no envía la clave pagos (payload de siempre)', () {
      final json = buildDto().toJson();
      expect(json.containsKey('pagos'), isFalse);
      expect(json['payment_method'], 'PAGOMOVIL');
    });

    test('con mixto serializa cada parte como metodo/monto', () {
      final json = buildDto(pagos: [
        PaymentSplit(method: 'EFECTIVO_USD', amount: 5.0),
        PaymentSplit(method: 'PAGOMOVIL', amount: 15.0),
      ]).toJson();

      expect(json['payment_method'], 'PAGOMOVIL'); // lo decide el caller
      expect(json['pagos'], [
        {'metodo': 'EFECTIVO_USD', 'monto': 5.0},
        {'metodo': 'PAGOMOVIL', 'monto': 15.0},
      ]);
    });
  });

  // ── Checkout ───────────────────────────────────────────────────────

  /// Todos los campos de monto del mixto (orden = orden de las filas).
  Finder mixedAmounts() => find.byWidgetPredicate(
        (w) =>
            w is TextFormField &&
            w.key is ValueKey<String> &&
            (w.key as ValueKey<String>).value.startsWith('mixed_amount_'),
      );

  Finder mixedAmount(int index) => mixedAmounts().at(index);

  Finder cashReceivedField() => find.byKey(const ValueKey('cash_usd_received'));
  Finder cashChangeField() => find.byKey(const ValueKey('cash_usd_change'));
  Finder volumeField() =>
      find.widgetWithText(TextFormField, 'Desc. Volumen (\$)');

  Future<void> selectPaymentOption(WidgetTester tester, String label) async {
    // 0 = entrega, 1 = método de pago.
    await tester.tap(find.byType(DropdownButtonFormField<String>).at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  Future<void> pumpCheckout(
    WidgetTester tester, {
    required void Function(CreateOrderIn payload) onSubmit,
    bool overrideConfig = false,
    double? currentRate,
  }) async {
    // Pantalla alta: el formulario completo cabe sin scrollear.
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          if (overrideConfig)
            paymentsConfigProvider.overrideWith(() => _FakePaymentsConfig()),
        ],
        child: MaterialApp(
          home: CheckoutScreen(
            cartItems: [OrderItemIn(variationId: 1, quantity: 2)],
            subtotal: 20.0,
            currentRate: currentRate,
            onSubmitOrder: (payload) async => onSubmit(payload),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> fillName(WidgetTester tester) async {
    await tester.enterText(find.byType(TextFormField).first, 'Ana');
    await tester.pump();
  }

  Future<void> submit(WidgetTester tester) async {
    final boton = find.text('PROCESAR ORDEN');
    await tester.ensureVisible(boton);
    await tester.pumpAndSettle();
    await tester.tap(boton);
    await tester.pumpAndSettle();
  }

  testWidgets('pago mixto: arma el reparto y elige el método de mayor monto',
      (tester) async {
    CreateOrderIn? captured;
    await pumpCheckout(tester,
        onSubmit: (p) => captured = p, currentRate: 36.5);

    await fillName(tester);
    await selectPaymentOption(tester, 'Pago mixto (varios métodos)');
    await tester.enterText(mixedAmount(0), '5'); // EFECTIVO_USD ($)
    await tester.pump();
    // PagoMóvil es en Bs: Bs 547.5 a tasa 36.5 = $15.
    await tester.enterText(mixedAmount(1), '547.5');
    await tester.pump();

    // Resumen del panel: asignado vs total.
    expect(find.text('Asignado \$20.00 de \$20.00'), findsOneWidget);

    await submit(tester);

    expect(captured, isNotNull);
    expect(captured!.paymentMethod, 'PAGOMOVIL'); // mayor monto (15)
    expect(captured!.pagos, hasLength(2));
    expect(captured!.pagos.first.method, 'EFECTIVO_USD');
    expect(captured!.pagos.first.amount, 5.0);
    expect(captured!.pagos.last.method, 'PAGOMOVIL');
    expect(captured!.pagos.last.amount, 15.0);
  });

  testWidgets('pago mixto que no cubre el total no se envía y avisa',
      (tester) async {
    CreateOrderIn? captured;
    await pumpCheckout(tester,
        onSubmit: (p) => captured = p, currentRate: 36.5);

    await fillName(tester);
    await selectPaymentOption(tester, 'Pago mixto (varios métodos)');
    await tester.enterText(mixedAmount(0), '5'); // EFECTIVO_USD ($)
    await tester.pump();
    // PagoMóvil en Bs: Bs 365 a tasa 36.5 = $10 → total $15 de $20.
    await tester.enterText(mixedAmount(1), '365');
    await tester.pump();

    expect(find.text('Asignado \$15.00 de \$20.00'), findsOneWidget);

    await submit(tester);

    expect(captured, isNull); // nunca llegó a onSubmitOrder
    expect(
      find.textContaining('El pago mixto suma \$15.00'),
      findsOneWidget,
    );
  });

  testWidgets('pago mixto con Bs pero sin tasa no se envía y avisa',
      (tester) async {
    CreateOrderIn? captured;
    // Sin currentRate no se puede convertir Bs a USD: se rechaza el envío.
    await pumpCheckout(tester, onSubmit: (p) => captured = p);

    await fillName(tester);
    await selectPaymentOption(tester, 'Pago mixto (varios métodos)');
    await tester.enterText(mixedAmount(0), '5');
    await tester.pump();
    await tester.enterText(mixedAmount(1), '365');
    await tester.pump();

    await submit(tester);

    expect(captured, isNull);
    expect(find.textContaining('falta la tasa'), findsOneWidget);
  });

  testWidgets('agrega y quita filas del pago mixto', (tester) async {
    await pumpCheckout(tester, onSubmit: (_) {});

    await fillName(tester);
    await selectPaymentOption(tester, 'Pago mixto (varios métodos)');
    expect(mixedAmounts(), findsNWidgets(2));

    await tester.tap(find.text('Agregar método'));
    await tester.pump();
    expect(mixedAmounts(), findsNWidgets(3));

    // Con tres filas la última se puede quitar; nunca bajan de dos.
    await tester.tap(find.byTooltip('Quitar este método').last);
    await tester.pump();
    expect(mixedAmounts(), findsNWidgets(2));
  });

  testWidgets('PayPal: muestra lo que envía el cliente con la comisión',
      (tester) async {
    await pumpCheckout(tester, onSubmit: (_) {}, overrideConfig: true);

    await fillName(tester);
    await selectPaymentOption(tester, 'PayPal');

    // (20 + 0.30) / (1 − 0.054) = 21.46
    expect(
      find.text('El cliente envía por PayPal \$21.46'),
      findsOneWidget,
    );
    expect(
      find.text('incluye la comisión 5.4% + \$0.30'),
      findsOneWidget,
    );
  });

  testWidgets('sin nombre el POS envía Cliente Anonimo', (tester) async {
    CreateOrderIn? captured;
    await pumpCheckout(tester, onSubmit: (p) => captured = p);

    // Ni se toca el campo: el form ya no exige nombre.
    await submit(tester);

    expect(captured, isNotNull);
    expect(captured!.customerName, 'Cliente Anonimo');
  });

  group('normalizeMixedPayments', () {
    test('mantiene intacto un reparto exacto', () {
      final res = normalizeMixedPayments([
        PaymentSplit(method: 'EFECTIVO_USD', amount: 5.0),
        PaymentSplit(method: 'PAGOMOVIL', amount: 15.0),
      ], 20.0);

      expect(res.paymentMethod, 'PAGOMOVIL');
      expect(res.pagos, hasLength(2));
      expect(res.pagos[0].method, 'EFECTIVO_USD');
      expect(res.pagos[0].amount, 5.0);
      expect(res.pagos[1].method, 'PAGOMOVIL');
      expect(res.pagos[1].amount, 15.0);
    });

    test('descuenta el excedente primero de la parte en Bs. (PAGOMOVIL)', () {
      final res = normalizeMixedPayments([
        PaymentSplit(method: 'EFECTIVO_USD', amount: 15.0),
        PaymentSplit(method: 'PAGOMOVIL', amount: 10.0),
      ], 20.0);

      expect(res.paymentMethod, 'EFECTIVO_USD');
      expect(res.pagos, hasLength(2));
      expect(res.pagos[0].amount, 15.0);
      expect(res.pagos[1].amount, 5.0);
    });

    test('colapsa a pago simple si el excedente absorbe por completo la parte en Bs.',
        () {
      final res = normalizeMixedPayments([
        PaymentSplit(method: 'EFECTIVO_USD', amount: 20.0),
        PaymentSplit(method: 'PAGOMOVIL', amount: 5.0),
      ], 17.0);

      expect(res.paymentMethod, 'EFECTIVO_USD');
      expect(res.pagos, isEmpty);
    });

    test('sin filas en Bs. descuenta de EFECTIVO_USD antes que otros métodos',
        () {
      final res = normalizeMixedPayments([
        PaymentSplit(method: 'BINANCE', amount: 10.0),
        PaymentSplit(method: 'EFECTIVO_USD', amount: 10.0),
      ], 17.0);

      expect(res.paymentMethod, 'BINANCE');
      expect(res.pagos, hasLength(2));
      expect(res.pagos[0].method, 'BINANCE');
      expect(res.pagos[0].amount, 10.0);
      expect(res.pagos[1].method, 'EFECTIVO_USD');
      expect(res.pagos[1].amount, 7.0);
    });

    test('con 3 filas descuenta en orden de prioridad y conserva partes positivas',
        () {
      final res = normalizeMixedPayments([
        PaymentSplit(method: 'EFECTIVO_USD', amount: 10.0),
        PaymentSplit(method: 'EFECTIVO_BS', amount: 5.0),
        PaymentSplit(method: 'PAGOMOVIL', amount: 10.0),
      ], 18.0);

      // Excedente $7: quita $5 a EFECTIVO_BS (queda 0) y $2 a PAGOMOVIL (queda 8).
      expect(res.paymentMethod, 'EFECTIVO_USD');
      expect(res.pagos, hasLength(2));
      expect(res.pagos[0].method, 'EFECTIVO_USD');
      expect(res.pagos[0].amount, 10.0);
      expect(res.pagos[1].method, 'PAGOMOVIL');
      expect(res.pagos[1].amount, 8.0);
    });

    test('ajusta diferencias de +-0.01 por redondeo al centavo exacto', () {
      final minusCent = normalizeMixedPayments([
        PaymentSplit(method: 'EFECTIVO_USD', amount: 10.0),
        PaymentSplit(method: 'PAGOMOVIL', amount: 9.99),
      ], 20.0);
      expect(
        minusCent.pagos.fold<double>(0, (s, p) => s + p.amount),
        closeTo(20.0, 1e-9),
      );

      final plusCent = normalizeMixedPayments([
        PaymentSplit(method: 'EFECTIVO_USD', amount: 10.0),
        PaymentSplit(method: 'PAGOMOVIL', amount: 10.01),
      ], 20.0);
      expect(
        plusCent.pagos.fold<double>(0, (s, p) => s + p.amount),
        closeTo(20.0, 1e-9),
      );
    });
  });

  group('Pago mixto con excedente y vuelto en Bs.', () {
    testWidgets(
        'muestra Vuelto a retornar en Bs. y envía el monto exacto al servidor',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await fillName(tester);
      await selectPaymentOption(tester, 'Pago mixto (varios métodos)');
      await tester.enterText(mixedAmount(0), '15'); // EFECTIVO_USD ($)
      await tester.pump();
      // Bs. 365 a tasa 36.5 = $10 → total entregado $25, excedente $5 = Bs. 182.50.
      await tester.enterText(mixedAmount(1), '365');
      await tester.pump();

      expect(find.text('Asignado \$25.00 de \$20.00'), findsOneWidget);
      expect(find.text('Vuelto a retornar: Bs. 182.50'), findsOneWidget);

      await submit(tester);

      expect(captured, isNotNull);
      expect(captured!.paymentMethod, 'EFECTIVO_USD');
      expect(captured!.pagos, hasLength(2));
      expect(captured!.pagos[0].method, 'EFECTIVO_USD');
      expect(captured!.pagos[0].amount, 15.0);
      expect(captured!.pagos[1].method, 'PAGOMOVIL');
      expect(captured!.pagos[1].amount, 5.0);
    });

    testWidgets(
        'calcula el vuelto en Bs. sin deriva de redondeo cuando el exceso viene en Bs.',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await fillName(tester);
      await selectPaymentOption(tester, 'Pago mixto (varios métodos)');
      await tester.enterText(mixedAmount(0), '10'); // EFECTIVO_USD ($)
      await tester.pump();
      // $10 faltantes = Bs. 365 → entregando Bs. 400 sobran exactamente Bs. 35.00.
      await tester.enterText(mixedAmount(1), '400');
      await tester.pump();

      expect(find.text('Vuelto a retornar: Bs. 35.00'), findsOneWidget);

      await submit(tester);

      expect(captured, isNotNull);
      expect(
        captured!.pagos.fold<double>(0, (s, p) => s + p.amount),
        closeTo(20.0, 1e-9),
      );
    });

    testWidgets(
        'colapsa a pago simple si el billete en USD ya cubre todo el total',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await fillName(tester);
      // Descuento $3 → total $17.
      await tester.enterText(volumeField(), '3');
      await tester.pump();

      await selectPaymentOption(tester, 'Pago mixto (varios métodos)');
      await tester.enterText(mixedAmount(0), '20'); // EFECTIVO_USD ($)
      await tester.pump();
      await tester.enterText(mixedAmount(1), '182.5'); // $5 en PagoMóvil
      await tester.pump();

      // Excedente $8 a tasa 36.5 = Bs. 292.00.
      expect(find.text('Vuelto a retornar: Bs. 292.00'), findsOneWidget);

      await submit(tester);

      expect(captured, isNotNull);
      expect(captured!.paymentMethod, 'EFECTIVO_USD');
      expect(captured!.pagos, isEmpty);
      expect(captured!.toJson().containsKey('pagos'), isFalse);
    });
  });

  group('Efectivo (\$) opcional y vuelto en Bs.', () {
    testWidgets('campos de efectivo vacíos permiten enviar la orden normal',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await selectPaymentOption(tester, 'Efectivo (\$)');
      expect(cashReceivedField(), findsOneWidget);
      expect(cashChangeField(), findsOneWidget);

      await submit(tester);

      expect(captured, isNotNull);
      expect(captured!.paymentMethod, 'EFECTIVO_USD');
      expect(captured!.pagos, isEmpty);
      expect(captured!.toJson().containsKey('pagos'), isFalse);
    });

    testWidgets(
        'con recibido y vuelto en billetes calcula el Vuelto a retornar en Bs.',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await selectPaymentOption(tester, 'Efectivo (\$)');
      // Total $20; recibe $50, da $25 en billetes → resta $5 = Bs. 182.50.
      await tester.enterText(cashReceivedField(), '50');
      await tester.pump();
      await tester.enterText(cashChangeField(), '25');
      await tester.pump();

      expect(find.text('Vuelto a retornar: Bs. 182.50'), findsOneWidget);

      await submit(tester);

      expect(captured, isNotNull);
      expect(captured!.paymentMethod, 'EFECTIVO_USD');
      expect(captured!.pagos, isEmpty);
    });

    testWidgets(
        'sin vuelto en billetes convierte todo el cambio restante a Bs.',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      // Total $20 - $6.50 = $13.50; recibe $20 → cambio $6.50 = Bs. 237.25.
      await tester.enterText(volumeField(), '6.50');
      await tester.pump();
      await selectPaymentOption(tester, 'Efectivo (\$)');
      await tester.enterText(cashReceivedField(), '20');
      await tester.pump();

      expect(find.text('Vuelto a retornar: Bs. 237.25'), findsOneWidget);

      await submit(tester);

      expect(captured, isNotNull);
      expect(captured!.paymentMethod, 'EFECTIVO_USD');
    });

    testWidgets(
        'cuando el cambio se cubre en billetes no queda vuelto pendiente en Bs.',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await selectPaymentOption(tester, 'Efectivo (\$)');
      await tester.enterText(cashReceivedField(), '25');
      await tester.pump();
      await tester.enterText(cashChangeField(), '5');
      await tester.pump();

      expect(find.textContaining('Vuelto a retornar'), findsNothing);
      expect(
        find.textContaining('Cambio cubierto en billetes'),
        findsOneWidget,
      );

      await submit(tester);

      expect(captured, isNotNull);
    });

    testWidgets(
        'valida recibido menor al total, vuelto en billetes excesivo y vuelto sin recibido',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await selectPaymentOption(tester, 'Efectivo (\$)');

      // 1) Recibido menor al total.
      await tester.enterText(cashReceivedField(), '15');
      await tester.pump();
      await submit(tester);
      expect(captured, isNull);
      expect(
        find.textContaining('El monto recibido (\$15.00) es menor al total'),
        findsOneWidget,
      );

      // 2) Vuelto en billetes mayor al cambio total ($5).
      await tester.enterText(cashReceivedField(), '25');
      await tester.pump();
      await tester.enterText(cashChangeField(), '10');
      await tester.pump();
      await submit(tester);
      expect(captured, isNull);
      expect(
        find.textContaining('El vuelto en billetes (\$10.00) supera el cambio'),
        findsOneWidget,
      );

      // 3) Vuelto en billetes escrito sin monto recibido.
      await tester.enterText(cashReceivedField(), '');
      await tester.pump();
      await tester.enterText(cashChangeField(), '5');
      await tester.pump();
      await submit(tester);
      expect(captured, isNull);
      expect(
        find.textContaining('Indica el monto recibido en billetes'),
        findsOneWidget,
      );
    });
  });

  group('Terminal POS', () {
    testWidgets(
        'como método único muestra referencia opcional y envía TERMINAL_POS',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await selectPaymentOption(tester, 'Terminal POS');

      final refField = find.widgetWithText(
        TextFormField,
        'Número de Referencia de Pago (Opcional)',
      );
      expect(refField, findsOneWidget);

      await tester.enterText(refField, '004219');
      await tester.pump();

      await submit(tester);

      expect(captured, isNotNull);
      expect(captured!.paymentMethod, 'TERMINAL_POS');
      expect(captured!.paymentRef, '004219');
      expect(captured!.pagos, isEmpty);
      expect(captured!.toJson().containsKey('pagos'), isFalse);
    });

    testWidgets(
        'en pago mixto usa monto en Bs., convierte con la tasa y descuenta excedente',
        (tester) async {
      CreateOrderIn? captured;
      await pumpCheckout(tester,
          onSubmit: (p) => captured = p, currentRate: 36.5);

      await selectPaymentOption(tester, 'Pago mixto (varios métodos)');
      // Cambia la segunda fila (índice 3: 0=entrega, 1=método, 2=fila0, 3=fila1)
      // de PagoMóvil a Terminal POS.
      await tester.tap(find.byType(DropdownButtonFormField<String>).at(3));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Terminal POS').last);
      await tester.pumpAndSettle();

      // Una fila en USD y la de Terminal POS en Bs.
      expect(find.text('Monto (\$)'), findsOneWidget);
      expect(find.text('Monto (Bs)'), findsOneWidget);

      await tester.enterText(mixedAmount(0), '10'); // EFECTIVO_USD ($)
      await tester.pump();
      // $10 faltantes = Bs. 365; pasando Bs. 400 sobran Bs. 35.00.
      await tester.enterText(mixedAmount(1), '400'); // TERMINAL_POS (Bs)
      await tester.pump();

      expect(find.text('Vuelto a retornar: Bs. 35.00'), findsOneWidget);

      await submit(tester);

      expect(captured, isNotNull);
      expect(captured!.pagos, hasLength(2));
      expect(captured!.pagos[0].method, 'EFECTIVO_USD');
      expect(captured!.pagos[0].amount, 10.0);
      expect(captured!.pagos[1].method, 'TERMINAL_POS');
      expect(captured!.pagos[1].amount, 10.0);
    });
  });
}

