# Application.mk for Moonlight

# APP_PLATFORM is the floor for standalone ndk-build runs; AGP overrides it
# with the minSdk from build.gradle (currently 30 / Android 11).
APP_PLATFORM := android-21

# We support 16KB pages
APP_SUPPORT_FLEXIBLE_PAGE_SIZES := true
