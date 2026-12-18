package com.duallink.app

import android.annotation.SuppressLint
import android.app.Activity
import android.bluetooth.*
import android.bluetooth.le.*
import android.content.pm.PackageManager
import android.os.*
import android.widget.*
import java.io.ByteArrayOutputStream
import java.util.UUID

@SuppressLint("MissingPermission")
class BleActivity : Activity() {
    private val service = UUID.fromString("DDA10001-9302-4E5F-B3EA-65F0A51241ED")
    private val channel = UUID.fromString("DDA10002-9302-4E5F-B3EA-65F0A51241ED")
    private val handler = Handler(Looper.getMainLooper())
    private var link: BluetoothGatt? = null
    private var scanner: BluetoothLeScanner? = null
    private val frames = ArrayDeque<ByteArray>()
    private val buffer = ByteArrayOutputStream()
    private lateinit var status: TextView
    private lateinit var result: TextView
    private var retried = false
    private var stage = "扫描"
    private var ready = false
    private var authTries = 0
    private var discoveryTries = 0
    private var reads = 0
    private val timeout = Runnable { stop("连接超时，请确认 iPhone 在前台广播，检查配对弹窗") }
    private fun deadline(ms: Long = 30000) {
        handler.removeCallbacks(timeout)
        handler.postDelayed(timeout,ms)
    }
    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code,permissions,results)
        if (code == 1 && results.isNotEmpty() && results.all { it == PackageManager.PERMISSION_GRANTED }) scan()
        else status.text = "请在系统设置中授权附近设备"
    }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val box = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(48,140,48,120)
        }
        fun button(label: String, action: () -> Unit) {
            box.addView(Button(this).apply { text = label; setOnClickListener { action() } })
        }
        status = TextView(this).apply { text = "请先在 iPhone 上开启广播"; textSize = 18f }
        box.addView(TextView(this).apply {
            text = "DualLink   /   iPhone 互联  0.3"
            textSize = 23f
        })
        box.addView(TextView(this).apply {
            text = "在 iPhone 点广播后，在此搜索。无需设置主力机或备用机。首次配对时请核对两端提示。"
            setPadding(0,24,0,32)
        })
        box.addView(status)
        button("连接附近首台 DualLink 广播机") { scan() }
        button("断开") { stop("已停止") }
        val draft = EditText(this).apply { hint = "输入或粘贴文本" }
        box.addView(draft)
        button("发送文本") { send(draft.text.toString()) }
        button("分享当前电量") {
            val level = getSystemService(BatteryManager::class.java).getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
            send("电量 $level%")
        }
        result = TextView(this).apply { setTextIsSelectable(true); textSize = 18f }
        box.addView(result)
        button("安卓互联 · 经典蓝牙（不支持 iPhone）") {
            stop("已切换到安卓互联")
            startActivity(android.content.Intent(this,MainActivity::class.java))
        }
        setContentView(ScrollView(this).apply { addView(box) })
    }

    private fun send(text: String) {
        val data = text.toByteArray()
        if (!ready || data.size !in 1..4096 || frames.isNotEmpty()) {
            status.text = "请检查连接、消息长度或等待传送完成"
            return
        }
        for (i in data.indices step 19) {
            val end = minOf(i + 19, data.size)
            frames.addLast(byteArrayOf(if (end == data.size) 1 else 0) + data.copyOfRange(i,end))
        }
        status.text = "发送中"
    }

    private fun scan(retry: Boolean = false) {
        retried = retry
        val perms = if (Build.VERSION.SDK_INT >= 31)
            arrayOf("android.permission.BLUETOOTH_SCAN","android.permission.BLUETOOTH_CONNECT")
        else arrayOf("android.permission.ACCESS_FINE_LOCATION")
        if (perms.any { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }) {
            requestPermissions(perms,1)
            status.text = "授权后请再次点击连接"
            return
        }
        stop("请打开蓝牙")
        val s = getSystemService(BluetoothManager::class.java).adapter?.bluetoothLeScanner ?: return
        scanner = s
        status.text = if (retry) "正在重新搜索 iPhone" else "正在搜索"
        s.startScan(emptyList<ScanFilter>(),
            ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(),scanCallback)
        handler.postDelayed({ if (scanner != null) stop("未发现设备") },20000)
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanFailed(errorCode: Int) { stop("搜索失败 $errorCode") }
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            if (result.scanRecord?.serviceUuids?.contains(ParcelUuid(service)) != true) return
            val s = scanner ?: return
            scanner = null
            s.stopScan(this)
            status.text = "连接中，请核对配对请求"
            stage = "建立蓝牙连接"
            deadline(45000)
            link = result.device.connectGatt(this@BleActivity,false,callback,BluetoothDevice.TRANSPORT_LE)
        }
    }

    private fun stop(message: String) {
        handler.removeCallbacksAndMessages(null)
        runCatching { scanner?.stopScan(scanCallback) }
        scanner = null
        runCatching { link?.disconnect() }
        runCatching { link?.close() }
        link = null
        ready = false
        authTries = 0
        discoveryTries = 0
        reads = 0
        frames.clear()
        buffer.reset()
        status.text = message
    }

    override fun onDestroy() { stop("已结束"); super.onDestroy() }

    @Suppress("DEPRECATION")
    private fun poll(g: BluetoothGatt) {
        handler.postDelayed({
            if (link !== g) return@postDelayed
            val c = g.getService(service)?.getCharacteristic(channel)
            if (c == null) { stop("通道不可用"); return@postDelayed }
            val ok = if (frames.isEmpty()) g.readCharacteristic(c) else {
                c.value = frames.first()
                g.writeCharacteristic(c)
            }
            if (!ok) stop("通信失败")
        },150)
    }

    private val callback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, code: Int, state: Int) {
            handler.post {
                if (link !== g) return@post
                if (code != 0 || state == BluetoothProfile.STATE_DISCONNECTED) {
                    val reason = "$stage · 连接断开 GATT $code"
                    if (!retried && !ready && code in listOf(8,19,22,62,133,257)) {
                        stop("$reason · 2 秒后重新搜索")
                        handler.postDelayed({ if (!isFinishing && !isDestroyed) scan(true) },2000)
                    } else stop(reason)
                } else if (state == BluetoothProfile.STATE_CONNECTED) {
                    stage = "发现服务"
                    status.text = "已建立蓝牙连接，正在查找 DualLink 服务"
                    handler.postDelayed({ if (link === g && !g.discoverServices()) stop("服务发现启动失败") },500)
                }
            }
        }
        override fun onServicesDiscovered(g: BluetoothGatt, code: Int) {
            handler.post {
                if (link !== g) return@post
                if (code != 0 || g.getService(service)?.getCharacteristic(channel) == null) {
                    if (++discoveryTries <= 2) handler.postDelayed({
                        if (link === g && !g.discoverServices()) stop("无法重新发现服务")
                    },1200)
                    else stop("未发现 BLE 通道 GATT $code，请在两端重新配对")
                } else {
                    stage = "加密配对"
                    status.text = "正在协商加密，请确认配对"
                    deadline(60000)
                    poll(g)
                }
            }
        }
        @Suppress("DEPRECATION")
        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, code: Int) {
            handleRead(g,c.value?.clone(),code)
        }
        override fun onCharacteristicRead(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray, code: Int) {
            handleRead(g,value.clone(),code)
        }
        private fun handleRead(g: BluetoothGatt, data: ByteArray?, code: Int) {
            handler.post {
                if (link !== g) return@post
                if (code in listOf(5,15,137) && ++authTries <= 12) {
                    status.text = "等待加密配对 $authTries/12 · GATT $code"
                    if (authTries == 1 && g.device.bondState == BluetoothDevice.BOND_NONE) {
                        runCatching { g.device.createBond() }
                    }
                    handler.postDelayed({ if (link === g) poll(g) },2500)
                    return@post
                }
                if (code != 0 || data == null || data.size !in 1..20) {
                    stop("读取失败，请检查配对 $code")
                    return@post
                }
                authTries = 0
                deadline()
                if (!ready && ++reads >= 4) { ready = true; stage = "数据传输"; status.text = "已连接 · 加密通道就绪" }
                if (data[0].toInt() in 0..1) {
                    buffer.write(data,1,data.size-1)
                    if (buffer.size() > 4096) { stop("消息过长"); return@post }
                    if (data[0].toInt() == 1) {
                        result.text = buffer.toByteArray().decodeToString()
                        buffer.reset()
                    }
                }
                poll(g)
            }
        }
        override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, code: Int) {
            handler.post {
                if (link !== g) return@post
                if (code != 0) { stop("发送失败 $code"); return@post }
                deadline()
                frames.removeFirst()
                if (frames.isEmpty()) status.text = "发送完成"
                poll(g)
            }
        }
    }
}

