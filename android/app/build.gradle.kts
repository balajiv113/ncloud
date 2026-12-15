plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "app.ncloud.ncloud"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlin {
        compilerOptions {
            jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
        }
    }

    val previewBuild = providers.gradleProperty("ncloudPreview").isPresent

    defaultConfig {
        applicationId = "app.ncloud.ncloud"
        manifestPlaceholders["appLabel"] = if (previewBuild) "nCloud Preview" else "nCloud"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    val previewKeystore = System.getenv("NCLOUD_PREVIEW_KEYSTORE")
    val uploadKeystore = System.getenv("NCLOUD_UPLOAD_KEYSTORE")
    val storeBundle = gradle.startParameter.taskNames.any { it.contains("bundle", ignoreCase = true) }
    signingConfigs {
        if (uploadKeystore != null) {
            create("upload") {
                storeFile = file(uploadKeystore)
                storePassword = requireNotNull(System.getenv("NCLOUD_STORE_PASSWORD"))
                keyAlias = requireNotNull(System.getenv("NCLOUD_UPLOAD_ALIAS"))
                keyPassword = requireNotNull(System.getenv("NCLOUD_KEY_PASSWORD"))
            }
        }
        if (previewKeystore != null) {
            create("preview") {
                storeFile = file(previewKeystore)
                storePassword = "android"
                keyAlias = "androiddebugkey"
                keyPassword = "android"
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            applicationIdSuffix = if (previewBuild) ".preview" else null
            // CI uses a persistent preview key so updates install over each other.
            signingConfig = when {
                uploadKeystore != null -> signingConfigs.getByName("upload")
                // Never sign Play bundles with the development preview key.
                storeBundle -> null
                previewKeystore != null -> signingConfigs.getByName("preview")
                else -> signingConfigs.getByName("debug")
            }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("androidx.browser:browser:1.10.0")
    testImplementation("junit:junit:4.13.2")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test:rules:1.6.1")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
}
