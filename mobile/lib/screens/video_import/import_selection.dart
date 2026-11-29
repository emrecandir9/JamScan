/// Which found records are ticked on the video import result screen.
///
/// It keeps the records the user unticked rather than the ticked ones, so
/// rows follow a change of target collection on their own: a record that
/// was only unticked because it was already in the old collection becomes
/// ticked again in a collection without it.
class ImportSelection {
  final Set<String> unticked = {};

  bool isTicked(String id, {required bool alreadyIn}) =>
      !alreadyIn && !unticked.contains(id);

  void toggle(String id) {
    if (!unticked.remove(id)) unticked.add(id);
  }

  void selectAll() => unticked.clear();

  void clear(Iterable<String> addableIds) => unticked.addAll(addableIds);
}

/// "Add all" when every addable record is ticked, otherwise
/// "Add N selected" ("Add selected" while nothing is ticked).
String addButtonLabel({required int ticked, required int addable}) {
  if (ticked == 0) return 'Add selected';
  return ticked == addable ? 'Add all' : 'Add $ticked selected';
}
