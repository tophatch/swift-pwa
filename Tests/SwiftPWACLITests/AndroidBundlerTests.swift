import Foundation
@testable import SwiftPWACLISupport
import SwiftPWACore
import Testing

/// Coverage for the bits of the Android bundler that don't actually
/// shell out to a Swift Android SDK / NDK / Gradle: manifest schema
/// round-trip, template rendering, and the signing-config resolver.
/// The full-bundle path is exercised by CI's `assembleDebug` job
/// against `Examples/HelloPWA`; this file pins the unit-level
/// behaviour we'd otherwise only catch on a regression.
@Suite("Android bundler — unit")
struct AndroidBundlerUnitTests {
    // MARK: - Manifest

    @Test("android.signing round-trips through pwa.json")
    func signingRoundTrip() throws {
        let original = PWAManifest(
            id: "com.example.hi",
            name: "Hi",
            version: "1.0.0",
            description: nil,
            icon: nil,
            web: .init(directory: "web", entry: "index.html"),
            window: .init(title: "Hi"),
            android: .init(
                packageId: "com.example.hi",
                minSdk: 28,
                targetSdk: 34,
                abis: ["arm64-v8a"],
                versionCode: 1,
                signing: .init(
                    keystore: "release.jks",
                    keyAlias: "upload-key",
                    storeType: "pkcs12"
                )
            )
        )
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pwa-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try original.write(to: tmp)
        let raw = try String(contentsOf: tmp, encoding: .utf8)
        // Snake-case keys should reach disk.
        #expect(raw.contains("\"key_alias\""))
        #expect(raw.contains("\"store_type\""))
        let decoded = try PWAManifest.load(from: tmp)
        #expect(decoded == original)
    }

    // MARK: - Template render

    @Test("AndroidManifest references the launcher mipmap only when an icon is present")
    func manifestIconAttribute() {
        let withIcon = AndroidTemplates.androidManifestXml(packageId: "com.example.hi", label: "Hi", hasIcon: true)
        #expect(withIcon.contains("android:icon=\"@mipmap/ic_launcher\""))

        let withoutIcon = AndroidTemplates.androidManifestXml(packageId: "com.example.hi", label: "Hi", hasIcon: false)
        #expect(!withoutIcon.contains("android:icon"))
    }

    @Test("background_color: manifest theme, WebView fill, and themed status bars only when set")
    func backgroundColor() {
        // Unset → stock AppCompat theme, no WebView fill, no custom theme
        // reference. It must still be a `@style/` resource reference — a bare
        // `Theme.AppCompat.Light.NoActionBar` fails AAPT resource linking with
        // "incompatible with attribute theme (attr) reference" (the v0.7.5
        // regression this guards against).
        let plainManifest = AndroidTemplates.androidManifestXml(
            packageId: "com.example.hi", label: "Hi", hasIcon: false, customTheme: false
        )
        #expect(plainManifest.contains("android:theme=\"@style/Theme.AppCompat.Light.NoActionBar\""))
        #expect(!plainManifest.contains("android:theme=\"@style/Theme.SwiftPWA\""))
        // Guard specifically against the bare (prefix-less) form regressing.
        #expect(!plainManifest.contains("android:theme=\"Theme.AppCompat"))
        let plainActivity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(!plainActivity.contains("webView.setBackgroundColor"))

        // Set → manifest points at the generated theme; WebView surface filled.
        let themedManifest = AndroidTemplates.androidManifestXml(
            packageId: "com.example.hi", label: "Hi", hasIcon: false, customTheme: true
        )
        #expect(themedManifest.contains("android:theme=\"@style/Theme.SwiftPWA\""))
        let themedActivity = AndroidTemplates.mainActivityKt(
            packageId: "com.example.hi", soBaseName: "Hi",
            background: AndroidTemplates.WindowBackground(.single("#F4F7F5"))
        )
        // A single colour paints unconditionally (no night branch).
        #expect(themedActivity.contains(
            "webView.setBackgroundColor(android.graphics.Color.parseColor(\"#F4F7F5\"))"
        ))
        #expect(!themedActivity.contains("UI_MODE_NIGHT_MASK"))
    }

    @Test("light/dark pair drives a night-aware pre-paint background")
    func backgroundColorPair() throws {
        let pair = try #require(AndroidTemplates.WindowBackground(.dayNight(light: "#F4F4F2", dark: "#0C0D0E")))
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi", background: pair)
        // The pre-paint colour branches on the active night mode: dark colour
        // in night mode, light otherwise — so a dark-mode user never gets the
        // light flash.
        #expect(activity.contains("UI_MODE_NIGHT_MASK"))
        #expect(activity.contains("if (swiftPwaNightMode) \"#0C0D0E\" else \"#F4F4F2\""))
    }

    @Test("document_types generate VIEW + SEND intent-filters; absent leaves only LAUNCHER")
    func documentTypeIntentFilters() {
        // No document types → only the MAIN/LAUNCHER filter, no VIEW/SEND.
        let plain = AndroidTemplates.androidManifestXml(
            packageId: "com.example.hi", label: "Hi", hasIcon: false
        )
        #expect(plain.contains("android.intent.action.MAIN"))
        #expect(!plain.contains("android.intent.action.VIEW"))
        #expect(!plain.contains("android.intent.action.SEND"))

        // Declared types → an ACTION_VIEW filter and an ACTION_SEND /
        // SEND_MULTIPLE filter, each with a <data> line per (de-duped) MIME
        // type; the LAUNCHER filter is still present.
        let withTypes = AndroidTemplates.androidManifestXml(
            packageId: "com.example.hi", label: "Hi", hasIcon: false,
            documentTypes: [
                .init(mimeTypes: ["image/png", "image/jpeg"]),
                .init(mimeTypes: ["image/png"]) // dup collapses
            ]
        )
        #expect(withTypes.contains("android.intent.category.LAUNCHER"))
        #expect(withTypes.contains("<action android:name=\"android.intent.action.VIEW\"/>"))
        #expect(withTypes.contains("<action android:name=\"android.intent.action.SEND\"/>"))
        #expect(withTypes.contains("<action android:name=\"android.intent.action.SEND_MULTIPLE\"/>"))
        #expect(withTypes.contains("<data android:mimeType=\"image/png\"/>"))
        #expect(withTypes.contains("<data android:mimeType=\"image/jpeg\"/>"))
        // image/png appears once per filter (deduped) → twice total (VIEW + SEND).
        #expect(withTypes.components(separatedBy: "android:mimeType=\"image/png\"").count - 1 == 2)
    }

    @Test("bridge delivery escapes the payload as a JS string literal, not a template literal")
    func deliveryDoesNotUseTemplateLiteral() {
        // Regression: postToPage used a backtick template literal, so a payload
        // whose text contained `${…}` (e.g. fs.readText of a REST-plugin def
        // with a `${secret}` header template) was interpreted as interpolation
        // → ReferenceError in evaluateJavascript → __deliver never ran → the JS
        // promise hung forever. The fix delivers a double-quoted, JSON-escaped
        // string literal instead (org.json.JSONObject.quote), where `${…}` is
        // inert.
        let bridge = AndroidTemplates.swiftPWABridgeKt()
        // The payload is quoted safely, and __deliver is not fed a template literal.
        #expect(bridge.contains("org.json.JSONObject.quote(json)"))
        #expect(bridge.contains("__SWIFT_PWA__.__deliver($arg)"))
        #expect(!bridge.contains("__SWIFT_PWA__.__deliver(`"))
    }

    /// What the page gets is checked on a device by
    /// Scripts/verify-android-viewport-fit.sh; this holds the wiring it needs.
    @Test("the page fills the window only with viewport-fit=cover or in fullscreen")
    func windowInsets() {
        let bridge = AndroidTemplates.swiftPWABridgeKt()
        #expect(bridge.contains("if (pageCovers || immersive) {"))
        #expect(bridge.contains("insets.inset(padding)"))
        #expect(bridge.contains("root.immersive = on"))
        #expect(bridge.contains("root.pageCovers = page.optBoolean(\"cover\")"))
        // A hosted app's page is on its own origin.
        #expect(bridge.components(separatedBy: "setOf(\"*\")").count - 1 == 2)
        // `theme-color` counts only where the page is behind the icons.
        #expect(bridge.contains("pageThemeIsLight?.takeIf { pageCovers } ?: darkIcons"))
        #expect(bridge.contains("activity.assets.open(\"swift_pwa/viewport-fit.js\")"))
        #expect(AndroidViewportFit.script.contains("window.top !== window || !window.__SwiftPWA__viewport"))

        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(activity.contains("root.drawBehindSystemBars()"))
        #expect(activity.contains("setContentView(root)"))
        // White behind the bars with the stock theme, whose icons are white.
        #expect(activity.contains("root.setBarIcons(dark = true)"))
        let coloured = AndroidTemplates.mainActivityKt(
            packageId: "com.example.hi", soBaseName: "Hi",
            background: AndroidTemplates.WindowBackground(.single("#101010"))
        )
        #expect(coloured.contains("root.setBarIcons(dark = false)"))
        let pair = AndroidTemplates.mainActivityKt(
            packageId: "com.example.hi", soBaseName: "Hi",
            background: AndroidTemplates.WindowBackground(.dayNight(light: "#F4F4F2", dark: "#0C0D0E"))
        )
        #expect(pair.contains("root.setBarIcons(dark = if (swiftPwaNightMode) false else true)"))

        // On Android 9–11 Chromium feeds env(safe-area-inset-*) from its own
        // OnApplyWindowInsetsListener; setting one on the WebView replaces it.
        #expect(!bridge.contains("setOnApplyWindowInsetsListener(webView"))
        #expect(bridge.contains("override fun dispatchApplyWindowInsets(insets: WindowInsets): WindowInsets"))
    }

    /// AGP 9 compiles Kotlin itself and fails a build that applies a Kotlin
    /// plugin or sets `kotlinOptions`.
    @Test("the Gradle project targets what Play takes and leaves Kotlin to AGP")
    func gradleStack() {
        let root = AndroidTemplates.rootBuildGradleKts
        #expect(root.contains("id(\"com.android.application\") version"))
        #expect(!root.contains("org.jetbrains.kotlin"))
        func app(target: Int) -> String {
            AndroidTemplates.appBuildGradleKts(
                packageId: "com.example.hi", versionCode: 1, versionName: "1.0.0", minSdk: 28,
                targetSdk: target, abis: ["arm64-v8a"], soBaseName: "Hi", signing: nil
            )
        }
        #expect(!app(target: 36).contains("kotlin"))
        // Compiling against a newer SDK than the target is what OkHttp needs;
        // a target newer still has to raise it.
        #expect(app(target: 36).contains("compileSdk = \(AndroidTemplates.compileSdk)\n"))
        #expect(app(target: 36).contains("targetSdk = 36\n"))
        #expect(app(target: 99).contains("compileSdk = 99\n"))

        #expect(AndroidBundler.targetSdkNote(34)?.contains("\"target_sdk\": 36") == true)
        #expect(AndroidBundler.targetSdkNote(36) == nil)
        #expect(AndroidBundler.targetSdkNote(37) == nil)
    }

    @Test("cleartext_domains: scoped network_security_config + manifest reference only when set")
    func cleartextNetworkConfig() throws {
        // Absent → no config, manifest has no networkSecurityConfig attribute
        // and cleartext stays off.
        #expect(AndroidTemplates.networkSecurityConfigXml(domains: []) == nil)
        let plain = AndroidTemplates.androidManifestXml(packageId: "com.example.hi", label: "Hi", hasIcon: false)
        #expect(!plain.contains("networkSecurityConfig"))
        #expect(plain.contains("android:usesCleartextTraffic=\"false\""))

        // Set → base-config keeps cleartext OFF, a scoped domain-config turns it
        // ON only for the listed hosts; "*.local" becomes an includeSubdomains
        // domain, a literal host does not; dups collapse.
        let xml = try #require(AndroidTemplates.networkSecurityConfigXml(
            domains: ["*.local", "192.168.1.50", "192.168.1.50"]
        ))
        #expect(xml.contains("<base-config cleartextTrafficPermitted=\"false\"/>"))
        #expect(xml.contains("<domain-config cleartextTrafficPermitted=\"true\">"))
        #expect(xml.contains("<domain includeSubdomains=\"true\">local</domain>"))
        #expect(xml.contains("<domain includeSubdomains=\"false\">192.168.1.50</domain>"))
        // 192.168.1.50 de-duped to a single entry.
        #expect(xml.components(separatedBy: ">192.168.1.50<").count - 1 == 1)

        // Manifest references it when staged.
        let staged = AndroidTemplates.androidManifestXml(
            packageId: "com.example.hi", label: "Hi", hasIcon: false, networkConfigStaged: true
        )
        #expect(staged.contains("android:networkSecurityConfig=\"@xml/network_security_config\""))
    }

    @Test("net.request is wired into the Android RPC dispatch table")
    func netRequestDispatch() {
        let kt = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(kt.contains("\"net.request\" -> netRequest(json, done)"))
        #expect(kt.contains("private fun netRequest("))
    }

    @Test("secrets.* is wired into the RPC dispatch + EncryptedSharedPreferences store")
    func secretsDispatch() {
        let kt = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(kt.contains("\"secrets.get\" -> secretsGet(json, done)"))
        #expect(kt.contains("\"secrets.set\" -> secretsSet(json, done)"))
        #expect(kt.contains("\"secrets.delete\" -> secretsDelete(json, done)"))
        #expect(kt.contains("EncryptedSharedPreferences.create("))
        #expect(kt.contains("import androidx.security.crypto.MasterKey"))
    }

    @Test("security-crypto is on the Gradle classpath for the secrets store")
    func secretsGradleDep() {
        let gradle = AndroidTemplates.appBuildGradleKts(
            packageId: "com.example.hi",
            versionCode: 1,
            versionName: "1.0.0",
            minSdk: 28,
            targetSdk: 34,
            abis: ["arm64-v8a", "x86_64"],
            soBaseName: "Hi",
            signing: nil
        )
        #expect(gradle.contains("androidx.security:security-crypto"))
    }

    @Test("swiftVersion(fromSDKBundleID:) parses the SDK's Swift major.minor")
    func androidSDKVersionParse() {
        // The cross-compile wraps the inner build in `swiftly run +<ver>` using
        // this — a mismatch is what shipped hollow APKs (no native .so).
        #expect(AndroidBundler.swiftVersion(fromSDKBundleID: "swift-6.2-RELEASE-android-0.1") == "6.2")
        #expect(AndroidBundler.swiftVersion(fromSDKBundleID: "swift-6.0.3-RELEASE-android") == "6.0")
        #expect(AndroidBundler.swiftVersion(fromSDKBundleID: "swift-6.10-RELEASE-android-0.2") == "6.10")
        #expect(AndroidBundler.swiftVersion(fromSDKBundleID: "android-sdk-no-version") == nil)
    }

    @Test("The staged Swift runtime leaves out the SDK's test frameworks and anything that isn't a .so")
    func shippableRuntimeLibraries() {
        // The Swift 6.4 Android SDK's runtime directory, abridged: the stdlib,
        // Foundation, and the four test-framework libraries `swift test` needs.
        let sdk = [
            "libswiftCore.so", "libFoundation.so", "lib_FoundationICU.so", "libswift_Concurrency.so",
            "libTesting.so", "lib_Testing_Foundation.so", "lib_TestingInterop.so", "libXCTest.so",
            "Swift.swiftmodule", "libswiftCore.a"
        ]
        #expect(
            AndroidBundler.shippableRuntimeLibraries(sdk)
                == ["libswiftCore.so", "libFoundation.so", "lib_FoundationICU.so", "libswift_Concurrency.so"]
        )
    }

    @Test("swiftVersion(fromVersionOutput:) reads both spellings `swift --version` prints")
    func ambientSwiftVersionParse() {
        // When the ambient toolchain already matches the Android SDK the
        // cross-compile uses it directly, because swiftly refuses outright for
        // a release it has no toolchain for rather than falling back.
        #expect(
            AndroidBundler.swiftVersion(fromVersionOutput: "Apple Swift version 6.4 (swift-6.4-RELEASE)\nTarget: arm64")
                == "6.4"
        )
        #expect(
            AndroidBundler.swiftVersion(fromVersionOutput: "Swift version 6.3.1 (swift-6.3.1-RELEASE)\nTarget: x86_64")
                == "6.3"
        )
        // A `swift --version` that didn't run, or a wrapper's banner.
        #expect(AndroidBundler.swiftVersion(fromVersionOutput: "") == nil)
        #expect(AndroidBundler.swiftVersion(fromVersionOutput: "command not found: swift") == nil)
    }

    @Test("swiftly lookup: env vars first, then ~/.swiftly — swiftly 1.x's own default home")
    func swiftlyLookupOrder() throws {
        let withEnv = AndroidBundler.swiftlyCandidates(
            env: ["HOME": "/Users/x", "SWIFTLY_HOME_DIR": "/opt/swiftly", "SWIFTLY_BIN_DIR": "/opt/swiftly/bin"]
        )
        #expect(withEnv.first == "/opt/swiftly/bin/swiftly")

        // No env: `~/.swiftly/bin` must be checked, and before the pre-1.0
        // XDG-style paths. A Homebrew swiftly keeps its home (and the
        // config.json that makes `swiftly run +6.2` resolve) there; missing it
        // fell back to the ambient `swift`, whose version mismatch fails the
        // cross-compile deep in the build.
        let bare = AndroidBundler.swiftlyCandidates(env: ["HOME": "/Users/x"])
        #expect(bare.first == "/Users/x/.swiftly/bin/swiftly")
        let dotSwiftly = try #require(bare.firstIndex(of: "/Users/x/.swiftly/bin/swiftly"))
        let xdg = try #require(bare.firstIndex(of: "/Users/x/.local/share/swiftly/bin/swiftly"))
        #expect(dotSwiftly < xdg)
    }

    @Test("swiftPWAThemeXml is DayNight, fills window + bars, and picks icon luminance per mode")
    func themeXmlLuminance() throws {
        // A near-white surface wants dark (light-bar) status/navigation icons.
        let bg = try #require(AndroidTemplates.WindowBackground(.dayNight(light: "#F4F7F5", dark: "#101418")))
        #expect(bg.light.hex == "#F4F7F5")
        #expect(bg.light.lightSystemBars == true)
        #expect(bg.dark.hex == "#101418")
        #expect(bg.dark.lightSystemBars == false)
        #expect(bg.isPair)

        // The parent must be DayNight (not *.Light.*): a Light parent pins the
        // AppCompat context to light uiMode, so `prefers-color-scheme: dark`
        // never matched inside the WebView.
        let lightXml = AndroidTemplates.swiftPWAThemeXml(bg.light)
        #expect(lightXml.contains("parent=\"Theme.AppCompat.DayNight.NoActionBar\""))
        #expect(!lightXml.contains(".Light.NoActionBar"))
        #expect(lightXml.contains("<color name=\"swift_pwa_window_background\">#F4F7F5</color>"))
        #expect(lightXml.contains("<item name=\"android:windowBackground\">@color/swift_pwa_window_background</item>"))
        #expect(lightXml.contains("<item name=\"android:statusBarColor\">@color/swift_pwa_window_background</item>"))
        #expect(lightXml.contains("<item name=\"android:windowLightStatusBar\">true</item>"))

        // The values-night variant carries the dark colour + light (white) bar icons.
        let darkXml = AndroidTemplates.swiftPWAThemeXml(bg.dark)
        #expect(darkXml.contains("parent=\"Theme.AppCompat.DayNight.NoActionBar\""))
        #expect(darkXml.contains("<color name=\"swift_pwa_window_background\">#101418</color>"))
        #expect(darkXml.contains("<item name=\"android:windowLightStatusBar\">false</item>"))
    }

    @Test("a single-colour background yields identical light/dark modes")
    func themeXmlSingleColour() throws {
        let bg = try #require(AndroidTemplates.WindowBackground(.single("#123456")))
        #expect(bg.light == bg.dark)
        #expect(!bg.isPair)
        #expect(bg.light.hex == "#123456")
    }

    @Test("an unparseable background colour degrades to no theme")
    func themeXmlInvalidColour() {
        #expect(AndroidTemplates.WindowBackground(.single("not-a-hex")) == nil)
        #expect(AndroidTemplates.WindowBackground(.dayNight(light: "#F4F7F5", dark: "nope")) == nil)
    }

    @Test("appBuildGradleKts without signing skips the signingConfigs block")
    func gradleNoSigning() {
        let kts = AndroidTemplates.appBuildGradleKts(
            packageId: "com.example.hi",
            versionCode: 1,
            versionName: "1.0.0",
            minSdk: 28,
            targetSdk: 34,
            abis: ["arm64-v8a", "x86_64"],
            soBaseName: "Hi",
            signing: nil
        )
        #expect(!kts.contains("signingConfigs"))
        #expect(!kts.contains("signingConfig = signingConfigs.getByName"))
        // Sanity: the no-signing variant still emits the surrounding
        // android { } block correctly — closing brace counts must
        // balance with a kts file Gradle accepts.
        #expect(kts.contains("buildTypes {"))
        #expect(kts.contains("release {"))
    }

    @Test("Gemini Nano: Gradle deps + Kotlin dispatch present iff enabled")
    func geminiNanoCodegen() {
        func gradle(_ enable: Bool) -> String {
            AndroidTemplates.appBuildGradleKts(
                packageId: "com.example.hi",
                versionCode: 1,
                versionName: "1.0.0",
                minSdk: 28,
                targetSdk: 34,
                abis: ["arm64-v8a"],
                soBaseName: "Hi",
                signing: nil,
                enableGeminiNano: enable
            )
        }
        // The ML Kit GenAI + coroutines deps appear only when enabled.
        #expect(gradle(true).contains("com.google.mlkit:genai-prompt"))
        #expect(gradle(true).contains("kotlinx-coroutines-android"))
        #expect(!gradle(false).contains("genai-prompt"))
        // The dependency placeholder must never leak into output either way.
        #expect(!gradle(true).contains("__SWIFT_PWA_GENAI"))
        #expect(!gradle(false).contains("__SWIFT_PWA_GENAI"))

        let on = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: true)
        let off = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        // Dispatch cases the Swift GeminiNanoBackend RPCs into.
        for method in ["ai.gemini.info", "ai.gemini.generate", "ai.gemini.generateStream", "ai.gemini.ensureModel"] {
            #expect(on.contains("\"\(method)\""), "missing dispatch for \(method)")
            #expect(!off.contains("\"\(method)\""))
        }
        // Backing impls + the streaming back-channel push.
        #expect(on.contains("com.google.mlkit.genai.prompt.Generation.getClient()"))
        #expect(on.contains("generateContentStream"))
        #expect(on.contains("bridge.nativeHostEvent"))
        // No placeholder comment survives in either rendering.
        #expect(!on.contains("__SWIFT_PWA_GENAI"))
        #expect(!off.contains("__SWIFT_PWA_GENAI"))
        // Off variant references no GenAI symbols at all.
        #expect(!off.contains("mlkit"))
    }

    @Test("appBuildGradleKts emits signingConfigs.release when signing is set")
    func gradleWithSigning() {
        let kts = AndroidTemplates.appBuildGradleKts(
            packageId: "com.example.hi",
            versionCode: 1,
            versionName: "1.0.0",
            minSdk: 28,
            targetSdk: 34,
            abis: ["arm64-v8a"],
            soBaseName: "Hi",
            signing: .init(
                keystoreAbsolutePath: "/secrets/release.jks",
                keyAlias: "upload-key",
                storeType: "pkcs12",
                v1SigningEnabled: true,
                v2SigningEnabled: true
            )
        )
        #expect(kts.contains("signingConfigs {"))
        #expect(kts.contains("create(\"release\")"))
        #expect(kts.contains("storeFile = file(\"/secrets/release.jks\")"))
        #expect(!kts.contains("java.io.File"))
        #expect(kts.contains("storeType = \"pkcs12\""))
        #expect(kts.contains("keyAlias = \"upload-key\""))
        // Both env vars referenced — the configure-time gate that
        // makes a missing-secret CI run fail loudly rather than
        // emitting an unsigned APK.
        #expect(kts.contains("SWIFT_PWA_ANDROID_STORE_PASSWORD"))
        #expect(kts.contains("SWIFT_PWA_ANDROID_KEY_PASSWORD"))
        // The release build type pulls in the named config.
        #expect(kts.contains("signingConfig = signingConfigs.getByName(\"release\")"))
        #expect(kts.contains("enableV1Signing = true"))
        #expect(kts.contains("enableV2Signing = true"))
    }

    @Test("A $ in the keystore path or alias isn't read as a Kotlin string template")
    func gradleDollarPath() {
        let kts = AndroidTemplates.appBuildGradleKts(
            packageId: "com.example.hi",
            versionCode: 1,
            versionName: "1.0.0",
            minSdk: 28,
            targetSdk: 34,
            abis: ["arm64-v8a"],
            soBaseName: "Hi",
            signing: .init(
                keystoreAbsolutePath: "/keys/$release.jks",
                keyAlias: "key$1",
                storeType: "jks",
                v1SigningEnabled: true,
                v2SigningEnabled: true
            )
        )
        #expect(kts.contains(#"storeFile = file("/keys/\$release.jks")"#))
        #expect(kts.contains(#"keyAlias = "key\$1""#))
    }

    @Test("An opened document carries its provider's display name and type (#298)")
    func openFileCarriesNameAndType() {
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(activity.contains(#".put("names", names).put("mimeTypes", types)"#))
        #expect(activity.contains("android.provider.OpenableColumns.DISPLAY_NAME"))
        #expect(activity.contains("contentResolver.getType(uri)"))
        // A wildcard from a multi-file share says nothing about any one file.
        #expect(activity.contains("intentType?.takeIf { !it.contains('*') }"))
        // The hand-off to a running app keeps the read grant and raises its task.
        #expect(activity.contains("keepOpenedUriGrants(intent)"))
        #expect(activity.contains("bringTaskToFront(owner)"))
        #expect(activity.contains("ownerTask.moveToFront()"))
    }

    @Test("Windows-style backslash paths are escaped for Kotlin")
    func gradleWindowsPath() {
        let kts = AndroidTemplates.appBuildGradleKts(
            packageId: "com.example.hi",
            versionCode: 1,
            versionName: "1.0.0",
            minSdk: 28,
            targetSdk: 34,
            abis: ["arm64-v8a"],
            soBaseName: "Hi",
            signing: .init(
                keystoreAbsolutePath: #"C:\Users\me\release.jks"#,
                keyAlias: "upload-key",
                storeType: "jks",
                v1SigningEnabled: true,
                v2SigningEnabled: true
            )
        )
        // Each backslash must be doubled so Kotlin's lexer doesn't
        // interpret `\U` / `\m` / `\r` as escape sequences.
        #expect(kts.contains(#"storeFile = file("C:\\Users\\me\\release.jks")"#))
    }

    // MARK: - Signing resolver

    @Test("CLI --sign + --android-key-alias overrides empty manifest signing")
    func resolveSigningCLIOnly() throws {
        let manifest = PWAManifest(
            id: "com.example.hi",
            name: "Hi",
            version: "1.0.0",
            description: nil,
            icon: nil,
            web: .init(directory: "web"),
            window: .init(title: "Hi"),
            android: .init(packageId: "com.example.hi")
        )
        let bundler = AndroidBundler(
            manifest: manifest,
            projectRoot: URL(fileURLWithPath: "/tmp/proj"),
            outputDir: URL(fileURLWithPath: "/tmp/proj/build"),
            abis: ["arm64-v8a"],
            crossCompile: false,
            pruneRuntime: false,
            signKeystoreOverride: "/secrets/release.jks",
            keyAliasOverride: "upload-key"
        )
        let signing = try bundler.resolveSigning()
        #expect(signing?.keystoreAbsolutePath == "/secrets/release.jks")
        #expect(signing?.keyAlias == "upload-key")
        #expect(signing?.storeType == "jks") // default when manifest has no storeType
    }

    @Test("relative pwa.json keystore is resolved against projectRoot")
    func resolveSigningRelativePath() throws {
        let manifest = PWAManifest(
            id: "com.example.hi",
            name: "Hi",
            version: "1.0.0",
            description: nil,
            icon: nil,
            web: .init(directory: "web"),
            window: .init(title: "Hi"),
            android: .init(
                packageId: "com.example.hi",
                signing: .init(keystore: "release.jks", keyAlias: "k")
            )
        )
        let bundler = AndroidBundler(
            manifest: manifest,
            projectRoot: URL(fileURLWithPath: "/Users/me/proj"),
            outputDir: URL(fileURLWithPath: "/Users/me/proj/build"),
            abis: ["arm64-v8a"],
            crossCompile: false,
            pruneRuntime: false,
            signKeystoreOverride: nil,
            keyAliasOverride: nil
        )
        let signing = try bundler.resolveSigning()
        #expect(signing?.keystoreAbsolutePath == "/Users/me/proj/release.jks")
    }

    @Test("missing key alias throws when keystore is configured")
    func resolveSigningMissingAlias() {
        let manifest = PWAManifest(
            id: "com.example.hi",
            name: "Hi",
            version: "1.0.0",
            description: nil,
            icon: nil,
            web: .init(directory: "web"),
            window: .init(title: "Hi"),
            android: .init(packageId: "com.example.hi")
        )
        let bundler = AndroidBundler(
            manifest: manifest,
            projectRoot: URL(fileURLWithPath: "/tmp"),
            outputDir: URL(fileURLWithPath: "/tmp/build"),
            abis: ["arm64-v8a"],
            crossCompile: false,
            pruneRuntime: false,
            signKeystoreOverride: "/secrets/release.jks",
            keyAliasOverride: nil
        )
        #expect(throws: AndroidBundlerError.self) {
            _ = try bundler.resolveSigning()
        }
    }

    @Test("unknown store_type rejected at resolve time")
    func resolveSigningUnknownStoreType() {
        let manifest = PWAManifest(
            id: "com.example.hi",
            name: "Hi",
            version: "1.0.0",
            description: nil,
            icon: nil,
            web: .init(directory: "web"),
            window: .init(title: "Hi"),
            android: .init(
                packageId: "com.example.hi",
                signing: .init(keystore: "release.jks", keyAlias: "k", storeType: "weird-vault")
            )
        )
        let bundler = AndroidBundler(
            manifest: manifest,
            projectRoot: URL(fileURLWithPath: "/tmp"),
            outputDir: URL(fileURLWithPath: "/tmp/build"),
            abis: ["arm64-v8a"],
            crossCompile: false,
            pruneRuntime: false,
            signKeystoreOverride: nil,
            keyAliasOverride: nil
        )
        #expect(throws: AndroidBundlerError.self) {
            _ = try bundler.resolveSigning()
        }
    }

    // MARK: - Kotlin scaffold (BroadcastReceiver wiring)

    @Test("SwiftPWABridge declares the nativeHostEvent JNI symbol")
    func bridgeKtDeclaresHostEvent() {
        let kt = AndroidTemplates.swiftPWABridgeKt()
        // The symbol the BroadcastReceiver path calls and the JNI shim
        // dispatches into `AndroidHostEventRouter`. Pinned here so a
        // rename on either side gets caught before the cross-compile
        // step that links the JNI symbols by name.
        #expect(kt.contains("external fun nativeHostEvent(json: String)"))
    }

    @Test("SwiftPWABridge SPA fallback: off by default, wired when enabled")
    func bridgeKtSpaFallback() {
        // Default (no opt-in): the fallback constant is false and the
        // interception path still delegates to the asset loader.
        let off = AndroidTemplates.swiftPWABridgeKt()
        #expect(off.contains("private val spaFallback = false"))
        #expect(off.contains("assetLoader.shouldInterceptRequest(request.url)"))

        // Opted in with a custom entry: the constant flips and the entry is
        // baked in for the main-frame route re-request.
        let on = AndroidTemplates.swiftPWABridgeKt(spaFallback: true, entry: "app.html")
        #expect(on.contains("private val spaFallback = true"))
        #expect(on.contains("private val spaEntry = \"app.html\""))
        // The fallback only fires for a main-frame route with no matching asset.
        #expect(on.contains("request.isForMainFrame"))
        #expect(on.contains("response?.data == null"))
        // Root, not `/web/`: the bundle handler prefixes `web/` itself so
        // that a page's root-absolute URLs resolve on Android the way they
        // do everywhere else.
        #expect(on.contains("\"https://swift-pwa.local/\" + spaEntry"))
        #expect(!on.contains("https://swift-pwa.local/web/"))
    }

    /// Issue #244: Chromium applies the `Range` to whatever stream we hand
    /// back — it skips to the start offset and reports `Content-Length` as the
    /// requested length, then reads to EOF. Capping the stream is the half
    /// that composes; skipping ourselves would deliver the wrong bytes.
    @Test("a ranged response's body is capped at the end of the range")
    func bridgeKtCapsRangedBodies() {
        let kt = AndroidTemplates.swiftPWABridgeKt()
        #expect(kt.contains("private fun capToRange("))
        #expect(kt.contains("private class RangeCappedInputStream("))
        // Every response path goes through the cap: the bundle, the SPA
        // fallback document, and a runtime `ctx.serveDirectory` mount.
        #expect(kt.contains("servedMountResponse(request)?.let { return capToRange(request, it) }"))
        #expect(kt.contains("return capToRange(request, response)"))
        #expect(kt.contains("capToRange(request, assetLoader.shouldInterceptRequest(entryUrl))"))
        // A suffix range (`bytes=-50`) already agrees with itself; passing it
        // to the cap as if `-50` were an end would truncate the body to zero.
        #expect(kt.contains("if (spec.isEmpty() || spec.startsWith(\"-\")) return response"))
        // `available()` must stay the full length — Chromium bounds the range
        // against it before skipping.
        #expect(kt.contains("override fun available(): Int = inner.available()"))
        // The stream is swapped in place. Rebuilding the response instead
        // throws `statusCode can't be less than 100` on Chromium's own thread
        // — a response from the 3-argument constructor has no status — and
        // that takes the app down, not just the request.
        #expect(kt.contains("response.data = RangeCappedInputStream(stream, end + 1)"))
        #expect(!kt.contains("response.reasonPhrase,"))
        // The skip Chromium performs has to move our counter, or the cap
        // measures from the offset rather than from the start of the file.
        #expect(kt.contains("position += skipped"))
    }

    /// Issue #242, second half: a not-found came back as a response with a
    /// null stream, which the WebView renders as `ERR_INVALID_RESPONSE` — a
    /// protocol failure, not a missing file, and an hour of looking for the
    /// wrong bug.
    @Test("a missing bundle path 404s with a body that names it")
    func bridgeKtNotFoundHasABody() {
        let kt = AndroidTemplates.swiftPWABridgeKt()
        #expect(kt.contains("private fun notFoundResponse(path: String): WebResourceResponse"))
        #expect(kt.contains("404,"))
        #expect(kt.contains("\"Not Found\","))
        // Only for our own origin: inventing a 404 for a null response on any
        // other host would break every outbound request the page makes.
        #expect(kt.contains("request.url.host == \"swift-pwa.local\""))
        // The path is escaped before it reaches the body.
        #expect(kt.contains(".replace(\"<\", \"&lt;\")"))
    }

    /// #243: an app could declare All-files access and never request it —
    /// the hand-off is `startActivity` on a Settings intent, which is JNI the
    /// Swift side has no route to.
    @Test("SwiftPWASystemPlugins can read and request All-files access")
    func systemPluginsAllFilesAccess() {
        let kt = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        // The two RPC names `AndroidPermissionAuthority` calls.
        #expect(kt.contains("\"permissions.allFilesState\" -> done(allFilesState(), null)"))
        #expect(kt.contains("\"permissions.requestAllFiles\" -> requestAllFiles(done)"))
        // Undeclared is `unavailable`, and the check is the app's own manifest
        // — a Settings screen shows nothing for an app that never asked, and
        // Play may refuse the declaration outright.
        #expect(kt.contains("private fun declaresPermission(name: String): Boolean"))
        #expect(kt.contains("MANAGE_EXTERNAL_STORAGE"))
        #expect(kt.contains("Environment.isExternalStorageManager()"))
        // The hand-off is a Settings screen, not a dialog, and the answer is
        // re-read when the user comes back.
        #expect(kt.contains("ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION"))
        #expect(kt.contains("ActivityResultContracts.StartActivityForResult()"))
        // Below API 30 the broad grant was the ordinary runtime pair, so an
        // app's Swift and JS don't branch on the OS version.
        #expect(kt.contains("READ_EXTERNAL_STORAGE"))
        #expect(kt.contains("legacyStoragePermLauncher.launch("))
    }

    @Test("SwiftPWASystemPlugins maps PackageInstaller status codes to stable names")
    func systemPluginsMapsStatuses() {
        let kt = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        // Each status the Swift side decodes must have a mapping
        // entry; missing entries would fall through to "UNKNOWN_<n>"
        // and the Swift router would surface them as
        // `STATUS_UNKNOWN_<n>` rather than the platform constant name.
        for name in [
            "SUCCESS",
            "FAILURE",
            "FAILURE_ABORTED",
            "FAILURE_BLOCKED",
            "FAILURE_CONFLICT",
            "FAILURE_INCOMPATIBLE",
            "FAILURE_INVALID",
            "FAILURE_STORAGE"
        ] {
            #expect(kt.contains("\"\(name)\""), "missing mapping for STATUS_\(name)")
        }
    }

    @Test("SwiftPWABridge declares a setFullscreen entry point wired to WindowInsetsControllerCompat")
    func bridgeKtDeclaresFullscreen() {
        let kt = AndroidTemplates.swiftPWABridgeKt()
        #expect(kt.contains("fun setFullscreen(on: Boolean)"))
        // The body must reach the modern AndroidX API; the deprecated
        // `View.setSystemUiVisibility` flag set would compile but
        // break edge-to-edge on API 30+.
        #expect(kt.contains("WindowInsetsControllerCompat"))
        #expect(kt.contains("WindowCompat.setDecorFitsSystemWindows"))
        #expect(kt.contains("BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE"))
    }

    /// Without these overrides Android WebView reports `fullscreenEnabled`
    /// false and rejects every `requestFullscreen()`. The behaviour itself is
    /// checked on a device; this pins the wiring a refactor could drop.
    @Test("element fullscreen is shown by the app, and Back leaves it first")
    func elementFullscreenWired() {
        let bridge = AndroidTemplates.swiftPWABridgeKt()
        #expect(bridge.contains("override fun onShowCustomView(view: View, callback: CustomViewCallback)"))
        #expect(bridge.contains("override fun onHideCustomView()"))
        #expect(bridge.contains("val on = appFullscreen || fullscreenView != null"))
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(activity.contains("bridge.exitElementFullscreen()"))
        #expect(activity.contains("bridge.onElementFullscreen = { leaveFullscreen.isEnabled = it }"))
    }

    @Test("selection.*: the WebView subclass is used, adds the page's items and reports gestures (#352, #353)")
    func selectionWired() {
        let bridge = AndroidTemplates.swiftPWABridgeKt()
        #expect(bridge.contains("class SwiftPWAWebView(context: Context) : WebView(context)"))
        // The page's items ride on Chromium's own toolbar via its callback.
        #expect(bridge.contains("override fun startActionMode(callback: ActionMode.Callback?, type: Int): ActionMode?"))
        #expect(bridge.contains("menu.add(SELECTION_GROUP, index, 0, title)"))
        // Handles are popup windows the WebView never sees; the class name
        // is what finds them, so a rename here is a silent loss of gestures.
        #expect(bridge.contains("\"org.chromium.android_webview.PopupTouchHandleDrawable\""))
        #expect(bridge.contains("WindowInspector.getGlobalWindowViews()"))
        #expect(bridge.contains("setOnLongClickListener"))
        // Swift's `AndroidWebViewAdapter.selectionChannel` and the Kotlin
        // dispatch name must match the strings Kotlin uses.
        #expect(bridge.contains("event.put(\"channel\", \"selection.event\")"))
        #expect(bridge.contains("fun setSelectionActions(json: JSONObject)"))
        let plugins = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(plugins.contains("\"selection.setActions\" -> { bridge.setSelectionActions(json); done(null, null) }"))
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(activity.contains("webView = SwiftPWAWebView(this)"))
        #expect(activity.contains("import dev.swiftpwa.runtime.SwiftPWAWebView"))
    }

    @Test("SwiftPWABridge declares spawnWindow + MainActivity reads the secondary intent extra")
    func bridgeKtDeclaresSpawnWindow() {
        let bridge = AndroidTemplates.swiftPWABridgeKt()
        // The Swift `AndroidAppContext.createWindow` JNI-calls this
        // entry on 2nd+ window creations; renaming either side
        // silently breaks multi-window.
        #expect(bridge.contains("fun spawnWindow(configJson: String)"))
        #expect(bridge.contains("swift-pwa.config-json"))
        #expect(bridge.contains("activity.startActivity(intent)"))

        // MainActivity is generated per-package via mainActivityKt;
        // it must recognise the secondary-Activity path via the same
        // extra key and skip spawning the Swift runtime thread (only
        // the primary owns the runtime).
        let activity = AndroidTemplates.mainActivityKt(
            packageId: "com.example.hi",
            soBaseName: "Hi"
        )
        #expect(activity.contains("\"swift-pwa.config-json\""))
        #expect(activity.contains("isSecondary = configJson != null"))
        // The onResume re-attach is what lets the primary's bridge
        // ref reclaim the global slot after the user backs out of a
        // secondary Activity.
        #expect(activity.contains("override fun onResume()"))
        #expect(activity.contains("bridge.attach()"))
    }

    /// Back can finish the root Activity while Android keeps the process, and
    /// the next primary used to start a second runtime beside the first,
    /// running the app's `configure` again (#288).
    @Test("MainActivity starts the runtime once per process and hands a new primary to it")
    func mainActivityRuntimeOncePerProcess() throws {
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(activity.contains("var runtimeStarted = false"))
        let start = try #require(activity.range(of: "if (!runtimeStarted) {"))
        let thread = try #require(activity.range(of: "thread(name = \"swift-pwa-runtime\""))
        #expect(start.upperBound < thread.lowerBound, "the runtime thread starts only behind the guard")
        #expect(activity.contains(".put(\"state\", \"reattached\")"))
        #expect(activity.contains("lastPrimaryUrl = webView.url"))
        // Back walks the page's history, and stands aside at the root.
        #expect(activity.contains("object : OnBackPressedCallback(false)"))
        #expect(activity.contains("back.isEnabled = canGoBack || pageWatchers > 0"))
        let bridge = AndroidTemplates.swiftPWABridgeKt()
        #expect(bridge.contains("override fun doUpdateVisitedHistory("))
    }

    /// Back goes to a close watcher the page holds before it walks history,
    /// as in Chrome, and a hung page can't keep it (#294).
    @Test("Back goes to the page's close watchers as Escape, and can't be trapped")
    func backGoesToCloseWatchers() throws {
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(activity.contains("import android.view.KeyEvent"))
        let watcherBranch = try #require(activity.range(of: "if (pageWatchers > 0 && unansweredBacks < 2) {"))
        let escape = try #require(activity.range(of: "KeyEvent.KEYCODE_ESCAPE"))
        let history = try #require(activity.range(of: "} else if (canGoBack) {"))
        #expect(watcherBranch.upperBound < escape.lowerBound && escape.upperBound < history.lowerBound)
        #expect(activity.contains("bridge.onBackWatchers = { count -> pageWatchers = count; unansweredBacks = 0;"))

        let bridge = AndroidTemplates.swiftPWABridgeKt()
        #expect(bridge.contains("\"__SwiftPWA__back\""))
        #expect(bridge.contains("if (isMainFrame) message.data?.toIntOrNull()?.let { onBackWatchers?.invoke(it) }"))
        #expect(bridge.contains("activity.assets.open(\"swift_pwa/back-watchers.js\")"))
        #expect(bridge.contains("var onBackWatchers: ((Int) -> Unit)? = null"))

        // The page side reports a count, and only from the top frame.
        #expect(AndroidBackWatchers.script.contains("window.top !== window || !window.__SwiftPWA__back"))
        #expect(AndroidBackWatchers.script.contains("window.CloseWatcher = class CloseWatcher extends Native"))
    }

    @Test("A debug cold start takes SWIFT_PWA_* extras as env before the library and the first WebView")
    func launchExtrasBecomeEnvironment() throws {
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        // Debug builds only: any app can start this one with extras.
        let gate = try #require(activity.range(of: """
        if ((applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0) {
                    if (!runtimeStarted && runtimeOwner == null) {
                        copyLaunchEnvironment(intent)
                        chooseWebData()
        """))
        // Before the runtime can read its environment, and before a WebView
        // exists, which is when WebView stops taking a data directory suffix.
        let load = try #require(activity.range(of: "System.loadLibrary(\"Hi\")"))
        let webView = try #require(activity.range(of: "webView = SwiftPWAWebView(this)"))
        #expect(gate.upperBound < load.lowerBound && load.upperBound < webView.lowerBound)
        #expect(activity.contains("android.system.Os.setenv(key, value, true)"))
        #expect(activity.contains("it.startsWith(\"SWIFT_PWA_\")"))
        #expect(activity.contains("\"ephemeral\" -> WebView.setDataDirectorySuffix(prefix +"))
    }

    @Test("TMPDIR is the cache dir before the library loads, and Swift can ask for both directories")
    func androidDirectories() throws {
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        let tmpdir = try #require(activity
            .range(of: "android.system.Os.setenv(\"TMPDIR\", cacheDir.absolutePath, true)"))
        let load = try #require(activity.range(of: "System.loadLibrary(\"Hi\")"))
        #expect(tmpdir.upperBound < load.lowerBound)
        // Not gated on a debug build: a release app on Android 11 needs it most.
        let gate = try #require(activity.range(of: "FLAG_DEBUGGABLE) != 0) {"))
        #expect(tmpdir.upperBound < gate.lowerBound)

        let plugins = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(plugins.contains("\"app.directories\" -> done("))
        #expect(plugins.contains(".put(\"files\", activity.filesDir.absolutePath)"))
    }

    @Test("A SAF listing asks the provider to refresh and waits for it, bounded")
    func safListingRefreshes() {
        let plugins = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(plugins.contains("internal object SafChildren"))
        #expect(plugins.contains("resolver.refresh(children, null, null)"))
        // Drive names the URI it notifies here, not on the cursor.
        #expect(plugins.contains("\"com.android.documentsui.extra.NOTIFICATION_URI\""))
        #expect(plugins.contains("val waitMs = json.optLong(\"loadingTimeoutMs\", 10_000L)"))
        #expect(plugins.contains(".put(\"loading\", listing.loading)"))
        // Serving looks in the cache before it refreshes.
        let bridge = AndroidTemplates.swiftPWABridgeKt()
        #expect(bridge.contains("projection, 0L, refresh = false, row = match)"))
    }

    @Test("A content path below a picked tree resolves, and writes create what's missing")
    func contentPathsCreate() {
        let plugins = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(plugins.contains("private fun resolveContentPath(raw: String, create: Create = Create.NOTHING"))
        #expect(plugins.contains("\"fs.mkdirContentUri\" -> fsMkdirContentUri(json, done)"))
        #expect(plugins.contains("resolveContentPath(uri, Create.FILE, mimeTypeFor(uri))"))
        // Looked up in a refreshed listing before anything is made.
        #expect(plugins
            .contains("SafChildren.query(activity.contentResolver, children, projection, 10_000L, row = named)"))
        #expect(plugins.contains("DocumentsContract.createDocument("))
    }

    @Test("fs.thumbnail asks a provider only when it declares thumbnails, and never reads the document")
    func thumbnails() {
        let plugins = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(plugins.contains("\"fs.thumbnailNative\" -> fsThumbnailNative(json, done)"))
        // Without the flag, loadThumbnail decodes an image document from its
        // full bytes — a download for Drive.
        #expect(plugins.contains("if (flags and DocumentsContract.Document.FLAG_SUPPORTS_THUMBNAIL == 0) return null"))
        #expect(plugins.contains("activity.contentResolver.loadThumbnail(uri, Size(maxSize, maxSize), null)"))
        #expect(plugins.contains("PdfRenderer(descriptor)"))
        #expect(plugins.contains("payload.put(\"image\", JSONObject.NULL)"))
    }

    @Test("build.serve mounts become InternalStoragePathHandler entries in MainActivity")
    func mainActivityServeMounts() throws {
        let activity = AndroidTemplates.mainActivityKt(
            packageId: "com.example.hi",
            soBaseName: "Hi",
            serveMounts: [
                .init(mount: "/packs", from: "data/packs"),
                .init(mount: "/thumbs", from: "cache/thumbs"),
                .init(mount: "/lib", from: "library") // bare → filesDir
            ]
        )
        // Bundle handler is present.
        #expect(activity.contains(".addPathHandler(\"/\", WebBundlePathHandler(this, \"index.html\"))"))
        // Each declared mount maps to an internal-storage handler under the
        // right root, prefix normalized to end with "/".
        #expect(activity.contains(
            ".addPathHandler(\"/packs/\", WebViewAssetLoader.InternalStoragePathHandler(this, File(filesDir, \"packs\").apply { mkdirs() }))"
        ))
        // Critical: served mounts must register BEFORE the catch-all "/" bundle
        // handler, or "/" shadows them (WebViewAssetLoader matches in order).
        let packsIdx = try #require(activity.range(of: ".addPathHandler(\"/packs/\""))
        let bundleIdx = try #require(activity.range(of: ".addPathHandler(\"/\", WebBundlePathHandler"))
        #expect(packsIdx.lowerBound < bundleIdx.lowerBound)
        #expect(activity.contains(
            ".addPathHandler(\"/thumbs/\", WebViewAssetLoader.InternalStoragePathHandler(this, File(cacheDir, \"thumbs\").apply { mkdirs() }))"
        ))
        #expect(activity.contains(
            ".addPathHandler(\"/lib/\", WebViewAssetLoader.InternalStoragePathHandler(this, File(filesDir, \"library\").apply { mkdirs() }))"
        ))
        // File import is pulled in for the handler construction.
        #expect(activity.contains("import java.io.File"))
    }

    /// Issue #212: Android served the bundle one directory down, at
    /// `/web/`, so every root-absolute URL in a page — `/styles/app.css`,
    /// `location.replace('/reader.html')` — 404'd there and nowhere else.
    /// The handler prefixes `web/` itself now, which is the only way to
    /// reach `assets/web/` from `/`: `AssetsPathHandler`'s public
    /// constructor takes no base path.
    @Test("the web bundle is served at the origin root, not under /web/")
    func mainActivityServesBundleAtRoot() {
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(activity.contains(".addPathHandler(\"/\", WebBundlePathHandler(this, \"index.html\"))"))
        #expect(activity.contains("private class WebBundlePathHandler"))
        // The prefix the delegate applies is what puts the bundle at the root.
        #expect(activity.contains("assets.handle(\"web/\" + resolved)"))
        // And nothing navigates to the old location any more.
        #expect(!activity.contains("swift-pwa.local/web/"))
    }

    /// Issue #242: the bundle entry was served at `/index.html` and at no
    /// other name, so `location.replace("/")` — the ordinary "go back to the
    /// top" — hit `ERR_INVALID_RESPONSE` on Android and worked everywhere
    /// else.
    @Test("the bundle handler serves web.entry at the origin root")
    func mainActivityServesEntryAtRoot() {
        let activity = AndroidTemplates.mainActivityKt(
            packageId: "com.example.hi", soBaseName: "Hi", entry: "app.html"
        )
        // The entry is baked into the handler, so an app whose entry isn't
        // called index.html has a working root too.
        #expect(activity.contains("WebBundlePathHandler(this, \"app.html\")"))
        #expect(activity.contains("relative.isEmpty() -> entry"))
        // A deeper directory has no entry of its own; it takes the web default.
        #expect(activity.contains("relative.endsWith(\"/\") -> relative + \"index.html\""))
    }

    @Test("no build.serve mounts leaves the asset loader chain unchanged")
    func mainActivityNoServeMounts() {
        let activity = AndroidTemplates.mainActivityKt(packageId: "com.example.hi", soBaseName: "Hi")
        #expect(!activity.contains("InternalStoragePathHandler"))
    }

    @Test("SwiftPWASystemPlugins exposes fs.* content-URI RPC methods")
    func systemPluginsContentURIDispatch() {
        let kt = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        // Four dispatch entries the Swift `AndroidContentResolver`
        // calls into. Renaming either side silently breaks SAF I/O.
        #expect(kt.contains("\"fs.readContentUri\" ->"))
        #expect(kt.contains("\"fs.writeContentUri\" ->"))
        #expect(kt.contains("\"fs.contentUriMetadata\" ->"))
        #expect(kt.contains("\"fs.readDirContentUri\" ->"))
        // Underlying calls into ContentResolver — pinning the API
        // surface so a SAF change doesn't go unnoticed.
        #expect(kt.contains("activity.contentResolver.openInputStream"))
        #expect(kt.contains("activity.contentResolver.openOutputStream"))
        #expect(kt.contains("activity.contentResolver.query"))
    }

    /// #250: Android is the one platform with no synchronous source for the
    /// app's own name — no `Info.plist`, and a process name of
    /// `app_process64`, the zygote binary. That reached `app.name`, and a
    /// user-visible folder derived from it would have been
    /// `/sdcard/Documents/app_process64`.
    @Test("SwiftPWASystemPlugins can report the Activity's own label")
    func systemPluginsReportsAppLabel() {
        let kt = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(kt.contains("\"app.label\" -> done(appLabel(), null)"))
        #expect(kt.contains("activity.applicationInfo.loadLabel(activity.packageManager)"))
        // The package name where a label isn't readable — never empty.
        #expect(kt.contains("if (label.isEmpty()) activity.packageName else label"))
    }

    /// #246: a SAF tree could be picked and persisted but never listed, so an
    /// app held a durable grant to a folder and could never learn the URIs of
    /// anything in it.
    @Test("SwiftPWASystemPlugins lists a SAF tree, tree-aware both ways")
    func systemPluginsListsSAFTree() {
        let kt = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        // A tree URI and a document URI are not interchangeable: children come
        // from the tree document id for a freshly picked tree and from the
        // document id once we're descending, so both spellings must be there.
        #expect(kt.contains("DocumentsContract.getTreeDocumentId(tree)"))
        #expect(kt.contains("DocumentsContract.isDocumentUri(activity, tree)"))
        #expect(kt.contains("DocumentsContract.buildChildDocumentsUriUsingTree(tree, documentId)"))
        // Each row's document id has to go back through this before it can be
        // opened or descended into; the raw id is not a URI, and the child's
        // URI without the tree carries no grant.
        #expect(kt.contains("DocumentsContract.buildDocumentUriUsingTree(tree, id)"))
        // The entries decode straight into `FsEntry`.
        for field in ["\"name\"", "\"path\"", "\"isDir\"", "\"isFile\""] {
            #expect(kt.contains(".put(\(field)"))
        }
        // Sorted, because the path-backed `fs.readDir` sorts and a page
        // rendering a library shouldn't have to care which one it got.
        #expect(kt.contains("rows.sortBy { it.getString(\"name\") }"))
        // And metadata stops claiming every content URI is a file — every
        // subdirectory in that listing is one an app asks about before
        // descending.
        #expect(kt.contains("DocumentsContract.Document.MIME_TYPE_DIR"))
        #expect(kt.contains("payload.put(\"isDir\", isDir)"))
        // An unknown size is omitted rather than zeroed: "0 bytes" is a claim
        // a caller acts on, and a network-backed provider legitimately has
        // nothing to say.
        #expect(kt.contains("if (size >= 0) payload.put(\"size\", size)"))
    }

    /// #255: `window.snapshot` is the one page-facing capability whose Android
    /// half is Kotlin — the WebView belongs to the bridge, and `View.draw` is
    /// UI-thread-only, so the Swift adapter can only ask.
    /// One shared thread made every file, network and secrets call wait
    /// behind a SAF listing's refresh wait (up to 10 s), and ran parallel
    /// listings one at a time (#322).
    @Test("the plugins run off-UI-thread work on a pool, not one shared thread")
    func pluginsUseAPool() throws {
        let plugins = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        let declaration = try #require(
            plugins.range(of: "private val backgroundExecutor = java.util.concurrent.ThreadPoolExecutor(")
        )
        let pool = plugins[declaration.upperBound...].prefix(160)
        #expect(pool.contains("8, 8, 30L, java.util.concurrent.TimeUnit.SECONDS"))
        #expect(pool.contains("allowCoreThreadTimeOut(true)"))
        #expect(!plugins.contains("backgroundExecutor = Executors.newSingleThreadExecutor()"))
        // The one piece of state an executor job set unguarded: two installs
        // on the pool could register the installer receiver twice.
        let register = try #require(plugins.range(of: "private fun registerInstallerReceiverIfNeeded()"))
        let annotation = try #require(plugins[..<register.lowerBound].range(of: "@Synchronized", options: .backwards))
        let adjacent = plugins[annotation.upperBound ..< register.lowerBound].allSatisfy(\.isWhitespace)
        #expect(adjacent)
    }

    @Test("the bridge can snapshot its WebView, and the RPC reaches it")
    func bridgeSnapshotsTheWebView() throws {
        let bridge = AndroidTemplates.swiftPWABridgeKt()
        // Drawing the view, not capturing the screen: the app's own pixels,
        // available while the window is occluded and with no permission.
        #expect(bridge
            .contains("fun snapshotPngBase64(region: android.graphics.RectF?, scale: Double, done: (String?) -> Unit)"))
        // PixelCopy reads the composited surface; `View.draw` alone misses
        // every GPU layer, which on a Fold7 turned a full-screen canvas of
        // noise into one flat colour while the DOM around it came through.
        #expect(bridge.contains("android.view.PixelCopy.request("))
        #expect(bridge.contains("webView.getLocationInWindow(origin)"))
        // …and it still falls back, because PixelCopy needs a window on screen,
        // drawing the same region the copy would have read.
        #expect(bridge.contains("canvas.translate(-crop.left.toFloat(), -crop.top.toFloat())"))
        #expect(bridge.contains("webView.draw(canvas)"))
        // A region is a share of the view, not CSS pixels times the density: a
        // page zoomed out to fit wide content made a density-scaled quarter the
        // whole window (#255). The copy itself is cropped, ahead of the encode.
        #expect(bridge.contains("Math.round(region.left * width), Math.round(region.top * height)"))
        #expect(bridge.contains("val source = android.graphics.Rect(crop).apply { offset(origin[0], origin[1]) }"))
        #expect(bridge.contains("android.graphics.Bitmap.CompressFormat.PNG"))
        // NO_WRAP: a base64 string with newlines in it is not what
        // `Data(base64Encoded:)` accepts on the Swift side by default.
        #expect(bridge.contains("android.util.Base64.NO_WRAP"))
        // A bitmap per snapshot is the largest allocation this bridge makes;
        // leaking one per frame of an animation would be the whole feature's
        // cost.
        #expect(bridge.contains("bitmap.recycle()"))
        // The encode is off the UI thread: a WebView draws no frames while that
        // thread is busy, and on a Pixel 3a the encode froze it for ~400 ms
        // per snapshot (#325).
        #expect(bridge
            .contains("private val snapshotEncoder = java.util.concurrent.Executors.newSingleThreadExecutor()"))
        let handOff = try #require(bridge.range(of: "snapshotEncoder.execute {"))
        let encode = try #require(bridge.range(of: "val encoded = encodeBitmapToPng(bitmap)"))
        #expect(handOff.upperBound < encode.lowerBound)
        // …and so is quoting the reply, which for a snapshot is hundreds of
        // kilobytes. One serial thread, then the post, so frames keep the order
        // they were sent in.
        let afterPost = try #require(bridge.components(separatedBy: "fun postToPage(json: String) {").last)
        let post = try #require(afterPost.components(separatedBy: "fun loadUrl(").first)
        let serial = try #require(post.range(of: "outbound.execute {"))
        let quote = try #require(post.range(of: "org.json.JSONObject.quote(json)"))
        let toMain = try #require(post.range(of: "main.post {"))
        #expect(serial.upperBound < quote.lowerBound && quote.upperBound < toMain.lowerBound)
        #expect(bridge.contains("private val outbound = java.util.concurrent.Executors.newSingleThreadExecutor()"))

        let plugins = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        #expect(plugins.contains("\"window.snapshot\" -> windowSnapshot(json, done)"))
        #expect(plugins.contains("val viewport = json.getJSONObject(\"viewport\")"))
        // The reply shape the Swift adapter decodes.
        #expect(plugins.contains("JSONObject().put(\"pngBase64\", encoded)"))
    }

    @Test("SwiftPWASystemPlugins pushes install events on the 'updater.install' channel")
    func systemPluginsPushesInstallChannel() {
        let kt = AndroidTemplates.swiftPWASystemPluginsKt(enableGeminiNano: false)
        // Channel name pins the contract between the Kotlin
        // BroadcastReceiver and `AndroidUpdater.installEventChannel`
        // on the Swift side. Keep these two in sync.
        #expect(kt.contains("\"channel\""))
        #expect(kt.contains("\"updater.install\""))
        // Receiver actually calls the JNI symbol — covers the path
        // from "broadcast lands" to "event reaches Swift".
        #expect(kt.contains("bridge.nativeHostEvent("))
    }

    @Test("no signing anywhere returns nil (back-compat with v0.5.0 scaffolds)")
    func resolveSigningNone() throws {
        let manifest = PWAManifest(
            id: "com.example.hi",
            name: "Hi",
            version: "1.0.0",
            description: nil,
            icon: nil,
            web: .init(directory: "web"),
            window: .init(title: "Hi"),
            android: .init(packageId: "com.example.hi")
        )
        let bundler = AndroidBundler(
            manifest: manifest,
            projectRoot: URL(fileURLWithPath: "/tmp"),
            outputDir: URL(fileURLWithPath: "/tmp/build"),
            abis: ["arm64-v8a"],
            crossCompile: false,
            pruneRuntime: false,
            signKeystoreOverride: nil,
            keyAliasOverride: nil
        )
        let signing = try bundler.resolveSigning()
        #expect(signing == nil)
    }
}

/// Coverage for the stale-incremental-cross-compile guard: fingerprinting the
/// swift-pwa runtime ABI surface and wiping `.build/<triple>` when it changes.
/// Prevents the value-witness-copy SIGSEGV that a mid-struct layout change
/// (e.g. PR #49's `WindowConfig`) produced from a stale Android build cache.
@Suite("Android bundler — ABI-fingerprint cache guard")
struct AndroidBundlerCacheGuardTests {
    private let triple = "aarch64-unknown-linux-android28"

    /// Build a fake consumer project with a git-checkout-shaped swift-pwa
    /// runtime tree and a populated `.build/<triple>` cache. Returns the project
    /// root and the one source file the tests mutate.
    private func makeProject() throws -> (root: URL, source: URL) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pwa-abi-\(UUID().uuidString)")
        let core = root.appendingPathComponent(".build/checkouts/swift-pwa/Sources/SwiftPWACore")
        try fm.createDirectory(at: core, withIntermediateDirectories: true)
        let source = core.appendingPathComponent("WindowConfig.swift")
        try "public struct WindowConfig { public var title: String }".write(
            to: source, atomically: true, encoding: .utf8
        )
        try fm.createDirectory(
            at: root.appendingPathComponent(".build/\(triple)"), withIntermediateDirectories: true
        )
        return (root, source)
    }

    @Test("fingerprint is stable for unchanged sources and shifts when they change")
    func fingerprintStability() throws {
        let (root, source) = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }

        let a = AndroidBundler.runtimeABIFingerprint(projectRoot: root)
        let b = AndroidBundler.runtimeABIFingerprint(projectRoot: root)
        #expect(a == b) // deterministic across calls (not Swift's randomized hashValue)

        try "public struct WindowConfig { public var origin: Int?; public var title: String }"
            .write(to: source, atomically: true, encoding: .utf8)
        let c = AndroidBundler.runtimeABIFingerprint(projectRoot: root)
        #expect(c != a) // a real content change moves the digest
    }

    @Test("locateSwiftPWASources finds the runtime tree under .build/checkouts")
    func locatesSources() throws {
        let (root, _) = try makeProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let found = AndroidBundler.locateSwiftPWASources(projectRoot: root)
        #expect(found?.appendingPathComponent("SwiftPWACore").lastPathComponent == "SwiftPWACore")
    }

    /// The toolchain half of the stamp, held constant unless a test varies it.
    private static let ndkA = AndroidBundler.crossCompileToolchainIdentity(
        ndk: "/Users/x/Library/Android/sdk/ndk/27.3.13750724", sdkBundleID: "swift-6.2-RELEASE-android-0.1"
    )

    @Test("guard wipes a pre-stamp cache, then leaves an unchanged one alone")
    func cleanOnFirstThenNoop() throws {
        let fm = FileManager.default
        let (root, _) = try makeProject()
        defer { try? fm.removeItem(at: root) }
        let tripleDir = root.appendingPathComponent(".build/\(triple)")
        let marker = tripleDir.appendingPathComponent("stale.o")
        try "old".write(to: marker, atomically: true, encoding: .utf8)

        // No stamp yet (a cache predating the guard) → must clean.
        AndroidBundler.cleanStaleCrossCompileCacheIfNeeded(
            projectRoot: root, triple: triple, toolchain: Self.ndkA
        )
        #expect(!fm.fileExists(atPath: marker.path)) // stale object wiped
        let stamp = tripleDir.appendingPathComponent(".swiftpwa-abi-fingerprint")
        #expect(fm.fileExists(atPath: stamp.path)) // fresh stamp written

        // A new object with the stamp matching current sources → no clean.
        try "new".write(to: marker, atomically: true, encoding: .utf8)
        AndroidBundler.cleanStaleCrossCompileCacheIfNeeded(
            projectRoot: root, triple: triple, toolchain: Self.ndkA
        )
        #expect(fm.fileExists(atPath: marker.path)) // preserved: incremental stays fast
    }

    @Test("guard re-cleans after the runtime sources change")
    func cleanAfterSourceChange() throws {
        let fm = FileManager.default
        let (root, source) = try makeProject()
        defer { try? fm.removeItem(at: root) }
        let tripleDir = root.appendingPathComponent(".build/\(triple)")

        // Stamp the cache against the current sources.
        AndroidBundler.cleanStaleCrossCompileCacheIfNeeded(
            projectRoot: root, triple: triple, toolchain: Self.ndkA
        )
        let marker = tripleDir.appendingPathComponent("obj.o")
        try "x".write(to: marker, atomically: true, encoding: .utf8)

        // Change a core type's layout → next guard run must wipe the cache.
        try "public struct WindowConfig { public var origin: Int?; public var title: String }"
            .write(to: source, atomically: true, encoding: .utf8)
        AndroidBundler.cleanStaleCrossCompileCacheIfNeeded(
            projectRoot: root, triple: triple, toolchain: Self.ndkA
        )
        #expect(!fm.fileExists(atPath: marker.path))
    }

    @Test("guard re-cleans when the NDK moves, with the sources untouched")
    func cleanAfterToolchainChange() throws {
        // The real failure this catches: the cached `.pcm` files embed the NDK's
        // header paths, so a moved (or upgraded) NDK makes the same module
        // resolve through two paths and the build dies with `module
        // '_Builtin_stddef' is defined in both …`.
        let fm = FileManager.default
        let (root, _) = try makeProject()
        defer { try? fm.removeItem(at: root) }
        let tripleDir = root.appendingPathComponent(".build/\(triple)")

        AndroidBundler.cleanStaleCrossCompileCacheIfNeeded(
            projectRoot: root, triple: triple, toolchain: Self.ndkA
        )
        let marker = tripleDir.appendingPathComponent("obj.o")
        try "x".write(to: marker, atomically: true, encoding: .utf8)

        let movedNDK = AndroidBundler.crossCompileToolchainIdentity(
            ndk: "/Users/x/Code-3p/android-ndk-r27d", sdkBundleID: "swift-6.2-RELEASE-android-0.1"
        )
        AndroidBundler.cleanStaleCrossCompileCacheIfNeeded(
            projectRoot: root, triple: triple, toolchain: movedNDK
        )
        #expect(!fm.fileExists(atPath: marker.path))
    }

    @Test("first-ever build stamps the cache, so the next one doesn't wipe a good one")
    func stampsBeforeFirstBuild() throws {
        let fm = FileManager.default
        let (root, _) = try makeProject()
        defer { try? fm.removeItem(at: root) }
        // No `.build/<triple>` at all — the state before the very first
        // cross-compile. Without a stamp here, the *second* build would see an
        // unstamped cache and force a needless full rebuild.
        let tripleDir = root.appendingPathComponent(".build/\(triple)")
        try fm.removeItem(at: tripleDir)

        AndroidBundler.cleanStaleCrossCompileCacheIfNeeded(
            projectRoot: root, triple: triple, toolchain: Self.ndkA
        )
        let stamp = tripleDir.appendingPathComponent(".swiftpwa-abi-fingerprint")
        #expect(fm.fileExists(atPath: stamp.path))

        let marker = tripleDir.appendingPathComponent("obj.o")
        try "x".write(to: marker, atomically: true, encoding: .utf8)
        AndroidBundler.cleanStaleCrossCompileCacheIfNeeded(
            projectRoot: root, triple: triple, toolchain: Self.ndkA
        )
        #expect(fm.fileExists(atPath: marker.path)) // second build keeps the cache
    }

    @Test("stamp round-trips and names which half changed")
    func stampReasons() throws {
        let stamp = AndroidBundler.CrossCompileStamp(runtime: "abc", toolchain: "ndk=/a sdk=s")
        #expect(AndroidBundler.CrossCompileStamp.parse(stamp.serialized) == stamp)
        #expect(AndroidBundler.CrossCompileStamp.parse("garbage") == nil)

        #expect(stamp.reasonToClean(comparedTo: stamp) == nil)
        #expect(stamp.reasonToClean(comparedTo: nil) == "no fingerprint from a previous build")
        let otherRuntime = AndroidBundler.CrossCompileStamp(runtime: "zzz", toolchain: "ndk=/a sdk=s")
        #expect(stamp.reasonToClean(comparedTo: otherRuntime) == "the swift-pwa runtime changed")
        let otherNDK = AndroidBundler.CrossCompileStamp(runtime: "abc", toolchain: "ndk=/b sdk=s")
        #expect(try #require(stamp.reasonToClean(comparedTo: otherNDK)).contains("Android toolchain changed"))
        let bothMoved = AndroidBundler.CrossCompileStamp(runtime: "zzz", toolchain: "ndk=/b sdk=s")
        #expect(stamp.reasonToClean(comparedTo: bothMoved)?.contains("both changed") == true)
    }
}
