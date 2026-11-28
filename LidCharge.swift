// LidCharge — «Умная зарядка» в строке меню.
// Крышка открыта → лимит 80%, закрыта → 100%.
// Кнопка «Держать 80% и при закрытой крышке» фиксирует 80% независимо от крышки.
// Работает через штатный «Лимит зарядки» macOS (Tahoe 26.4+, Apple silicon)
// и две Быстрые команды: ChargeLimit80 и ChargeLimit100.
//
// Ничего не опрашивает по таймеру: подписывается на системные события
// (крышка, сон/пробуждение, питание) и просыпается только когда они приходят.

import SwiftUI
import AppKit
import Combine
import IOKit
import IOKit.pwr_mgt
import IOKit.ps
import ServiceManagement

// MARK: - Системные константы IOKit (в Swift не импортируются как макросы)

let kClamshellMessage: UInt32      = 0xE0034100 // kIOPMMessageClamshellStateChange
let kMsgCanSystemSleep: UInt32     = 0xE0000270 // kIOMessageCanSystemSleep
let kMsgSystemWillSleep: UInt32    = 0xE0000280 // kIOMessageSystemWillSleep
let kMsgSystemHasPoweredOn: UInt32 = 0xE0000300 // kIOMessageSystemHasPoweredOn

// MARK: - Чтение состояния

enum Lid { case open, closed, unknown }

func readLid() -> Lid {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return .unknown }
    defer { IOObjectRelease(root) }
    guard let value = IORegistryEntryCreateCFProperty(
        root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    else { return .unknown }
    return value ? .closed : .open
}

struct BatteryInfo {
    var percent: Int? = nil
    var charging = false
    var onAC = false
}

func readBattery() -> BatteryInfo {
    var info = BatteryInfo()
    guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef]
    else { return info }
    for ps in list {
        guard let d = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any],
              d["Type"] as? String == "InternalBattery" else { continue }
        if let cur = d["Current Capacity"] as? Int, let max = d["Max Capacity"] as? Int, max > 0 {
            info.percent = cur * 100 / max
        }
        info.charging = d["Is Charging"] as? Bool ?? false
        info.onAC = d["Power Source State"] as? String == "AC Power"
    }
    return info
}

/// Запуск /usr/bin/shortcuts с таймаутом. Возвращает успех и вывод.
func runShortcuts(_ args: [String], timeout: Double = 20) -> (ok: Bool, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice

    let finished = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in finished.signal() }
    do { try p.run() } catch { return (false, "") }

    var data = Data()
    let readDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
        data = pipe.fileHandleForReading.readDataToEndOfFile()
        readDone.signal()
    }
    if finished.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        return (false, "")
    }
    _ = readDone.wait(timeout: .now() + 2)
    return (p.terminationStatus == 0, String(data: data, encoding: .utf8) ?? "")
}

// MARK: - Логика

final class Controller: ObservableObject {
    static let limitedShortcut = "ChargeLimit80"
    static let fullShortcut = "ChargeLimit100"
    static let limitedValue = 80

    @Published var enabled: Bool
    @Published var fullOnce: Bool
    @Published var force80: Bool
    @Published var lid: Lid = .unknown
    @Published var battery = BatteryInfo()
    @Published var appliedLimit: Int?
    @Published var shortcutsOK = true
    @Published var availableShortcuts: Set<String> = []
    @Published var checkingShortcuts = false
    @Published var copiedText: String?
    @Published var lastError: String?
    @Published var log: [String] = []
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    private let defaults = UserDefaults.standard
    private let workQueue = DispatchQueue(label: "lidcharge.work")    // все запуски команд — строго по очереди
    private let powerQueue = DispatchQueue(label: "lidcharge.power")
    private var applied: Int?                                          // трогаем только из workQueue

    private var lidPort: IONotificationPortRef?
    private var lidNotifier: io_object_t = 0
    private var powerPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var rootConnect: io_connect_t = 0

    init() {
        UserDefaults.standard.register(defaults: ["enabled": true, "fullOnce": false, "force80": false])
        _enabled = Published(initialValue: UserDefaults.standard.bool(forKey: "enabled"))
        _fullOnce = Published(initialValue: UserDefaults.standard.bool(forKey: "fullOnce"))
        _force80 = Published(initialValue: UserDefaults.standard.bool(forKey: "force80"))
        lid = readLid()
        battery = readBattery()
        startObserving()
        checkShortcuts()
        addLog("приложение запущено")
        workQueue.async { self.applyLocked(lid: readLid(), force: true, reason: "запуск") }
    }

    // MARK: Подписки на события

    private func startObserving() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        // 1. Крышка: событие приходит сразу при открытии/закрытии (и с внешним монитором тоже)
        lidPort = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(lidPort, DispatchQueue.main)
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if root != 0 {
            IOServiceAddInterestNotification(lidPort, root, "IOGeneralInterest", { refCon, _, type, arg in
                guard type == kClamshellMessage, let refCon else { return }
                let c = Unmanaged<Controller>.fromOpaque(refCon).takeUnretainedValue()
                let closed = (Int(bitPattern: arg) & 1) != 0
                c.lidChanged(closed ? .closed : .open)
            }, ctx, &lidNotifier)
            IOObjectRelease(root)
        }

        // 2. Сон / пробуждение: перед сном система ждёт, пока мы применим лимит
        rootConnect = IORegisterForSystemPower(ctx, &powerPort, { refCon, _, type, arg in
            guard let refCon else { return }
            Unmanaged<Controller>.fromOpaque(refCon).takeUnretainedValue()
                .powerMessage(type, Int(bitPattern: arg))
        }, &powerNotifier)
        if rootConnect != 0 {
            IONotificationPortSetDispatchQueue(powerPort, powerQueue)
        }

        // 3. Батарея / кабель
        if let src = IOPSNotificationCreateRunLoopSource({ refCon in
            guard let refCon else { return }
            Unmanaged<Controller>.fromOpaque(refCon).takeUnretainedValue().batteryChanged()
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        }
    }

    private func lidChanged(_ l: Lid) {            // главный поток
        lid = l
        let reason = l == .closed ? "крышка закрыта" : "крышка открыта"
        workQueue.async { self.applyLocked(lid: l, force: false, reason: reason) }
    }

    private func powerMessage(_ type: UInt32, _ id: Int) {   // powerQueue
        switch type {
        case kMsgCanSystemSleep:
            IOAllowPowerChange(rootConnect, id)
        case kMsgSystemWillSleep:
            // Смотрим на реальную крышку: уснул с открытой — остаётся 80%, с закрытой — 100%
            let l = readLid()
            workQueue.sync { self.applyLocked(lid: l, force: false, reason: "уход в сон") }
            IOAllowPowerChange(rootConnect, id)
        case kMsgSystemHasPoweredOn:
            DispatchQueue.main.async { self.refresh() }
            workQueue.async { self.applyLocked(lid: readLid(), force: false, reason: "пробуждение") }
        default:
            break
        }
    }

    private func batteryChanged() {               // главный поток
        let b = readBattery()
        battery = b
        if fullOnce && !b.onAC {
            setFullOnce(false, reason: "кабель отключён")
        }
    }

    // MARK: Применение лимита (только в workQueue)

    private func applyLocked(lid: Lid, force: Bool, reason: String) {
        guard defaults.bool(forKey: "enabled") else { return }
        let target: Int
        if defaults.bool(forKey: "fullOnce") { target = 100 }
        else if defaults.bool(forKey: "force80") { target = Self.limitedValue } // 80% даже при закрытой крышке
        else if lid == .closed { target = 100 }
        else if lid == .open { target = Self.limitedValue }
        else { return }
        if !force && applied == target { return }
        setLimitLocked(target, reason: reason)
    }

    private func setLimitLocked(_ target: Int, reason: String) {
        let name = target == 100 ? Self.fullShortcut : Self.limitedShortcut
        let ok = runShortcuts(["run", name]).ok
        if ok { applied = target }
        DispatchQueue.main.async {
            if ok {
                self.appliedLimit = target
                self.lastError = nil
                self.addLog("\(reason) → \(target)%")
            } else {
                self.lastError = "Не удалось запустить команду «\(name)»"
                self.addLog("ошибка запуска «\(name)»")
                self.checkShortcuts()
            }
        }
    }

    // MARK: Действия из интерфейса

    func setEnabled(_ on: Bool) {
        enabled = on
        defaults.set(on, forKey: "enabled")
        if !on && (fullOnce || force80) {
            fullOnce = false
            force80 = false
            defaults.set(false, forKey: "fullOnce")
            defaults.set(false, forKey: "force80")
        }
        workQueue.async {
            if on { self.applyLocked(lid: readLid(), force: true, reason: "включено") }
            else { self.setLimitLocked(100, reason: "выключено") }
        }
    }

    func setFullOnce(_ v: Bool, reason: String? = nil) {
        fullOnce = v
        defaults.set(v, forKey: "fullOnce")
        if v && force80 {
            force80 = false
            defaults.set(false, forKey: "force80")
        }
        let why = reason ?? (v ? "полный заряд" : "полный заряд отменён")
        workQueue.async { self.applyLocked(lid: readLid(), force: false, reason: why) }
    }

    /// Кнопка «Держать 80% и при закрытой крышке»: фиксирует лимит 80% независимо от крышки.
    func setForce80(_ v: Bool, reason: String? = nil) {
        force80 = v
        defaults.set(v, forKey: "force80")
        if v && fullOnce {
            fullOnce = false
            defaults.set(false, forKey: "fullOnce")
        }
        let why = reason ?? (v ? "80% при закрытой крышке включено" : "80% при закрытой крышке отменено")
        workQueue.async { self.applyLocked(lid: readLid(), force: false, reason: why) }
    }

    func setLaunchAtLogin(_ v: Bool) {
        do {
            if v { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = "Автозапуск: \(error.localizedDescription)"
        }
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled
        if status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func refresh() {
        lid = readLid()
        battery = readBattery()
        launchAtLogin = SMAppService.mainApp.status == .enabled
        checkShortcuts()
    }

    func checkShortcuts(completion: (() -> Void)? = nil) {
        checkingShortcuts = true
        DispatchQueue.global(qos: .utility).async {
            let out = runShortcuts(["list"], timeout: 10).output
            let names = Set(out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
            let found = Set([Self.limitedShortcut, Self.fullShortcut].filter { names.contains($0) })
            DispatchQueue.main.async {
                self.availableShortcuts = found
                self.shortcutsOK = found.count == 2
                self.checkingShortcuts = false
                completion?()
            }
        }
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedText = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if self.copiedText == text { self.copiedText = nil }
        }
    }

    func openShortcuts() {
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Shortcuts.app"),
            configuration: NSWorkspace.OpenConfiguration())
    }

    private func addLog(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        log.append("\(f.string(from: Date()))  \(s)")
        if log.count > 50 { log.removeFirst(log.count - 50) }
    }

    // MARK: Для отображения

    var menuIcon: String {
        if !enabled { return "bolt.slash" }
        if fullOnce { return "battery.100.bolt" }
        return appliedLimit == 100 ? "battery.100" : "battery.75"
    }

    var modeSubtitle: String {
        if !enabled { return "Выключено, обычная зарядка" }
        if fullOnce { return "Полный заряд до 100% (до отключения кабеля)" }
        if force80 { return "Зафиксировано 80% — крышка не важна" }
        return "Открыта → 80%, закрыта → 100%"
    }

    var modeShort: String {
        if !enabled { return "выкл." }
        if fullOnce { return "100% разово" }
        if force80 { return "80% всегда" }
        return "авто"
    }

    var lidText: String {
        switch lid {
        case .open: return "открыта"
        case .closed: return "закрыта"
        case .unknown: return "—"
        }
    }

    var batteryText: String {
        let p = battery.percent.map { "\($0)%" } ?? "—"
        if battery.charging { return "\(p) · заряжается" }
        if battery.onAC { return "\(p) · от сети" }
        return "\(p) · от батареи"
    }
}

// MARK: - Интерфейс

struct InfoRow: View {
    let icon: String
    let title: String
    let value: String
    var body: some View {
        HStack {
            Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
    }
}

struct PanelView: View {
    @EnvironmentObject var c: Controller
    @Environment(\.openWindow) private var openWindow

    private func openSetup() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "setup")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Умная зарядка").font(.headline)
                    Text(c.modeSubtitle)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(get: { c.enabled }, set: { c.setEnabled($0) }))
                    .toggleStyle(.switch).labelsHidden()
            }

            Divider()

            VStack(spacing: 8) {
                InfoRow(icon: "laptopcomputer", title: "Крышка", value: c.lidText)
                InfoRow(icon: c.battery.charging ? "battery.100.bolt" : "battery.75",
                        title: "Батарея", value: c.batteryText)
                InfoRow(icon: "slider.horizontal.3", title: "Лимит сейчас",
                        value: c.appliedLimit.map { "\($0)%" } ?? "—")
                InfoRow(icon: "gearshape", title: "Режим", value: c.modeShort)
            }

            VStack(spacing: 8) {
                Button {
                    c.setForce80(!c.force80)
                } label: {
                    Label(c.force80 ? "Отменить 80% при закрытой крышке"
                                    : "Держать 80% при закрытой крышке",
                          systemImage: c.force80 ? "checkmark.circle.fill" : "battery.75")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!c.enabled)

                Button {
                    c.setFullOnce(!c.fullOnce)
                } label: {
                    Label(c.fullOnce ? "Отменить полный заряд"
                                     : "Зарядить до 100% (до отключения кабеля)",
                          systemImage: "bolt.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!c.enabled)

                Button {
                    openSetup()
                } label: {
                    Label("Настроить команды…", systemImage: "wrench.and.screwdriver")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            Text("«Держать 80%» фиксирует лимит 80% и при закрытой крышке — например, когда Mac закрыт и работает от внешнего монитора.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !c.shortcutsOK {
                Label("Не найдены Быстрые команды \(Controller.limitedShortcut) и \(Controller.fullShortcut)",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let e = c.lastError {
                Text(e).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            DisclosureGroup("Журнал") {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(c.log.suffix(8).reversed().enumerated()), id: \.offset) { item in
                        Text(item.element).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }

            Divider()

            Toggle("Запускать при входе в систему",
                   isOn: Binding(get: { c.launchAtLogin }, set: { c.setLaunchAtLogin($0) }))

            HStack {
                Spacer()
                Button("Выйти") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 330)
        .onAppear { c.refresh() }
    }
}

// MARK: - Настройка команд

struct SetupView: View {
    @EnvironmentObject var c: Controller

    private static let commandNames = [Controller.limitedShortcut, Controller.fullShortcut]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Команды для лимита зарядки").font(.title3.bold())
                Text("LidCharge меняет лимит через две Быстрые команды. Создайте их один раз — приложение проверит, что они на месте.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 8) {
                ForEach(Self.commandNames, id: \.self) { name in
                    HStack(spacing: 10) {
                        Image(systemName: c.availableShortcuts.contains(name) ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(c.availableShortcuts.contains(name) ? .green : .secondary)
                        Text(name).font(.body.monospaced())
                        Spacer()
                        Text(c.availableShortcuts.contains(name) ? "найдена" : "не найдена")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            c.copyToPasteboard(name)
                        } label: {
                            Image(systemName: c.copiedText == name ? "checkmark.circle.fill" : "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("Скопировать имя команды")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 10) {
                    Button {
                        c.checkShortcuts()
                    } label: {
                        Label(c.checkingShortcuts ? "Проверяю…" : "Проверить снова", systemImage: "arrow.clockwise")
                    }
                    .disabled(c.checkingShortcuts)

                    Button {
                        c.openShortcuts()
                    } label: {
                        Label("Открыть «Команды»", systemImage: "arrow.up.forward.app")
                    }
                    Spacer()
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Как создать команду").font(.headline)
                    step(1, "Откройте «Команды» и нажмите «＋», чтобы создать новую команду.")
                    step(2, "Добавьте действие «Задать лимит зарядки» (Set Charging Limit) — найдите его поиском по действиям.")
                    step(3, "Выберите 80% и назовите команду ChargeLimit80. Имя должно совпадать точно, без пробелов.")
                    step(4, "Повторите то же с 100% и именем ChargeLimit100.")
                    Text("Когда вернётесь в приложение, статус обновится сам. Команды хранятся в «Командах» и переживают перезапуск.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            Toggle("Запускать при входе в систему",
                   isOn: Binding(get: { c.launchAtLogin }, set: { c.setLaunchAtLogin($0) }))

            HStack(spacing: 10) {
                Button {
                    c.copyToPasteboard(instructionsText)
                } label: {
                    Label("Скопировать инструкцию", systemImage: "doc.on.doc")
                }
                if c.copiedText == instructionsText {
                    Text("Скопировано").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Закрыть") { NSApp.keyWindow?.close() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 600)
        .onAppear {
            c.refresh()
            c.checkShortcuts()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            c.checkShortcuts()
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.callout.weight(.semibold))
                .frame(width: 22, height: 22)
                .background(.quaternary, in: Circle())
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var instructionsText: String {
        """
        LidCharge: как создать Быстрые команды
        1. Откройте «Команды» и нажмите «＋».
        2. Добавьте действие «Задать лимит зарядки» (Set Charging Limit).
        3. Для первой команды: лимит 80%, имя ChargeLimit80.
        4. Для второй: лимит 100%, имя ChargeLimit100.
        Имена должны совпадать точно. Затем откройте LidCharge — он найдёт команды сам.
        """
    }
}

@main
struct LidChargeApp: App {
    @StateObject private var controller = Controller()

    var body: some Scene {
        MenuBarExtra {
            PanelView().environmentObject(controller)
        } label: {
            Image(systemName: controller.menuIcon)
        }
        .menuBarExtraStyle(.window)

        Window("Настройка команд", id: "setup") {
            SetupView().environmentObject(controller)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}
