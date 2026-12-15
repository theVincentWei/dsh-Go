# R8 rules for the release build (Flutter adds its own on top).

# Conscrypt's pre-Lollipop socket adapters reference platform classes that
# don't exist on minSdk 26; those paths are never reached.
-dontwarn com.android.org.conscrypt.SSLParametersImpl
-dontwarn org.apache.harmony.xnet.provider.jsse.SSLParametersImpl

# 不打扰模式: the privileged process is started by class name, outside R8's
# view (Shizuku UserService, `app_process … PrivilegedDisplayMain` over self-ADB),
# and talks to the app through a hand-written Binder and Parcel/Bundle protocol.
-keep class io.github.ccch1mneyyy.dsh_app.phone.background.** { *; }

# Independent Shizuku service and self-ADB/app_process command entry points.
-keep class io.github.ccch1mneyyy.dsh_app.phone.shell.** { *; }

# The one-attempt self-update UserService is loaded by Shizuku outside R8 references.
-keep class io.github.ccch1mneyyy.dsh_app.update.privileged.** { *; }

# Bouncy Castle and Conscrypt look providers and algorithms up by name;
# libadb-android drives both for wireless-debugging pairing and TLS.
-keep class org.bouncycastle.** { *; }
-dontwarn org.bouncycastle.**
-keep class org.conscrypt.** { *; }
-keep class io.github.muntashirakon.adb.** { *; }

# Dimina 容器全包 keep(2026-12-15 双因素验证包,判别 R8 嫌疑):
# 手机 release(R8)点开市场包即闪退、demo 宿主 debug(无 R8)同包正常,
# 头号嫌疑是 R8 对容器非 bean 包(api/容器核心/ext)的混淆破坏了反射/序列化
# 路径。验证包先宽 keep 全保 com.didi.dimina.**(含原 bean keep 的parcel
# 语义);判别成立后正式包再收窄到实际反射面。
-keep class com.didi.dimina.** { *; }

# ML Kit 组件注册 keep(2026-12-15 用户手机实锤:v1.0.1 demo 报
# 「dshObjDetect:fail MlKitContext has not been initialized」)——ML Kit 的
# 组件注册类(DefaultObjectsRegistrar 等)经 manifest meta-data 字符串反射
# Class.forName 加载,R8 混淆改名后 forName 失败 → MlKitContext 初始化静默
# 失败 → objdetect 全线不可用;live 链未 catch 原生异常,同根因解释实时识别
# 进程崩。验证包宽 keep,判别后按实际 Registrar 面收窄。
-keep class com.google.mlkit.** { *; }
-keep class com.google.firebase.components.** { *; }
-keep class com.google.firebase.** { *; }
