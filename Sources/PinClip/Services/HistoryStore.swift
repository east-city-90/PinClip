import Foundation
import Observation

/// 历史存储：SQLite 元数据 + media 目录图片文件 + SHA256 去重 + 保留策略（设计方案 §5.3/5.4）
@MainActor
@Observable
final class HistoryStore {
    /// 任意数据变化自增，SwiftUI 面板据此刷新
    public private(set) var revision = 0
    /// 历史库无法打开，已降级为内存库（本次运行数据不落盘，重启不保留）
    public private(set) var degraded = false

    /// Database 自身用串行队列保证线程安全；保留策略/图片落盘在 ioQueue 访问它。
    private nonisolated(unsafe) let db: Database
    private let ioQueue = DispatchQueue(label: "pinclip.store.io", qos: .userInitiated)
    private var settingsProvider: () -> AppSettings
    private var retentionTimer: Timer?

    init(databaseURL: URL = Paths.dbURL, settingsProvider: @escaping () -> AppSettings) {
        self.settingsProvider = settingsProvider
        var opened: Database?
        do {
            opened = try Database(url: databaseURL)
        } catch {
            // 库打不开（损坏/磁盘错误）：把旧库文件整体挪开保留现场，重建新库；
            // 仍失败则降级内存库——绝不让应用在启动时崩溃循环
            let fm = FileManager.default
            let stamp = Int(Date().timeIntervalSince1970)
            for suffix in ["", "-wal", "-shm"] {
                let f = databaseURL.path + suffix
                if fm.fileExists(atPath: f) {
                    try? fm.moveItem(atPath: f, toPath: f + ".corrupt-\(stamp)")
                }
            }
            do {
                opened = try Database(url: databaseURL)
                NSLog("PinClip: 历史库已重建（旧库备份为 .corrupt-\(stamp)）")
            } catch {
                NSLog("PinClip: 历史库重建失败 \(error)，降级为内存库")
                opened = try? Database(url: URL(fileURLWithPath: ":memory:"))
                degraded = true
            }
        }
        if let opened {
            db = opened
        } else {
            // 内存库都建不出来（进程级异常）才放弃
            fatalError("PinClip: 无法创建历史库（磁盘不可写？）")
        }
    }

    // MARK: - 写入（剪贴板监听/截图流程调用）

    nonisolated static let columns = "id, kind, text_content, media_path, thumb_path, source_app, source_name, width, height, pinned, hit_count, created_at, source_url"

    /// 文本入库；命中去重则旧条目前移 + hit_count+1。返回是否写入。
    @discardableResult
    func record(text: String, source: AppSource, sourceURL: String? = nil) -> Bool {
        let hash = ImageKit.sha256Hex(Data(text.utf8))
        if bumpIfExists(hash: hash, kind: .text) { return true }
        return insertRecord(
            sql: """
            INSERT INTO items (kind, content_hash, text_content, source_app, source_name, source_url, created_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            """,
            binds: [.text(ClipKind.text.rawValue), .text(hash), .text(text),
                    .text(source.bundleID ?? ""), .text(source.name ?? ""),
                    sourceURL.map { SQLValue.text($0) } ?? .null,
                    .double(Date().timeIntervalSince1970)]
        )
    }

    /// 图片入库（截图 kind 用 .screenshot）。原始 png/tiff 进来即可，
    /// 解码/PNG 编码/落盘/缩略图全部在 ioQueue，主线程零解码。
    func recordImage(png: Data?, tiff: Data?, source: AppSource, kind: ClipKind = .image, sourceURL: String? = nil) {
        guard kind == .image || kind == .screenshot else { return }
        guard png != nil || tiff != nil else { return }
        // 用复制发生的时间入库，而不是后台解码/落盘完成的时间：
        // 大图处理期间用户可能又复制了文本，否则图片会错误地排到文本后面。
        let createdAt = Date().timeIntervalSince1970
        ioQueue.async { [weak self] in
            guard let payload = ImageKit.canonicalImage(png: png, tiff: tiff) else {
                NSLog("PinClip: 剪贴板位图解码失败（忽略本次图片记录）")
                return
            }
            let hash = ImageKit.sha256Hex(payload.data)
            let original = Paths.mediaURL(hash: hash, ext: "png")
            do { try payload.data.write(to: original, options: .atomic) } catch {
                NSLog("PinClip: 图片写入失败 \(error)")
                return
            }
            let thumb = ImageKit.thumbnail(png: payload.data, maxDim: 320)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.bumpIfExists(hash: hash, kind: kind, createdAt: createdAt) { return }
                _ = self.insertRecord(
                    sql: """
                    INSERT INTO items (kind, content_hash, text_content, media_path, thumb_path, source_app, source_name, source_url, width, height, created_at)
                    VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
                    """,
                    binds: [
                        .text(kind.rawValue), .text(hash), .null,
                        .text(original.path),
                        thumb.map { SQLValue.text($0.path) } ?? .null,
                        .text(source.bundleID ?? ""), .text(source.name ?? ""),
                        sourceURL.map { SQLValue.text($0) } ?? .null,
                        .int(payload.width), .int(payload.height),
                        .double(createdAt),
                    ]
                )
            }
        }
    }

    /// 文件路径列表入库（files），text_content 存换行分隔路径
    @discardableResult
    func recordFiles(paths: [String], source: AppSource, sourceURL: String? = nil) -> Bool {
        guard !paths.isEmpty else { return false }
        let joined = paths.joined(separator: "\n")
        let hash = ImageKit.sha256Hex(Data(joined.utf8))
        if bumpIfExists(hash: hash, kind: .files) { return true }
        return insertRecord(
            sql: """
            INSERT INTO items (kind, content_hash, text_content, source_app, source_name, source_url, created_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            """,
            binds: [.text(ClipKind.files.rawValue), .text(hash), .text(joined),
                    .text(source.bundleID ?? ""), .text(source.name ?? ""),
                    sourceURL.map { SQLValue.text($0) } ?? .null,
                    .double(Date().timeIntervalSince1970)]
        )
    }

    // MARK: - 读取（面板）

    nonisolated func nextPage(query: String, kind: HistoryFilter, offset: Int) async -> HistoryPage {
        page(query: query, kind: kind, offset: offset)
    }

    /// 分页读取：仅首页包含全部置顶记录，每页另取未置顶 limit 条（offset 翻页）。hasMore=后面还有更早条目。
    /// 搜索匹配 text_content / 来源应用名 / 来源 URL——图片条目 text_content 为空，
    /// 只靠 text_content 会把图片全部排除（v0.1.x 的缺陷）。
    nonisolated func page(query: String, kind: HistoryFilter, limit: Int = 200, offset: Int = 0) -> HistoryPage {
        var conditions: [String] = []
        var binds: [SQLValue] = []
        if kind == .image {
            // 「图片」不仅包含剪贴板位图/截图，也包含访达里复制的单张图片文件。
            // 单张图片文件的 text_content 只有一个路径（不含换行），按扩展名判断即可；
            // 多文件条目仍留在「文件」分类，避免误判。
            let extConditions = ImageFileTypes.extensions
                .map { "lower(text_content) LIKE '%.\($0)'" }
                .joined(separator: " OR ")
            conditions.append("(kind IN (?, ?) OR (kind = ? AND instr(text_content, char(10)) = 0 AND (\(extConditions))))")
            binds.append(contentsOf: [
                .text(ClipKind.image.rawValue),
                .text(ClipKind.screenshot.rawValue),
                .text(ClipKind.files.rawValue),
            ])
        } else if kind == .files {
            // 与图片筛选互斥：单张图片文件归「图片」，多文件条目（即使含图片）仍归「文件」
            let extConditions = ImageFileTypes.extensions
                .map { "lower(text_content) LIKE '%.\($0)'" }
                .joined(separator: " OR ")
            conditions.append("(kind = ? AND (instr(text_content, char(10)) > 0 OR NOT (\(extConditions))))")
            binds.append(.text(ClipKind.files.rawValue))
        } else if kind != .all {
            let placeholders = kind.sqlKinds.map { _ in "?" }.joined(separator: ",")
            conditions.append("kind IN (\(placeholders))")
            binds.append(contentsOf: kind.sqlKinds.map { SQLValue.text($0) })
        }
        if !query.isEmpty {
            let escaped = query
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let like = "%\(escaped)%"
            // 三个字段共用同一个搜索词；这里必须用三个未编号 ?，
            // 不能与前面的 kind 占位符混用 ?1（SQLite 会把 ?1 指向第一个 kind 参数）。
            conditions.append("(text_content LIKE ? ESCAPE '\\' OR source_name LIKE ? ESCAPE '\\' OR source_url LIKE ? ESCAPE '\\')")
            binds.append(contentsOf: [.text(like), .text(like), .text(like)])
        }
        func selectSQL(pinnedFlag: Int, withPaging: Bool) -> (String, [SQLValue]) {
            var all = conditions
            all.append("pinned=\(pinnedFlag)")
            var sql = "SELECT \(Self.columns) FROM items WHERE \(all.joined(separator: " AND ")) ORDER BY created_at DESC, id DESC"
            var b = binds
            if withPaging {
                sql += " LIMIT ? OFFSET ?"
                b.append(.int(limit))
                b.append(.int(offset))
            }
            return (sql, b)
        }

        var pinned: [ClipItem] = []
        var items: [ClipItem] = []
        var hasMore = false
        do {
            if offset == 0 {
                let (pinnedSQL, pinnedBinds) = selectSQL(pinnedFlag: 1, withPaging: false)
                try db.query(pinnedSQL, binds: pinnedBinds) { r in
                    pinned.append(Self.item(from: r))
                }
            }
            let (itemSQL, itemBinds) = selectSQL(pinnedFlag: 0, withPaging: true)
            try db.query(itemSQL, binds: itemBinds) { r in
                items.append(Self.item(from: r))
            }
            hasMore = items.count == limit
        } catch {
            NSLog("PinClip: 查询失败 \(error)")
        }
        return HistoryPage(pinned: pinned, items: items, hasMore: hasMore)
    }

    private nonisolated static func item(from r: RowReader) -> ClipItem {
        let text = r.optionalText(2)
        return ClipItem(
            id: Int64(r.int(0)),
            kind: ClipKind(rawValue: r.text(1) ?? "text") ?? .text,
            textContent: text,
            mediaPath: r.optionalText(3),
            thumbPath: r.optionalText(4),
            sourceApp: r.optionalText(5),
            sourceName: r.optionalText(6),
            sourceURL: r.optionalText(12),
            width: r.optionalInt(7),
            height: r.optionalInt(8),
            pinned: r.int(9) == 1,
            hitCount: r.int(10),
            createdAt: Date(timeIntervalSince1970: r.double(11)),
            charCount: text.flatMap { $0.utf8.count <= 4096 ? $0.count : nil }
        )
    }

    // MARK: - 面板操作

    func togglePin(id: Int64) -> Bool {
        let current = latestPinnedState(id: id)
        try? db.run("UPDATE items SET pinned=?1 WHERE id=?2", binds: [.int(current ? 0 : 1), .int(Int(id))])
        changed()
        return !current
    }

    func delete(id: Int64) {
        // 先取出媒体文件路径再删行删文件
        var paths: [String] = []
        try? db.query("SELECT media_path, thumb_path FROM items WHERE id=?1", binds: [.int(Int(id))]) { r in
            if let p = r.optionalText(0) { paths.append(p) }
            if let p = r.optionalText(1) { paths.append(p) }
        }
        try? db.run("DELETE FROM items WHERE id=?1", binds: [.int(Int(id))])
        for p in paths { try? FileManager.default.removeItem(atPath: p) }
        changed()
    }

    func clearAll(imagesOnly: Bool) {
        var paths: [String] = []
        try? db.query("SELECT media_path, thumb_path FROM items") { r in
            if let p = r.optionalText(0) { paths.append(p) }
            if let p = r.optionalText(1) { paths.append(p) }
        }
        if imagesOnly {
            try? db.run("DELETE FROM items WHERE kind IN (?1, ?2)", binds: [.text(ClipKind.image.rawValue), .text(ClipKind.screenshot.rawValue)])
        } else {
            try? db.run("DELETE FROM items", binds: [])
        }
        sweepOrphanMedia() // imagesOnly 时文本项媒体本就为空；全清则目录可整体清空
        if imagesOnly {
            for p in paths { try? FileManager.default.removeItem(atPath: p) }
        }
        changed()
    }

    /// 条目被使用（回填/贴图）：移动到顶部 + hit_count+1
    func bump(id: Int64) {
        try? db.run("UPDATE items SET created_at=?1, hit_count=hit_count+1 WHERE id=?2", binds: [
            .double(Date().timeIntervalSince1970), .int(Int(id)),
        ])
        changed()
    }

    func latestImageItem() -> ClipItem? {
        var result: ClipItem?
        try? db.query("SELECT \(Self.columns) FROM items WHERE kind IN (?1,?2) ORDER BY created_at DESC LIMIT 1", binds: [.text(ClipKind.image.rawValue), .text(ClipKind.screenshot.rawValue)]) { r in
            result = Self.item(from: r)
        }
        return result
    }

    func latestTextItem() -> ClipItem? {
        var result: ClipItem?
        try? db.query("SELECT \(Self.columns) FROM items WHERE kind=?1 ORDER BY created_at DESC LIMIT 1", binds: [.text(ClipKind.text.rawValue)]) { r in
            result = Self.item(from: r)
        }
        return result
    }

    // MARK: - 保留策略

    /// 启动后立即执行，之后每 6 小时一次：文本上限 / 图片超期 / 孤儿媒体清理
    func startRetentionLoop(settingsProvider: @escaping () -> AppSettings) {
        runRetention()
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.runRetention() }
        }
    }

    func runRetention() {
        let settings = settingsProvider()
        ioQueue.async { [weak self] in
            guard let self else { return }
            // 文本/文件条数上限（置顶除外）
            let surplus = self.db.scalarInt("""
                SELECT COUNT(*) FROM items
                WHERE pinned=0 AND kind IN (?1, ?2) AND id NOT IN (
                    SELECT id FROM items WHERE pinned=0 AND kind IN (?1, ?2) ORDER BY created_at DESC LIMIT ?3
                )
                """, binds: [.text(ClipKind.text.rawValue), .text(ClipKind.files.rawValue), .int(settings.textLimit)]) ?? 0
            if surplus > 0 {
                try? self.db.run("""
                    DELETE FROM items WHERE pinned=0 AND kind IN (?1, ?2) AND id NOT IN (
                        SELECT id FROM items WHERE pinned=0 AND kind IN (?1, ?2) ORDER BY created_at DESC LIMIT ?3
                    )
                    """, binds: [.text(ClipKind.text.rawValue), .text(ClipKind.files.rawValue), .int(settings.textLimit)])
            }
            // 图片超期
            let cutoff = Date().addingTimeInterval(-Double(settings.imageDays) * 86400).timeIntervalSince1970
            var expiredPaths: [String] = []
            try? self.db.query("SELECT media_path, thumb_path FROM items WHERE pinned=0 AND kind IN (?1,?2) AND created_at < ?3", binds: [.text(ClipKind.image.rawValue), .text(ClipKind.screenshot.rawValue), .double(cutoff)]) { r in
                if let p = r.optionalText(0) { expiredPaths.append(p) }
                if let p = r.optionalText(1) { expiredPaths.append(p) }
            }
            try? self.db.run("DELETE FROM items WHERE pinned=0 AND kind IN (?1,?2) AND created_at < ?3", binds: [.text(ClipKind.image.rawValue), .text(ClipKind.screenshot.rawValue), .double(cutoff)])

            // 孤儿媒体清理：收集 DB 引用，比对文件系统
            var referenced = Set<String>()
            try? self.db.query("SELECT media_path, thumb_path FROM items") { r in
                if let p = r.optionalText(0) { referenced.insert(p) }
                if let p = r.optionalText(1) { referenced.insert(p) }
            }
            let fm = FileManager.default
            if let dirs = try? fm.contentsOfDirectory(at: Paths.mediaDir, includingPropertiesForKeys: nil) {
                for dir in dirs {
                    let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                    for f in files where !referenced.contains(f.path) {
                        try? fm.removeItem(at: f)
                    }
                    if (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?.isEmpty == true {
                        try? fm.removeItem(at: dir)
                    }
                }
            }
            for p in expiredPaths { try? fm.removeItem(atPath: p) }

            DispatchQueue.main.async { [weak self] in
                if surplus > 0 || !expiredPaths.isEmpty { self?.changed() }
            }
        }
    }

    // MARK: - 私有

    private func insertRecord(sql: String, binds: [SQLValue]) -> Bool {
        do {
            try db.run(sql, binds: binds)
            changed()
            return true
        } catch {
            NSLog("PinClip: 写入失败 \(error)")
            return false
        }
    }

    private func bumpIfExists(hash: String, kind: ClipKind, createdAt: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        // 必须连同 kind 查询：文本和文件路径可能产生相同 SHA-256，
        // 只按 hash 会把「复制路径文本」和「复制该文件」误判成同一条。
        let existing = db.scalarInt("SELECT id FROM items WHERE content_hash=?1 AND kind=?2", binds: [
            .text(hash), .text(kind.rawValue),
        ])
        guard let id = existing else { return false }
        try? db.run("UPDATE items SET created_at=?1, hit_count=hit_count+1 WHERE id=?2", binds: [
            .double(createdAt), .int(id),
        ])
        changed()
        return true
    }

    private func latestPinnedState(id: Int64) -> Bool {
        var pinned = false
        try? db.query("SELECT pinned FROM items WHERE id=?1", binds: [.int(Int(id))]) { r in
            pinned = r.int(0) == 1
        }
        return pinned
    }

    /// 清空历史时整体重建 media 目录
    private func sweepOrphanMedia() {
        let fm = FileManager.default
        try? fm.removeItem(at: Paths.mediaDir)
        try? fm.createDirectory(at: Paths.mediaDir, withIntermediateDirectories: true)
    }

    private func changed() {
        revision += 1
        NotificationCenter.default.post(name: .pinclipHistoryChanged, object: nil)
    }
}
