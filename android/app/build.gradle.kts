plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.compose)
}

android {
    namespace = "lab.esp32bleaudio.rx"
    compileSdk {
        version = release(37) { minorApiLevel = 1 }
    }
    defaultConfig {
        applicationId = "lab.esp32bleaudio.rx"
        minSdk = 31
        targetSdk = 36
        versionCode = 1
        versionName = "0.1"
        // 手機與 Apple 晶片 Mac 的模擬器都是 arm64；其他 CPU 的 ML Kit 函式庫約 46 MB，不包
        ndk { abiFilters += "arm64-v8a" }
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    // 語音範例跟 iOS 共用同一個檔（不複製一份 600 KB 的二進位檔）
    sourceSets["main"].assets.directories.add("../../ios/BLEAudioRx/Resources")
    buildFeatures { compose = true }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation(project(":core"))
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.lifecycle.runtime.compose)
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.material3)
    implementation(libs.compose.ui.tooling.preview)
    implementation(libs.mlkit.translate) // 裝置上翻譯（ADR 0021 H1）
    implementation(libs.mlkit.speech) // 裝置上轉文字（ADR 0021 E1）
    implementation(libs.mlkit.prompt) // 裝置上草稿，Gemini Nano（ADR 0021 G1）
    debugImplementation(libs.compose.ui.tooling)
    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.kotlin.test)
}
