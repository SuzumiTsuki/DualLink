from pathlib import Path
from shutil import copyfile
import plistlib
import sys

if sys.argv[1] == "ios":
    app = Path("Payload/DualLink.app")
    app.mkdir(parents=True, exist_ok=True)
    info = dict(CFBundleIdentifier="io.suzumitsuki.duallink",
        CFBundleName="DualLink", CFBundleExecutable="DualLink",
        CFBundlePackageType="APPL", CFBundleVersion="3", CFBundleInfoDictionaryVersion="6.0", CFBundleDisplayName="DualLink", UIBackgroundModes=["bluetooth-central","bluetooth-peripheral"], NSSupportsLiveActivities=True,
        CFBundleShortVersionString="0.3", MinimumOSVersion="16.2",
        UIDeviceFamily=[1], CFBundleSupportedPlatforms=["iPhoneOS"],
        LSRequiresIPhoneOS=True, UILaunchScreen={},
        NSBluetoothAlwaysUsageDescription="通过蓝牙与附近手机互传文本和电量")
    (app/"Info.plist").write_bytes(plistlib.dumps(info))
    import subprocess
    ext = app/"PlugIns/LinkIsland.appex"
    ext.mkdir(parents=True,exist_ok=True)
    widget = dict(info)
    for key in ["UIBackgroundModes","NSSupportsLiveActivities","UILaunchScreen","NSBluetoothAlwaysUsageDescription"]:
        widget.pop(key)
    widget.update(CFBundleIdentifier=info["CFBundleIdentifier"]+".LinkIsland",
        CFBundleDisplayName="DualLink Live", CFBundleExecutable="LinkIsland", CFBundleName="LinkIsland", CFBundlePackageType="XPC!",
        NSExtension=dict(NSExtensionPointIdentifier="com.apple.widgetkit-extension"))
    (ext/"Info.plist").write_bytes(plistlib.dumps(widget))
    sdk = subprocess.check_output(["xcrun","--sdk","iphoneos","--show-sdk-path"],text=True).strip()
    subprocess.run(["xcrun","--sdk","iphoneos","swiftc","-sdk",sdk,"-target","arm64-apple-ios16.2",
        "-parse-as-library","-application-extension","-module-name","LinkIsland","LinkAttributes.swift","Island.swift",
        "-o",str(ext/"LinkIsland")],check=True)
else:
    root = Path("app/src/main")
    copyfile("BleActivity.kt",root/"java/com/duallink/app/BleActivity.kt")
    def insert(path, old, new):
        text = path.read_text(encoding="utf8")
        assert text.count(old) == 1
        path.write_text(text.replace(old,new),encoding="utf8")
    insert(root/"AndroidManifest.xml","<application",'''<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30"/>
    <application''')
    manifest = root/"AndroidManifest.xml"
    import re
    data = manifest.read_text(encoding="utf8")
    data,n = re.subn(r'(<activity\s+android:name="\.MainActivity"[^>]*>)\s*<intent-filter>\s*<action android:name="android.intent.action.MAIN"\s*/>\s*<category android:name="android.intent.category.LAUNCHER"\s*/>\s*</intent-filter>',r'\1',data)
    assert n==1
    manifest.write_text(data,encoding="utf8")
    insert(root/"AndroidManifest.xml","</application>",'''<activity android:name=".BleActivity" android:exported="true" android:label="DualLink BLE" android:configChanges="orientation|screenSize|keyboardHidden">
        <intent-filter>
            <action android:name="android.intent.action.MAIN"/>
            <category android:name="android.intent.category.LAUNCHER"/>
        </intent-filter>
    </activity>
    </application>''')
    insert(Path("app/build.gradle.kts"),'applicationId = "com.duallink.app"','applicationId = "com.duallink.app.ble03"')
