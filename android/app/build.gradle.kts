import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
val hasReleaseSigning = keystorePropertiesFile.exists()
if (hasReleaseSigning) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}

android {
    androidResources { noCompress += "tflite" }
    namespace = "com.applenana.banana_thermal"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.applenana.banana_thermal"
        manifestPlaceholders["appLabel"] = "BananaThermal Studio"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseSigning) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    externalNativeBuild {
        cmake { path = file("../../native/starthermal/CMakeLists.txt") }
    }

    buildTypes {
        getByName("debug") {
            // Hardware testing alongside a signed installation and its photo library.
            applicationIdSuffix = ".srpreview"
            manifestPlaceholders["appLabel"] = "BananaThermal SR"
        }
        release {
            // Allow AOT performance tests without replacing the production app.
            if (!hasReleaseSigning && providers.environmentVariable("BANANA_SR_PREVIEW").orNull == "1") {
                applicationIdSuffix = ".srpreview"
                manifestPlaceholders["appLabel"] = "BananaThermal SR"
            }
            // 本地未配置 key.properties 时保留 debug 回退，方便开发构建；
            // GitHub tag 构建会强制注入持久 release 密钥，不允许静默换签名。
            signingConfig = if (hasReleaseSigning) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation(project(":mobile-sr"))
}
