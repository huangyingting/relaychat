plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "io.relaychat.app"
    compileSdk = 36
    ndkVersion = "27.2.12479018"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "io.relaychat.app"
        minSdk = 26
        targetSdk = 35
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        if (!project.hasProperty("split-per-abi")) {
            ndk {
                abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
            }
        }
    }

    sourceSets {
        getByName("main") {
            jniLibs.srcDirs("src/main/jniLibs")
        }
    }

    signingConfigs {
        val keystorePath = System.getenv("RELAYCHAT_KEYSTORE_PATH")
        if (!keystorePath.isNullOrBlank()) {
            create("release") {
                storeFile = file(keystorePath)
                storePassword = System.getenv("RELAYCHAT_KEYSTORE_PASSWORD") ?: ""
                keyAlias = System.getenv("RELAYCHAT_KEY_ALIAS") ?: ""
                keyPassword = System.getenv("RELAYCHAT_KEY_PASSWORD") ?: ""
            }
        }
    }

    packaging {
        jniLibs {
            // Compress .so payloads inside APK/AAB to keep per-ABI downloads lean (~25-30 MB).
            useLegacyPackaging = true
        }
    }

    buildTypes {
        release {
            val releaseSign = signingConfigs.findByName("release")
            val allowDebugFallback =
                project.hasProperty("allowDebugReleaseSigning") ||
                System.getenv("RELAYCHAT_ALLOW_DEBUG_RELEASE_SIGNING") == "1"
            if (releaseSign != null) {
                signingConfig = releaseSign
            } else if (allowDebugFallback) {
                signingConfig = signingConfigs.getByName("debug")
            } else {
                // Issue #40: Fail fast when assembling a release artifact without a real keystore.
                val requestedRelease = gradle.startParameter.taskNames.any {
                    it.contains("Release", ignoreCase = true)
                }
                if (requestedRelease) {
                    throw GradleException(
                        "Release signing keystore not configured. Set RELAYCHAT_KEYSTORE_PATH (and password/alias env vars) or pass -PallowDebugReleaseSigning for local testing."
                    )
                }
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("com.google.zxing:core:3.5.3")
    testImplementation("junit:junit:4.13.2")
}
