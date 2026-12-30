import SwiftUI

/// Mirrors the JSON sent by helper/helper.py.
struct ImportJob: Decodable {
    struct Item: Decodable, Identifiable {
        let index: Int
        let id: String
        let title: String
        let state: String
        let progress: Double
        let error: String?
        let size: Int64?
    }

    let id: String
    let state: String
    let error: String?
    let playlist: String?
    let playlistID: String?
    let format: String?
    let items: [Item]
}

enum DownloadFormat: String {
    case mp3, mp4
}

struct HelperError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Talks to the helper program on the PC.
struct HelperClient {
    private struct Failure: Decodable { let error: String }
    private struct NewJob: Encodable {
        let url: String
        let have: [String]
        let format: String
    }

    let base: URL
    let code: String

    init(address: String, code: String) throws {
        var host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.lowercased().hasPrefix("http://") { host = String(host.dropFirst(7)) }
        while host.hasSuffix("/") { host = String(host.dropLast()) }
        if !host.contains(":") { host += ":8787" }
        guard let url = URL(string: "http://\(host)"), url.host != nil else {
            throw HelperError(message: "That PC address doesn't look right.")
        }
        base = url
        self.code = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    func start(link: String, have: [String], format: DownloadFormat) async throws -> ImportJob {
        let body = try JSONEncoder().encode(NewJob(url: link, have: have, format: format.rawValue))
        return try JSONDecoder().decode(ImportJob.self, from: try await send("POST", "jobs", body: body))
    }

    func status(_ id: String) async throws -> ImportJob {
        try JSONDecoder().decode(ImportJob.self, from: try await send("GET", "jobs/\(id)"))
    }

    func delete(_ path: String) async throws {
        _ = try await send("DELETE", path)
    }

    /// Downloads to a temporary file that the caller must move.
    func download(job: String, item: ImportJob.Item) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(for: request("GET", "jobs/\(job)/files/\(item.index)"))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        guard status == 200, item.size == nil || size == item.size else {
            try? FileManager.default.removeItem(at: file)
            throw URLError(.networkConnectionLost)
        }
        return file
    }

    private func request(_ method: String, _ path: String) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue(code, forHTTPHeaderField: "X-Pair-Code")
        return request
    }

    private func send(_ method: String, _ path: String, body: Data? = nil) async throws -> Data {
        var request = request(method, path)
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw HelperError(message: failure?.error ?? "The PC sent an unexpected answer.")
        }
        return data
    }
}

@MainActor
final class YouTubeImporter: ObservableObject {
    @Published private(set) var job: ImportJob?
    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var problems: [String] = []

    private struct Request {
        let link: String
        let format: DownloadFormat
        var song: UUID? // set when swapping one song for its video
    }

    private let library: Library
    private let player: PlayerModel
    private var task: Task<Void, Never>?
    private var queue: [Request] = []

    init(library: Library, player: PlayerModel) {
        self.library = library
        self.player = player
    }

    func start(link: String, format: DownloadFormat) {
        guard !running else { return }
        enqueue(Request(link: link.trimmingCharacters(in: .whitespacesAndNewlines), format: format))
    }

    func getVideo(for video: Video) {
        guard let sourceID = video.sourceID, !library.gettingVideo.contains(video.id) else { return }
        guard !Self.setting("helperAddress").isEmpty, !Self.setting("helperCode").isEmpty else {
            library.message = "Enter your PC's address and code in the YouTube tab first."
            return
        }
        library.gettingVideo.insert(video.id)
        enqueue(Request(link: "https://www.youtube.com/watch?v=\(sourceID)", format: .mp4, song: video.id))
    }

    private static func setting(_ key: String) -> String {
        UserDefaults.standard.string(forKey: key) ?? ""
    }

    private func enqueue(_ request: Request) {
        queue.append(request)
        guard !running else { return }
        running = true
        // Transfers stop when the phone locks, so keep it awake.
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            while !queue.isEmpty {
                let next = queue.removeFirst()
                await perform(next)
            }
            UIApplication.shared.isIdleTimerDisabled = false
            running = false
        }
    }

    private func perform(_ request: Request) async {
        job = nil
        problems = []
        status = "Contacting your PC…"
        await run(link: request.link, format: request.format,
                  address: Self.setting("helperAddress"), code: Self.setting("helperCode"))
        guard let song = request.song else { return }
        library.gettingVideo.remove(song)
        if !Task.isCancelled, let video = library.video(song), video.isAudio {
            library.message = "Couldn't get the video for “\(video.title)”.\n" + (problems.first ?? status)
        }
    }

    func cancel() {
        status = "Cancelling…"
        for request in queue {
            if let song = request.song { library.gettingVideo.remove(song) }
        }
        queue = []
        task?.cancel()
    }

    private func run(link: String, format: DownloadFormat, address: String, code: String) async {
        var client: HelperClient?
        var jobID: String?
        do {
            let helper = try HelperClient(address: address, code: code)
            client = helper
            // When asking for videos, songs don't count as already here: they get swapped.
            let have = library.videos.filter { format == .mp3 || !$0.isAudio }.compactMap { $0.sourceID }
            let first = try await helper.start(link: link, have: have, format: format)
            jobID = first.id
            job = first
            try await follow(first.id, helper)
        } catch {
            if Task.isCancelled {
                status = "Cancelled. Anything that already arrived is kept."
            } else if error is URLError {
                status = "Can't reach your PC. Check that it's on, on the same Wi-Fi, and that the address is right. "
                    + "Also allow OfflineTube in Settings > Privacy & Security > Local Network."
            } else {
                status = error.localizedDescription
            }
        }
        if let client, let jobID {
            // A new task, because this one may be cancelled.
            Task { try? await client.delete("jobs/\(jobID)") }
        }
    }

    private func follow(_ id: String, _ client: HelperClient) async throws {
        var fetched: Set<Int> = []
        var networkFailures = 0
        while true {
            try Task.checkCancellation()
            do {
                let current = try await client.status(id)
                job = current
                if current.state == "failed" { throw HelperError(message: current.error ?? "The import failed.") }
                status = summary(current, fetched: fetched.count)
                if !current.items.isEmpty { syncPlaylist(current) }

                for item in current.items where item.state == "ready" && !fetched.contains(item.index) {
                    status = "Copying “\(item.title)” to your phone…"
                    let file = try await client.download(job: id, item: item)
                    let existing = library.videos.first { $0.sourceID == item.id }?.id
                    if existing != nil && existing == player.currentID { player.savePosition() }
                    try library.addDownloaded(file, title: item.title, sourceID: item.id,
                                              fileExtension: current.format ?? "mp4")
                    if let existing { player.reload(existing) }
                    fetched.insert(item.index)
                    syncPlaylist(current)
                    try? await client.delete("jobs/\(id)/files/\(item.index)")
                }
                networkFailures = 0

                let waiting = current.items.contains { $0.state == "ready" && !fetched.contains($0.index) }
                if current.state == "done" && !waiting {
                    finish(current, fetched: fetched.count)
                    return
                }
            } catch let error as URLError {
                // Brief drops happen, for example when the app was in the background.
                try Task.checkCancellation()
                networkFailures += 1
                if networkFailures >= 6 { throw error }
                status = "Lost the connection, retrying…"
            }
            try await Task.sleep(for: .seconds(1.5))
        }
    }

    private func summary(_ job: ImportJob, fetched: Int) -> String {
        if job.state == "listing" { return "Reading the link…" }
        let wanted = job.items.filter { $0.state != "have" }.count
        return "\(fetched) of \(wanted) on your phone"
    }

    private func finish(_ job: ImportJob, fetched: Int) {
        problems = job.items.filter { $0.state == "failed" }.map { "\($0.title): \($0.error ?? "failed")" }
        let had = job.items.filter { $0.state == "have" }.count
        status = "Done. Got \(fetched)"
            + (had > 0 ? ", \(had) already here." : ".")
    }

    private func syncPlaylist(_ job: ImportJob) {
        guard let name = job.playlist, let sourceID = job.playlistID else { return }
        library.syncPlaylist(name: name, sourceID: sourceID, order: job.items.map { $0.id })
    }
}

struct YouTubeScreen: View {
    @EnvironmentObject private var importer: YouTubeImporter
    @AppStorage("helperAddress") private var address = ""
    @AppStorage("helperCode") private var code = ""
    @State private var link = ""
    @State private var format = DownloadFormat.mp3

    private var ready: Bool {
        ![link, address, code].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("Playlist or video link", text: $link)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    PasteButton(payloadType: String.self) { strings in
                        guard let text = strings.first else { return }
                        Task { @MainActor in link = text }
                    }
                    .labelStyle(.iconOnly)
                }
                Picker("Download as", selection: $format) {
                    Text("Audio (mp3)").tag(DownloadFormat.mp3)
                    Text("Video (mp4)").tag(DownloadFormat.mp4)
                }
                if importer.running {
                    Button("Cancel", role: .cancel) { importer.cancel() }
                } else {
                    Button("Import") { importer.start(link: link, format: format) }
                        .disabled(!ready)
                }
            } footer: {
                Text("Keep the app open while importing. Pasting the same link again only gets what's missing. To swap a song for its video, long-press it and tap Get Video.")
            }

            if !importer.status.isEmpty {
                Section("Progress") {
                    HStack(spacing: 12) {
                        if importer.running { ProgressView() }
                        Text(importer.status)
                    }
                    ForEach(importer.job?.items.filter { $0.state == "downloading" } ?? []) { item in
                        VStack(alignment: .leading) {
                            Text("PC is downloading “\(item.title)”").font(.caption).lineLimit(1)
                            ProgressView(value: min(1, max(0, item.progress)))
                        }
                    }
                }
            }

            if !importer.problems.isEmpty {
                Section("Skipped") {
                    ForEach(importer.problems, id: \.self) { Text($0).font(.caption) }
                }
            }

            Section {
                TextField("PC address, like 192.168.1.20", text: $address)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Code", text: $code)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
            } header: {
                Text("Your PC")
            } footer: {
                Text("On your PC, open http://localhost:8787 to see both.")
            }
        }
        .navigationTitle("YouTube")
    }
}
