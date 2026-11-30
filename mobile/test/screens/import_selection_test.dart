import 'package:flutter_test/flutter_test.dart';
import 'package:jamscan/screens/video_import/import_selection.dart';

void main() {
  test('addButtonLabel', () {
    expect(addButtonLabel(ticked: 3, addable: 3), 'Add all');
    expect(addButtonLabel(ticked: 2, addable: 3), 'Add 2 selected');
    expect(addButtonLabel(ticked: 0, addable: 3), 'Add selected');
    expect(addButtonLabel(ticked: 0, addable: 0), 'Add selected');
  });

  test('rows start ticked unless already in the collection', () {
    final selection = ImportSelection();
    expect(selection.isTicked('a', alreadyIn: false), isTrue);
    expect(selection.isTicked('a', alreadyIn: true), isFalse);
  });

  test('toggle, clear and selectAll', () {
    final selection = ImportSelection()..toggle('a');
    expect(selection.isTicked('a', alreadyIn: false), isFalse);
    selection.toggle('a');
    expect(selection.isTicked('a', alreadyIn: false), isTrue);

    selection.clear(['a', 'b']);
    expect(selection.isTicked('b', alreadyIn: false), isFalse);
    selection.selectAll();
    expect(selection.isTicked('a', alreadyIn: false), isTrue);
    expect(selection.isTicked('b', alreadyIn: false), isTrue);
  });
}
