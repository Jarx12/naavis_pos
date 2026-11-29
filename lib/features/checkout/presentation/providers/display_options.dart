import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/utils/fuzzy_match.dart';

/// Opciones de visualización y búsqueda del grid del POS (persistidas en prefs):
///
/// - [showInvisible]: mostrar productos con `is_visible == false` (ocultos
///   en la tienda) con badge "OCULTO".
/// - [showOutOfStock]: mostrar productos sin ninguna variación con stock
///   con badge "AGOTADO".
/// - [fuzzyTolerance]: tolerancia máxima a errores de tipeo en la búsqueda
///   (entre [kMinFuzzyTolerance] y [kMaxFuzzyTolerance]).
///
/// Por defecto los toggles arrancan apagados (mismo comportamiento que el
/// server con `only_visible=true`) y la tolerancia en [kDefaultFuzzyTolerance].
class DisplayOptions {
  final bool showInvisible;
  final bool showOutOfStock;
  final int fuzzyTolerance;

  const DisplayOptions({
    this.showInvisible = false,
    this.showOutOfStock = false,
    this.fuzzyTolerance = kDefaultFuzzyTolerance,
  });

  DisplayOptions copyWith({
    bool? showInvisible,
    bool? showOutOfStock,
    int? fuzzyTolerance,
  }) {
    return DisplayOptions(
      showInvisible: showInvisible ?? this.showInvisible,
      showOutOfStock: showOutOfStock ?? this.showOutOfStock,
      fuzzyTolerance: fuzzyTolerance ?? this.fuzzyTolerance,
    );
  }
}

const _kShowInvisible = 'pos_show_invisible';
const _kShowOutOfStock = 'pos_show_out_of_stock';
const _kFuzzyTolerance = 'pos_fuzzy_tolerance';

class DisplayOptionsNotifier extends Notifier<DisplayOptions> {
  /// true si el cajero ya tocó una opción ANTES de que termine la carga
  /// inicial: en ese caso la carga no debe pisar su decisión.
  bool _dirty = false;

  @override
  DisplayOptions build() {
    Future.microtask(_load);
    return const DisplayOptions();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted || _dirty) return;
      final savedTolerance = prefs.getInt(_kFuzzyTolerance);
      state = DisplayOptions(
        showInvisible: prefs.getBool(_kShowInvisible) ?? false,
        showOutOfStock: prefs.getBool(_kShowOutOfStock) ?? false,
        fuzzyTolerance: (savedTolerance ?? kDefaultFuzzyTolerance)
            .clamp(kMinFuzzyTolerance, kMaxFuzzyTolerance),
      );
    } catch (_) {
      // Sin prefs (entorno raro): se quedan los defaults.
    }
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kShowInvisible, state.showInvisible);
      await prefs.setBool(_kShowOutOfStock, state.showOutOfStock);
      await prefs.setInt(_kFuzzyTolerance, state.fuzzyTolerance);
    } catch (_) {
      // Best-effort.
    }
  }

  void setShowInvisible(bool value) {
    _dirty = true;
    state = state.copyWith(showInvisible: value);
    _save();
  }

  void setShowOutOfStock(bool value) {
    _dirty = true;
    state = state.copyWith(showOutOfStock: value);
    _save();
  }

  void setFuzzyTolerance(int value) {
    _dirty = true;
    state = state.copyWith(
      fuzzyTolerance: value.clamp(kMinFuzzyTolerance, kMaxFuzzyTolerance),
    );
    _save();
  }
}

final displayOptionsProvider =
    NotifierProvider<DisplayOptionsNotifier, DisplayOptions>(
        DisplayOptionsNotifier.new);
