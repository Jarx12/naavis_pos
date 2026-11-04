import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../domain/cart_item_model.dart';
import '../domain/stored_list_model.dart';

const String _kStoredListsKey = 'pos_stored_lists_v1';

/// Listas de artículos guardadas por el cajero, persistidas en prefs
/// (`localStorage` en web). Conveniencia local: no se sincronizan con el
/// server. La serialización de items y el contrato tolerante a errores son
/// los mismos que `PrefsCartStore` (JSON corrupto nunca rompe el POS).
class StoredListsRepository {
  Future<List<StoredList>> loadAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_kStoredListsKey);
      if (raw == null || raw.isEmpty) return const [];
      final decoded = jsonDecode(raw) as List<dynamic>;
      final lists = <StoredList>[];
      for (final e in decoded.whereType<Map<String, dynamic>>()) {
        final rawItems = (e['items'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>();
        lists.add(StoredList(
          id: e['id'] as String? ?? '',
          name: e['name'] as String? ?? 'Lista',
          createdAt:
              DateTime.tryParse(e['createdAt']?.toString() ?? '') ??
              DateTime.now(),
          items: [
            for (final i in rawItems)
              CartItem(
                variationId: (i['variationId'] as num?)?.toInt() ?? 0,
                productName: i['productName'] as String? ?? '',
                price: (i['price'] as num?)?.toDouble() ?? 0,
                quantity: (i['quantity'] as num?)?.toInt() ?? 0,
                maxStock: (i['maxStock'] as num?)?.toInt() ?? 0,
              ),
          ],
        ));
      }
      // Más recientes primero.
      lists.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return lists;
    } catch (_) {
      // JSON corrupto u otro fallo: empezar vacío (mejor que romper el POS).
      return const [];
    }
  }

  /// Upsert por id: agrega la lista si es nueva o reemplaza la existente.
  Future<void> save(StoredList list) async {
    final all = await loadAll();
    final index = all.indexWhere((l) => l.id == list.id);
    final updated = List<StoredList>.from(all);
    if (index != -1) {
      updated[index] = list;
    } else {
      updated.add(list);
    }
    await _persist(updated);
  }

  Future<void> delete(String id) async {
    final all = await loadAll();
    await _persist(all.where((l) => l.id != id).toList());
  }

  Future<void> _persist(List<StoredList> lists) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kStoredListsKey, jsonEncode([
      for (final l in lists)
        {
          'id': l.id,
          'name': l.name,
          'createdAt': l.createdAt.toIso8601String(),
          'items': [
            for (final i in l.items)
              {
                'variationId': i.variationId,
                'productName': i.productName,
                'price': i.price,
                'quantity': i.quantity,
                'maxStock': i.maxStock,
              },
          ],
        },
    ]));
  }
}

final storedListsRepositoryProvider =
    Provider<StoredListsRepository>((ref) => StoredListsRepository());