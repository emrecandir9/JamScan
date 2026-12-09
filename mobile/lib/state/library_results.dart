enum AddAlbumResult { added, duplicate, listMissing }

/// Result of moving or copying several entries to another list.
class TransferResult {
  const TransferResult({required this.transferred, required this.skipped});

  final int transferred;

  /// Entries already in the target list.
  final int skipped;
}
