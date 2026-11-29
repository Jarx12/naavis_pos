import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/stored_lists_repository.dart';
import '../../domain/cart_item_model.dart';
import '../../domain/stored_list_model.dart';

/// Estado de las listas de artículos guardadas por el cajero.
class StoredListsNotifier extends AsyncNotifier<List<StoredList>> {
  int _idSeq = 0;

  @override
  Future<List<StoredList>> build() {
    return ref.watch(storedListsRepositoryProvider).loadAll();
  }

  String _newId() => '${DateTime.now().microsecondsSinceEpoch}_${_idSeq++}';

  /// Crea una lista nueva con [name] y los [items] dados, y la persiste.
  Future<StoredList> addList({
    required String name,
    required List<CartItem> items,
  }) async {
    final list = StoredList(
      id: _newId(),
      name: name.trim().isEmpty ? 'Lista' : name.trim(),
      createdAt: DateTime.now(),
      items: List<CartItem>.from(items),
    );
    final repo = ref.read(storedListsRepositoryProvider);
    await repo.save(list);
    state = AsyncData(await repo.loadAll());
    return list;
  }

  Future<void> rename(String id, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    final repo = ref.read(storedListsRepositoryProvider);
    final current = state.value ?? const [];
    final index = current.indexWhere((l) => l.id == id);
    if (index == -1) return;
    await repo.save(current[index].copyWith(name: trimmed));
    state = AsyncData(await repo.loadAll());
  }

  Future<void> deleteList(String id) async {
    final repo = ref.read(storedListsRepositoryProvider);
    await repo.delete(id);
    state = AsyncData(await repo.loadAll());
  }
}

final storedListsProvider =
    AsyncNotifierProvider<StoredListsNotifier, List<StoredList>>(
        StoredListsNotifier.new);