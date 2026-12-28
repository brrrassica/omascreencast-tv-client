# Don't obfuscate code
-dontobfuscate

# Moonlight common
-keep class com.limelight.nvstream.jni.* {*;}

# Okio
-dontwarn java.nio.file.*
-dontwarn org.codehaus.mojo.animal_sniffer.IgnoreJRERequirement
-dontwarn okio.**
