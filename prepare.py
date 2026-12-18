from pathlib import Path
from shutil import copyfile
import plistlib
import sys

if sys.argv[1] == "ios":
    app = Path("Payload/DualLink.app")
    app.mkdir(parents=True, exist_ok=True)
    info = dict(CFBundleIdentifier="io.suzumitsuki.duallink",
        CFBundleName="DualLink", CFBundleExecutable="DualLink",
        CFBundlePackageType="APPL", CFBundleVersion="1",
        CFBundleShortVersionString="0.1", MinimumOSVersion="16.0",
        UIDeviceFamily=[1], CFBundleSupportedPlatforms=["iPhoneOS"],
        LSRequiresIPhoneOS=True, UILaunchScreen={},
        NSBluetoothAlwaysUsageDescription="通过蓝牙与附近手机互传文本和电量")
    (app/"Info.plist").write_bytes(plistlib.dumps(info))
else:
    root = Path("app/src/main")
    copyfile("BleActivity.kt",root/"java/com/duallink/app/BleActivity.kt")
    def insert(path, old, new):
        text = path.read_text(encoding="utf8")
        assert text.count(old) == 1
        path.write_text(text.replace(old,new),encoding="utf8")
    insert(root/"AndroidManifest.xml","<application",'''<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30"/>
    <application''')
    insert(root/"AndroidManifest.xml","</application>",'''<activity android:name=".BleActivity" android:exported="true" android:label="DualLink BLE">
        <intent-filter>
            <action android:name="android.intent.action.MAIN"/>
            <category android:name="android.intent.category.LAUNCHER"/>
        </intent-filter>
    </activity>
    </application>''')
    insert(Path("app/build.gradle.kts"),'applicationId = "com.duallink.app"','applicationId = "com.duallink.app.preview"')
