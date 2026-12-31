// Android shell for the Hypno operator app: a WebView that loads
// out/hypno_web from the app's assets.  Built by tools/hooks/apk.aiml.
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = "hypno"
include(":app")
