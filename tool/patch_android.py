from pathlib import Path
import re

manifest = Path("android/app/src/main/AndroidManifest.xml")
text = manifest.read_text(encoding="utf-8")

permissions = [
    "android.permission.INTERNET",
    "android.permission.RECORD_AUDIO",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_MEDIA_PROJECTION",
    "android.permission.FOREGROUND_SERVICE_MICROPHONE",
    "android.permission.SYSTEM_ALERT_WINDOW",
]
for permission in permissions:
    if permission not in text:
        tag = f'<uses-permission android:name="{permission}"/>'
        text = text.replace("<application", f"    {tag}\n    <application", 1)

service_tag = (
    '<service\n'
    '            android:name="com.example.alad_pro.ProjectionForegroundService"\n'
    '            android:exported="false"\n'
    '            android:foregroundServiceType="mediaProjection|microphone" />'
)
if "ProjectionForegroundService" not in text:
    text = text.replace("</application>", f"        {service_tag}\n    </application>")

overlay_service_tag = (
    '<service\n'
    '            android:name="com.example.alad_pro.TranslationOverlayService"\n'
    '            android:exported="false" />'
)
if "TranslationOverlayService" not in text:
    text = text.replace("</application>", f"        {overlay_service_tag}\n    </application>")

manifest.write_text(text, encoding="utf-8")

gradle = Path("android/app/build.gradle")
if gradle.exists():
    s = gradle.read_text(encoding="utf-8")
    s = re.sub(r"minSdkVersion\s+\d+", "minSdkVersion 29", s)
    gradle.write_text(s, encoding="utf-8")
else:
    gradle = Path("android/app/build.gradle.kts")
    if gradle.exists():
        s = gradle.read_text(encoding="utf-8")
        s = re.sub(r"minSdk\s*=\s*\d+", "minSdk = 29", s)
        gradle.write_text(s, encoding="utf-8")


# On-device translation dependency (download language model once, then offline).
gradle_groovy = Path("android/app/build.gradle")
gradle_kts = Path("android/app/build.gradle.kts")
if gradle_groovy.exists():
    g = gradle_groovy.read_text(encoding="utf-8")
    dep = "implementation 'com.google.mlkit:translate:17.0.3'"
    if dep not in g:
        if "dependencies {" in g:
            g = g.replace("dependencies {", "dependencies {\n    " + dep, 1)
        else:
            g += "\ndependencies { " + dep + " }\n"
    gradle_groovy.write_text(g, encoding="utf-8")
elif gradle_kts.exists():
    g = gradle_kts.read_text(encoding="utf-8")
    dep = 'implementation("com.google.mlkit:translate:17.0.3")'
    if dep not in g:
        if "dependencies {" in g:
            g = g.replace("dependencies {", "dependencies {\n    " + dep, 1)
        else:
            g += "\ndependencies { " + dep + " }\n"
    gradle_kts.write_text(g, encoding="utf-8")
