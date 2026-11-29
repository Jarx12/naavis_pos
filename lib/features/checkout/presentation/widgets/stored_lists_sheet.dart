import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/exchange_rate.dart';
import '../../domain/cart_item_model.dart';
import '../../domain/stored_list_model.dart';
import '../providers/cart_provider.dart';
import '../providers/stored_lists_provider.dart';

/// Resultado devuelto al cargar una lista desde [StoredListsSheet].
class StoredListLoadResult {
  final String loadedListName;
  final String? savedQuickListName;

  const StoredListLoadResult({
    required this.loadedListName,
    this.savedQuickListName,
  });
}

/// Hoja para administrar las listas de artículos guardadas por el cajero:
/// - **Previsualizar**: permite revisar los artículos, cantidades y montos
///   antes de cargar la lista al carrito.
/// - **Cargar**: mueve la lista al carrito (eliminándola de las listas
///   guardadas). Si el carrito ya tiene artículos, ofrece guardarlos en una
///   lista rápida auto-nombrada, descartarlos o agregarlos.
/// - **Renombrar / Eliminar**: mantienen la biblioteca local de listas.
///
/// Al cargar una lista exitosamente la hoja se cierra y devuelve
/// [StoredListLoadResult] (para mostrar el aviso sobre el Scaffold del POS).
class StoredListsSheet extends ConsumerWidget {
  const StoredListsSheet({super.key});

  /// Devuelve el resultado de carga si el cajero aplicó una lista al carrito.
  static Future<StoredListLoadResult?> show(BuildContext context) {
    return showModalBottomSheet<StoredListLoadResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const FractionallySizedBox(
        heightFactor: 0.8,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: StoredListsSheet(),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final listsAsync = ref.watch(storedListsProvider);
    // Mantiene hidratado el carrito aunque la hoja se abra de forma aislada.
    ref.watch(cartProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Listas guardadas',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 2),
        const Text(
          'Guardadas solo en este equipo para agilizar la venta.',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const Divider(),
        Expanded(
          child: listsAsync.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (err, _) => Center(
              child: Text(
                'Error al leer las listas: $err',
                style: const TextStyle(color: Colors.red),
              ),
            ),
            data: (lists) => _buildList(context, ref, lists),
          ),
        ),
      ],
    );
  }

  Widget _buildList(
      BuildContext context, WidgetRef ref, List<StoredList> lists) {
    if (lists.isEmpty) {
      return const Center(
        child: Text(
          'No hay listas guardadas.\n'
          'Guarda el carrito actual desde el panel del POS con el botón de '
          'marcador para tenerlo a mano en la próxima venta.',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.grey),
        ),
      );
    }

    return ListView.separated(
      itemCount: lists.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final list = lists[index];
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => _previewList(context, ref, list),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      const Icon(Icons.bookmark, color: Colors.indigo),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              list.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 15,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${list.totalQuantity} artículos · '
                              '\$${list.subtotal.toStringAsFixed(2)} · '
                              '${_formatDate(list.createdAt)}',
                              style: const TextStyle(
                                fontSize: 12,
                                color: Colors.black54,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 4,
                children: [
                  Tooltip(
                    message: 'Ver artículos',
                    child: TextButton.icon(
                      onPressed: () => _previewList(context, ref, list),
                      icon: const Icon(Icons.visibility_outlined, size: 18),
                      label: const Text('Ver'),
                    ),
                  ),
                  Tooltip(
                    message: 'Cargar al carrito',
                    child: TextButton.icon(
                      onPressed: () => _loadIntoCart(context, ref, list),
                      icon: const Icon(Icons.add_shopping_cart, size: 18),
                      label: const Text('Cargar'),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 40, minHeight: 40),
                    icon: const Icon(Icons.edit_outlined, size: 20),
                    tooltip: 'Renombrar',
                    onPressed: () => _rename(context, ref, list),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 40, minHeight: 40),
                    icon: const Icon(
                      Icons.delete_outline,
                      size: 20,
                      color: Colors.red,
                    ),
                    tooltip: 'Eliminar',
                    onPressed: () => _confirmDelete(context, ref, list),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  /// Muestra el detalle de los artículos guardados en [list] con opción
  /// directa para cargarla al carrito.
  Future<void> _previewList(
      BuildContext context, WidgetRef ref, StoredList list) async {
    final rate = ref
        .read(currentExchangeRateProvider)
        .maybeWhen(data: (r) => r.rate, orElse: () => null);

    final shouldLoad = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(list.name),
            const SizedBox(height: 2),
            Text(
              '${list.totalQuantity} artículos · '
              '${_formatDate(list.createdAt)}',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.normal,
                color: Colors.grey,
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 360),
            child: list.items.isEmpty
                ? const Text(
                    'Esta lista no tiene artículos.',
                    style: TextStyle(color: Colors.grey),
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: list.items.length,
                          separatorBuilder: (_, _) => const Divider(height: 1),
                          itemBuilder: (_, index) {
                            final item = list.items[index];
                            final lineUsd = item.total;
                            final lineBs =
                                rate != null ? lineUsd * rate : null;
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          item.productName,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w600,
                                            fontSize: 14,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          '${item.quantity} × '
                                          '\$${item.price.toStringAsFixed(2)}',
                                          style: const TextStyle(
                                            fontSize: 12,
                                            color: Colors.grey,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Column(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Text(
                                        '\$${lineUsd.toStringAsFixed(2)}',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          color: Colors.indigo,
                                        ),
                                      ),
                                      if (lineBs != null)
                                        Text(
                                          'Bs. ${lineBs.toStringAsFixed(2)}',
                                          style: const TextStyle(
                                            fontSize: 11,
                                            color: Colors.grey,
                                          ),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                      const Divider(height: 16),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Total',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                '\$${list.subtotal.toStringAsFixed(2)}',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: Colors.indigo,
                                ),
                              ),
                              if (rate != null)
                                Text(
                                  'Bs. ${(list.subtotal * rate).toStringAsFixed(2)}',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Colors.grey,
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
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cerrar'),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.add_shopping_cart, size: 18),
            label: const Text('Cargar al carrito'),
          ),
        ],
      ),
    );

    if (shouldLoad == true && context.mounted) {
      await _loadIntoCart(context, ref, list);
    }
  }

  /// Carga [list] al carrito y la quita de las listas guardadas. Si el
  /// carrito ya tiene artículos pregunta si guardarlos en una lista rápida
  /// auto-nombrada antes de reemplazar, descartarlos o agregar al carrito.
  Future<void> _loadIntoCart(
      BuildContext context, WidgetRef ref, StoredList list) async {
    final currentCart = List<CartItem>.from(ref.read(cartProvider));
    final cartNotifier = ref.read(cartProvider.notifier);
    final listsNotifier = ref.read(storedListsProvider.notifier);

    if (currentCart.isEmpty) {
      cartNotifier.addItems(list.items, replace: true);
      await listsNotifier.deleteList(list.id);
      if (context.mounted) {
        Navigator.of(context).pop(
          StoredListLoadResult(loadedListName: list.name),
        );
      }
      return;
    }

    final existing = ref.read(storedListsProvider).value ?? const <StoredList>[];
    final quickName = nextAvailableListName(existing, prefix: 'Lista rápida');
    final cartTotalQty =
        currentCart.fold<int>(0, (sum, item) => sum + item.quantity);

    final mode = await showDialog<_LoadMode>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text('Cargar "${list.name}"'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'El carrito actual tiene $cartTotalQty artículo(s). '
                    '¿Qué quieres hacer con ellos?',
                  ),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: () =>
                        Navigator.pop(ctx, _LoadMode.saveAndReplace),
                    icon: const Icon(Icons.bookmark_add_outlined),
                    label: Text('Guardar en "$quickName" y reemplazar'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.red,
                      side: const BorderSide(color: Colors.red),
                    ),
                    onPressed: () =>
                        Navigator.pop(ctx, _LoadMode.discardAndReplace),
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('Descartar carrito y reemplazar'),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () => Navigator.pop(ctx, _LoadMode.add),
                    icon: const Icon(Icons.add_shopping_cart),
                    label: const Text('Agregar al carrito actual'),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, _LoadMode.cancel),
                child: const Text('Cancelar'),
              ),
            ],
          ),
        ) ??
        _LoadMode.cancel;

    if (mode == _LoadMode.cancel) return;

    String? savedQuickListName;
    switch (mode) {
      case _LoadMode.saveAndReplace:
        cartNotifier.addItems(list.items, replace: true);
        await listsNotifier.deleteList(list.id);
        await listsNotifier.addList(name: quickName, items: currentCart);
        savedQuickListName = quickName;
      case _LoadMode.discardAndReplace:
        cartNotifier.addItems(list.items, replace: true);
        await listsNotifier.deleteList(list.id);
      case _LoadMode.add:
        cartNotifier.addItems(list.items, replace: false);
        await listsNotifier.deleteList(list.id);
      case _LoadMode.cancel:
        return;
    }

    if (context.mounted) {
      // Cierra la hoja y avisa al botón del POS para el SnackBar (el que se
      // mostraría desde aquí quedaría detrás de la hoja modal en móvil).
      Navigator.of(context).pop(
        StoredListLoadResult(
          loadedListName: list.name,
          savedQuickListName: savedQuickListName,
        ),
      );
    }
  }

  Future<void> _rename(
      BuildContext context, WidgetRef ref, StoredList list) async {
    final controller = TextEditingController(text: list.name);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Renombrar lista'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Nombre de la lista',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Guardar'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    await ref.read(storedListsProvider.notifier).rename(list.id, name);
  }

  Future<void> _confirmDelete(
      BuildContext context, WidgetRef ref, StoredList list) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Eliminar lista'),
        content: Text(
          'Se eliminará la lista "${list.name}" de este equipo.\n'
          'El carrito actual no se modifica. ¿Continuar?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Eliminar'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ref.read(storedListsProvider.notifier).deleteList(list.id);
    }
  }

  static String _formatDate(DateTime d) {
    final dd = d.day.toString().padLeft(2, '0');
    final mm = d.month.toString().padLeft(2, '0');
    final hh = d.hour.toString().padLeft(2, '0');
    final min = d.minute.toString().padLeft(2, '0');
    return '$dd/$mm/${d.year} $hh:$min';
  }
}

enum _LoadMode { saveAndReplace, discardAndReplace, add, cancel }
