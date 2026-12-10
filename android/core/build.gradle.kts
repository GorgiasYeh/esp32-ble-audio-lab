// 純 Kotlin/JVM：協定、.baf、虛擬裝置。不依賴 Android，可以在 Mac 上直接 `gradle :core:test`（ADR 0021）。
plugins { alias(libs.plugins.kotlin.jvm) }

kotlin { jvmToolchain(17) }

dependencies {
    testImplementation(libs.kotlin.test)
    testImplementation(libs.junit)
}

tasks.test {
    // 跟 Swift、韌體共用的位元組範例
    systemProperty("vectorsFile", rootProject.file("../firmware/components/bap_proto/test/vectors.txt").absolutePath)
}
