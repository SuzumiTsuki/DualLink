import CryptoKit
import ActivityKit
import SwiftUI
import Combine
import CoreBluetooth

let serviceID = CBUUID(string:"DDA10001-9302-4E5F-B3EA-65F0A51241ED")
let channelID = CBUUID(string:"DDA10002-9302-4E5F-B3EA-65F0A51241ED")

let signalID = CBUUID(string:"DDA10003-9302-4E5F-B3EA-65F0A51241ED")

final class Radio: NSObject, ObservableObject, CBPeripheralManagerDelegate, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var status = "请选择角色"
    @Published var received = ""
    @Published var ready = false
    @Published var active = false
    @Published var broadcasting = false
    @Published var messages = [String]()
    @Published var remote = "—"
    @Published var local = "—"
    @Published var notice = ""
    @Published var sending = false
    @Published var events = [String]()
    @Published var islandError = ""
    @Published var islandStatus = "未运行"
    private let secureService = CBUUID(string:"DDA10701-9302-4E5F-B3EA-65F0A51241ED")
    private var key: SymmetricKey?
    private var recvCounter: UInt64 = 0
    private var sentCounter: UInt64 = 0
    private var wanted: CBUUID { key == nil ? serviceID : secureService }
    func join(_ code:String) {
        let clean = code.filter { !$0.isWhitespace && $0 != "-" }
        guard clean.utf8.count == 32, clean.allSatisfy({$0.isHexDigit}) else {
            status = "请输入安卓显示的 32 位连接码"; return
        }
        var bytes = Data()
        for i in stride(from:0,to:32,by:2) {
            guard let b = UInt8(clean.dropFirst(i).prefix(2),radix:16) else { return }
            bytes.append(b)
        }
        start(false,secret:SymmetricKey(data:bytes))
    }
    func secureFrame(_ text:String)->Data? {
        guard let key else { return nil }
        var n = (sentCounter + 1).bigEndian
        let packet = withUnsafeBytes(of:&n) { Data($0) } + Data(text.utf8)
        guard let result = try? AES.GCM.seal(packet,using:key,authenticating:Data("DL7-I".utf8)).combined else { return nil }
        sentCounter += 1
        return result
    }
    func decode(_ packet:Data)->String? {
        guard let key else { return String(decoding:packet,as:UTF8.self) }
        guard let box = try? AES.GCM.SealedBox(combined:packet),
              let plain = try? AES.GCM.open(box,using:key,authenticating:Data("DL7-A".utf8)),
              plain.count > 8, plain.count <= 4104 else { return nil }
        let n = plain.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard n > recvCounter else { return nil }
        recvCounter = n
        return String(data:plain.dropFirst(8),encoding:.utf8)
    }
    var foreground = true
    var signal: CBMutableCharacteristic?
    var listening: CBCentral?
    var subscribed = false
    var pendingRead = false
    var resuming: TimeInterval = 0
    var demo = false
    var demoTask: Task<Void,Never>?
    var hasExtension: Bool {
        guard let url = Bundle.main.builtInPlugInsURL,
              let files = try? FileManager.default.contentsOfDirectory(at:url,includingPropertiesForKeys:nil) else { return false }
        return files.contains { $0.pathExtension == "appex" && Bundle(url:$0)?.object(forInfoDictionaryKey:"CFBundleExecutable") as? String == "LinkIsland" }
    }
    func testIsland() {
        demoTask?.cancel()
        demo = !ready
        refreshIsland()
        if demo {
            demoTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds:30_000_000_000)
                guard !Task.isCancelled, let self else { return }
                self.demo = false
                self.refreshIsland()
            }
        }
    }
    func onPhase(_ phase: ScenePhase) {
        foreground = phase == .active
        guard foreground else {
            if phase == .background { log("进入后台，等待蓝牙事件") }
            return
        }
        resuming = now + 12
        if ready {
            log("返回前台，重新检查链路")
            if broadcasting { wake() } else { pendingRead = true; poll() }
        }
        tick()
        refreshIsland()
    }
    func wake() {
        guard let signal, let listening, client == listening.identifier, !queue.isEmpty else { return }
        _ = host.updateValue(Data([2]),for:signal,onSubscribedCentrals:[listening])
    }
    func peripheralManagerIsReady(toUpdateSubscribers peripheral:CBPeripheralManager) { wake() }
    func peripheralManager(_ peripheral:CBPeripheralManager,central:CBCentral,didSubscribeTo characteristic:CBCharacteristic) {
        guard broadcasting, characteristic.uuid == signalID, client == nil || client == central.identifier else { return }
        listening = central
        client = central.identifier
        host.stopAdvertising()
        online()
        log("已建立加密事件订阅")
        wake()
    }
    func peripheralManager(_ peripheral:CBPeripheralManager,central:CBCentral,didUnsubscribeFrom characteristic:CBCharacteristic) {
        guard characteristic.uuid == signalID, listening?.identifier == central.identifier else { return }
        listening = nil
        if broadcasting { start(true); log("订阅已断开，恢复广播") }
    }
    var hosted: CBMutableService?
    var heartbeat: Timer?
    var candidate: UUID?
    var samples = 0
    var first: TimeInterval = 0
    var last: TimeInterval = 0
    var total = 0
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    func log(_ text:String) {
        events.insert(Date().formatted(date:.omitted,time:.standard)+"  "+text, at:0)
        if events.count > 40 { events.removeLast() }
    }
    func battery() {
        let v = UIDevice.current.batteryLevel
        local = v < 0 ? "—" : "\(Int((v*100).rounded()))%"
    }
    func online() {
        last = now
        if !ready { ready = true; status = "已连接"; log(status); refreshIsland() }
    }
    func tick() {
        let old = local
        battery()
        if old != local { refreshIsland() }
        if key != nil && !ready && now-last > 45 { stop("验证超时，请重新广播并输入新连接码"); return }
        if ready && foreground && UIApplication.shared.applicationState == .active && now > resuming && !subscribed && listening == nil && now-last > 10 {
            if broadcasting { start(true); log("对端超时，恢复广播") }
            else { stop("对端超时") }
        }
    }
    func refreshIsland() {
        if #available(iOS 16.2, *) { syncIsland() }
    }
    @available(iOS 16.2, *)
    func syncIsland() {
        let activities = Activity<LinkAttributes>.activities
        if (!ready && !demo) || UserDefaults.standard.object(forKey:"island") as? Bool == false {
            islandStatus = "未运行"
            islandError = ""
            for a in activities { Task { await a.end(nil,dismissalPolicy:.immediate) } }
            return
        }
        guard hasExtension else { islandError = "未检测到 LinkIsland 扩展。请重新安装并保留 App Extensions。"; return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { islandError = "请在系统设置允许实时活动"; return }
        let state = LinkAttributes.ContentState(status:ready ? status : "实时活动测试", power:remote == "—" ? local : remote,total:total)
        let content = ActivityContent(state:state,staleDate:demo && !ready ? Date().addingTimeInterval(30) : nil)
        islandError = ""
        if let a = activities.first(where: { $0.activityState == .active || $0.activityState == .stale }) {
            islandStatus = "系统活动已启动"
            Task { await a.update(content) }
        }
        else {
            guard UIApplication.shared.applicationState == .active else { islandStatus = "回到前台后启动"; return }
            do {
                _ = try Activity.request(attributes:LinkAttributes(),content:content,pushType:nil)
                islandStatus = "系统已接受请求"
                log("已请求实时活动")
            }
            catch {
                islandError = String(describing:error) + " · " + (error as NSError).domain + " " + String((error as NSError).code)
                islandStatus = "系统拒绝请求"
                log(islandError)
            }
        }
    }
    var host: CBPeripheralManager!
    var scanner: CBCentralManager!
    var peer: CBPeripheral?
    var channel: CBCharacteristic?
    var client: UUID?
    var queue = [Data]()
    var input = Data()
    var busy = false
    var timer: Timer?

    override init() {
        super.init()
        host = CBPeripheralManager(delegate:self, queue:nil)
        scanner = CBCentralManager(delegate:self, queue:nil)
        UIDevice.current.isBatteryMonitoringEnabled = true
        battery()
        refreshIsland()
    }
    func stop(_ reason:String) {
        key = nil; recvCounter = 0; sentCounter = 0
        timer?.invalidate()
        heartbeat?.invalidate()
        active = false
        hosted = nil
        listening = nil
        signal = nil
        pendingRead = false
        subscribed = false
        demo = false
        demoTask?.cancel()
        broadcasting = false
        candidate = nil
        samples = 0
        remote = "—"
        sending = false
        notice = ""
        peer?.delegate = nil
        if scanner.state == .poweredOn {
            scanner.stopScan()
            if let p = peer { scanner.cancelPeripheralConnection(p) }
        }
        if host.state == .poweredOn { host.stopAdvertising(); host.removeAllServices() }
        client = nil
        peer = nil
        channel = nil
        busy = false
        ready = false
        input.removeAll()
        queue.removeAll()
        status = reason
        refreshIsland()
        if reason != "请开启蓝牙" { log(reason) }
    }
    func peripheralManagerDidUpdateState(_ peripheral:CBPeripheralManager) {
        if peripheral.state != .poweredOn { stop("请检查蓝牙和权限") }
    }
    func centralManagerDidUpdateState(_ central:CBCentralManager) {
        if central.state != .poweredOn { stop("请检查蓝牙和权限") }
    }
    func start(_ broadcast:Bool,secret:SymmetricKey? = nil) {
        stop("请开启蓝牙")
        guard scanner.state == .poweredOn, host.state == .poweredOn else { return }
        key = secret
        if secret != nil { last = now }
        active = true
        broadcasting = broadcast
        heartbeat = Timer.scheduledTimer(withTimeInterval:1,repeats:true) { [weak self] _ in self?.tick() }
        if broadcast {
            status = "等待对方连接"
            let s = CBMutableService(type:serviceID,primary:true)
            s.characteristics = [CBMutableCharacteristic(type:channelID,properties:[.read,.write],value:nil,permissions:[.readEncryptionRequired,.writeEncryptionRequired])]
            let notify = CBMutableCharacteristic(type:signalID,properties:[.indicate,.indicateEncryptionRequired],value:nil,permissions:[])
            signal = notify
            s.characteristics = (s.characteristics ?? []) + [notify]
            hosted = s
            host.add(s)
        } else {
            status = "搜索中"
            scanner.scanForPeripherals(withServices:[wanted])
        }
    }
    func peripheralManager(_ peripheral:CBPeripheralManager,didAdd service:CBService,error:Error?) {
        guard broadcasting, service.uuid == serviceID else { return }
        guard error == nil else { stop("服务启动失败"); return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey:[serviceID]])
    }
    func peripheralManagerDidStartAdvertising(_ peripheral:CBPeripheralManager,error:Error?) {
        guard broadcasting, !ready else { return }
        if let error { stop(error.localizedDescription); return }
        status = "广播中，等待连接"
        log(status)
    }
    func receive(_ frame:Data) {
        guard let flag = frame.first, frame.count <= 20, flag <= 1 else { return }
        input.append(frame.dropFirst())
        if input.count > (key == nil ? 4096 : 4132) { stop("消息过长"); return }
        if flag == 1 {
            guard let message = decode(input) else { stop("验证失败，请核对连接码并重新广播"); return }
            input.removeAll()
            if key != nil && !ready && recvCounter == 1 {
                guard message == "DL7-HELLO", let ack = secureFrame("DL7-ACK") else { stop("握手无效"); return }
                enqueue(Array(ack))
                status = "正在验证安卓端"
                return
            }
            if key != nil && recvCounter == 2 {
                guard message == "DL7-READY" else { stop("对端未完成确认"); return }
                online()
                return
            }
            guard ready else { stop("未验证的会话"); return }
            received = message
            messages.insert(received,at:0)
            if messages.count > 30 { messages.removeLast() }
            if received.contains("电量"), let percent = received.split(separator:" ").last,
               percent.last == "%", let value = Int(percent.dropLast()), (0...100).contains(value) {
                remote = String(value)+"%"
            }
            total += 1
            refreshIsland()
            input.removeAll()
        }
    }
    func send(_ text:String) {
        let bytes = Array(text.utf8)
        guard ready, !bytes.isEmpty, bytes.count <= 4096, queue.isEmpty else { notice = "请检查连接、消息长度或等待发送完成"; return }
        if key != nil {
            guard let sealed = secureFrame(text) else { notice = "消息加密失败"; return }
            enqueue(Array(sealed))
        } else { enqueue(bytes) }
        sending = true
        notice = "发送中"
        if broadcasting { wake() } else if subscribed { poll() }
    }
    func enqueue(_ bytes:[UInt8]) {
        for i in stride(from:0,to:bytes.count,by:19) {
            let end = min(i+19,bytes.count)
            queue.append(Data([UInt8(end == bytes.count ? 1 : 0)] + Array(bytes[i..<end])))
        }
    }
    func sent() {
        if queue.isEmpty && sending {
            sending = false
            notice = "已传出，请在对端核对"
            total += 1
            refreshIsland()
        }
    }
    func peripheralManager(_ peripheral:CBPeripheralManager,didReceiveRead request:CBATTRequest) {
        let id = request.central.identifier
        guard broadcasting, request.characteristic.uuid == channelID,
              request.offset == 0, client == nil || client == id else {
            peripheral.respond(to:request,withResult:.unlikelyError); return
        }
        if client == nil {
            if candidate != id || now-last > 1.5 {
                candidate = id
                first = now
                samples = 0
                log("检测到读取，等待连续轮询")
            }
            last = now
            samples += 1
            guard samples >= 4, now-first >= 0.35 else {
                request.value = Data([2])
                peripheral.respond(to:request,withResult:.success)
                return
            }
            client = id
            peripheral.stopAdvertising()
        }
        online()
        request.value = queue.isEmpty ? Data([2]) : queue.removeFirst()
        sent()
        peripheral.respond(to:request,withResult:.success)
    }
    func peripheralManager(_ peripheral:CBPeripheralManager,didReceiveWrite requests:[CBATTRequest]) {
        guard let r = requests.first else { return }
        guard broadcasting, requests.count == 1, r.characteristic.uuid == channelID,
              let d = r.value, (2...20).contains(d.count), d[0] <= 1,
              client == r.central.identifier || (client == nil && candidate == r.central.identifier && now-last < 1.5) else {
            peripheral.respond(to:r,withResult:.writeNotPermitted); return
        }
        client = r.central.identifier
        peripheral.stopAdvertising()
        online()
        receive(d)
        peripheral.respond(to:r,withResult:.success)
    }
    func centralManager(_ central:CBCentralManager,didDiscover peripheral:CBPeripheral,advertisementData:[String:Any],rssi RSSI:NSNumber) {
        guard active, !broadcasting, peer == nil else { return }
        central.stopScan()
        peer = peripheral
        peripheral.delegate = self
        status = key == nil ? "连接中，请核对配对请求" : "正在建立加密会话"
        central.connect(peripheral)
    }
    func centralManager(_ central:CBCentralManager,didConnect peripheral:CBPeripheral) {
        guard peer === peripheral else { return }
        peripheral.discoverServices([wanted])
    }
    func centralManager(_ central:CBCentralManager,didDisconnectPeripheral peripheral:CBPeripheral,error:Error?) {
        if peer === peripheral { stop("连接已断开 · " + (error?.localizedDescription ?? "无系统错误")) }
    }
    func centralManager(_ central:CBCentralManager,didFailToConnect peripheral:CBPeripheral,error:Error?) {
        if peer === peripheral { stop("连接失败") }
    }
    func peripheral(_ peripheral:CBPeripheral,didDiscoverServices error:Error?) {
        guard let s = peripheral.services?.first(where:{$0.uuid == self.wanted}) else { stop("找不到服务"); return }
        peripheral.discoverCharacteristics([channelID,signalID],for:s)
    }
    func peripheral(_ peripheral:CBPeripheral,didDiscoverCharacteristicsFor service:CBService,error:Error?) {
        guard let c = service.characteristics?.first(where:{$0.uuid == channelID}) else { stop("通道不可用"); return }
        channel = c
        if key == nil, let s = service.characteristics?.first(where:{$0.uuid == signalID}) {
            peripheral.setNotifyValue(true,for:s)
        } else { legacyPoll() }
    }
    func peripheral(_ peripheral:CBPeripheral,didUpdateNotificationStateFor characteristic:CBCharacteristic,error:Error?) {
        guard peer === peripheral, characteristic.uuid == signalID else { return }
        if error != nil || !characteristic.isNotifying {
            subscribed = false
            log("订阅不可用，改为轮询")
            legacyPoll()
            return
        }
        subscribed = true
        timer?.invalidate()
        pendingRead = true
        poll()
    }
    func legacyPoll() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval:0.15,repeats:true) { [weak self] _ in self?.poll() }
    }
    func poll() {
        guard !busy, let p = peer, let c = channel else { return }
        busy = true
        if let d = queue.first { p.writeValue(d,for:c,type:.withResponse) }
        else { pendingRead = false; p.readValue(for:c) }
    }
    func peripheral(_ peripheral:CBPeripheral,didUpdateValueFor characteristic:CBCharacteristic,error:Error?) {
        guard peripheral === peer else { return }
        if characteristic.uuid == signalID {
            pendingRead = true
            poll()
            return
        }
        guard error == nil, let d = characteristic.value else { stop("读取失败 · " + (error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "空响应")); return }
        busy = false
        if key == nil || ready { online() }
        receive(d)
        if subscribed && (pendingRead || !queue.isEmpty || d.first == 0) { poll() }
    }
    func peripheral(_ peripheral:CBPeripheral,didWriteValueFor characteristic:CBCharacteristic,error:Error?) {
        guard peripheral === peer, !queue.isEmpty else { return }
        guard error == nil else { stop("发送失败"); return }
        queue.removeFirst()
        busy = false
        if key == nil || ready { online() }
        sent()
        if subscribed && (pendingRead || !queue.isEmpty) { poll() }
    }
}


@main struct DualLinkApp: App {
    @StateObject private var radio = Radio()
    var body: some Scene {
        WindowGroup {
            if #available(iOS 26.0, *) { Dashboard(r:radio) }
            else { Legacy(r:radio) }
        }
    }
}
struct Legacy: View {
    @ObservedObject var r: Radio
    @State private var text = ""
    var body: some View {
        Form {
            Text(r.status)
            Button("广播"){r.start(true)}
            Button("搜索"){r.start(false)}
            Button("停止"){r.stop("已停止")}
            TextField("文本",text:$text)
            Button("发送"){r.send(text)}
            Button("分享电量"){r.send("电量 "+r.local)}
            Text(r.received).textSelection(.enabled)
        }
    }
}
@available(iOS 26.0, *)
struct Dashboard: View {
    @ObservedObject var r: Radio
    @State private var tab = 0
    @State private var pairingCode = ""
    @State private var draft = ""
    @AppStorage("primary") var primary = true
    @AppStorage("island") var island = true
    @AppStorage("vibrate") var vibrate = true
    @AppStorage("lost") var lost = true
    @AppStorage("autoBattery") var autoBattery = false
    @Environment(\.scenePhase) var phase
    let pulse = Timer.publish(every:60,on:.main,in:.common).autoconnect()
    var body: some View {
        TabView(selection:$tab) {
            Tab("主页",systemImage:"house.fill",value:0) { home }
            Tab("模块",systemImage:"square.grid.2x2.fill",value:1) { modules }
            Tab("设置",systemImage:"gearshape.fill",value:2) { settings }
        }
        .tint(.teal)
        .onChange(of:r.ready) { old, new in
            if new && autoBattery { share() }
            if old && !new && lost && r.status != "已停止" { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
        }
        .onChange(of:r.messages) { _, items in
            if vibrate && !items.isEmpty { UIImpactFeedbackGenerator(style:.light).impactOccurred() }
        }
        .onChange(of:island) { r.refreshIsland() }
        .onChange(of:phase) { r.onPhase(phase) }
        .onReceive(pulse) { _ in
            if r.ready { r.refreshIsland(); if autoBattery && !r.sending { share() } }
        }
    }
    func share() { if r.local != "—" { r.send("电量 "+r.local) } }
    func panel<Content:View>(_ name:String,_ icon:String,@ViewBuilder content:()->Content) -> some View {
        VStack(alignment:.leading,spacing:14) {
            Label(name,systemImage:icon).font(.headline)
            content()
        }
        .frame(maxWidth:.infinity,alignment:.leading).padding(18)
        .glassEffect(.regular,in:.rect(cornerRadius:26))
    }
    func power(_ label:String,_ value:String) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.system(.title,design:.rounded,weight:.semibold)).monospacedDigit()
            ProgressView(value:(Double(value.dropLast()) ?? 0)/100)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    var home: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing:16) {
                    panel("电量看板","battery.75percent") {
                        HStack(spacing:26) {
                            power(primary ? "本机 · 主力机" : "本机 · 备用机",r.local)
                            power("对端 · 最近上报",r.remote)
                        }
                        Button("分享本机电量",systemImage:"arrow.up.circle"){share()}
                            .buttonStyle(.glass).disabled(!r.ready || r.sending)
                    }
                    panel("连接","antenna.radiowaves.left.and.right") {
                        HStack {
                            Circle().fill(r.ready ? Color.green : r.active ? Color.orange : Color.gray).frame(width:10,height:10)
                            Text(r.status).font(.subheadline)
                            Spacer()
                            if r.active { Text(r.broadcasting ? "广播端" : "搜索端").font(.caption).foregroundStyle(.secondary) }
                        }
                        if r.active {
                            Button(r.ready ? "断开连接" : "停止",role:.destructive){r.stop("已停止")}.buttonStyle(.glass)
                        } else {
                            HStack {
                                Button("广播",systemImage:"dot.radiowaves.left.and.right"){r.start(true)}.buttonStyle(.glassProminent)
                                Button("搜索",systemImage:"magnifyingglass"){r.start(false)}.buttonStyle(.glass)
                            }.controlSize(.large)
                        }
                        if !r.active {
                            SecureField("安卓 0.7 一次性连接码",text:$pairingCode)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
                            Button("用连接码搜索安卓",systemImage:"lock.shield") {
                                r.join(pairingCode)
                                if r.active { pairingCode = "" }
                            }.buttonStyle(.glassProminent).disabled(pairingCode.isEmpty)
                        }
                        Button("文本互传",systemImage:"paperplane"){tab=1}
                        if !r.messages.isEmpty { Text(r.received).lineLimit(2).textSelection(.enabled) }
                    }
                    panel("本机角色","iphone.gen3") {
                        Picker("本机角色",selection:$primary) { Text("主力机").tag(true);Text("备用机").tag(false) }.pickerStyle(.segmented)
                        Text("角色仅标记本机用途，两种角色都可以广播或搜索。").font(.caption).foregroundStyle(.secondary)
                    }
                    panel("通知镜像","bell.badge") {
                        Toggle("收到文本时轻触反馈",isOn:$vibrate)
                        Text("当前仅接收 DualLink 消息，未接入其他应用通知。").font(.footnote).foregroundStyle(.secondary)
                    }
                    panel("音乐控制","waveform") {
                        Text("当前 BLE 协议暂不支持远程播放控制。").font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding()
            }.background(LinearGradient(colors:[.teal.opacity(0.20),.cyan.opacity(0.06),.indigo.opacity(0.14)],startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea())
            .navigationTitle("DualLink")
        }
    }
    var modules: some View {
        NavigationStack {
            List {
                Section("文本互传") {
                    TextField("输入或粘贴文本",text:$draft,axis:.vertical).lineLimit(2...6)
                    HStack {
                        Text("\(draft.utf8.count) / 4096 B").font(.caption)
                        Spacer()
                        Button("发送",systemImage:"paperplane.fill"){r.send(draft)}.buttonStyle(.glassProminent)
                            .disabled(!r.ready || r.sending || draft.isEmpty || draft.utf8.count > 4096)
                    }
                    Text(r.notice.isEmpty ? r.status : r.notice).font(.footnote).foregroundStyle(.secondary)
                }
                Section("电量与防丢") {
                    Toggle("连接后每分钟分享电量",isOn:$autoBattery)
                    Toggle("意外断开时震动",isOn:$lost)
                    Text("后台由系统调度，自动分享仅在前台定时执行。自动分享会通过文本通道发送电量。").font(.caption).foregroundStyle(.secondary)
                }
                Section("最近收到 · 仅保留在内存中") {
                    if r.messages.isEmpty { Text("暂无消息").foregroundStyle(.secondary) }
                    ForEach(Array(r.messages.enumerated()),id:\.offset) { item in
                        Text(item.element).textSelection(.enabled).contextMenu {
                            Button("复制"){UIPasteboard.general.string=item.element}
                        }
                    }
                    if !r.messages.isEmpty { Button("清空记录",role:.destructive){r.messages=[];r.received=""} }
                }
            }.navigationTitle("模块").scrollDismissesKeyboard(.interactively)
        }
    }
    var settings: some View {
        NavigationStack {
            Form {
                Section("实时活动") {
                    Toggle("灵动岛与锁屏",isOn:$island)
                    Text("连接后显示对端最近上报的电量，未上报时显示本机电量。").font(.footnote)
                    LabeledContent("主程序支持声明",value:(Bundle.main.object(forInfoDictionaryKey:"NSSupportsLiveActivities") as? Bool == true) ? "已启用" : "缺失")
                    LabeledContent("系统许可",value:ActivityAuthorizationInfo().areActivitiesEnabled ? "允许" : "关闭")
                    LabeledContent("扩展",value:r.hasExtension ? "已安装" : "未检测到")
                    LabeledContent("实时活动状态",value:r.islandStatus)
                    Button(r.ready ? "刷新实时活动" : "测试实时活动（30 秒）"){r.testIsland()}.disabled(!island)
                    Text("测试后回到主屏幕或锁屏查看。安装时请保留 LinkIsland 扩展。").font(.caption)
                    if !r.islandError.isEmpty { Text(r.islandError).foregroundStyle(.orange) }
                }
                Section("连接诊断") {
                    Text("连续轮询或有效写入后确认连接。轮询模式前台超过 10 秒无通信，广播端会重新等待连接。")
                    ForEach(Array(r.events.enumerated()),id:\.offset) { item in Text(item.element).font(.caption.monospacedDigit()) }
                }
                Section("关于") { LabeledContent("DualLink",value:"0.4 · BLE");Text("搜索会连接首台匹配设备，请核对配对请求。") }
            }.navigationTitle("设置")
        }
    }
}


