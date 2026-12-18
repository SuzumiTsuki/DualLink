import ActivityKit

struct LinkAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var status: String
        var power: String
        var total: Int
    }
}

import SwiftUI
import Combine
import CoreBluetooth

let serviceID = CBUUID(string:"DDA10001-9302-4E5F-B3EA-65F0A51241ED")
let channelID = CBUUID(string:"DDA10002-9302-4E5F-B3EA-65F0A51241ED")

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
        if ready && now-last > 6 {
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
        if !ready || UserDefaults.standard.object(forKey:"island") as? Bool == false {
            for a in activities { Task { await a.end(nil,dismissalPolicy:.immediate) } }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { islandError = "请在系统设置允许实时活动"; return }
        let state = LinkAttributes.ContentState(status:status, power:remote == "—" ? local : remote,total:total)
        let content = ActivityContent(state:state,staleDate:Date().addingTimeInterval(120))
        islandError = ""
        if let a = activities.first { Task { await a.update(content) } }
        else {
            do { _ = try Activity.request(attributes:LinkAttributes(),content:content,pushType:nil) }
            catch { islandError = error.localizedDescription }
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
        timer?.invalidate()
        heartbeat?.invalidate()
        active = false
        hosted = nil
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
    func start(_ broadcast:Bool) {
        stop("请开启蓝牙")
        guard scanner.state == .poweredOn, host.state == .poweredOn else { return }
        active = true
        broadcasting = broadcast
        heartbeat = Timer.scheduledTimer(withTimeInterval:1,repeats:true) { [weak self] _ in self?.tick() }
        if broadcast {
            status = "等待对方连接"
            let s = CBMutableService(type:serviceID,primary:true)
            s.characteristics = [CBMutableCharacteristic(type:channelID,properties:[.read,.write],value:nil,permissions:[.readEncryptionRequired,.writeEncryptionRequired])]
            hosted = s
            host.add(s)
        } else {
            status = "搜索中"
            scanner.scanForPeripherals(withServices:[serviceID])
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
        if input.count > 4096 { stop("消息过长"); return }
        if flag == 1 {
            received = String(decoding:input,as:UTF8.self)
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
        for i in stride(from:0,to:bytes.count,by:19) {
            let end = min(i+19,bytes.count)
            queue.append(Data([UInt8(end == bytes.count ? 1 : 0)] + Array(bytes[i..<end])))
        }
        sending = true
        notice = "发送中"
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
        status = "连接中，请核对配对请求"
        central.connect(peripheral)
    }
    func centralManager(_ central:CBCentralManager,didConnect peripheral:CBPeripheral) {
        guard peer === peripheral else { return }
        peripheral.discoverServices([serviceID])
    }
    func centralManager(_ central:CBCentralManager,didDisconnectPeripheral peripheral:CBPeripheral,error:Error?) {
        if peer === peripheral { stop("连接已断开") }
    }
    func centralManager(_ central:CBCentralManager,didFailToConnect peripheral:CBPeripheral,error:Error?) {
        if peer === peripheral { stop("连接失败") }
    }
    func peripheral(_ peripheral:CBPeripheral,didDiscoverServices error:Error?) {
        guard let s = peripheral.services?.first(where:{$0.uuid == serviceID}) else { stop("找不到服务"); return }
        peripheral.discoverCharacteristics([channelID],for:s)
    }
    func peripheral(_ peripheral:CBPeripheral,didDiscoverCharacteristicsFor service:CBService,error:Error?) {
        guard let c = service.characteristics?.first(where:{$0.uuid == channelID}) else { stop("通道不可用"); return }
        channel = c
        timer = Timer.scheduledTimer(withTimeInterval:0.15,repeats:true) { [weak self] _ in self?.poll() }
    }
    func poll() {
        guard !busy, let p = peer, let c = channel else { return }
        busy = true
        if let d = queue.first { p.writeValue(d,for:c,type:.withResponse) }
        else { p.readValue(for:c) }
    }
    func peripheral(_ peripheral:CBPeripheral,didUpdateValueFor characteristic:CBCharacteristic,error:Error?) {
        guard peripheral === peer else { return }
        guard error == nil, let d = characteristic.value else { stop("读取失败，请重新配对"); return }
        busy = false
        online()
        receive(d)
    }
    func peripheral(_ peripheral:CBPeripheral,didWriteValueFor characteristic:CBCharacteristic,error:Error?) {
        guard peripheral === peer, !queue.isEmpty else { return }
        guard error == nil else { stop("发送失败"); return }
        queue.removeFirst()
        busy = false
        online()
        sent()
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
        .onChange(of:phase) { if phase == .active { r.tick(); r.refreshIsland() } }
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
                    Text("请保持前台运行。自动分享会通过文本通道发送电量。").font(.caption).foregroundStyle(.secondary)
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
                    if !r.islandError.isEmpty { Text(r.islandError).foregroundStyle(.orange) }
                }
                Section("连接诊断") {
                    Text("连续轮询或有效写入后确认连接。前台超过 6 秒无通信，广播端会重新等待连接。")
                    ForEach(Array(r.events.enumerated()),id:\.offset) { item in Text(item.element).font(.caption.monospacedDigit()) }
                }
                Section("关于") { LabeledContent("DualLink",value:"0.2 · BLE");Text("搜索会连接首台匹配设备，请核对配对请求。") }
            }.navigationTitle("设置")
        }
    }
}

