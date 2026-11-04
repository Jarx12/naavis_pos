import 'cart_item_model.dart';

/// Lista de artículos guardada localmente por el cajero (conveniencia local:
/// no viaja al server ni se sincroniza). Sirve para recuperar en un toque
/// una combinación de productos frecuente sin volver a buscarlos uno a uno.
class StoredList {
  final String id;
  final String name;
  final DateTime createdAt;
  final List<CartItem> items;

  const StoredList({
    required this.id,
    required this.name,
    required this.createdAt,
    required this.items,
  });

  /// Cantidad total de unidades (para el subtítulo "N artículos").
  int get totalQuantity => items.fold(0, (sum, item) => sum + item.quantity);

  /// Total en USD de la lista (útil al recuperarla o borrarla).
  double get subtotal => items.fold(0.0, (sum, item) => sum + item.total);

  StoredList copyWith({String? name, List<CartItem>? items}) {
    return StoredList(
      id: id,
      name: name ?? this.name,
      createdAt: createdAt,
      items: items ?? this.items,
    );
  }
}