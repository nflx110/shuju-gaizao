import AppKit
import AVFoundation
import Darwin
import CoreMediaIO
import CoreImage
import ImageIO
import UniformTypeIdentifiers

struct Device: Equatable, Codable {
    let platform: String
    let id: String
    let name: String

    var title: String {
        let label = platform == "HarmonyOS" ? "鸿蒙" : platform
        return "\(label) · \(name.isEmpty ? id : name) \(name.isEmpty ? "" : "· \(id.suffix(6))")"
    }
}

struct Recording: Codable {
    let device: Device
    let file: URL
    var pid = ""
    var stopped = false
}

struct CaptureError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

final class IOSCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureFileOutputRecordingDelegate {
    private let queue = DispatchQueue(label: "devicecapture.ios")
    private let context = CIContext()
    private let session = AVCaptureSession()
    private var movie: AVCaptureMovieFileOutput?
    private var finishImage: ((Result<URL, Error>) -> Void)?
    private var imagePath: URL?
    private var finishMovie: ((Result<URL, Error>) -> Void)?
    private var startMovie: ((Result<Void, Error>) -> Void)?

    static func devices() -> [AVCaptureDevice] {
        if #available(macOS 14, *) {
            return AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified).devices
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: [.externalUnknown], mediaType: .muxed, position: .unspecified).devices
    }

    private func configure(_ id: String, output: AVCaptureOutput) throws {
        guard let device = Self.devices().first(where: { $0.uniqueID == id }) else {
            throw CaptureError("iPhone/iPad 已断开，或屏幕源尚未就绪。")
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CaptureError("无法打开 iOS 屏幕输入。") }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw CaptureError("无法打开 iOS 采集输出。") }
        session.addOutput(output)
        session.startRunning()
        guard session.isRunning else { throw CaptureError("iOS 屏幕未开始传输。") }
    }

    func screenshot(_ id: String, file: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            let frames = AVCaptureVideoDataOutput()
            frames.alwaysDiscardsLateVideoFrames = true
            frames.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            frames.setSampleBufferDelegate(self, queue: self.queue)
            self.imagePath = file
            self.finishImage = completion
            do { try self.configure(id, output: frames) }
            catch { self.completeImage(.failure(error)) }
            self.queue.asyncAfter(deadline: .now() + 7) {
                self.completeImage(.failure(CaptureError("没有收到 iOS 画面。请保持解锁，并关闭正在占用屏幕的 QuickTime 窗口。")))
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let path = imagePath, let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        let frame = CIImage(cvPixelBuffer: buffer)
        guard let image = context.createCGImage(frame, from: frame.extent),
              let writer = CGImageDestinationCreateWithURL(path as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            completeImage(.failure(CaptureError("无法保存 iOS 截图。")))
            return
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else {
            completeImage(.failure(CaptureError("无法写入 iOS 截图。")))
            return
        }
        completeImage(.success(path))
    }

    private func completeImage(_ result: Result<URL, Error>) {
        guard let finish = finishImage else { return }
        finishImage = nil
        imagePath = nil
        if session.isRunning { session.stopRunning() }
        DispatchQueue.main.async { finish(result) }
    }

    func record(_ id: String, file: URL, started: @escaping (Result<Void, Error>) -> Void, finished: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            self.startMovie = started
            self.finishMovie = finished
            let movie = AVCaptureMovieFileOutput()
            self.movie = movie
            do {
                try self.configure(id, output: movie)
                movie.startRecording(to: file, recordingDelegate: self)
                self.queue.asyncAfter(deadline: .now() + 12) {
                    guard let pending = self.startMovie else { return }
                    self.startMovie = nil
                    self.finishMovie = nil
                    if movie.isRecording { movie.stopRecording() }
                    if self.session.isRunning { self.session.stopRunning() }
                    DispatchQueue.main.async { pending(.failure(CaptureError("iOS 录屏未能启动，请重新连接后重试。"))) }
                }
            } catch {
                self.startMovie = nil
                self.finishMovie = nil
                if self.session.isRunning { self.session.stopRunning() }
                DispatchQueue.main.async { started(.failure(error)) }
            }
        }
    }

    func stop() { queue.async { self.movie?.stopRecording() } }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo url: URL, from connections: [AVCaptureConnection]) {
        queue.async {
            guard let started = self.startMovie else { return }
            self.startMovie = nil
            DispatchQueue.main.async { started(.success(())) }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
            let started = self.startMovie
            let finished = self.finishMovie
            self.startMovie = nil
            self.finishMovie = nil
            DispatchQueue.main.async {
                if let started { started(.failure(error ?? CaptureError("iOS 录屏提前结束。"))); return }
                if let error, (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
                    finished?(.failure(error))
                } else if (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 > 0 {
                    finished?(.success(url))
                } else {
                    finished?(.failure(CaptureError("未收到有效的 iOS 视频。")))
                }
            }
        }
    }
}

final class CaptureApp: NSObject, NSApplicationDelegate {
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/DeviceCaptures", isDirectory: true)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 610, height: 360), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    let chooser = NSPopUpButton()
    let state = NSTextField(wrappingLabelWithString: "正在查找 USB 设备…")
    let hint = NSTextField(wrappingLabelWithString: "安卓和鸿蒙请允许 USB 调试。iPhone / iPad 请解锁并信任 Mac。")
    let refreshButton = NSButton(title: "刷新设备", target: nil, action: nil)
    let photoButton = NSButton(title: "截图", target: nil, action: nil)
    let startButton = NSButton(title: "开始录屏", target: nil, action: nil)
    let stopButton = NSButton(title: "结束并保存", target: nil, action: nil)
    let viewButton = NSButton(title: "查看最新文件", target: nil, action: nil)
    let folderButton = NSButton(title: "打开保存目录", target: nil, action: nil)
    let iosButton = NSButton(title: "iOS 采集授权", target: nil, action: nil)
    let quickTimeButton = NSButton(title: "打开 QuickTime", target: nil, action: nil)
    private var devices: [Device] = []
    private var hardware: [Device] = []
    private var appleDevices: [Device] = []
    private let appleDiscoveryQueue = DispatchQueue(label: "devicecapture.discovery")
    private var discoveringApple = false
    private var busy = false
    private var refreshing = false
    private var recording: Recording?
    private var ios: IOSCapture?
    private var timer: Timer?
    private var originalWiredCapture: UInt32?
    private let wiredCaptureSelector = CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices)
    private var lastFile: URL?
    private let defaultsKey = "usbRecording"
    private let bridge = Bundle.main.url(forResource: "capture", withExtension: "sh")!
    private var selected: Device? { devices.indices.contains(chooser.indexOfSelectedItem) ? devices[chooser.indexOfSelectedItem] : nil }

    func applicationDidFinishLaunching(_ note: Notification) {
        restoreRecording()
        makeWindow()
        enableIOS()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self, !self.busy else { return }
            self.discoverAppleDevices()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindow() {
        window.title = "全端截图录屏"
        window.isReleasedWhenClosed = false
        let appMenu = NSMenu()
        let root = NSMenuItem()
        appMenu.addItem(root)
        let items = NSMenu()
        items.addItem(withTitle: "退出全端截图录屏", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        root.submenu = items
        NSApp.mainMenu = appMenu

        let title = NSTextField(labelWithString: "全端截图录屏")
        title.font = .systemFont(ofSize: 26, weight: .semibold)
        let subtitle = NSTextField(labelWithString: "Android  /  iOS  /  鸿蒙")
        subtitle.textColor = .secondaryLabelColor
        state.font = .systemFont(ofSize: 13, weight: .medium)
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        chooser.setContentHuggingPriority(.defaultLow, for: .horizontal)
        chooser.target = self
        chooser.action = #selector(selectDevice)
        let buttons: [(NSButton, Selector)] = [(refreshButton, #selector(refresh)), (photoButton, #selector(capturePhoto)), (startButton, #selector(startRecording)), (stopButton, #selector(stopRecording)), (viewButton, #selector(viewLatest)), (folderButton, #selector(openFolder)), (iosButton, #selector(authorizeIOS)), (quickTimeButton, #selector(openQuickTime))]
        for (button, action) in buttons {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
        }
        func row(_ views: [NSView]) -> NSStackView {
            let row = NSStackView(views: views)
            row.spacing = 8
            row.alignment = .centerY
            return row
        }
        let layout = NSStackView(views: [title, subtitle, row([chooser, refreshButton]), row([photoButton, startButton, stopButton]), row([viewButton, folderButton, iosButton, quickTimeButton]), state, hint])
        layout.orientation = .vertical
        layout.alignment = .leading
        layout.spacing = 13
        layout.edgeInsets = NSEdgeInsets(top: 24, left: 26, bottom: 18, right: 26)
        layout.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            layout.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            layout.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            chooser.widthAnchor.constraint(equalToConstant: 416),
            state.widthAnchor.constraint(equalToConstant: 558),
            hint.widthAnchor.constraint(equalToConstant: 558)
        ])
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func enableIOS() {
        var address = CMIOObjectPropertyAddress(mSelector: wiredCaptureSelector,
            mScope: .init(kCMIOObjectPropertyScopeGlobal), mElement: .init(kCMIOObjectPropertyElementMain))
        var previous: UInt32 = 0
        var actualSize: UInt32 = 0
        if CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, 4, &actualSize, &previous) == noErr {
            originalWiredCapture = previous
        }
        var enabled: UInt32 = 1
        _ = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, 4, &enabled)
        var devicesAddress = CMIOObjectPropertyAddress(mSelector: .init(kCMIOHardwarePropertyDevices),
            mScope: .init(kCMIOObjectPropertyScopeGlobal), mElement: .init(kCMIOObjectPropertyElementMain))
        CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &devicesAddress, .main) { [weak self] _, _ in
            guard let self, !self.busy else { return }
            self.discoverAppleDevices()
        }
    }

    @objc private func authorizeIOS() {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async {
                self.show(granted ? "iOS 采集已授权。请解锁设备并点「信任」。" : "请在「系统设置 → 隐私与安全性 → 相机」允许本工具。")
                self.discoverAppleDevices()
            }
        }
    }

    @objc private func openQuickTime() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/QuickTime Player.app"))
        show("QuickTime 备用：文件 → 新建影片录制 → 选择已连接的 iPhone 或 iPad。")
    }

    private func discoverAppleDevices() {
        guard !discoveringApple else { return }
        discoveringApple = true
        appleDiscoveryQueue.async {
            let found = IOSCapture.devices().map { Device(platform: "iOS", id: $0.uniqueID, name: $0.localizedName) }
            DispatchQueue.main.async {
                self.discoveringApple = false
                self.appleDevices = found
                self.updateDevices()
            }
        }
    }

    private func updateDevices() {
        let old = selected
        let next = (hardware + appleDevices).sorted { ($0.platform, $0.name, $0.id) < ($1.platform, $1.name, $1.id) }
        if next != devices || chooser.numberOfItems == 0 {
            devices = next
            chooser.removeAllItems()
            if devices.isEmpty { chooser.addItem(withTitle: "没有可用设备") }
            else { chooser.addItems(withTitles: devices.map(\.title)) }
            if let old, let index = devices.firstIndex(where: { $0.platform == old.platform && $0.id == old.id }) {
                chooser.selectItem(at: index)
            }
        }
        updateButtons()
    }

    @objc private func refresh() {
        guard !refreshing, !busy else { return }
        refreshing = true
        updateButtons()
        discoverAppleDevices()
        show("正在查找已连接的设备…")
        DispatchQueue.global(qos: .userInitiated).async {
            var found: [Device] = []
            var warnings: [String] = []
            for platform in ["Android", "HarmonyOS"] {
                do {
                    let list = try self.command([platform, "list"])
                    for line in list.split(separator: "\n") {
                        let fields = line.split(separator: "\t", maxSplits: 1)
                        guard let id = fields.first else { continue }
                        found.append(Device(platform: platform, id: String(id), name: fields.count > 1 ? String(fields[1]) : ""))
                    }
                } catch { warnings.append(platform == "Android" ? "安卓未就绪" : "鸿蒙未就绪") }
            }
            DispatchQueue.main.async {
                self.hardware = found
                self.refreshing = false
                self.updateDevices()
                let notes = warnings.isEmpty ? "" : "（\(warnings.joined(separator: "、"))）"
                self.show(self.devices.isEmpty ? "未找到可用设备。解锁后确认调试或信任，再点刷新。\(notes)" : "已找到 \(self.devices.count) 台设备。\(notes)")
                if self.recording != nil { self.show("录屏已开始或等待保存。请点「\(self.stopButton.title)」。") }
            }
        }
    }

    private func command(_ args: [String]) throws -> String {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("device-capture-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw CaptureError("无法创建采集命令的临时日志。")
        }
        defer { try? FileManager.default.removeItem(at: output) }
        let log = try FileHandle(forUpdating: output)
        defer { try? log.close() }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [bridge.path] + args
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = log
        task.standardError = log
        let finished = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in finished.signal() }
        try task.run()

        let seconds = args[1] == "list" ? 6 : (args[1] == "export" ? 240 : 30)
        guard finished.wait(timeout: .now() + .seconds(seconds)) == .success else {
            if task.isRunning {
                task.terminate()
                if finished.wait(timeout: .now() + .seconds(1)) == .timedOut, task.isRunning {
                    kill(task.processIdentifier, SIGKILL)
                }
            }
            throw CaptureError("\(args[0]) 设备命令超时。请检查 USB 连接后重试。")
        }
        try log.seek(toOffset: 0)
        let data = try log.readToEnd() ?? Data()
        let result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard task.terminationStatus == 0 else {
            throw CaptureError(result.isEmpty ? "设备命令失败。" : String(result.suffix(420)))
        }
        return result
    }

    private func invoke(_ device: Device, _ action: String, _ file: URL, pid: String = "", complete: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try self.command([device.platform, action, device.id, file.lastPathComponent, file.path, pid]) }
            DispatchQueue.main.async { complete(result) }
        }
    }

    private func output(for device: Device, suffix: String) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return folder.appendingPathComponent("\(device.platform.lowercased())-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(6)).\(suffix)")
    }

    private func withIOSPermission(_ operation: @escaping () -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { allowed in
            DispatchQueue.main.async {
                guard allowed else { self.finishError(CaptureError("请在系统设置中允许相机访问，用于读取 USB 连接的 iOS 屏幕。")); return }
                do { try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true); operation() }
                catch { self.finishError(error) }
            }
        }
    }

    @objc private func capturePhoto() {
        guard let device = selected, !busy, recording == nil else { return }
        let file = output(for: device, suffix: device.platform == "HarmonyOS" ? "jpeg" : "png")
        setBusy(true, "正在截图…")
        if device.platform == "iOS" {
            withIOSPermission {
                self.ios = IOSCapture()
                self.ios?.screenshot(device.id, file: file) { result in
                    self.ios = nil
                    self.finishFile(result)
                }
            }
        } else { invoke(device, "screenshot", file) { self.finishFile($0.map { _ in file }) } }
    }

    @objc private func startRecording() {
        guard let device = selected, !busy, recording == nil else { return }
        let file = output(for: device, suffix: device.platform == "iOS" ? "mov" : "mp4")
        setBusy(true, "正在启动录屏…")
        if device.platform == "iOS" {
            withIOSPermission {
                self.ios = IOSCapture()
                self.ios?.record(device.id, file: file, started: { result in
                    switch result {
                    case .success: self.setRecording(Recording(device: device, file: file)); self.setBusy(false, "正在录屏。完成操作后点「结束并保存」。")
                    case .failure(let error): self.ios = nil; self.finishError(error)
                    }
                }, finished: { result in
                    self.ios = nil
                    self.setRecording(nil)
                    self.finishFile(result)
                })
            }
        } else {
            invoke(device, "start", file) { result in
                switch result {
                case .success(let pid):
                    self.setRecording(Recording(device: device, file: file, pid: pid))
                    let limit = device.platform == "Android" ? " 安卓默认约 3 分钟自动停录。" : ""
                    self.setBusy(false, "正在录屏。完成操作后点「结束并保存」。" + limit)
                case .failure(let error): self.finishError(error)
                }
            }
        }
    }

    @objc private func stopRecording() {
        guard let active = recording, !busy else { return }
        setBusy(true, "正在结束录屏并保存…")
        if active.device.platform == "iOS" { ios?.stop(); return }
        if active.stopped { export(active); return }
        invoke(active.device, "stop", active.file, pid: active.pid) { result in
            switch result {
            case .success:
                var stopped = active
                stopped.stopped = true
                self.setRecording(stopped)
                self.export(stopped)
            case .failure(let error): self.finishError(error)
            }
        }
    }

    private func export(_ active: Recording) {
        invoke(active.device, "export", active.file) { result in
            if case .success = result { self.setRecording(nil) }
            self.finishFile(result.map { _ in active.file })
        }
    }

    private func setRecording(_ value: Recording?) {
        recording = value
        if let value, value.device.platform != "iOS", let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        } else { UserDefaults.standard.removeObject(forKey: defaultsKey) }
        updateButtons()
    }

    private func restoreRecording() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey) {
            recording = try? JSONDecoder().decode(Recording.self, from: data)
        }
    }

    @objc private func selectDevice() { updateButtons() }

    private func updateButtons() {
        chooser.isEnabled = !busy && recording == nil && !devices.isEmpty
        refreshButton.isEnabled = !busy && !refreshing
        photoButton.isEnabled = !busy && !refreshing && recording == nil && selected != nil
        startButton.isEnabled = photoButton.isEnabled
        stopButton.isEnabled = !busy && recording != nil
        stopButton.title = recording?.stopped == true ? "重新保存录屏" : "结束并保存"
    }

    private func setBusy(_ value: Bool, _ text: String) { busy = value; show(text); updateButtons() }
    private func show(_ text: String) { state.stringValue = text }

    private func finishError(_ error: Error) { setBusy(false, error.localizedDescription) }

    private func finishFile(_ result: Result<URL, Error>) {
        switch result {
        case .success(let file): lastFile = file; setBusy(false, "已保存到桌面 DeviceCaptures：\(file.lastPathComponent)")
        case .failure(let error): finishError(error)
        }
    }

    @objc private func openFolder() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch { finishError(error) }
    }

    @objc private func viewLatest() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)) ?? []
        let latest = files.filter { ["png", "jpeg", "mp4", "mov"].contains($0.pathExtension) }.max {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
        if let file = latest ?? lastFile, FileManager.default.fileExists(atPath: file.path) { NSWorkspace.shared.open(file) }
        else { show("还没有可查看的截图或录屏。") }
    }

    func applicationWillTerminate(_ note: Notification) {
        if var original = originalWiredCapture {
            var address = CMIOObjectPropertyAddress(mSelector: wiredCaptureSelector,
                mScope: .init(kCMIOObjectPropertyScopeGlobal), mElement: .init(kCMIOObjectPropertyElementMain))
            _ = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, 4, &original)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if busy || recording?.device.platform == "iOS" {
            show("请先完成采集或结束并保存录屏。")
            return .terminateCancel
        }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window.makeKeyAndOrderFront(nil) }
        return true
    }
}

let app = NSApplication.shared
let controller = CaptureApp()
app.delegate = controller
app.setActivationPolicy(.regular)
app.run()
