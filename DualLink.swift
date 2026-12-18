import SwiftUI
import CoreBluetooth

let serviceID = CBUUID(string:"DDA10001-9302-4E5F-B3EA-65F0A51241ED")
let channelID = CBUUID(string:"DDA10002-9302-4E5F-B3EA-65F0A51241ED")

final class Radio: NSObject, ObservableObject, CBPeripheralManagerDelegate, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var status = "请选择角色"
    @Published var received = ""
    @Published var ready = false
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
    }
    func stop(_ reason:String) {
        timer?.invalidate()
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
        if broadcast {
            status = "等待对方连接"
            let s = CBMutableService(type:serviceID,primary:true)
            s.characteristics = [CBMutableCharacteristic(type:channelID,properties:[.read,.write],value:nil,permissions:[.readEncryptionRequired,.writeEncryptionRequired])]
            host.add(s)
        } else {
            status = "搜索中"
            scanner.scanForPeripherals(withServices:[serviceID])
        }
    }
    func peripheralManager(_ peripheral:CBPeripheralManager,didAdd service:CBService,error:Error?) {
        guard error == nil else { stop("服务启动失败"); return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey:[serviceID]])
    }
    func receive(_ frame:Data) {
        guard let flag = frame.first, frame.count <= 20, flag <= 1 else { return }
        input.append(frame.dropFirst())
        if input.count > 4096 { stop("消息过长"); return }
        if flag == 1 {
            received = String(decoding:input,as:UTF8.self)
            input.removeAll()
        }
    }
    func send(_ text:String) {
        let bytes = Array(text.utf8)
        guard ready, !bytes.isEmpty, bytes.count <= 4096, queue.isEmpty else { status = "请检查连接、消息长度或等待发送完成"; return }
        for i in stride(from:0,to:bytes.count,by:19) {
            let end = min(i+19,bytes.count)
            queue.append(Data([UInt8(end == bytes.count ? 1 : 0)] + Array(bytes[i..<end])))
        }
        status = "等待传送"
    }
    func peripheralManager(_ peripheral:CBPeripheralManager,didReceiveRead request:CBATTRequest) {
        guard request.offset == 0, client == nil || client == request.central.identifier else {
            peripheral.respond(to:request,withResult:.unlikelyError); return
        }
        client = request.central.identifier
        peripheral.stopAdvertising()
        ready = true
        request.value = queue.isEmpty ? Data([2]) : queue.removeFirst()
        if queue.isEmpty && status != "已连接" { status = "已连接" }
        peripheral.respond(to:request,withResult:.success)
    }
    func peripheralManager(_ peripheral:CBPeripheralManager,didReceiveWrite requests:[CBATTRequest]) {
        guard let r = requests.first else { return }
        guard requests.count == 1, client == r.central.identifier, let d = r.value else {
            peripheral.respond(to:r,withResult:.writeNotPermitted); return
        }
        receive(d)
        peripheral.respond(to:r,withResult:.success)
    }
    func centralManager(_ central:CBCentralManager,didDiscover peripheral:CBPeripheral,advertisementData:[String:Any],rssi RSSI:NSNumber) {
        guard peer == nil else { return }
        central.stopScan()
        peer = peripheral
        peripheral.delegate = self
        status = "连接中，请核对配对请求"
        central.connect(peripheral)
    }
    func centralManager(_ central:CBCentralManager,didConnect peripheral:CBPeripheral) {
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
        if !ready { ready = true; status = "已连接" }
        receive(d)
    }
    func peripheral(_ peripheral:CBPeripheral,didWriteValueFor characteristic:CBCharacteristic,error:Error?) {
        guard peripheral === peer, !queue.isEmpty else { return }
        guard error == nil else { stop("发送失败"); return }
        queue.removeFirst()
        busy = false
        if queue.isEmpty { status = "发送完成" }
    }
}

@main struct DualLinkApp: App {
    @StateObject private var radio = Radio()
    @State private var draft = ""
    var body: some Scene {
        WindowGroup {
            NavigationStack {
                Form {
                    Section("附近设备 · 前台测试") {
                        Label(radio.status,systemImage:radio.ready ? "link" : "antenna.radiowaves.left.and.right")
                        Button("广播 · 等待安卓或 iPhone") { radio.start(true) }
                        Button("搜索 · 连接附近首台广播机") { radio.start(false) }
                        Button("停止",role:.destructive) { radio.stop("已停止") }
                    }
                    Section("发送 · 最多 4096 字节") {
                        TextField("输入或粘贴文本",text:$draft,axis:.vertical)
                        Button("发送文本") { radio.send(draft) }
                        Button("分享当前电量") { radio.send("电量 \(Int(UIDevice.current.batteryLevel*100))%") }
                    }.disabled(!radio.ready)
                    Section("最新收到") { Text(radio.received).textSelection(.enabled) }
                }.navigationTitle("DualLink")
            }
        }
    }
}
