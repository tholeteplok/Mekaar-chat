import java.util.Properties
import java.io.FileInputStream
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.google.gms.google-services")
}

android {
    namespace = "com.mekaar.mekaar_chat"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        val isCI = System.getenv("CI") == "true" || System.getenv("GITHUB_ACTIONS") == "true"
        val isExplicitProd = project.hasProperty("prod") || System.getenv("MEKAAR_PROD") == "true"
        val isProduction = isCI || isExplicitProd

        val targetApplicationId = if (isProduction) "com.mekaar.app" else "com.mekaar.dev"
        val targetAppName = if (isProduction) "Mekaar" else "Mekaar Dev"

        applicationId = targetApplicationId
        manifestPlaceholders["appName"] = targetAppName
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    val keystorePropertiesFile = rootProject.file("key.properties")
    val keystoreProperties = Properties()
    if (keystorePropertiesFile.exists()) {
        keystoreProperties.load(FileInputStream(keystorePropertiesFile))
    }

    signingConfigs {
        create("release") {
            val keystoreFile = file("mekaar_release.jks")
            val envPass: String? = System.getenv("KEYSTORE_PASSWORD")
            val propPass: String? = keystoreProperties.getProperty("storePassword")
            val pass = if (!envPass.isNullOrEmpty()) envPass else propPass

            val envKeyPass: String? = System.getenv("KEY_PASSWORD")
            val propKeyPass: String? = keystoreProperties.getProperty("keyPassword")
            val keyPass = if (!envKeyPass.isNullOrEmpty()) envKeyPass else (propKeyPass ?: pass)

            val envAlias: String? = System.getenv("KEY_ALIAS")
            val propAlias: String? = keystoreProperties.getProperty("keyAlias")
            val alias = if (!envAlias.isNullOrEmpty()) envAlias else propAlias

            val isCI = System.getenv("CI") == "true" || System.getenv("GITHUB_ACTIONS") == "true"
            val isExplicitProd = project.hasProperty("prod") || System.getenv("MEKAAR_PROD") == "true"
            val isProduction = isCI || isExplicitProd

            if (isProduction) {
                if (!keystoreFile.exists() ||
                    pass.isNullOrEmpty() ||
                    keyPass.isNullOrEmpty() ||
                    alias.isNullOrEmpty()
                ) {
                    throw GradleException(
                        "Build produksi (com.mekaar.app) membutuhkan android/app/mekaar_release.jks, " +
                            "KEYSTORE_PASSWORD, KEY_PASSWORD, dan KEY_ALIAS yang valid. " +
                            "Fallback password & debug signing diblokir (U-03/U-07)."
                    )
                }
                storeFile = keystoreFile
                storePassword = pass
                keyAlias = alias
                keyPassword = keyPass
            } else if (keystoreFile.exists() && !pass.isNullOrEmpty() && !keyPass.isNullOrEmpty() && !alias.isNullOrEmpty()) {
                storeFile = keystoreFile
                storePassword = pass
                keyAlias = alias
                keyPassword = keyPass
            } else {
                val debugSigning = signingConfigs.getByName("debug")
                storeFile = debugSigning.storeFile
                storePassword = debugSigning.storePassword
                keyAlias = debugSigning.keyAlias
                keyPassword = debugSigning.keyPassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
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
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation("androidx.core:core-ktx:1.13.1")
    implementation(platform("com.google.firebase:firebase-bom:35.2.0"))
    implementation("com.google.firebase:firebase-messaging")
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
