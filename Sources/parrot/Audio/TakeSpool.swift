import Foundation

/// The audio of takes that haven't reached history yet, on disk, so a crash
/// or a quit mid-take doesn't lose what was said.
///
/// One file per take: raw 16 kHz mono Float32, written as the mic delivers
/// it. A take's file is removed once its pipeline has finished with it, so
/// anything in the directory at launch belongs to a run that died first.
///
/// Raw samples rather than WAV: a WAV header carries the data length, which
/// a crash leaves wrong, and a file that may end mid-write is exactly the
/// case this exists for. A trailing partial sample is dropped on read.
///
/// All file I/O happens on one serial queue. `append` is called from the
/// audio thread, which must never wait on the disk, and the queue keeps
/// every write ordered before the close that follows it.
final class TakeSpool {
    static let fileExtension = "f32"
    /// What a leftover is renamed to while it is being recovered. One found at
    /// launch means a recovery died part way, and it is deleted rather than
    /// tried again: a file that crashed the engine once doesn't get to do it at
    /// every launch.
    static let recoveringExtension = "recovering"

    private let directory: URL
    private let queue = DispatchQueue(label: "parrot.take-spool", qos: .utility)
    /// Queue only.
    private var handle: FileHandle?
    private var current: URL?

    init(directory: URL = ParrotPaths.pendingTakesDirectory) {
        self.directory = directory
    }

    /// Starts the file for a new take and returns it.
    func begin() -> URL {
        let millis = Int(Date().timeIntervalSince1970 * 1000)
        let url = directory.appendingPathComponent("\(millis)-\(UUID().uuidString.prefix(8)).\(Self.fileExtension)")
        queue.async { [self] in
            closeCurrent()
            let fm = FileManager.default
            do {
                try fm.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                // 0600 for the same reason as history: it is what was said.
                guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                handle = try FileHandle(forWritingTo: url)
                current = url
            } catch {
                FileHandle.standardError.write(Data("spool: couldn't start \(url.lastPathComponent): \(error)\n".utf8))
            }
        }
        return url
    }

    /// Appends samples to the open take. Dropped when none is open, which is
    /// what a settings preview's audio should be.
    func append(_ samples: [Float]) {
        queue.async { [self] in
            guard let handle else { return }
            do {
                try samples.withUnsafeBytes { try handle.write(contentsOf: Data($0)) }
            } catch {
                // A full disk stops the spool, not the recording, which is
                // still whole in memory.
                FileHandle.standardError.write(Data("spool: write failed, no longer saving this take: \(error)\n".utf8))
                closeCurrent()
            }
        }
    }

    /// Closes the open take and keeps its file until `remove`.
    func finish() {
        queue.async { [self] in closeCurrent() }
    }

    /// `finish`, but waits for every pending write first. For exit: queued
    /// writes die with the process, and a quit mid-take is one of the cases
    /// the spool exists for.
    func flush() {
        queue.sync { closeCurrent() }
    }

    /// Deletes a take's file, closing it first if it is still open.
    func remove(_ url: URL) {
        queue.async { [self] in
            if current == url { closeCurrent() }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Takes a previous run left behind, oldest first, each renamed to its
    /// recovering name. Remove each when done with it.
    func claimLeftovers() -> [URL] {
        queue.sync {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                return []
            }
            var claimed: [URL] = []
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file != current {
                switch file.pathExtension {
                case Self.recoveringExtension:
                    FileHandle.standardError.write(Data("spool: dropping \(file.lastPathComponent), its recovery didn't finish\n".utf8))
                    try? fm.removeItem(at: file)
                case Self.fileExtension:
                    let target = file.deletingPathExtension().appendingPathExtension(Self.recoveringExtension)
                    if (try? fm.moveItem(at: file, to: target)) != nil { claimed.append(target) }
                default:
                    continue
                }
            }
            return claimed
        }
    }

    /// The samples in a take's file.
    static func read(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        let count = data.count / MemoryLayout<Float>.size
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(count)) }
    }

    /// When the take started, from its filename.
    static func startDate(of url: URL) -> Date? {
        let stem = url.deletingPathExtension().lastPathComponent
        guard let millis = stem.split(separator: "-").first.flatMap({ Double($0) }) else { return nil }
        return Date(timeIntervalSince1970: millis / 1000)
    }

    private func closeCurrent() {
        try? handle?.close()
        handle = nil
        current = nil
    }
}
