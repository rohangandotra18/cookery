import Foundation

enum FileStore {
  private static let folderName = "CookeryStores"

  static func url(for key: String) -> URL {
    let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let dir = root.appendingPathComponent(folderName, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("\(key).json")
  }

  static func read(key: String) -> Data? {
    try? Data(contentsOf: url(for: key))
  }

  static func write(_ data: Data, key: String) {
    try? data.write(to: url(for: key), options: [.atomic])
  }

  /// One serial queue for every background write.
  ///
  /// The stores used to fan their snapshot writes out onto
  /// `DispatchQueue.global`, which is concurrent: two snapshots of the same
  /// cache enqueued a millisecond apart could land in either order, and the
  /// older one winning meant the newest barcode lookup was simply gone from
  /// disk. FIFO on one queue makes the last snapshot enqueued the last one
  /// written, which is the only ordering that means anything here.
  private static let ioQueue = DispatchQueue(label: "com.aptoswasthy.cookery.filestore", qos: .utility)

  /// Writes off the caller's thread, in enqueue order.
  static func writeAsync(_ data: Data, key: String) {
    ioQueue.async { write(data, key: key) }
  }

  static func clear(key: String) {
    try? FileManager.default.removeItem(at: url(for: key))
  }
}
