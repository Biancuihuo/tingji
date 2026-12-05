import Foundation
import OpenBeanKit

/// 录音豆（soundcore Work）。听记一直在找它，进了蓝牙范围就连上、给它对时；豆子没在录音时，
/// 把新录音一条条经蓝牙拉下来解密，存成 spool/bean/<开始毫秒>.ogg 交给后台（按真实时间转写、跟电脑麦克风去重）。
/// 拉得完整（帧数一帧不差、中间不缺、帧头一致）、本机这份解出来的时长也对得上，才删豆子上的那条
/// （OpenBeanKit 的安全删除：删前确认没在录音，删后确认别的都在）。
///
/// 驱动是 开源项目 OpenBean 的 OpenBeanKit。连接、自动同步、删除的做法照 OpenBean.app 的
/// DeviceController、AutoSync、LibraryStore；只走蓝牙，不开 Wi‑Fi 热点（那会让 Mac 断网）。
/// 2026-11-13 独立审查后改过一轮：只认本人那颗、断线检测、同步不被新触发打断、删前更严的核对。
@MainActor
final class Bean {
    enum Phase: String { case searching, connecting, ready, syncing }

    struct Progress { var id: UInt32; var n: Int; var total: Int; var fraction: Double }

    /// beans.json：认的是哪颗豆子；拉过哪些、核对过没有、删了没有。防止重复拉同一条
    struct Record: Codable {
        struct File: Codable {
            var startMs: Int64
            var durationMs: UInt32
            var pulledAt: Date?
            var localSeconds: Double?
            /// 拉得完整、本机这份时长也对得上：可以删豆子上的
            var verified = false
            var deletedAt: Date?
            /// 没拉完整的次数
            var attempts: Int?
            var note: String?
        }
        var files: [String: File] = [:]
        /// 系统给这颗豆子的蓝牙标识，下次直接连
        var device: String?
        /// 认人：第一次连上的那颗的序列号，之后只连它（附近别人的豆子不连、不拉、不删）
        var serial: String?
        /// 广播里的地址：扫描时先按它挑
        var mac: String?
        var lastSeen: Date?
        var lastSync: Date?
    }

    enum BeanError: Error, CustomStringConvertible {
        case notOurs(String)
        case incomplete(String)
        var description: String {
            switch self {
            case let .notOurs(s): return "附近这颗录音豆（序列号尾号 \(s.suffix(4))）不是本人那颗，不连"
            case let .incomplete(s): return "没拉完整（\(s)）"
            }
        }
    }

    /// 收分片计数（只在蓝牙队列上读写）
    private final class SliceCounter: @unchecked Sendable { var n = 0 }

    private let link = Link()
    private var session: D3200Session?
    private let dir: URL       // spool/bean：交给后台
    private let openDir: URL   // spool/bean/open：正在写、还没交出去
    private let archive: URL   // bean：后台处理完挪过去，留几天
    private let recordURL: URL
    private let commandURL: URL  // bean-command.json：{"record_seconds": 150} 让豆子录这么久再停（验收、以后给 AI 用）
    private var record = Record()

    private(set) var phase: Phase = .searching
    private(set) var lastError: String?
    private(set) var battery: Int?
    private(set) var recording = false
    private(set) var onDevice: [RecordingFile] = []
    private(set) var listedAt: Date?
    private(set) var progress: Progress?

    /// 连接号：每次连上、断开都加一。旧连接上的同步、请求看到号变了就停
    private var conn = 0
    /// 连上一看序列号不对的（别人的豆子），扫描时跳过
    private var notOurs: Set<UUID> = []
    private var loop: Task<Void, Never>?
    private var poller: Task<Void, Never>?
    /// 只管「等几秒再同步」。同步本身另起 Task：之后谁取消 pending 都打断不了正在跑的同步
    private var pending: Task<Void, Never>?
    private var syncing = false
    /// 同步期间又来了触发：跑完再来一轮
    private var rerun: String?
    /// 正在按命令录音：录完收尾之前不同步
    private var commanding = false
    /// 自动停录（11-14 本人定：豆子只在出门时用）：连上时豆子还在录、而且这条不是连着电脑时开始的（在外面按的），
    /// 连着 2 分钟后让它停下、开始同步，免得回来忘了按停、同步一直等着。连着电脑时按的（在家特意录）不自动停。
    /// settings.json：bean_auto_stop 写 false 关掉；bean_auto_stop_seconds 改等多久（默认 120）
    private var autoStop: Task<Void, Never>?
    /// 连着电脑时收到过「开始录音」、之后还没停：这条是在家按的。短暂断开再连上也还算；录音器重启后不知道，会按在外面开始的算
    private var startedWhileConnected = false
    /// 豆子开始录音了：手上这条拉完就停，不再拉下一条。不中途放弃：协议没有「取消传输」，
    /// 放弃了豆子可能还在往外发，会混进下一条
    private var stopAfterCurrent = false
    private var failures = 0
    private var notBefore = Date.distantPast

    init(home: URL, spool: URL) {
        dir = spool.appendingPathComponent("bean")
        openDir = dir.appendingPathComponent("open")
        archive = home.appendingPathComponent("bean")
        recordURL = home.appendingPathComponent("beans.json")
        commandURL = home.appendingPathComponent("bean-command.json")
        try? FileManager.default.createDirectory(at: openDir, withIntermediateDirectories: true)
        // 上次写到一半退出留下的，没交出去，删掉（豆子上的还在，下次重新拉）
        for f in (try? FileManager.default.contentsOfDirectory(at: openDir, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: f)
        }
        if let d = try? Data(contentsOf: recordURL) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            if let r = try? dec.decode(Record.self, from: d) { record = r }
        }
        // 第一次：用 OpenBean.app 连过的那颗。连上以后记下序列号，之后只认它
        if record.device == nil, record.serial == nil {
            let f = home.deletingLastPathComponent().appendingPathComponent("openbean/last-device.txt")
            if let s = try? String(contentsOf: f, encoding: .utf8), UUID(uuidString: s.trimmingCharacters(in: .whitespacesAndNewlines)) != nil {
                record.device = s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }

    // MARK: 连接

    func start() {
        guard loop == nil else { return }
        link.sync {
            link.onDisconnect = { [weak self] in
                Task { @MainActor in self?.lostConnection() }
            }
        }
        Log.write("[bean] 开始找录音豆" + (record.serial.map { "（认的是序列号尾号 \($0.suffix(4)) 那颗）" } ?? ""))
        loop = Task { [weak self] in await self?.connectLoop() }
    }

    private func connectLoop() async {
        var delay: UInt64 = 2
        while !Task.isCancelled {
            do {
                try await link.waitPoweredOn()
                try await connectOnce()
                return
            } catch {
                if Task.isCancelled { return }
                phase = .searching
                let why = "\(error)"
                if why != lastError { Log.write("[bean] 没连上：\(why)（之后每隔最多 30 秒再找，原因变了才再写日志）") }
                lastError = why
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 30)
            }
        }
    }

    private func connectOnce() async throws {
        phase = .searching
        var picked: Discovered?
        let remembered = record.device.flatMap { UUID(uuidString: $0) }.flatMap { link.retrieve($0) }
        var target = remembered
        if let p = target {
            phase = .connecting
            do { try await link.connect(p, timeout: 8) } catch { target = nil }
        }
        if target == nil {
            let found = await link.scan(seconds: 6).filter {
                $0.serviceMatch && !notOurs.contains($0.peripheral.identifier)
                    && (record.mac == nil || $0.mac == nil || $0.mac == record.mac)
            }
            guard let d = found.first else { throw LinkError.missing("录音豆（不在附近，或者在盒子里还没唤醒）") }
            phase = .connecting
            try await link.connect(d.peripheral)
            picked = d
        }
        let c0 = conn  // 下面任何一步之间断开，号会变
        let s = D3200Session(link: link)
        let info: DeviceInfo?
        do {
            info = try await s.deviceInfo()
            let serial = info?.serial ?? ""
            if let pinned = record.serial, serial != pinned {
                if let d = picked { notOurs.insert(d.peripheral.identifier) } else if let p = remembered {
                    notOurs.insert(p.identifier)
                    record.device = nil  // 记的标识指向了别的豆子，作废，之后按广播地址扫
                }
                throw BeanError.notOurs(serial.isEmpty ? "未知" : serial)
            }
            try await s.handshake()
            try? await s.syncTime()  // 每次连上都对一次时间：录音的编号就是豆子钟上的开始时刻
            guard conn == c0 else { throw LinkError.disconnected }  // 中途断了（断开的回调先到了）
        } catch {
            link.disconnect()
            throw error
        }
        if record.serial == nil, let serial = info?.serial, !serial.isEmpty {
            record.serial = serial
            Log.write("[bean] 认下这颗录音豆：序列号尾号 \(serial.suffix(4))，以后只连它")
        }
        if let d = picked {
            record.device = d.peripheral.identifier.uuidString
            if let m = d.mac { record.mac = m }
        }
        conn += 1
        session = s
        s.observeEvents { [weak self] e in
            Task { @MainActor in self?.handle(e) }
        }
        battery = info?.micBattery
        recording = info?.recording ?? false
        phase = .ready
        lastError = nil
        failures = 0  // 新连上，之前的失败退避不算了
        notBefore = .distantPast
        record.lastSeen = Date()
        save()
        Log.write("[bean] 已连接，电量 \(battery.map { "\($0)%" } ?? "?")，固件 \(info?.firmware ?? "?")\(recording ? "，正在录音" : "")")
        if recording && !startedWhileConnected { armAutoStop() }
        startPolling()
        schedule("连上了", after: 3)
    }

    private func lostConnection() {
        conn += 1
        guard session != nil else { return }  // 还在连的过程中：connectOnce 看到号变了自己会重来
        Log.write("[bean] 断开了（走出蓝牙范围、没电，或者蓝牙关了），接着找")
        autoStop?.cancel()
        session = nil
        phase = .searching
        poller?.cancel()
        pending?.cancel()
        record.lastSeen = Date()
        save()
        loop?.cancel()
        loop = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await self?.connectLoop()
        }
    }

    /// 发请求时发现连接已经没了（关蓝牙、Mac 睡眠时系统不一定报断开）：主动断开，按断开处理
    private func dropped(_ why: String) {
        guard session != nil else { return }
        Log.write("[bean] \(why)，按断开处理")
        link.disconnect()
        lostConnection()
    }

    private static func isDisconnect(_ e: Error) -> Bool {
        if let l = e as? LinkError, case .disconnected = l { return true }
        return false
    }

    private func handle(_ e: DeviceEvent) {
        switch e {
        case let .recordingStarted(fileId):
            lastStartedFileId = fileId
            startedWhileConnected = true
            autoStop?.cancel()
            recording = true
            pending?.cancel()
            if syncing { stopAfterCurrent = true }
            Log.write("[bean] 豆子开始录音")
        case .recordingStopped:
            startedWhileConnected = false
            autoStop?.cancel()
            recording = false
            Log.write("[bean] 豆子停止录音")
            schedule("录完一条", after: 5)  // 豆子要几秒把文件收尾
        case let .battery(r, _):
            if let r { battery = r }
        case let .charging(r, _):
            if r { schedule("放回盒子", after: 3) }
        }
    }

    /// 每分钟读一次电量和录音状态（连着 3 次读不到，或者发现连接已经没了，按断开处理）；
    /// 每 10 分钟重新看一遍有没有新录音（按键事件漏了也能补上）
    private func startPolling() {
        poller?.cancel()
        let myConn = conn
        poller = Task { [weak self] in
            var minutes = 0
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled, let self, self.conn == myConn, let s = self.session else { return }
                minutes += 1
                if self.syncing || self.commanding { continue }
                do {
                    if let i = try await s.deviceInfo() {
                        if let b = i.micBattery { self.battery = b }
                        if let r = i.recording { self.recording = r }
                    }
                    misses = 0
                    self.record.lastSeen = Date()
                } catch {
                    guard self.conn == myConn else { return }
                    misses += 1
                    if Self.isDisconnect(error) { self.dropped("读设备信息时发现连接已经没了"); return }
                    if misses >= 3 { self.dropped("连着 3 次读不到设备信息"); return }
                }
                if minutes % 10 == 0 {
                    self.save()
                    self.schedule("定时检查", after: 0)
                }
            }
        }
    }

    // MARK: 命令

    /// 用蓝牙命令开始的录音，豆子大约 60 秒后自己不再收音（11-14 实测：命令录 180 秒，文件里只有前 59.96 秒，
    /// 之后这条每次拉都多出几十帧、等不到传完通知，核对不过、删不掉）；按键录的不受影响（11-13 一条连着录了 7.7 分钟）。
    /// 那次豆子放在充电盒上，跟盒子有没有关系没分清
    static let commandMaxSeconds = 55.0

    /// 录音器每秒调一次：有 bean-command.json 就照着让豆子录一段（先暂停再结束，豆子把文件收尾成独立一条），录完同步
    func checkCommand() {
        guard !commanding, FileManager.default.fileExists(atPath: commandURL.path) else { return }
        guard let s = session, !syncing else { return }  // 没连上或者正在同步：文件留着，等下次
        let j = (try? Data(contentsOf: commandURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        try? FileManager.default.removeItem(at: commandURL)
        // {"experiment": "pull_while_recording"}：试豆子录着音的时候能不能拉（11-14 本人同意试），见 experimentPullWhileRecording
        if (j?["experiment"] as? String) == "pull_while_recording" {
            guard !recording else {
                Log.write("[bean] 豆子在录音，实验不做")
                return
            }
            commanding = true
            Task { [weak self] in
                await self?.experimentPullWhileRecording(s)
                self?.commanding = false
                self?.schedule("实验做完", after: 3)
            }
            return
        }
        // {"delete_file": 编号}：拉了 3 次都核对不过、留在豆子上的那种，确认不要了用它删。只删已经交给后台一份的；
        // 删的时候走同步里那条路：本机这份要在、解出来的时长要对得上（DeletePolicy），删完再列一遍确认别的都在
        if let id = (j?["delete_file"] as? NSNumber)?.int64Value {
            let k = String(id)
            guard var r = record.files[k], r.pulledAt != nil, r.deletedAt == nil else {
                Log.write("[bean] 命令要删 \(k)：没拉下来过或者已经删了，不删")
                return
            }
            r.verified = true
            r.note = (r.note.map { $0 + "；" } ?? "") + "按命令确认不要了，删豆子上的"
            record.files[k] = r
            save()
            Log.write("[bean] 按命令删豆子上的 \(k)（本机有一份，删前照样核对时长）")
            schedule("按命令删", after: 1)
            return
        }
        guard let asked = (j?["record_seconds"] as? NSNumber)?.doubleValue, asked >= 1 else {
            Log.write("[bean] bean-command.json 看不懂，要写 {\"record_seconds\": 秒数}（1–\(Int(Self.commandMaxSeconds))）或 {\"delete_file\": 编号}")
            return
        }
        let secs = min(asked, Self.commandMaxSeconds)
        if asked > secs {
            Log.write("[bean] 命令要录 \(Int(asked)) 秒，蓝牙命令开始的录音豆子约 60 秒后就不收音了，只录 \(Int(secs)) 秒；长的按豆子上的键录")
        }
        guard !recording else {
            Log.write("[bean] 豆子已经在录了，命令不执行")
            return
        }
        commanding = true
        Task { [weak self] in
            do {
                try await s.startRecording()
                Log.write("[bean] 按命令开始录 \(Int(secs)) 秒")
                try await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
                try await s.pauseRecording()
                let id = try await s.stopRecording()
                // 收尾通知里的文件号这样录出来的总是 0（11-14 实测两次），不靠它，下面照常列文件同步
                Log.write("[bean] 按命令录完" + (id.flatMap { $0 > 0 ? "，文件 \($0)" : nil } ?? ""))
            } catch {
                Log.write("[bean] 按命令录音出错：\(error)")
            }
            self?.commanding = false
            self?.schedule("按命令录完", after: 3)
        }
    }

    // MARK: 自动停录

    private func armAutoStop() {
        guard (setting("bean_auto_stop") as? Bool) ?? true, !commanding else { return }
        let wait = max(5, (setting("bean_auto_stop_seconds") as? NSNumber)?.doubleValue ?? 120)
        autoStop?.cancel()
        let myConn = conn
        Log.write("[bean] 连上时豆子还在录（不是连着电脑时开始的，按在外面开始的算），连着 \(Int(wait)) 秒后自动让它停下、开始同步")
        autoStop = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self, self.conn == myConn, let s = self.session,
                  !self.startedWhileConnected, !self.commanding else { return }
            // 豆子回暂停的包也算「停止录音」事件，handle 里会 cancel autoStop：先摘掉，免得把正在发的停录打断
            self.autoStop = nil
            do {
                // 再问一次，别停了已经停掉的
                guard let info = try await s.deviceInfo(), info.recording == true else { return }
                try await s.pauseRecording()
                _ = try await s.stopRecording()
                Log.write("[bean] 已自动让豆子停录（在外面开始的录音，回到电脑旁边 \(Int(wait)) 秒了），接着同步")
            } catch {
                Log.write("[bean] 自动停录没成：\(error)")
            }
        }
    }

    // MARK: 实验：豆子录着音的时候能不能拉（2026-11-14）

    private var lastStartedFileId: UInt32?

    /// 第二版。第一版（11-14 10:08）发现：B 录着的时候要 A，豆子回的是实时文件头（size FFFFFFFF），从帧号 0 起每秒约 78 帧
    /// 一直发、没有传完通知，帧数远多于 A，像是在发 B（还在录的那条）从头开始的内容；第一版没记文件头里的文件号，也没来得及比。
    /// 1) 命令录一条 10 秒的 A 并收尾；2) 开始录 B；3) B 录 12 秒时要 A，一直收着；4) 收 20 秒后让 B 停（暂停＋结束），
    ///    接着收到传完通知或 8 秒没动静；5) 停了以后把 A、B 各完整拉一遍，跟录音中收到的按帧号逐字节比，看收到的是哪条、全不全
    private func experimentPullWhileRecording(_ s: D3200Session) async {
        let t0 = Date()
        func X(_ m: String) { Log.write("[bean][实验 \(String(format: "%.0f", Date().timeIntervalSince(t0)))s] \(m)") }
        var bRecording = false
        do {
            X("第二版开始。先命令录一条 10 秒的 A")
            lastStartedFileId = nil
            try await s.startRecording()
            try await Task.sleep(nanoseconds: 10_000_000_000)
            try await s.pauseRecording()
            _ = try await s.stopRecording()
            let idA = lastStartedFileId
            try await Task.sleep(nanoseconds: 3_000_000_000)
            var files = try await s.listFiles()
            guard let fileA = files.first(where: { $0.id == idA }) ?? files.max(by: { $0.id < $1.id }) else {
                X("列表里找不到 A，停")
                return
            }
            X("A 录完：\(fileA.id)，\(fileA.durationMs) 毫秒")

            lastStartedFileId = nil
            try await s.startRecording()
            bRecording = true
            let bStart = Date()
            func bSecs() -> String { String(format: "%.1f", Date().timeIntervalSince(bStart)) }
            try await Task.sleep(nanoseconds: 12_000_000_000)
            let idB = lastStartedFileId
            X("B（\(idB.map(String.init) ?? "编号没收到")）已录 \(bSecs()) 秒，现在要 A，一直收着")
            try await drain()
            let asked = Date()
            async let got = s.pull(fileA, idle: 8, maxSeconds: 90) { _, _, _ in }
            try await Task.sleep(nanoseconds: 20_000_000_000)
            X("收了 20 秒，B 已录 \(bSecs()) 秒，让 B 停")
            try await s.pauseRecording()
            _ = try await s.stopRecording()
            bRecording = false
            let stoppedAt = Date()
            X("B 停了（录了 \(String(format: "%.1f", stoppedAt.timeIntervalSince(bStart))) 秒），接着收，等传完通知或 8 秒没动静")
            let t = try await got
            let headId = t.head.map { String($0.fileId) } ?? "无"
            let tail = t.arrivals.last.map { String(format: "；最后一帧在 B 停后 %.1f 秒到", $0.at.timeIntervalSince(stoppedAt)) } ?? ""
            X("录音中收到的：文件头里的文件号 \(headId)；" + Self.expSummary(t, requestedAt: asked, expectFrames: nil) + tail)

            try await Task.sleep(nanoseconds: 3_000_000_000)
            files = try await s.listFiles()
            let listing = files.map { "\($0.id)（\($0.durationMs) 毫秒）" }.joined(separator: "，")
            guard let fileA2 = files.first(where: { $0.id == fileA.id }), let idB, let fileB2 = files.first(where: { $0.id == idB }) else {
                X("停了以后列表：\(listing)，找不到 A 或 B")
                return
            }
            X("停了以后列表：\(listing)")
            try await drain()
            let a2 = try await s.pull(fileA2, idle: 10) { _, _, _ in }
            let a2Id = a2.head.map { String($0.fileId) } ?? "无"
            X("停后完整拉 A：文件号 \(a2Id)；" + Self.expSummary(a2, requestedAt: Date(), expectFrames: Int(fileA2.durationMs) / 20))
            try await drain()
            let b2 = try await s.pull(fileB2, idle: 10) { _, _, _ in }
            let b2Id = b2.head.map { String($0.fileId) } ?? "无"
            X("停后完整拉 B：文件号 \(b2Id)；" + Self.expSummary(b2, requestedAt: Date(), expectFrames: Int(fileB2.durationMs) / 20))
            X("录音中收到的 对比 A：" + Self.expCompare(t, a2))
            X("录音中收到的 对比 B：" + Self.expCompare(t, b2))
            X("做完")
        } catch {
            X("出错：\(error)")
            if bRecording {
                try? await s.pauseRecording()
                _ = try? await s.stopRecording()
                X("已让豆子停录")
            }
        }
    }

    nonisolated private static func expSummary(_ t: Transfer, requestedAt: Date, expectFrames: Int?) -> String {
        var s = "收到 \(t.audio.count / OggOpus.frameSize) 帧"
        if let a = t.firstSeq, let b = t.lastSeq { s += "（帧号 \(a)–\(b)，中间缺 \(t.missingSeqs)）" }
        if let e = expectFrames { s += "，应有 \(e) 帧" }
        s += "，解密\(t.decrypted ? "成功" : "没成")，帧头一致率 \(Int(t.tocConsistency * 100))%，传完通知\(t.gotDone ? "有" : "没有")，用了 \(String(format: "%.1f", t.seconds)) 秒"
        if let h = t.head {
            s += "，文件头 size=" + (h.size == 0xFFFFFFFF ? "FFFFFFFF（实时）" : "\(h.size)（约 \(Int(h.size) / 166) 帧）") + "，错误码 \(h.errorCode)"
        } else {
            s += "，没收到文件头"
        }
        if let f = t.arrivals.first, let l = t.arrivals.last, t.arrivals.count > 1 {
            let span = l.at.timeIntervalSince(f.at)
            s += String(format: "，第一帧在请求后 %.1f 秒到，到达速度 %.0f 帧/秒（录音本身是 50 帧/秒）",
                        f.at.timeIntervalSince(requestedAt), span > 0 ? Double(t.arrivals.count - 1) / span : 0)
        }
        return s
    }

    /// 两次拉同一个文件，按帧号逐字节比
    nonisolated private static func expCompare(_ x: Transfer, _ y: Transfer) -> String {
        func frames(_ t: Transfer) -> [UInt32: ArraySlice<UInt8>] {
            var d: [UInt32: ArraySlice<UInt8>] = [:]
            for (i, a) in t.arrivals.enumerated() where (i + 1) * OggOpus.frameSize <= t.audio.count {
                d[a.seq] = t.audio[(i * OggOpus.frameSize)..<((i + 1) * OggOpus.frameSize)]
            }
            return d
        }
        let fx = frames(x), fy = frames(y)
        let common = Set(fx.keys).intersection(fy.keys)
        let same = common.filter { fx[$0]! == fy[$0]! }.count
        return "录音中拉到 \(fx.count) 帧、停后拉到 \(fy.count) 帧，帧号重合 \(common.count) 个，其中逐字节一样 \(same) 个"
    }

    // MARK: 同步

    private func schedule(_ reason: String, after delay: TimeInterval) {
        if syncing {
            rerun = reason
            return
        }
        pending?.cancel()
        pending = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            Task { await self.sync(reason) }
        }
    }

    private func sync(_ reason: String) async {
        guard let s = session, !syncing, !commanding else { return }
        let wait = notBefore.timeIntervalSinceNow
        if wait > 0 {
            schedule(reason, after: wait)  // 退避中：到点再试
            return
        }
        let myConn = conn
        syncing = true
        stopAfterCurrent = false
        defer {
            syncing = false
            progress = nil
            if session != nil { phase = .ready }
            if let r = rerun {
                rerun = nil
                if conn == myConn, session != nil { schedule(r, after: 1) }
            }
        }
        do {
            guard let info = try await s.deviceInfo() else { throw LinkError.missing("设备信息") }
            if let b = info.micBattery { battery = b }
            recording = info.recording ?? true
            guard info.recording == false else { return }  // 在录音（或读不到状态）不同步，录完会再触发
            let files = try await s.listFiles()
            onDevice = files
            listedAt = Date()
            record.lastSeen = Date()
            let todo = files.filter { $0.durationMs > 0 && record.files[key($0)]?.pulledAt == nil }.sorted { $0.id < $1.id }
            let retry = files.filter { f in record.files[key(f)].map { $0.verified && $0.deletedAt == nil } ?? false }
            if todo.isEmpty && retry.isEmpty {
                record.lastSync = Date()
                save()
                return
            }
            phase = .syncing
            if !todo.isEmpty {
                let mins = todo.reduce(0) { $0 + $1.durationSeconds } / 60
                Log.write("[bean] 同步（\(reason)）：\(todo.count) 条，共 \(String(format: "%.1f", mins)) 分钟")
            }
            // 一条拉不下来（比如豆子上这条坏了）不挡后面的：记下来接着拉，拉完再按失败退避
            var failed: [String] = []
            for (n, f) in todo.enumerated() {
                if stopAfterCurrent || conn != myConn { return }
                do { try await pull(f, s, n: n, total: todo.count, conn: myConn) } catch {
                    if Self.isDisconnect(error) || conn != myConn { throw error }
                    Log.write("[bean] \(f.id) 这次没拉下来：\(error)")
                    failed.append("\(f.id)")
                }
            }
            if stopAfterCurrent || conn != myConn { return }
            // 以前拉下来、核对过、当时没删成的（比如删的时候豆子在录音）
            for f in retry {
                if stopAfterCurrent || conn != myConn { return }
                await delete(f, s, local: nil, conn: myConn)
            }
            if !failed.isEmpty { throw LinkError.missing("完整的录音 \(failed.joined(separator: "、"))") }
            failures = 0
            notBefore = .distantPast
            record.lastSync = Date()
            save()
        } catch {
            if conn != myConn { return }  // 断开了：重连以后会再同步
            if Self.isDisconnect(error) {
                dropped("同步时发现连接已经没了")
                return
            }
            failures += 1
            let wait = min(60 * pow(2, Double(failures - 1)), 1800)
            notBefore = Date().addingTimeInterval(wait)
            Log.write("[bean] 同步没完成（\(error)），\(Int(wait)) 秒后再试")
            save()
            schedule("重试", after: wait)
        }
    }

    /// 豆子上一次传输要是没收完（断开、超时），它可能还在往外发分片：等它 2 秒没动静再要下一条，
    /// 免得残余分片混进这一条（分片里没有文件号，混进来分不出来）。最多等 60 秒
    private func drain() async throws {
        let box = SliceCounter()
        link.sync {
            link.onPacket = { p in
                if Rx.isTransport(p), p.id == Rx.fileSlice || p.id == Rx.fileSliceMark { box.n += 1 }
            }
        }
        defer { link.sync { link.onPacket = nil } }
        var last = -1
        var quietSince = Date()
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            let n = link.sync { box.n }
            if n != last {
                last = n
                quietSince = Date()
            } else if Date().timeIntervalSince(quietSince) >= 2 {
                if n > 0 { Log.write("[bean] 等豆子发完上一次传输的残余（\(n) 片）再拉") }
                return
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw LinkError.timeout("豆子还在发上一次传输的数据，等会儿再同步")
    }

    /// 拉一条：先等豆子安静 → 拉、解密 → 核对完整 → 写成 Ogg Opus 交给后台 → 时长核对 → 删豆子上的
    private func pull(_ f: RecordingFile, _ s: D3200Session, n: Int, total: Int, conn myConn: Int) async throws {
        progress = Progress(id: f.id, n: n + 1, total: total, fraction: 0)
        let start = startMs(f)
        Log.write("[bean] 拉第 \(n + 1)/\(total) 条：\(f.id)，\(stamp(start)) 开始，\(String(format: "%.1f", f.durationSeconds)) 秒")
        if f.id <= 1_500_000_000 {
            Log.write("[bean] \(f.id) 的编号不像真实时间（豆子钟没对过？），按\(f.endTime.map { $0 > 1_500_000_000 } == true ? "结束时间" : "现在")倒推开始时间")
        }
        if let e = f.endTime, e > 1_500_000_000, f.id > 1_500_000_000,
           abs(Double(e) - Double(f.id) - f.durationSeconds) > 5 {
            Log.write("[bean] \(f.id) 起止时间 \(Int(e) - Int(f.id)) 秒、录音时长 \(Int(f.durationSeconds)) 秒，对不上（中途可能暂停过），先按开始时间放")
        }
        try await drain()
        guard conn == myConn else { throw LinkError.disconnected }
        let t = try await s.pull(f, shouldCancel: { [weak self] in
            await MainActor.run { self?.conn != myConn }  // 只在断开时放弃；豆子开始录音也把这条拉完
        }) { [weak self] got, expected, _ in
            await MainActor.run {
                self?.progress = Progress(id: f.id, n: n + 1, total: total,
                                          fraction: expected > 0 ? min(1, Double(got) / Double(expected)) : 0)
            }
        }
        guard conn == myConn else { throw LinkError.disconnected }

        // 完整：解密成功、帧数正好等于时长 ÷ 20 毫秒、中间一帧不缺、帧头几乎全一样（协议文档：都是 0xBC）。
        // 只看时长不够：缺的帧补了静音、或者混进了别的分片，时长照样对得上
        let expectedFrames = Int(f.durationMs) / 20
        let got = t.audio.count / OggOpus.frameSize
        let toc = t.tocConsistency
        let complete = t.decrypted && t.missingSeqs == 0 && got >= expectedFrames - 2 && got <= expectedFrames + 1 && toc >= 0.99
        let k = key(f)
        if !complete {
            var r = record.files[k] ?? Record.File(startMs: start, durationMs: f.durationMs)
            let tries = (r.attempts ?? 0) + 1
            let why = "收到 \(got)/\(expectedFrames) 帧，中间缺 \(t.missingSeqs) 帧，帧头一致率 \(Int(toc * 100))%"
                + (t.decrypted ? "" : "，没解密成功") + (t.gotDone ? "" : "，没等到传完通知")
            r.attempts = tries
            r.note = "第 \(tries) 次没拉完整：\(why)"
            record.files[k] = r
            save()
            // 连着 3 次都不完整、但解密是对的（帧头一致）、拉到了大半：先把有的交给后台（缺的补静音，后面的话不错位），豆子上的留着
            guard tries >= 3, t.decrypted, toc >= 0.9, got >= expectedFrames / 2 else { throw BeanError.incomplete(why) }
            let local = try await handOver(t, start: start, padded: true)
            record.files[k]?.pulledAt = Date()
            record.files[k]?.localSeconds = local
            record.files[k]?.verified = false
            record.files[k]?.note = "拉了 \(tries) 次都不完整（\(why)），先把有的交给后台，豆子上的留着"
            save()
            Log.write("[bean] \(f.id) 拉了 \(tries) 次都不完整（\(why)），先把有的交给后台，豆子上的不删")
            return
        }
        let local = try await handOver(t, start: start, padded: false)
        // OpenBean 原来那道核对：本机这份解出来的时长跟豆子上的差不超过 1 秒或 1%
        let refusal = DeletePolicy.check(onRecorder: true, downloaded: true, localSeconds: local, expectedSeconds: f.durationSeconds,
                                         recorderRecording: false, busy: false)
        var r = Record.File(startMs: start, durationMs: f.durationMs)
        r.pulledAt = Date()
        r.localSeconds = local
        r.verified = refusal == nil
        r.attempts = record.files[k]?.attempts
        if let refusal { r.note = "\(refusal)，豆子上的留着" }
        record.files[k] = r
        save()
        let localText = local.map { String(format: "%.1f", $0) } ?? "?"
        Log.write("[bean] 已拉下 \(f.id)：\(got) 帧（帧号 \(t.firstSeq.map(String.init) ?? "?")–\(t.lastSeq.map(String.init) ?? "?")，帧头一致率 \(Int(toc * 100))%），"
                  + "\(t.audio.count / 1024) KB，用了 \(Int(t.seconds)) 秒，本机解出 \(localText) 秒"
                  + (refusal.map { "；\($0)，豆子上的不删" } ?? ""))
        if refusal == nil { await delete(f, s, local: local, conn: myConn) }
    }

    /// 写成 Ogg Opus → 解一遍算时长 → 挪进 spool/bean 交给后台。在后台线程上做：几小时的录音也不卡菜单
    private func handOver(_ t: Transfer, start: Int64, padded: Bool) async throws -> Double? {
        let tmp = openDir.appendingPathComponent("\(start).ogg")
        let dest = dir.appendingPathComponent("\(start).ogg")
        return try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let frames = padded ? Bean.paddedFrames(t) : OggOpus.frames(from: t.audio)
                    try Data(OggOpus.mux(frames: frames)).write(to: tmp, options: .atomic)
                    let secs = LocalAudio.decodedSeconds(tmp)
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: tmp, to: dest)
                    c.resume(returning: secs)
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
    }

    /// 帧号中间有缺的，补上只有 TOC 字节的空帧（解码器当丢包处理），后面的话不会往前错位。只用于「拉不完整、先交出去」那条路
    nonisolated private static func paddedFrames(_ t: Transfer) -> [[UInt8]] {
        let raw = OggOpus.frames(from: t.audio)
        guard t.missingSeqs > 0, t.arrivals.count == raw.count, let toc = t.dominantTOC else { return raw }
        var out: [[UInt8]] = []
        out.reserveCapacity(raw.count + t.missingSeqs)
        var prev: UInt32?
        for (i, a) in t.arrivals.enumerated() {
            if let p = prev, a.seq > p + 1 { out += Array(repeating: [toc], count: Int(a.seq - p - 1)) }
            out.append(raw[i])
            prev = a.seq
        }
        return out
    }

    /// 删豆子上的一条。local 是本机这份解出来的秒数（nil 就现解一遍）
    private func delete(_ f: RecordingFile, _ s: D3200Session, local: Double?, conn myConn: Int) async {
        guard conn == myConn, let r = record.files[key(f)], r.verified, r.deletedAt == nil else { return }
        var secs = local
        if secs == nil {
            guard let url = localCopy(r.startMs) else {
                Log.write("[bean] \(f.id) 本机这份找不到了，豆子上的不删")
                record.files[key(f)]?.verified = false
                record.files[key(f)]?.note = "本机这份找不到了，豆子上的留着"
                save()
                return
            }
            secs = await decodedSeconds(url)
        }
        do {
            let after = try await s.deleteFile(id: f.id) { dev in
                if let refusal = DeletePolicy.check(onRecorder: true, downloaded: true, localSeconds: secs,
                                                    expectedSeconds: dev.durationSeconds, recorderRecording: false, busy: false) {
                    throw DeleteError.refused(refusal)
                }
            }
            onDevice = after
            record.files[key(f)]?.deletedAt = Date()
            save()
            Log.write("[bean] 已删掉豆子上的 \(f.id)，豆子上还有 \(after.count) 条")
        } catch {
            Log.write("[bean] 豆子上的 \(f.id) 这次没删：\(error)")
            // 回包丢了但其实删成了（列表里已经没有）：照样记下
            if conn == myConn, let files = try? await s.listFiles() {
                onDevice = files
                if !files.contains(where: { $0.id == f.id }) {
                    record.files[key(f)]?.deletedAt = Date()
                    save()
                    Log.write("[bean] \(f.id) 其实已经从豆子上删掉了")
                }
            }
        }
    }

    private func localCopy(_ startMs: Int64) -> URL? {
        let name = "\(startMs).ogg"
        return [dir.appendingPathComponent(name), archive.appendingPathComponent(name)]
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func decodedSeconds(_ url: URL) async -> Double? {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .utility).async { c.resume(returning: LocalAudio.decodedSeconds(url)) }
        }
    }

    // MARK: 状态

    private func key(_ f: RecordingFile) -> String { String(f.id) }

    /// 录音的真实开始时间（毫秒）：编号就是豆子钟上的开始时刻；豆子钟不对时用结束时间倒推
    private func startMs(_ f: RecordingFile) -> Int64 {
        if f.id > 1_500_000_000 { return Int64(f.id) * 1000 }
        if let e = f.endTime, e > 1_500_000_000 { return Int64(e) * 1000 - Int64(f.durationMs) }
        return Int64(Date().timeIntervalSince1970 * 1000) - Int64(f.durationMs)
    }

    /// 豆子上还没拉下来的（以最近一次读到的列表为准）
    var unsynced: [RecordingFile] {
        onDevice.filter { $0.durationMs > 0 && record.files[key($0)]?.pulledAt == nil }
    }

    /// 拉下来过、但核对不过留在豆子上的（后台已经有一份）
    var kept: [RecordingFile] {
        onDevice.filter { f in record.files[key(f)].map { $0.pulledAt != nil && !$0.verified && $0.deletedAt == nil } ?? false }
    }

    var lastSeen: Date? { session != nil ? Date() : record.lastSeen }

    private func save() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(record) { try? d.write(to: recordURL, options: .atomic) }
    }

    private func stamp(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    private static func ms(_ d: Date?) -> Any { d.map { Int64($0.timeIntervalSince1970 * 1000) } ?? NSNull() }

    /// 写进 status.json 的 bean 一项（后台、命令行、MCP 都从这里读）
    var status: [String: Any] {
        let u = unsynced
        var j: [String: Any] = [
            "phase": phase.rawValue,
            "connected": session != nil,
            "recording": session != nil && recording,
            "battery": battery.map { $0 as Any } ?? NSNull(),
            "unsynced": u.count,
            "unsynced_seconds": Int(u.reduce(0) { $0 + $1.durationSeconds }),
            "unsynced_from": u.map { startMs($0) }.min().map { $0 as Any } ?? NSNull(),
            "last_seen": Self.ms(lastSeen),
            "last_sync": Self.ms(record.lastSync),
            "listed_at": Self.ms(listedAt),
            "error": lastError.map { $0 as Any } ?? NSNull(),
            "kept": kept.map { Int64($0.id) },
        ]
        if let p = progress {
            j["syncing"] = ["id": p.id, "n": p.n, "total": p.total, "fraction": (p.fraction * 100).rounded() / 100]
        }
        return j
    }

    /// 菜单栏里的一行
    var menuLine: String {
        switch phase {
        case .syncing:
            if let p = progress { return "录音豆：正在同步第 \(p.n)/\(p.total) 条（\(Int(p.fraction * 100))%）" }
            return "录音豆：正在同步…"
        case .ready:
            var s = "录音豆：已连接"
            if let b = battery { s += " · 电量 \(b)%" }
            if recording { s += " · 正在录音" }
            let n = unsynced.count
            if n > 0 { s += " · \(n) 条没同步" }
            let k = kept.count
            if k > 0 { s += " · \(k) 条核对不过、留在豆子上" }
            return s
        case .connecting:
            return "录音豆：正在连接…"
        case .searching:
            if let e = lastError, e.contains("权限") { return "录音豆：没有蓝牙权限（系统设置 → 隐私与安全性 → 蓝牙）" }
            if let t = record.lastSeen {
                let f = DateFormatter()
                f.dateFormat = Calendar.current.isDateInToday(t) ? "HH:mm" : "M月d日 HH:mm"
                return "录音豆：不在附近（最后连上 \(f.string(from: t))）"
            }
            return "录音豆：还没连上"
        }
    }
}
