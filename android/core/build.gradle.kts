import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    kotlin("jvm") version "2.2.10"
}

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
        allWarningsAsErrors.set(true)
    }
}

dependencies {
    // Android has org.json itself, so the app is to take it from there.
    compileOnly("org.json:json:20260814")
    testImplementation("org.json:json:20260814")
    testImplementation("junit:junit:4.13.2")
}

tasks.test {
    val repository = rootDir.parentFile
    systemProperty("repository", repository.path)
    inputs.dir(repository.resolve("schema"))
    inputs.dir(repository.resolve("example"))
    inputs.file(repository.resolve("tools/serve-examples.py"))
    maxHeapSize = "256m"
    testLogging { events("passed", "failed", "skipped") }
}
