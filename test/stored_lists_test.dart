import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:naavis_pos/core/db/app_database.dart';
import 'package:naavis_pos/core/db/app_providers.dart';
import 'package:naavis_pos/features/checkout/data/cart_store.dart';
import 'package:naavis_pos/features/checkout/data/models/exchange_rate.dart';
import 'package:naavis_pos/features/checkout/data/stored_lists_repository.dart';
import 'package:naavis_pos/features/checkout/domain/cart_item_model.dart';
import 'package:naavis_pos/features/checkout/domain/stored_list_model.dart';
import 'package:naavis_pos/features/checkout/presentation/providers/cart_provider.dart';
import 'package:naavis_pos/features/checkout/presentation/providers/stored_lists_provider.dart';
import 'package:naavis_pos/features/checkout/presentation/widgets/cart_panel.dart';
import 'package:naavis_pos/features/checkout/presentation/widgets/stored_lists_sheet.dart';

class _FakeExchangeRateNotifier extends ExchangeRateNotifier {
  @override
  Future<ExchangeRate> build() async => ExchangeRate(
        currency: 'USD_VES',
        rate: 36.5,
        updatedAt: DateTime.now(),
      );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() => db.close());

  CartItem item({
    int id = 1,
    int qty = 2,
    int stock = 10,
    String name = 'Café',
  }) {
    return CartItem(
      variationId: id,
      productName: name,
      price: 5.0,
      quantity: qty,
      maxStock: stock,
    );
  }

  ProviderContainer makeContainer() {
    final container = ProviderContainer(
      overrides: [appDatabaseProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    return container;
  }

  group('StoredListsRepository', () {
    test('roundtrip: guarda y recarga una lista', () async {
      final repo = StoredListsRepository();
      await repo.save(StoredList(
        id: '1',
        name: 'Desayunos',
        createdAt: DateTime(2026, 1, 2, 3, 4),
        items: [item()],
      ));

      final loaded = await repo.loadAll();
      expect(loaded, hasLength(1));
      expect(loaded.single.name, 'Desayunos');
      expect(loaded.single.items.single.variationId, 1);
      expect(loaded.single.items.single.quantity, 2);
      expect(loaded.single.createdAt, DateTime(2026, 1, 2, 3, 4));
    });

    test('las listas nuevas quedan primero (más recientes)', () async {
      final repo = StoredListsRepository();
      await repo.save(StoredList(
          id: '1', name: 'Vieja', createdAt: DateTime(2026, 1, 1), items: const []));
      await repo.save(StoredList(
          id: '2', name: 'Nueva', createdAt: DateTime(2026, 1, 5), items: const []));

      final loaded = await repo.loadAll();
      expect(loaded.map((l) => l.name).toList(), ['Nueva', 'Vieja']);
    });

    test('delete quita la lista', () async {
      final repo = StoredListsRepository();
      await repo.save(StoredList(
          id: '1', name: 'A', createdAt: DateTime.now(), items: const []));
      await repo.save(StoredList(
          id: '2', name: 'B', createdAt: DateTime.now(), items: const []));
      await repo.delete('1');

      final loaded = await repo.loadAll();
      expect(loaded, hasLength(1));
      expect(loaded.single.name, 'B');
    });

    test('save con el mismo id reemplaza (upsert)', () async {
      final repo = StoredListsRepository();
      await repo.save(StoredList(
          id: '1', name: 'Antes', createdAt: DateTime.now(), items: const []));
      await repo.save(StoredList(
          id: '1', name: 'Después', createdAt: DateTime.now(), items: const []));

      final loaded = await repo.loadAll();
      expect(loaded, hasLength(1));
      expect(loaded.single.name, 'Después');
    });
  });

  group('StoredListsNotifier', () {
    test('addList persiste y se ve en un contenedor nuevo (app reiniciada)',
        () async {
      final container = makeContainer();
      await container.read(storedListsProvider.notifier).addList(
            name: 'Frecuente',
            items: [item()],
          );

      final lists = container.read(storedListsProvider).value ?? [];
      expect(lists, hasLength(1));
      expect(lists.single.name, 'Frecuente');

      // App reiniciada: la lista sigue en prefs.
      final second = makeContainer();
      await second.read(storedListsProvider.future);
      final reloaded = second.read(storedListsProvider).value ?? [];
      expect(reloaded, hasLength(1));
      expect(reloaded.single.name, 'Frecuente');
      expect(reloaded.single.items.single.variationId, 1);
    });

    test('rename y deleteList actualizan el estado', () async {
      final container = makeContainer();
      final notifier = container.read(storedListsProvider.notifier);
      await notifier.addList(name: 'Viejo', items: const []);
      final id = container.read(storedListsProvider).value!.single.id;

      await notifier.rename(id, 'Nuevo');
      expect(container.read(storedListsProvider).value!.single.name, 'Nuevo');

      await notifier.deleteList(id);
      expect(container.read(storedListsProvider).value, isEmpty);
    });
  });

  group('CartNotifier.addItems (cargar lista al carrito)', () {
    test('suma cantidades de la misma variación al carrito actual', () async {
      final container = makeContainer();
      await Future<void>.delayed(Duration.zero); // hidratación del carrito
      final notifier = container.read(cartProvider.notifier);
      notifier.addProduct(variationId: 1, name: 'Café', price: 5, maxStock: 10);

      notifier.addItems([item(id: 1, qty: 3, stock: 10)]);
      final cart = container.read(cartProvider);
      expect(cart, hasLength(1));
      expect(cart.single.quantity, 4); // 1 + 3
    });

    test('clampa la cantidad al stock vigente si bajó', () async {
      final container = makeContainer();
      final notifier = container.read(cartProvider.notifier);

      // Stock bajó a 3 después de guardar la lista con cantidad 9.
      notifier.addItems([item(id: 1, qty: 9, stock: 3)]);
      final cart = container.read(cartProvider);
      expect(cart.single.quantity, 3);
    });

    test('descarta items sin stock vigente', () async {
      final container = makeContainer();
      final notifier = container.read(cartProvider.notifier);
      notifier.addItems([item(id: 1, qty: 2, stock: 0)]);
      expect(container.read(cartProvider), isEmpty);
    });

    test('replace reemplaza el carrito por completo', () async {
      final container = makeContainer();
      final notifier = container.read(cartProvider.notifier);
      notifier.addProduct(variationId: 99, name: 'Otro', price: 1, maxStock: 5);

      notifier.addItems([item(id: 1, qty: 2, stock: 8)], replace: true);
      final cart = container.read(cartProvider);
      expect(cart, hasLength(1));
      expect(cart.single.variationId, 1);
      expect(cart.single.quantity, 2);
    });
  });

  group('nextAvailableListName y unicidad de IDs', () {
    StoredList listWithName(String name, {String id = '1'}) => StoredList(
          id: id,
          name: name,
          createdAt: DateTime(2026, 1, 1),
          items: const [],
        );

    test('genera nombres correlativos, llena huecos e ignora mayúsculas', () {
      expect(nextAvailableListName(const []), 'Lista 1');
      expect(
        nextAvailableListName([listWithName('Lista 1'), listWithName('Lista 2')]),
        'Lista 3',
      );
      expect(
        nextAvailableListName([listWithName('Lista 1'), listWithName('Lista 3')]),
        'Lista 2',
      );
      expect(
        nextAvailableListName([listWithName('  lista 1  ')]),
        'Lista 2',
      );
      expect(
        nextAvailableListName(
          [listWithName('Lista rápida 1')],
          prefix: 'Lista rápida',
        ),
        'Lista rápida 2',
      );
    });

    test('addList consecutivos generan IDs distintos', () async {
      final container = makeContainer();
      final notifier = container.read(storedListsProvider.notifier);
      final a = await notifier.addList(name: 'A', items: [item(id: 1)]);
      final b = await notifier.addList(name: 'B', items: [item(id: 2)]);
      expect(a.id, isNot(equals(b.id)));
      expect(container.read(storedListsProvider).value, hasLength(2));
    });
  });

  group('Flujo UI de listas guardadas y carrito', () {
    Future<ProviderContainer> pumpCartPanel(
      WidgetTester tester, {
      ValueChanged<String>? onListSaved,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(db),
            currentExchangeRateProvider
                .overrideWith(() => _FakeExchangeRateNotifier()),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: CartPanel(
                currentRate: 36.5,
                onCheckout: () {},
                onListSaved: onListSaved,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return ProviderScope.containerOf(tester.element(find.byType(CartPanel)));
    }

    Future<({
      ProviderContainer container,
      List<StoredListLoadResult?> results,
    })> pumpListsLauncher(WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final results = <StoredListLoadResult?>[];
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(db),
            currentExchangeRateProvider
                .overrideWith(() => _FakeExchangeRateNotifier()),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      results.add(await StoredListsSheet.show(context));
                    },
                    child: const Text('Abrir listas'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.text('Abrir listas')),
      );
      // Asegura que el carrito termine de hidratarse desde SQLite antes de abrir la hoja.
      container.read(cartProvider);
      await tester.pumpAndSettle();
      return (container: container, results: results);
    }

    testWidgets(
        'guardar lista desde CartPanel crea la lista y vacía el carrito',
        (tester) async {
      await CartStore(db).saveAll([item(id: 1, qty: 2, stock: 10, name: 'Café')]);
      String? savedName;
      final container = await pumpCartPanel(
        tester,
        onListSaved: (n) => savedName = n,
      );

      expect(container.read(cartProvider), hasLength(1));

      await tester.tap(find.byTooltip('Guardar lista de artículos'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Guardar'));
      await tester.pumpAndSettle();

      expect(savedName, 'Lista 1');
      expect(container.read(cartProvider), isEmpty);
      final lists = container.read(storedListsProvider).value ?? [];
      expect(lists, hasLength(1));
      expect(lists.single.name, 'Lista 1');
      expect(lists.single.items.single.productName, 'Café');
    });

    testWidgets('cancelar guardar lista deja el carrito intacto',
        (tester) async {
      await CartStore(db).saveAll([item(id: 1, qty: 2, stock: 10, name: 'Café')]);
      final container = await pumpCartPanel(tester);

      await tester.tap(find.byTooltip('Guardar lista de artículos'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Cancelar'));
      await tester.pumpAndSettle();

      expect(container.read(cartProvider), hasLength(1));
      expect(container.read(storedListsProvider).value ?? [], isEmpty);
    });

    testWidgets(
        'aplicar una lista con carrito vacío la carga y la elimina de listas',
        (tester) async {
      await StoredListsRepository().save(StoredList(
        id: 'list-1',
        name: 'Combo A',
        createdAt: DateTime(2026, 2, 1, 10, 0),
        items: [item(id: 5, qty: 2, stock: 10, name: 'Empanada')],
      ));

      final ctx = await pumpListsLauncher(tester);
      await tester.tap(find.text('Abrir listas'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Cargar al carrito'));
      await tester.pumpAndSettle();

      final cart = ctx.container.read(cartProvider);
      expect(cart, hasLength(1));
      expect(cart.single.productName, 'Empanada');
      expect(ctx.container.read(storedListsProvider).value, isEmpty);
      expect(ctx.results.single?.loadedListName, 'Combo A');
      expect(ctx.results.single?.savedQuickListName, isNull);
    });

    testWidgets(
        'reemplazar carrito puede guardar el carrito actual en una lista rápida auto-nombrada',
        (tester) async {
      await StoredListsRepository().save(StoredList(
        id: 'list-1',
        name: 'Combo A',
        createdAt: DateTime(2026, 2, 1, 10, 0),
        items: [item(id: 5, qty: 2, stock: 10, name: 'Empanada')],
      ));
      await CartStore(db).saveAll([item(id: 99, qty: 3, stock: 10, name: 'Pan')]);

      final ctx = await pumpListsLauncher(tester);
      await tester.tap(find.text('Abrir listas'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Cargar al carrito'));
      await tester.pumpAndSettle();

      expect(
        find.text('Guardar en "Lista rápida 1" y reemplazar'),
        findsOneWidget,
      );
      expect(find.text('Descartar carrito y reemplazar'), findsOneWidget);

      await tester.tap(find.text('Guardar en "Lista rápida 1" y reemplazar'));
      await tester.pumpAndSettle();

      final cart = ctx.container.read(cartProvider);
      expect(cart, hasLength(1));
      expect(cart.single.productName, 'Empanada');

      final lists = ctx.container.read(storedListsProvider).value ?? [];
      expect(lists, hasLength(1));
      expect(lists.single.name, 'Lista rápida 1');
      expect(lists.single.items.single.productName, 'Pan');
      expect(lists.single.items.single.quantity, 3);
      expect(ctx.results.single?.loadedListName, 'Combo A');
      expect(ctx.results.single?.savedQuickListName, 'Lista rápida 1');
    });

    testWidgets(
        'reemplazar carrito descartando no crea lista rápida y borra la lista aplicada',
        (tester) async {
      await StoredListsRepository().save(StoredList(
        id: 'list-1',
        name: 'Combo A',
        createdAt: DateTime(2026, 2, 1, 10, 0),
        items: [item(id: 5, qty: 2, stock: 10, name: 'Empanada')],
      ));
      await CartStore(db).saveAll([item(id: 99, qty: 3, stock: 10, name: 'Pan')]);

      final ctx = await pumpListsLauncher(tester);
      await tester.tap(find.text('Abrir listas'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Cargar al carrito'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Descartar carrito y reemplazar'));
      await tester.pumpAndSettle();

      final cart = ctx.container.read(cartProvider);
      expect(cart, hasLength(1));
      expect(cart.single.productName, 'Empanada');
      expect(ctx.container.read(storedListsProvider).value, isEmpty);
      expect(ctx.results.single?.loadedListName, 'Combo A');
      expect(ctx.results.single?.savedQuickListName, isNull);
    });

    testWidgets(
        'agregar lista al carrito actual también quita la lista aplicada',
        (tester) async {
      await StoredListsRepository().save(StoredList(
        id: 'list-1',
        name: 'Combo A',
        createdAt: DateTime(2026, 2, 1, 10, 0),
        items: [item(id: 5, qty: 2, stock: 10, name: 'Empanada')],
      ));
      await CartStore(db).saveAll([item(id: 99, qty: 1, stock: 10, name: 'Pan')]);

      final ctx = await pumpListsLauncher(tester);
      await tester.tap(find.text('Abrir listas'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Cargar al carrito'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Agregar al carrito actual'));
      await tester.pumpAndSettle();

      final cart = ctx.container.read(cartProvider);
      expect(cart.map((i) => i.productName), containsAll(['Pan', 'Empanada']));
      expect(ctx.container.read(storedListsProvider).value, isEmpty);
    });

    testWidgets(
        'cancelar diálogo de carga deja intactos el carrito y las listas',
        (tester) async {
      await StoredListsRepository().save(StoredList(
        id: 'list-1',
        name: 'Combo A',
        createdAt: DateTime(2026, 2, 1, 10, 0),
        items: [item(id: 5, qty: 2, stock: 10, name: 'Empanada')],
      ));
      await CartStore(db).saveAll([item(id: 99, qty: 1, stock: 10, name: 'Pan')]);

      final ctx = await pumpListsLauncher(tester);
      await tester.tap(find.text('Abrir listas'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Cargar al carrito'));
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(TextButton, 'Cancelar'));
      await tester.pumpAndSettle();

      expect(ctx.container.read(cartProvider).single.productName, 'Pan');
      expect(ctx.container.read(storedListsProvider).value, hasLength(1));
      expect(ctx.results, isEmpty);
    });

    testWidgets(
        'previsualizar lista muestra artículos, totales y permite cargarla',
        (tester) async {
      await StoredListsRepository().save(StoredList(
        id: 'list-preview',
        name: 'Desayunos',
        createdAt: DateTime(2026, 2, 1, 9, 30),
        items: [
          item(id: 1, qty: 2, stock: 10, name: 'Café con leche'),
          CartItem(
            variationId: 2,
            productName: 'Jugo natural',
            price: 3.5,
            quantity: 1,
            maxStock: 10,
          ),
        ],
      ));

      final ctx = await pumpListsLauncher(tester);
      await tester.tap(find.text('Abrir listas'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Ver artículos'));
      await tester.pumpAndSettle();

      expect(find.text('Café con leche'), findsOneWidget);
      expect(find.text('2 × \$5.00'), findsOneWidget);
      expect(find.text('\$10.00'), findsOneWidget);
      expect(find.text('Jugo natural'), findsOneWidget);
      expect(find.text('1 × \$3.50'), findsOneWidget);
      expect(find.text('\$3.50'), findsOneWidget);
      expect(find.text('\$13.50'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, 'Cargar al carrito'));
      await tester.pumpAndSettle();

      expect(ctx.container.read(cartProvider), hasLength(2));
      expect(ctx.container.read(storedListsProvider).value, isEmpty);
    });
  });
}