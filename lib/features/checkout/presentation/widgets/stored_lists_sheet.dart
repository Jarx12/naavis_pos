import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/stored_list_model.dart';
import '../providers/cart_provider.dart';
import '../providers/stored_lists_provider.dart';

/// Hoja para administrar las listas de artículos guardadas por el cajero:
/// - **Cargar**: copia la lista al carrito (agregando o reemplazando, según
///   el estado actual del carrito).
/// - **Renombrar / Eliminar**: mantienen la biblioteca local de listas.
///
/// Al cargar una lista exitosamente la hoja se cierra y el botón que la abrió
/// recibe `true` (para mostrar el aviso sobre el Scaffold del POS).
class StoredListsSheet extends ConsumerWidget {
  const StoredListsSheet({super.key});

  /// Devuelve `true` si el cajero cargó una lista al carrito.
  static Future<bool?> show(BuildContext context) {
    return showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const FractionallySizedBox(
        heightFactor: 0.8,
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: StoredListsSheet(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final listsAsync = ref.watch(storedListsProvider);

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
        return ListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          leading: const Icon(Icons.bookmark, color: Colors.indigo),
          title: Text(
            list.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            '${list.totalQuantity} artículos · \$${list.subtotal.toStringAsFixed(2)}\n'
            '${_formatDate(list.createdAt)}',
            style: const TextStyle(fontSize: 12),
          ),
          isThreeLine: true,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                icon: const Icon(Icons.add_shopping_cart, size: 20),
                tooltip: 'Cargar al carrito',
                onPressed: () => _loadIntoCart(context, ref, list),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                icon: const Icon(Icons.edit_outlined, size: 20),
                tooltip: 'Renombrar',
                onPressed: () => _rename(context, ref, list),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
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
        );
      },
    );
  }

  /// Carga [list] al carrito. Si el carrito ya tiene artículos pregunta si
  /// agregar o reemplazar; si se carga, cierra la hoja avisando al llamador.
  Future<void> _loadIntoCart(
      BuildContext context, WidgetRef ref, StoredList list) async {
    final cartNotifier = ref.read(cartProvider.notifier);
    final cartCount = ref.read(cartProvider).length;

    var mode = _LoadMode.add;
    if (cartCount > 0) {
      mode = await showDialog<_LoadMode>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('Cargar lista al carrito'),
              content: Text(
                'El carrito ya tiene $cartCount artículo(s). ¿Cómo quieres '
                'cargar "${list.name}"?',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, _LoadMode.add),
                  child: const Text('Agregar a lo actual'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Cancelar'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, _LoadMode.replace),
                  child: const Text('Reemplazar carrito'),
                ),
              ],
            ),
          ) ??
          _LoadMode.cancel;
    }
    if (mode == _LoadMode.cancel) return;

    cartNotifier.addItems(list.items, replace: mode == _LoadMode.replace);
    if (context.mounted) {
      // Cierra la hoja y avisa al botón del POS para el SnackBar (el que se
      // mostraría desde aquí quedaría detrás de la hoja modal en móvil).
      Navigator.of(context).pop(true);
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

enum _LoadMode { add, replace, cancel }