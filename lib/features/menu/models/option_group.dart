/// Customer-configurable option groups, loaded with the menu item in one query.
///
/// The database is the only source of truth: there are no hard-coded sizes or
/// crusts here. Old app versions keep using the enum-based fields on CartItem;
/// new carts carry a [SelectedOption] snapshot instead.
library;

enum OptionSelectionType { single, multiple }

OptionSelectionType optionSelectionTypeFromString(String raw) =>
    raw.toLowerCase() == 'multiple'
        ? OptionSelectionType.multiple
        : OptionSelectionType.single;

class OptionChoice {
  final String id;
  final String groupId;
  final String name;
  final double priceDelta;
  final bool isDefault;
  final bool isAvailable;
  final int sortOrder;

  const OptionChoice({
    required this.id,
    required this.groupId,
    required this.name,
    this.priceDelta = 0,
    this.isDefault = false,
    this.isAvailable = true,
    this.sortOrder = 0,
  });

  factory OptionChoice.fromMap(Map<String, dynamic> map) {
    return OptionChoice(
      id: (map['id'] ?? '').toString(),
      groupId: (map['group_id'] ?? '').toString(),
      name: (map['name'] ?? '').toString(),
      priceDelta: (map['price_delta'] is num)
          ? (map['price_delta'] as num).toDouble()
          : double.tryParse(map['price_delta']?.toString() ?? '') ?? 0,
      isDefault: map['is_default'] == true,
      isAvailable: map['is_available'] != false,
      sortOrder: map['sort_order'] is num
          ? (map['sort_order'] as num).toInt()
          : int.tryParse(map['sort_order']?.toString() ?? '') ?? 0,
    );
  }
}

class OptionGroup {
  final String id;
  final String menuItemId;
  final String name;
  final bool isRequired;
  final OptionSelectionType selectionType;
  final int minSelect;
  final int? maxSelect;
  final int sortOrder;
  final List<OptionChoice> choices;

  const OptionGroup({
    required this.id,
    required this.menuItemId,
    required this.name,
    this.isRequired = false,
    this.selectionType = OptionSelectionType.single,
    this.minSelect = 0,
    this.maxSelect,
    this.sortOrder = 0,
    this.choices = const [],
  });

  factory OptionGroup.fromMap(Map<String, dynamic> map) {
    final rawChoices = map['option_choices'] ?? map['choices'];
    final choices = <OptionChoice>[
      if (rawChoices is List)
        for (final raw in rawChoices.whereType<Map<String, dynamic>>())
          OptionChoice.fromMap(raw),
    ]..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));

    final rawMin = map['min_select'];
    final rawMax = map['max_select'];
    return OptionGroup(
      id: (map['id'] ?? '').toString(),
      menuItemId: (map['menu_item_id'] ?? '').toString(),
      name: (map['name'] ?? '').toString(),
      isRequired: map['is_required'] == true,
      selectionType:
          optionSelectionTypeFromString(map['selection_type']?.toString() ?? ''),
      minSelect: rawMin is num ? rawMin.toInt() : 0,
      maxSelect: rawMax == null
          ? null
          : (rawMax is num
              ? rawMax.toInt()
              : int.tryParse(rawMax.toString())),
      sortOrder: map['sort_order'] is num
          ? (map['sort_order'] as num).toInt()
          : int.tryParse(map['sort_order']?.toString() ?? '') ?? 0,
      choices: choices,
    );
  }

  List<OptionChoice> get availableChoices =>
      choices.where((choice) => choice.isAvailable).toList(growable: false);

  bool get isSingle => selectionType == OptionSelectionType.single;

  String get hint {
    if (isRequired && isSingle) return 'Required';
    if (isRequired && maxSelect != null) return 'Required · Choose up to $maxSelect';
    if (isRequired && minSelect > 1) return 'Required · Choose at least $minSelect';
    if (maxSelect != null) return 'Optional · Choose up to $maxSelect';
    return 'Optional';
  }

  /// The message shown under the Add to Cart button while this group is empty.
  String? missingSelectionMessage(Set<String> selectedChoiceIds) {
    final picked = availableChoices
        .where((choice) => selectedChoiceIds.contains(choice.id))
        .length;
    final minimum = isRequired ? (minSelect > 1 ? minSelect : 1) : minSelect;
    if (picked >= minimum) return null;
    if (isRequired && isSingle) return 'Please choose a "$name".';
    if (isRequired && minimum > 1) return 'Please choose $minimum from "$name".';
    return 'Please choose at least $minimum from "$name".';
  }

  OptionChoice? get defaultChoice {
    for (final choice in availableChoices) {
      if (choice.isDefault) return choice;
    }
    return null;
  }
}

List<OptionGroup> parseOptionGroups(Object? raw) {
  if (raw is! List) return const [];
  final groups = <OptionGroup>[
    for (final entry in raw.whereType<Map<String, dynamic>>())
      OptionGroup.fromMap(entry),
  ]..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
  return groups;
}

/// One choice the customer selected, frozen into the cart and order item.
///
/// The price delta is a snapshot for display. The server recomputes the real
/// delta from the database when the order is placed, so a stale value can never
/// change what the customer is charged.
class SelectedOption {
  final String groupId;
  final String groupName;
  final String choiceId;
  final String choiceName;
  final double priceDelta;

  const SelectedOption({
    required this.groupId,
    required this.groupName,
    required this.choiceId,
    required this.choiceName,
    required this.priceDelta,
  });

  factory SelectedOption.fromChoice(OptionGroup group, OptionChoice choice) {
    return SelectedOption(
      groupId: group.id,
      groupName: group.name,
      choiceId: choice.id,
      choiceName: choice.name,
      priceDelta: choice.priceDelta,
    );
  }

  Map<String, dynamic> toMap() => {
        'group_id': groupId,
        'group_name': groupName,
        'choice_id': choiceId,
        'choice_name': choiceName,
        'price_delta': priceDelta,
      };

  factory SelectedOption.fromMap(Map<String, dynamic> map) {
    return SelectedOption(
      groupId: map['group_id']?.toString() ?? '',
      groupName: map['group_name']?.toString() ?? '',
      choiceId: map['choice_id']?.toString() ?? '',
      choiceName: map['choice_name']?.toString() ?? '',
      priceDelta: map['price_delta'] is num
          ? (map['price_delta'] as num).toDouble()
          : double.tryParse(map['price_delta']?.toString() ?? '') ?? 0,
    );
  }

  /// Stable identity for cart lines: two burgers with different extras must be
  /// two separate lines. Group/choice ids win; names are the legacy fallback.
  String get identity =>
      groupId.isNotEmpty && choiceId.isNotEmpty
          ? '$groupId:$choiceId'
          : '$groupName:$choiceName';
}

/// Compact text for cart lines, order summaries and tracking screens.
String formatSelectedOptions(List<SelectedOption> options) =>
    options.map((o) => '${o.groupName}: ${o.choiceName}').join(' • ');

List<SelectedOption> parseSelectedOptions(Object? raw) {
  if (raw is! List) return const [];
  final options = <SelectedOption>[];
  for (final entry in raw) {
    if (entry is Map<String, dynamic>) {
      options.add(SelectedOption.fromMap(entry));
    }
  }
  options.sort((a, b) => a.groupId.compareTo(b.groupId));
  return options;
}
