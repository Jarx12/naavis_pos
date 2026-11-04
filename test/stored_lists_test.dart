import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:naavis_pos/core/db/app_database.dart';
import 'package:naavis_pos/core/db/app_providers.dart';
import 'package:naavis_pos/features/checkout/data/stored_lists_repository.dart';
import 'package:naavis_pos/features/checkout/domain/cart_item_model.dart';
import 'package:naavis_pos/features/checkout/domain/stored_list_model.dart';
import 'package:naavis_pos/features/checkout/presentation/providers/cart_provider.dart';
import 'package:naavis_pos/features/checkout/presentation/providers/stored_lists_provider.dart';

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
}