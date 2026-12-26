// 맥 캘린더 일정을 읽어 JSON 파일로 저장하는 보조 프로그램 (읽기만 함)
// Hammerspoon에는 캘린더 권한이 없어 별도 앱으로 분리했습니다. 빌드: ./build.sh
import AppKit
import EventKit

let daysAhead = 8
let hammerspoonID = "org.hammerspoon.Hammerspoon"
let outputDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Caches/local.hammerspoon.calendarhelper")
let outputFile = outputDir.appendingPathComponent("events.json")

final class Helper: NSObject, NSApplicationDelegate {
    let store = EKEventStore()
    var pending: DispatchWorkItem?
    var timer: Timer?

    func applicationDidFinishLaunching(_ note: Notification) {
        // Hammerspoon이 종료되면 함께 종료
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier == hammerspoonID { NSApp.terminate(nil) }
        }

        if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
            write(status: "waiting", events: [])
            NSApp.activate(ignoringOtherApps: true)
        }
        store.requestFullAccessToEvents { granted, _ in
            DispatchQueue.main.async { granted ? self.start() : self.deny() }
        }
    }

    func deny() {
        write(status: "denied", events: [])
        NSApp.terminate(nil)
    }

    func start() {
        NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: .main
        ) { [weak self] _ in self?.exportSoon() }
        // 날짜가 바뀌면 조회 범위도 옮겨야 하므로 주기적으로 다시 읽음
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in self?.export() }
        export()
    }

    // 동기화 중에는 변경 알림이 연달아 오므로 1초로 묶음
    func exportSoon() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.export() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    func export() {
        let from = Calendar.current.startOfDay(for: Date())
        let to = Calendar.current.date(byAdding: .day, value: daysAhead, to: from)!
        let found = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
        let events: [[String: Any]] = found
            .filter { event in
                let me = event.attendees?.first { $0.isCurrentUser }
                return event.status != .canceled && me?.participantStatus != .declined
            }
            .sorted { $0.startDate < $1.startDate }
            .map { [
                "title": $0.title ?? "",
                "start": Int($0.startDate.timeIntervalSince1970),
                "end": Int($0.endDate.timeIntervalSince1970),
                "allDay": $0.isAllDay,
                "calendar": $0.calendar?.title ?? "",
            ] }
        write(status: "ok", events: events)
    }

    func write(status: String, events: [[String: Any]]) {
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: outputDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let data = try JSONSerialization.data(
                withJSONObject: ["status": status, "events": events], options: [.sortedKeys])
            try data.write(to: outputFile, options: .atomic)
        } catch {
            NSLog("CalendarHelper: 저장 실패 \(error)")
        }
    }
}

let app = NSApplication.shared
let helper = Helper()
app.delegate = helper
app.setActivationPolicy(.accessory)
app.run()
