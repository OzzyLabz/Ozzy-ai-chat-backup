import CryptoKit
import Foundation

// Сохранение: обходит все источники, пишет Markdown, ведёт журнал и делает копию архива.

struct RunResult {
    var status: AppStatus
    var message: String
}

final class Exporter {
    let config: AppConfig
    let trigger: Trigger
    private var state = ArchiveState.load()
    private let fm = FileManager.default
    private var created = 0
    private var updated = 0
    private var restored = 0     // переписок, в которые вернулся пропущенный раньше текст

    // Источники, файлы которых нужно пересобрать целиком (например, после улучшения фильтра служебных вставок).
    var rebuild: Set<String> = []

    init(config: AppConfig, trigger: Trigger) {
        self.config = config
        self.trigger = trigger
    }

    private var archive: URL { config.archiveURL }

    // Блокировка, чтобы ручное и автоматическое сохранение не шли одновременно.
    private static func lock() -> Int32? {
        Paths.ensureSupport()
        let fd = open(Paths.lock.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
        return fd
    }

    static func scan(_ kind: SourceKind, _ config: AppConfig) -> SourceScan {
        switch kind {
        case .claude: return ClaudeScan.scan(config)
        case .codex: return CodexScan.scan(config)
        case .dsh: return DSHScan.scan(config)
        case .hermes: return HermesScan.scan(config)
        case .vscode: return VSCodeScan.scan(config)
        case .claudeai, .chatgpt: return WebScan.scan(kind, config)
        }
    }

    func run() -> RunResult {
        guard let fd = Exporter.lock() else {
            return RunResult(status: AppStatus.load(), message: "Сохранение уже идёт")
        }
        defer { flock(fd, LOCK_UN); close(fd) }

        var status = AppStatus.load()
        do {
            try fm.createDirectory(at: archive, withIntermediateDirectories: true)
            let probe = archive.appendingPathComponent(".backup-ai-probe")
            try Data().write(to: probe)
            try? fm.removeItem(at: probe)
        } catch {
            return finish(status: &status, sources: [], level: .err,
                          parts: [RunPart(label: nil, msgs: [Msg("Нет доступа к папке архива: %@", [Fmt.shortPath(archive.path)])])])
        }
        if state.archivePath != archive.path {
            state = ArchiveState(sessions: [:], archivePath: archive.path)
        }
        restoreFromArchive()

        var sources: [SourceStatus] = []
        for kind in SourceKind.allCases where config.enabled(kind) {
            sources.append(export(kind))
            state.save()   // сохраняем по ходу: если что-то упадёт, сделанное не придётся повторять
        }
        for folder in config.mdFolders { sources.append(exportMD(folder)) }
        state.reader = SessionRecord.reader
        state.save()
        if let problem = mirror() {
            var st = SourceStatus(name: "Копия архива", kind: "mirror", path: config.mirrorPath, found: true, level: .warn, formatOK: true)
            st.set([problem])
            sources.append(st)
        }

        let levels = sources.map(\.level)
        let level: Level = levels.contains(.err) ? .err : (levels.contains(.warn) ? .warn : (levels.contains(.ok) ? .ok : .none))
        var parts = [RunPart(label: nil, msgs: [created == 0 && updated == 0 ? Msg("без изменений") : Msg("%@ новых, %@ обновлено", ["\(created)", "\(updated)"])])]
        if restored > 0 { parts[0].msgs.append(Msg("возвращён пропущенный текст, переписок: %@", ["\(restored)"])) }
        for s in sources where s.level == .warn || s.level == .err {
            parts.append(RunPart(label: s.name, msgs: s.msgs ?? [Msg(s.note)]))
        }
        return finish(status: &status, sources: sources, level: level, parts: parts)
    }

    private func finish(status: inout AppStatus, sources: [SourceStatus], level: Level, parts: [RunPart]) -> RunResult {
        let now = Date()
        let summary = parts.map(\.ru).joined(separator: " · ")
        status.lastRun = now
        status.lastTrigger = trigger
        status.level = level
        if !sources.isEmpty { status.sources = sources }
        status.history.insert(RunRecord(date: now, trigger: trigger, level: level, summary: summary, parts: parts), at: 0)
        if status.history.count > 60 { status.history = Array(status.history.prefix(60)) }
        status.save()
        appendJournal("\(Fmt.full.string(from: now)) · \(tr(trigger.title)) · \(level.mark) " + parts.map(\.text).joined(separator: " · "))
        return RunResult(status: status, message: summary)
    }

    private func appendJournal(_ line: String) {
        let url = archive.appendingPathComponent(AW.journalFile)
        if !fm.fileExists(atPath: url.path) {
            try? "# \(AW.w("Журнал сохранений"))\n\n\(AW.w("Записи программы «Бэкап ИИ». Новые — внизу."))\n\n".write(to: url, atomically: true, encoding: .utf8)
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        h.seekToEndOfFile()
        h.write(Data("- \(line)\n".utf8))
        try? h.close()
    }

    // Если запись о сохранённом потерялась (файл состояния удалён, архив перенесли или папку выбрали заново),
    // восстанавливаем соответствие по самому архиву — по номеру сессии в начале файла.
    // Без этого программа завела бы вторые копии всех разговоров: «Название (2).md».
    private func restoreFromArchive() {
        let known = Set(state.sessions.values.map(\.file))
        let srcKey = AW.w("источник") + ": ", idKey = AW.w("сессия") + ": "
        let root = archive.resolvingSymlinksInPath()
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        var added = 0
        for case let u as URL in e where u.pathExtension.lowercased() == "md" {
            let rel = relative(u, to: root)
            if known.contains(rel) { continue }
            guard let text = try? String(contentsOf: u, encoding: .utf8) else { continue }
            var source: String?, id: String?
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                if line.hasPrefix(srcKey) { source = String(line.dropFirst(srcKey.count)).trimmingCharacters(in: .whitespaces) }
                else if line.hasPrefix(idKey) { id = String(line.dropFirst(idKey.count)).trimmingCharacters(in: .whitespaces) }
                if source != nil && id != nil { break }
            }
            guard let source, let id, !id.isEmpty,
                  let kind = SourceKind.allCases.first(where: { $0.title == source }) else { continue }
            let key = kind.rawValue + ":" + id
            if state.sessions[key] != nil { continue }
            // Отпечатка нет: исходник будет прочитан заново, и в файл допишется только то, чего в нём нет.
            state.sessions[key] = SessionRecord(file: rel, written: 0, sourceSize: -1, sourceModified: 0)
            added += 1
        }
        if added > 0 { state.save() }
    }

    private func unchanged(_ key: String, size: Int64, mod: Double) -> Bool {
        guard let r = state.sessions[key], r.sourceSize == size, r.sourceModified == mod else { return false }
        return fm.fileExists(atPath: archive.appendingPathComponent(r.file).path)
    }

    // MARK: Один источник

    private func export(_ kind: SourceKind) -> SourceStatus {
        let scan = Exporter.scan(kind, config)
        var st = SourceStatus(name: kind.title, kind: kind.rawValue, path: config.path(kind), found: scan.found)
        guard scan.found else {
            st.set([Msg(kind.isWebExport ? "экспорт ещё не импортирован" : "не найден на этом Mac")])
            return st
        }
        var problems = scan.problems
        var readable = 0
        var empty = 0
        var fallback = 0
        var versions = Set<String>()
        let rebuilding = rebuild.contains(kind.rawValue)
        for var ref in scan.refs {
            if rebuilding { ref.rewrite = true }
            else if unchanged(ref.key, size: ref.size, mod: ref.mod), ref.rewrite || state.sessions[ref.key]?.checked == true { readable += 1; continue }
            // Непрочитанное не записывается в состояние — при следующем сохранении программа попробует снова.
            guard let s = ref.load() else { problems.append(Msg("не прочитано: %@", [ref.label])); continue }
            // Служебная ветка подагента — не разговор с человеком, в архив не идёт и ошибкой не считается.
            if s.helper { empty += 1; continue }
            if s.turns.isEmpty {
                // Пустая сессия (открыли и ничего не написали) — не ошибка.
                if s.messageLines > 0 { problems.append(Msg("не извлечён текст: %@", [ref.label])) } else { empty += 1 }
                continue
            }
            readable += 1
            if s.fallback { fallback += 1; if let v = s.version { versions.insert(v) } }
            if s.badLines > 0 && !s.fallback { problems.append(Msg("%@ нечитаемых строк: %@", ["\(s.badLines)", ref.label])) }
            if let problem = write(s, kind: kind, ref: ref) { problems.append(problem) }
        }
        if fallback > 0 {
            problems.append(versions.isEmpty ? Msg("%@ сохранено упрощённым способом — формат изменился", ["\(fallback)"])
                : Msg("%@ сохранено упрощённым способом — формат изменился (версия %@)", ["\(fallback)", versions.sorted().joined(separator: ", ")]))
        }
        return summarize(&st, prefix: kind.rawValue + ":", files: scan.refs.count - empty, readable: readable, problems: problems)
    }

    private func summarize(_ st: inout SourceStatus, prefix: String, files: Int, readable: Int, problems: [Msg]) -> SourceStatus {
        let today = "/" + Fmt.day.string(from: Date()) + "/"
        let mine = state.sessions.filter { $0.key.hasPrefix(prefix) }
        st.sessions = mine.count
        st.newToday = mine.values.filter { $0.file.contains(today) }.count
        if files == 0 && problems.isEmpty {
            st.level = .none
            st.set([Msg("переписок пока нет")])
        } else if files > 0 && readable == 0 {
            st.level = .err
            st.formatOK = false
            st.set([Msg("формат не понятен — текст не найден ни в одной сессии")])
        } else if !problems.isEmpty {
            st.level = .warn
            st.formatOK = !problems.contains { $0.k.hasPrefix("не извлечён") || $0.k.contains("упрощённым") || $0.k.contains("формат") }
            st.set(problems)
        } else {
            st.level = .ok
            st.set([Msg("формат понятен")])
        }
        return st
    }

    // MARK: Запись Markdown

    // Возвращает описание беды, если текст не записался или после записи не сошёлся с исходником.
    // Такой разговор не отмечается сохранённым — программа пробует снова при каждом сохранении.
    private func write(_ s: ParsedSession, kind: SourceKind, ref: SessionRef) -> Msg? {
        // Сессия ещё идёт (менялась последние 2 минуты) — последнюю реплику допишем в следующий раз.
        let active = !ref.rewrite && Date().timeIntervalSince1970 - ref.mod < 120
        let complete = active ? max(0, s.turns.count - 1) : s.turns.count
        let start = s.start ?? s.turns.first?.date ?? Date(timeIntervalSince1970: ref.mod)
        let day = Fmt.day.string(from: start)
        let pieces = ArchiveText.pieces(s.turns.prefix(complete)) { self.header($0, kind: kind, day: day) }
        var rec = SessionRecord(file: "", written: complete, sourceSize: active ? -1 : ref.size, sourceModified: ref.mod,
                                parts: pieces.count, digest: ArchiveText.digest(pieces[...]), reader: SessionRecord.reader)

        if let r = state.sessions[ref.key], fm.fileExists(atPath: archive.appendingPathComponent(r.file).path) {
            let url = archive.appendingPathComponent(r.file)
            rec.file = r.file
            if ref.rewrite {
                // Экспорт с сайта содержит весь разговор целиком — пересобираем файл, ничего не теряя.
                do {
                    try document(s, kind: kind, title: title(s), start: start, day: day, count: complete)
                        .write(to: url, atomically: true, encoding: .utf8)
                } catch { return Msg("не записано в архив: %@", [r.file]) }
                updated += 1
            } else {
                switch ArchiveText.update(url, pieces, known: r.reader == SessionRecord.reader ? r.parts : nil, digest: r.digest) {
                case .same: break
                case .appended: updated += 1
                case .merged(let gap):
                    updated += 1
                    // Исходник с прошлого раза не менялся, а текста не хватало — значит, это пропуск, а не продолжение разговора.
                    if gap || unchanged(ref.key, size: ref.size, mod: ref.mod) { restored += 1 }
                case .failed: return Msg("не записано в архив: %@", [r.file])
                }
            }
            state.sessions[ref.key] = rec
            return nil
        }

        let name = title(s)
        let folder = "\(kind.title)/\(day)"
        try? fm.createDirectory(at: archive.appendingPathComponent(folder), withIntermediateDirectories: true)
        let used = Set(state.sessions.values.map(\.file))
        var rel = "\(folder)/\(Fmt.fileName(name)).md"
        var n = 2
        while used.contains(rel) || fm.fileExists(atPath: archive.appendingPathComponent(rel).path) {
            rel = "\(folder)/\(Fmt.fileName(name)) (\(n)).md"
            n += 1
        }
        do {
            try document(s, kind: kind, title: name, start: start, day: day, count: complete)
                .write(to: archive.appendingPathComponent(rel), atomically: true, encoding: .utf8)
        } catch { return Msg("не записано в архив: %@", [rel]) }
        created += 1
        rec.file = rel
        state.sessions[ref.key] = rec
        return nil
    }

    private func title(_ s: ParsedSession) -> String {
        s.title.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespacesAndNewlines)) }.flatMap { $0.isEmpty ? nil : $0 }
            ?? s.turns.first(where: { $0.role == .user }).map { String($0.text.prefix(60)) } ?? AW.w("Без названия")
    }

    private func document(_ s: ParsedSession, kind: SourceKind, title: String, start: Date, day: String, count: Int) -> String {
        var md = """
        ---
        \(AW.w("источник")): \(kind.title)
        \(AW.w("дата")): \(day)
        \(AW.w("время")): \(Fmt.time.string(from: start))
        \(AW.w("проект")): "\(Fmt.shortPath(s.cwd))"
        \(AW.w("сессия")): \(s.id)
        ---

        # \(title.replacingOccurrences(of: "\n", with: " "))


        """
        md += s.turns.prefix(count).map { render($0, kind: kind, day: day) }.joined()
        return md
    }

    private func header(_ t: Turn, kind: SourceKind, day: String) -> String {
        let who = t.role == .user ? config.userName : kind.speaker
        var when = ""
        if let d = t.date {
            when = " · " + (Fmt.day.string(from: d) == day ? Fmt.time.string(from: d) : Fmt.dayTime.string(from: d))
        }
        return "### \(who)\(when)"
    }

    private func render(_ t: Turn, kind: SourceKind, day: String) -> String {
        var out = header(t, kind: kind, day: day) + "\n\n\(t.text)\n\n"
        for alt in t.alts {
            let quoted = alt.replacingOccurrences(of: WebScan.userMark, with: config.userName).split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
            out += "> **\(AW.w("↳ другой вариант"))**\n>\n\(quoted)\n\n"
        }
        return out
    }

    // MARK: Папки с экспортами .md (Cursor, Windsurf и любые другие программы)

    private func exportMD(_ folder: MDFolder) -> SourceStatus {
        var st = SourceStatus(name: folder.name, kind: "md", path: folder.path, found: dirExists(folder.path))
        guard st.found == true else {
            st.level = .warn
            st.set([Msg("папка не найдена (диск не подключён?)")])
            return st
        }
        let root = URL(fileURLWithPath: folder.path).resolvingSymlinksInPath()
        let prefix = "md:\(folder.path):"
        var problems: [Msg] = []
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let f as URL in e where ["md", "markdown", "txt"].contains(f.pathExtension.lowercased()) {
                let rel = relative(f, to: root)
                let (size, mod) = fileStamp(f)
                guard size < 20_000_000 else { problems.append(Msg("слишком большой файл: %@", [rel])); continue }
                let key = prefix + rel
                if unchanged(key, size: size, mod: mod) { continue }
                let target = "\(Fmt.fileName(folder.name))/\(rel)"
                let dest = archive.appendingPathComponent(target)
                try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                do {
                    let existed = fm.fileExists(atPath: dest.path)
                    if existed { try fm.removeItem(at: dest) }
                    try fm.copyItem(at: f, to: dest)
                    if existed { updated += 1 } else { created += 1 }
                    state.sessions[key] = SessionRecord(file: target, written: 0, sourceSize: size, sourceModified: mod)
                } catch {
                    problems.append(Msg("не скопирован: %@", [rel]))
                }
            }
        }
        st.sessions = state.sessions.keys.filter { $0.hasPrefix(prefix) }.count
        st.level = problems.isEmpty ? (st.sessions > 0 ? .ok : .none) : .warn
        st.set(problems.isEmpty ? [Msg(st.sessions > 0 ? "файлы скопированы" : "в папке пока нет .md")] : problems)
        return st
    }

    // Путь файла относительно папки. Пути сравниваем после раскрытия ссылок (/tmp → /private/tmp).
    private func relative(_ f: URL, to root: URL) -> String {
        let full = f.resolvingSymlinksInPath().path
        let base = root.resolvingSymlinksInPath().path
        return String(full.hasPrefix(base) ? full.dropFirst(base.count) : Substring(f.lastPathComponent))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // MARK: Копия архива во вторую папку (внешний диск, облако). Только добавляет и обновляет, ничего не удаляет.

    private func mirror() -> Msg? {
        guard let path = config.mirrorPath, !path.isEmpty else { return nil }
        let dest = URL(fileURLWithPath: path, isDirectory: true)
        guard dirExists(dest.path) || dirExists(dest.deletingLastPathComponent().path) else {
            return Msg("папка для копии недоступна: %@ — диск не подключён?", [Fmt.shortPath(path)])
        }
        do { try fm.createDirectory(at: dest, withIntermediateDirectories: true) } catch { return Msg("нет доступа к папке копии") }
        var failed = 0
        let source = archive.resolvingSymlinksInPath()
        if let e = fm.enumerator(at: source, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let f as URL in e where ["md", "markdown", "txt"].contains(f.pathExtension.lowercased()) {
                let rel = relative(f, to: source)
                let target = dest.appendingPathComponent(rel)
                let (size, mod) = fileStamp(f)
                let (tsize, tmod) = fileStamp(target)
                if fm.fileExists(atPath: target.path) && tsize == size && tmod >= mod { continue }
                do {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                    try fm.copyItem(at: f, to: target)
                } catch { failed += 1 }
            }
        }
        return failed > 0 ? Msg("%@ файлов не скопировано в копию архива", ["\(failed)"]) : nil
    }

    // MARK: Проверка формата без записи

    static func checkFormat(_ config: AppConfig) -> String {
        var lines: [String] = []
        let state = ArchiveState.load()
        let sameArchive = state.archivePath == config.archiveURL.path
        for kind in SourceKind.allCases where config.enabled(kind) {
            let scan = scan(kind, config)
            guard scan.found else {
                lines.append("\(kind.title): \(kind.isWebExport ? "экспорт не импортирован" : "не найден на этом Mac")")
                continue
            }
            var ok = 0, simple = 0, failed = 0, empty = 0
            var full = 0, waiting = 0
            var gaps: [String] = []
            for ref in scan.refs {
                guard let s = autoreleasepool(invoking: { ref.load() }) else { failed += 1; continue }
                if s.helper { empty += 1; continue }
                if s.turns.isEmpty { if s.messageLines > 0 { failed += 1 } else { empty += 1 }; continue }
                if s.fallback { simple += 1 } else { ok += 1 }
                // Сверка с архивом: есть ли в файле весь текст исходника. Изменившиеся после сохранения ждут следующего.
                guard sameArchive, let r = state.sessions[ref.key], r.sourceSize == ref.size, r.sourceModified == ref.mod, ref.rewrite || r.checked,
                      let data = try? Data(contentsOf: config.archiveURL.appendingPathComponent(r.file)) else { waiting += 1; continue }
                if ArchiveText.merge(data, ArchiveText.pieces(s.turns[...]) { _ in "###" }).missed.isEmpty { full += 1 } else { gaps.append(r.file) }
            }
            let total = scan.refs.count - empty
            var line = "\(kind.title): прочитано \(ok + simple) из \(total)"
            if total == 0 { line = "\(kind.title): переписок пока нет" }
            else if ok + simple == 0 { line += " ❌ формат не понятен" }
            else if simple > 0 || failed > 0 { line += " ⚠️" + (simple > 0 ? " упрощённым способом: \(simple)" : "") + (failed > 0 ? " не прочитано: \(failed)" : "") }
            else { line += " ✅" }
            for p in scan.problems { line += "\n   ⚠️ \(p.text)" }
            if full + gaps.count > 0 {
                line += "\n   в архиве весь текст: \(full) из \(full + gaps.count) " + (gaps.isEmpty ? "✅" : "⚠️")
                for g in gaps.prefix(5) { line += "\n   ⚠️ не весь текст: \(g)" }
            }
            if waiting > 0 { line += "\n   ждут следующего сохранения: \(waiting)" }
            lines.append(line)
        }
        lines.append("Распаковщик zstd: " + (Zstd.path() == nil ? "не найден ⚠️" : "есть ✅"))
        return lines.joined(separator: "\n")
    }
}

// MARK: - Сверка файла архива с исходником
//
// Файл архива — шапка, заголовок и реплики «### Кто · время», внутри реплики сообщения разделены пустой строкой.
// Программа ничего из файла не убирает: находит в нём каждое сообщение исходника и вставляет на своё место те, которых нет.
enum ArchiveText {
    struct Piece {
        var text: [UInt8]
        var header: [UInt8]     // «### Кто · время»
        var first: Bool         // с этого сообщения начинается реплика
        var user: Bool
    }

    enum Outcome { case same, appended, merged(gap: Bool), failed }

    struct Merged {
        var data: Data
        var changed = false
        var missed: [Int] = []       // номера сообщений, которых не хватало
        var gap = false              // не хватало в середине: после пропуска в файле есть более позднее сообщение
    }

    static func pieces(_ turns: ArraySlice<Turn>, header: (Turn) -> String) -> [Piece] {
        turns.flatMap { t -> [Piece] in
            let head = [UInt8](header(t).utf8)
            return t.parts.enumerated().map { Piece(text: [UInt8]($1.utf8), header: head, first: $0 == 0, user: t.role == .user) }
        }
    }

    static func digest(_ pieces: ArraySlice<Piece>) -> String {
        var h = SHA256()
        for p in pieces { h.update(data: [p.user ? 1 : 2]); h.update(data: p.text); h.update(data: [0]) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // known и digest — сколько сообщений уже записано и их отпечаток. Совпали с исходником — дописываем только новое в конец,
    // и то, что человек сам убрал из файла, не возвращается. Не совпали или их нет — сверяем файл целиком.
    static func update(_ url: URL, _ pieces: [Piece], known: Int?, digest: String?) -> Outcome {
        if let n = known, let digest, n <= pieces.count, ArchiveText.digest(pieces[..<n]) == digest {
            if n == pieces.count { return .same }
            guard let tail = tailOf(url) else { return .failed }
            var chunk = [UInt8](String(repeating: "\n", count: max(0, 2 - tail)).utf8)
            for p in pieces[n...] { chunk += (p.first ? p.header + [10, 10] : []) + p.text + [10, 10] }
            return append(Data(chunk), to: url) ? .appended : .failed
        }
        guard let old = try? Data(contentsOf: url) else { return .failed }
        var m = merge(old, pieces)
        guard m.changed else { return .same }
        // Записываем, только если после вставки сошлось всё. Не сошлось (похожие короткие сообщения сбили поиск) —
        // вставляем без догадок о выросших сообщениях, пока в файле не окажется каждое.
        if !merge(m.data, pieces).missed.isEmpty {
            let gap = m.gap
            m = Merged(data: old)
            for _ in 0..<5 {
                m = merge(m.data, pieces, growing: false)
                if m.missed.isEmpty { break }
            }
            guard m.missed.isEmpty || merge(m.data, pieces, growing: false).missed.isEmpty else { return .failed }
            m.gap = gap
        }
        let created = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate]
        do { try m.data.write(to: url, options: .atomic) } catch { return .failed }
        if let created { try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path) }
        guard (try? Data(contentsOf: url)) == m.data else { return .failed }
        return .merged(gap: m.gap)
    }

    // Сколько переводов строки стоит в самом конце файла (0, 1 или 2).
    private static func tailOf(_ url: URL) -> Int? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return nil }
        try? h.seek(toOffset: size > 2 ? size - 2 : 0)
        guard let end = try? h.readToEnd() ?? Data() else { return nil }
        return end.reversed().prefix { $0 == 10 }.count
    }

    private static func append(_ chunk: Data, to url: URL) -> Bool {
        guard let h = try? FileHandle(forUpdating: url) else { return false }
        defer { try? h.close() }
        do {
            let size = try h.seekToEnd()
            do { try h.write(contentsOf: chunk) } catch { try? h.truncate(atOffset: size); return false }
            try h.synchronize()
            try h.seek(toOffset: size)
            return try h.readToEnd() == chunk
        } catch { return false }
    }

    // MARK: Поиск и вставка

    // Места в тексте, где может начинаться сообщение: после пустой строки. Ключ — первая строка сообщения.
    private struct Index {
        let bytes: [UInt8]
        private var starts: [ArraySlice<UInt8>: [Int]] = [:]

        init(_ bytes: [UInt8], from: Int) {
            self.bytes = bytes
            var line = from
            var blank = true
            while line < bytes.count {
                let end = bytes[line...].firstIndex(of: 10) ?? bytes.count
                if end > line {
                    if blank { starts[bytes[line..<end], default: []].append(line) }
                    blank = false
                } else { blank = true }
                line = end + 1
            }
        }

        func places(_ p: [UInt8], from: Int = 0, to: Int? = nil) -> [Int] {
            let limit = to ?? bytes.count
            guard let list = starts[p[..<(p.firstIndex(of: 10) ?? p.count)]] else { return [] }
            return list.filter { at in
                let end = at + p.count
                guard at >= from, end <= limit, bytes[at..<end].elementsEqual(p) else { return false }
                return end == bytes.count || (bytes[end] == 10 && (end + 1 == bytes.count || bytes[end + 1] == 10))
            }
        }
    }

    // Абзацы без знаков и пробелов: по ним узнаём сообщение, если прежняя версия записала его чуть иначе.
    private static func paragraphs(_ bytes: [UInt8]) -> [String: Int] {
        var out: [String: Int] = [:]
        for p in String(decoding: bytes, as: UTF8.self).components(separatedBy: "\n\n") {
            let n = String(String.UnicodeScalarView(p.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
            if !n.isEmpty { out[n, default: 0] += 1 }
        }
        return out
    }

    private static func bodyStart(_ b: [UInt8]) -> Int {
        var line = 0, fences = 0
        while line < b.count {
            let end = b[line...].firstIndex(of: 10) ?? b.count
            let text = b[line..<end]
            if text.elementsEqual([45, 45, 45]) { fences += 1 }
            else if fences != 1 {
                if text.starts(with: [35, 32]) { return min(end + 1, b.count) }   // «# Название»
                if text.starts(with: [35, 35, 35, 32]) { return line }            // названия нет — сразу реплики
            }
            line = end + 1
        }
        return b.count
    }

    static func merge(_ old: Data, _ pieces: [Piece], growing: Bool = true) -> Merged {
        let b = [UInt8](old)
        var out = Merged(data: old)
        guard !pieces.isEmpty else { return out }
        let start = bodyStart(b)
        let file = Index(b, from: start)
        var full: [UInt8] = []
        for p in pieces { full += (p.first ? p.header + [10, 10] : []) + p.text + [10, 10] }
        let whole = Index(full, from: 0)
        var next: [Int] = []         // где в файле стоит ближайшая следующая опора
        // Начало выросшего сообщения — только то, что само по себе не сообщение.
        func growth(_ i: Int, after: Int) -> Int? {
            guard growing, let g = grown(b, pieces[i], after: after, before: next[i]) else { return nil }
            let own = b[growStart(b, pieces[i], after: after)..<g]
            return pieces.contains { $0.text.elementsEqual(own) } ? nil : g
        }

        // 1. Опоры: сообщения, которые и в исходнике, и в файле встречаются ровно один раз и стоят в том же порядке.
        var anchors: [(piece: Int, at: Int)] = []
        for (i, p) in pieces.enumerated() {
            let here = file.places(p.text)
            if here.count == 1, whole.places(p.text).count == 1 { anchors.append((i, here[0])) }
        }
        var found = [Int?](repeating: nil, count: pieces.count)
        for k in increasing(anchors.map(\.at)) { found[anchors[k].piece] = anchors[k].at }

        // 2. Остальные («да», «ок» и другие повторы) подбираем между соседними опорами: чтобы совпало как можно больше,
        // а из одинаковых — то, где сходятся автор и время.
        next = [Int](repeating: b.count, count: pieces.count + 1)
        for i in pieces.indices.reversed() { next[i] = found[i] ?? next[i + 1] }
        let heads = headers(b, from: start)
        var i = 0, cursor = start
        while i < pieces.count {
            if let at = found[i] { cursor = at + pieces[i].text.count; i += 1; continue }
            var last = i
            while last < pieces.count, found[last] == nil { last += 1 }
            for (k, at) in align(pieces, i..<last, file, from: cursor, to: next[i], heads) { found[k] = at }
            i = last
        }

        // 3. Вставляем недостающие сразу за предыдущим найденным сообщением.
        lazy var have = paragraphs(Array(b[start...]))
        lazy var need = paragraphs(full)
        var inserts: [(at: Int, bytes: [UInt8])] = []
        var end: Int?            // конец предыдущего найденного сообщения
        var added = false        // после него уже что-то вставили
        func firstHeader() -> Int {
            var line = start
            while line < b.count {
                if b[line...].starts(with: [35, 35, 35, 32]) { return line }
                line = (b[line...].firstIndex(of: 10) ?? b.count) + 1
            }
            return b.count
        }
        for (i, p) in pieces.enumerated() {
            if let at = found[i] {
                if !out.missed.isEmpty { out.gap = true }
                if p.first, added || end != nil, !hasHeader(b, end ?? start, at) { inserts.append((at, p.header + [10, 10])) }
                end = at + p.text.count
                added = false
                continue
            }
            // То же сообщение, записанное чуть иначе или в другом месте, второй раз не пишем.
            let own = paragraphs(p.text)
            if !own.isEmpty {
                var size = 0, present = 0
                for (k, n) in own {
                    size += k.count * n
                    if have[k] ?? 0 >= need[k] ?? 0 { present += k.count * n }
                }
                if present == size || (own.count > 1 && present * 2 >= size && growth(i, after: end ?? start) == nil) { continue }
            }
            out.missed.append(i)
            // Сообщение выросло: в файле стоит его начало — дописываем остаток.
            if !added, let g = growth(i, after: end ?? start) {
                inserts.append((g, Array(p.text[(g - growStart(b, p, after: end ?? start))...])))
                end = g
                added = true
                continue
            }
            let body = (p.first ? p.header + [10, 10] : []) + p.text
            if let end { inserts.append((end, [10, 10] + body)) } else { inserts.append((firstHeader(), body + [10, 10])) }
            added = true
        }
        guard !inserts.isEmpty else { return out }
        var result: [UInt8] = []
        result.reserveCapacity(b.count + inserts.reduce(0) { $0 + $1.bytes.count })
        var from = 0
        for x in inserts { result += b[from..<x.at]; result += x.bytes; from = x.at }
        result += b[from...]
        out.data = Data(result)
        out.changed = true
        return out
    }

    // Заголовки реплик в файле: место и текст строки.
    private static func headers(_ b: [UInt8], from: Int) -> [(at: Int, line: ArraySlice<UInt8>)] {
        var out: [(at: Int, line: ArraySlice<UInt8>)] = []
        var line = from, blank = true
        while line < b.count {
            let end = b[line...].firstIndex(of: 10) ?? b.count
            if blank, b[line..<end].starts(with: [35, 35, 35, 32]) { out.append((line, b[line..<end])) }
            blank = end == line
            line = end + 1
        }
        return out
    }

    private static func name(_ header: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        // « · » отделяет имя от времени.
        let dot: [UInt8] = [32, 194, 183, 32]
        var at = header.endIndex - dot.count
        while at > header.startIndex { if header[at...].starts(with: dot) { return header[..<at] }; at -= 1 }
        return header
    }

    private static func align(_ pieces: [Piece], _ range: Range<Int>, _ file: Index, from: Int, to: Int,
                              _ heads: [(at: Int, line: ArraySlice<UInt8>)]) -> [(Int, Int)] {
        guard from < to else { return [] }
        var all: [(piece: Int, at: Int, end: Int, weight: Int)] = []
        for i in range {
            let p = pieces[i]
            for at in file.places(p.text, from: from, to: to) {
                var lo = 0, hi = heads.count
                while lo < hi { let m = (lo + hi) / 2; if heads[m].at < at { lo = m + 1 } else { hi = m } }
                var w = 100
                if lo > 0 {
                    if heads[lo - 1].line.elementsEqual(p.header) { w += 2 }
                    else if name(heads[lo - 1].line).elementsEqual(name(p.header[...])) { w += 1 }
                }
                all.append((i, at, at + p.text.count, w))
            }
        }
        // Очень длинный ряд одинаковых сообщений: берём по порядку.
        if all.count > 4000 {
            var out: [(Int, Int)] = [], cursor = from
            for i in range { if let at = file.places(pieces[i].text, from: cursor, to: to).first { out.append((i, at)); cursor = at + pieces[i].text.count } }
            return out
        }
        var best = all.map(\.weight), prev = [Int](repeating: -1, count: all.count)
        for k in all.indices {
            for j in 0..<k where all[j].piece < all[k].piece && all[j].end <= all[k].at && best[j] + all[k].weight > best[k] {
                best[k] = best[j] + all[k].weight
                prev[k] = j
            }
        }
        var out: [(Int, Int)] = []
        var k = best.indices.max { best[$0] < best[$1] } ?? -1
        while k >= 0 { out.append((all[k].piece, all[k].at)); k = prev[k] }
        return out.reversed()
    }

    private static func hasHeader(_ b: [UInt8], _ from: Int, _ to: Int) -> Bool {
        var line = from
        while line < to {
            if b[line..<to].starts(with: [35, 35, 35, 32]) { return true }
            line = (b[line..<to].firstIndex(of: 10) ?? to) + 1
        }
        return false
    }

    // Где в файле начинается следующий за найденным текст (пропускаем пустые строки и заголовок реплики).
    private static func growStart(_ b: [UInt8], _ p: Piece, after: Int) -> Int {
        var at = after
        while at < b.count, b[at] == 10 { at += 1 }
        if p.first, b[at...].starts(with: [35, 35, 35, 32]) {
            at = b[at...].firstIndex(of: 10) ?? b.count
            while at < b.count, b[at] == 10 { at += 1 }
        }
        return at
    }

    // Конец куска, если между соседними сообщениями в файле стоит начало этого сообщения и больше ничего.
    private static func grown(_ b: [UInt8], _ p: Piece, after: Int, before: Int) -> Int? {
        let at = growStart(b, p, after: after)
        guard at < before else { return nil }
        var end = before
        // Перед следующим найденным сообщением может стоять его заголовок.
        var line = at
        while line < before {
            if line > at, b[line - 1] == 10, b[line..<before].starts(with: [35, 35, 35, 32]),
               !p.text.dropFirst(line - at).starts(with: b[line..<(b[line..<before].firstIndex(of: 10) ?? before)]) { end = line; break }
            line = (b[line..<before].firstIndex(of: 10) ?? before) + 1
        }
        while end > at, b[end - 1] == 10 { end -= 1 }
        return end > at && end - at < p.text.count && p.text.starts(with: b[at..<end]) ? end : nil
    }

    // Самая длинная возрастающая последовательность: номера элементов.
    private static func increasing(_ a: [Int]) -> [Int] {
        var tails: [Int] = [], prev = [Int](repeating: -1, count: a.count)
        for i in a.indices {
            var lo = 0, hi = tails.count
            while lo < hi { let m = (lo + hi) / 2; if a[tails[m]] < a[i] { lo = m + 1 } else { hi = m } }
            if lo > 0 { prev[i] = tails[lo - 1] }
            if lo == tails.count { tails.append(i) } else { tails[lo] = i }
        }
        var out: [Int] = [], k = tails.last ?? -1
        while k >= 0 { out.append(k); k = prev[k] }
        return out.reversed()
    }
}
