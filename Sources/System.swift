import Foundation
import Security
import ServiceManagement
import UserNotifications

// Расписание через launchd: каждый день в выбранное время и при входе в систему.
enum Scheduler {
    // Проверка на временной задаче: BACKUP_AI_SCHEDULE_TEST=<имя задачи>, только вместе с BACKUP_AI_SUPPORT.
    // Файл расписания тогда лежит в папке проверки, настоящие расписание и настройки не трогаются.
    private static let testLabel: String? = {
        let env = ProcessInfo.processInfo.environment
        return !Build.demo && env["BACKUP_AI_SUPPORT"] != nil ? env["BACKUP_AI_SCHEDULE_TEST"] : nil
    }()
    static let off = Paths.isTest && testLabel == nil
    static let label = testLabel ?? "com.ozzy.backup-ai"
    static let folder = testLabel == nil ? Paths.home.appendingPathComponent("Library/LaunchAgents", isDirectory: true) : Paths.support
    static var plistURL: URL { folder.appendingPathComponent("\(label).plist") }
    static var domain: String { "gui/\(getuid())" }
    // Расписание меняется по очереди, в фоне: два изменения подряд не мешают друг другу.
    static let queue = DispatchQueue(label: "com.ozzy.backup-ai.scheduler", qos: .utility)

    // В проверке задача получает те же подмены папок, что и сама программа.
    static func withTestEnv(_ plist: [String: Any]) -> [String: Any] {
        guard testLabel != nil else { return plist }
        var p = plist
        p["EnvironmentVariables"] = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("BACKUP_AI_") }
        return p
    }

    static func desiredPlist(_ config: AppConfig) -> [String: Any] {
        withTestEnv([
            "Label": label,
            "ProgramArguments": [Bundle.main.executablePath ?? "", "--export", "--auto"],
            "StartCalendarInterval": ["Hour": config.hour, "Minute": config.minute],
            "RunAtLoad": true,
            "ProcessType": "Background",
            "StandardOutPath": Paths.launchLog.path,
            "StandardErrorPath": Paths.launchLog.path
        ])
    }

    static func currentPlist() -> NSDictionary? { NSDictionary(contentsOf: plistURL) }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    // Приводит расписание в соответствие с настройками. Вызывается при запуске программы,
    // поэтому после переноса программы в другую папку путь в расписании исправится сам.
    //
    // refresh — при запуске окна: задачи создаются заново, даже если файл расписания прежний.
    // При входе в систему macOS привязывает задачу к подписи программы, а подпись у каждой версии своя:
    // после обновления macOS отклоняет все запуски по расписанию («Launch Constraint Violation»), и само это не проходит.
    // У задачи, созданной заново, привязки нет, поэтому она переживает и обновление, поставленное при выходе.
    static func apply(_ config: AppConfig, refresh: Bool = false) {
        guard !off else { return }
        KitScheduler.apply(config, refresh: refresh)
        guard config.autoEnabled, config.setupDone else { remove(); return }
        let wanted = desiredPlist(config) as NSDictionary
        let same = currentPlist() == wanted
        if same && !refresh { return }
        Paths.ensureSupport()
        // Новая задача сразу запускается (RunAtLoad). Если программа прежняя и сохранение не пропущено, сохранять незачем.
        let app = signature
        let quiet = same && ScheduleMark.load()?.app == app && !missed(config)
        register(label, plistURL, wanted) { ScheduleMark(app: app, date: Date(), quiet: quiet).save() }
    }

    // Создаёт задачу заново. Идущее сохранение не прерывает — ждёт, пока оно закончится.
    static func register(_ label: String, _ url: URL, _ plist: NSDictionary, before: () -> Void = {}) {
        var waits = 0
        while waits < 300, isRunning(label) { Thread.sleep(forTimeInterval: 2); waits += 1 }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        launchctl(["bootout", "\(domain)/\(label)"])
        if NSDictionary(contentsOf: url) != plist { plist.write(to: url, atomically: true) }
        before()
        // macOS снимает прежнюю задачу не мгновенно: пробуем, пока новая не встанет.
        for _ in 0..<20 {
            if launchctl(["bootstrap", domain, url.path]) == 0 { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        NSLog("Расписание %@ не создано", label)
    }

    static func isRunning(_ label: String) -> Bool {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["list", label]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.contains("\"PID\" =")
    }

    // Последнее время по расписанию прошло, а сохранения после него не было.
    static func missed(_ config: AppConfig, now: Date = Date()) -> Bool {
        let cal = Calendar.current
        guard let last = AppStatus.load().lastRun,
              let today = cal.date(bySettingHour: config.hour, minute: config.minute, second: 0, of: now),
              let planned = today <= now ? today : cal.date(byAdding: .day, value: -1, to: today) else { return true }
        return last < planned && now.timeIntervalSince(planned) > 120
    }

    // Отпечаток подписи этой сборки: по нему же macOS узнаёт программу.
    static var signature: String {
        var code: SecCode?, file: SecStaticCode?, info: CFDictionary?
        if SecCodeCopySelf([], &code) == errSecSuccess, let code,
           SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
           SecCodeCopySigningInformation(file, [], &info) == errSecSuccess,
           let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data {
            return hash.map { String(format: "%02x", $0) }.joined()
        }
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    }

    static func remove() {
        guard !off else { return }
        guard isInstalled else { return }
        launchctl(["bootout", "\(domain)/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit() } catch { return -1 }
        return p.terminationStatus
    }

    // Запуск от launchd: по расписанию, если время совпало, иначе — при входе или после сна.
    static func autoTrigger(_ config: AppConfig, now: Date = Date()) -> Trigger {
        let cal = Calendar.current
        guard let planned = cal.date(bySettingHour: config.hour, minute: config.minute, second: 0, of: now) else { return .login }
        let late = now.timeIntervalSince(planned)
        return late >= -5 && late <= 120 ? .schedule : .login
    }
}

// Пометка к созданию расписания: для какой сборки оно создано и нужно ли сохранять сразу.
struct ScheduleMark: Codable {
    var app: String
    var date: Date
    var quiet: Bool

    private static let url = Paths.support.appendingPathComponent("schedule.json")
    static func load() -> ScheduleMark? { JSONFile.load(ScheduleMark.self, from: url) }
    func save() { JSONFile.save(self, to: Self.url) }

    // Задачу только что создали заново при запуске окна, сохранять нечего.
    static var skipRun: Bool {
        guard let m = load(), m.quiet else { return false }
        return abs(Date().timeIntervalSince(m.date)) < 30
    }
}

// Своё время для навыков и MCP (когда выключено «Вместе с переписками»): вторая задача launchd.
enum KitScheduler {
    static let label = Scheduler.label + ".kit"
    static var plistURL: URL { Scheduler.folder.appendingPathComponent("\(label).plist") }

    static func apply(_ config: AppConfig, refresh: Bool = false) {
        guard !Scheduler.off else { return }
        guard config.setupDone, config.kitEnabled, !config.kitWithChats else { remove(); return }
        let wanted = Scheduler.withTestEnv([
            "Label": label,
            "ProgramArguments": [Bundle.main.executablePath ?? "", "--kit", "--auto"],
            "StartCalendarInterval": ["Hour": config.kitHour, "Minute": config.kitMinute],
            "ProcessType": "Background",
            "StandardOutPath": Paths.launchLog.path,
            "StandardErrorPath": Paths.launchLog.path
        ]) as NSDictionary
        if !refresh, NSDictionary(contentsOf: plistURL) == wanted { return }
        Scheduler.register(label, plistURL, wanted)
    }

    static func remove() {
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return }
        Scheduler.launchctl(["bootout", "\(Scheduler.domain)/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
    }
}

// «Запускать приложение при входе в macOS».
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) -> String? {
        guard !Paths.isTest else { return nil }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

// Сколько дней Claude Code хранит переписки (настройка cleanupPeriodDays, по умолчанию 30).
enum ClaudeRetention {
    static let wanted = 3650

    static var installed: Bool { FileManager.default.fileExists(atPath: Paths.home.appendingPathComponent(".claude").path) }

    static var days: Int {
        guard let data = try? Data(contentsOf: Paths.claudeSettings),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 30 }
        return json["cleanupPeriodDays"] as? Int ?? 30
    }

    // Добавляет или меняет одну строку, остальные настройки не трогает. Перед правкой делает копию.
    static func extend() -> String? { set(wanted) }

    // Сколько дней Claude Code хранит переписки: 30 (как у него по умолчанию), 365 или 3650.
    static func set(_ days: Int) -> String? {
        let url = Paths.claudeSettings
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? "{\n}\n"
        if FileManager.default.fileExists(atPath: url.path) {
            let backup = url.deletingLastPathComponent().appendingPathComponent("settings.json.backup-ai-bak")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: url, to: backup)
        }
        if text.contains("\"cleanupPeriodDays\"") {
            text = Fmt.replace(text, "\"cleanupPeriodDays\"\\s*:\\s*\\d+", "\"cleanupPeriodDays\": \(days)")
        } else if let brace = text.firstIndex(of: "{") {
            let rest = text[text.index(after: brace)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let comma = rest.hasPrefix("}") ? "" : ","
            text.insert(contentsOf: "\n  \"cleanupPeriodDays\": \(days)\(comma)", at: text.index(after: brace))
        } else {
            return "Не удалось разобрать файл настроек Claude Code"
        }
        guard let data = text.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) != nil else {
            return "Файл настроек Claude Code получился бы повреждённым — изменение отменено"
        }
        do { try data.write(to: url, options: .atomic) } catch { return error.localizedDescription }
        return nil
    }
}

// Уведомление macOS о проблеме при автоматическом сохранении — от имени самой программы,
// с её значком. По клику открывается окно с объяснением. Если уведомления программе
// запрещены, запасной путь — системное уведомление через osascript.
enum Notifier {
    static let problemID = "backup-ai-problem"

    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    @discardableResult
    static func post(_ title: String, _ body: String) -> Bool {
        let center = UNUserNotificationCenter.current()
        let sem = DispatchSemaphore(value: 0)
        var allowed = false
        center.getNotificationSettings { settings in
            allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        if allowed {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            var delivered = false
            center.add(UNNotificationRequest(identifier: problemID, content: content, trigger: nil)) { error in
                delivered = error == nil
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 5)
            if delivered { return true }
        }
        let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\""]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return false
    }
}

// Раз в месяц напоминает скачать экспорт с сайтов claude.ai и ChatGPT.
// Дата последнего напоминания — в отдельном файле, чтобы её не затирали сохранения настроек из окна.
enum ExportReminder {
    static let file = Paths.support.appendingPathComponent("reminder.txt")

    static func checkAndNotify() {
        let config = AppConfig.load()
        guard config.setupDone, config.exportReminder else { return }
        let now = Date()
        guard let text = try? String(contentsOf: file, encoding: .utf8), let last = Double(text) else {
            Paths.ensureSupport()
            try? String(now.timeIntervalSince1970).write(to: file, atomically: true, encoding: .utf8)
            return
        }
        guard now.timeIntervalSince1970 - last > 30 * 24 * 3600 else { return }
        try? String(now.timeIntervalSince1970).write(to: file, atomically: true, encoding: .utf8)
        Notifier.post(tr("Бэкап ИИ — пора скачать экспорт"),
                      tr("claude.ai и ChatGPT: скачайте экспорт в настройках сайта и перетащите ZIP в окно программы. Подробно — «Как скачать?» в разделе «Источники»."))
    }
}
