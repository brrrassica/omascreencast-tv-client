# Android.mk for moonlight-core and binding
MY_LOCAL_PATH := $(call my-dir)

PREBUILT_LIBS_DIR := $(MY_LOCAL_PATH)/../../../../../libs

ifeq ($(wildcard $(PREBUILT_LIBS_DIR)/opus),)
$(error Missing prebuilt dependencies in $(PREBUILT_LIBS_DIR). Run './gradlew :app:setupDeps' to download them.)
endif

ifeq ($(wildcard $(PREBUILT_LIBS_DIR)/openssl),)
$(error Missing prebuilt dependencies in $(PREBUILT_LIBS_DIR). Run './gradlew :app:setupDeps' to download them.)
endif

ifeq ($(wildcard $(PREBUILT_LIBS_DIR)/libexpat),)
$(error Missing prebuilt dependencies in $(PREBUILT_LIBS_DIR). Run './gradlew :app:setupDeps' to download them.)
endif

# setupDeps only populates the prebuilt libs above. The nested moonlight-common-c
# submodule sources compiled below are fetched by git, so a cold checkout needs
# BOTH steps before this makefile can build.
ifeq ($(wildcard $(MY_LOCAL_PATH)/moonlight-common-c/enet/callbacks.c),)
$(error Missing moonlight-common-c enet submodule sources. Run BOTH './gradlew :app:setupDeps' AND 'git submodule update --init --recursive' before building.)
endif

ifeq ($(wildcard $(MY_LOCAL_PATH)/moonlight-common-c/nanors/rs.c),)
$(error Missing moonlight-common-c nanors submodule sources. Run BOTH './gradlew :app:setupDeps' AND 'git submodule update --init --recursive' before building.)
endif

LOCAL_PATH := $(PREBUILT_LIBS_DIR)/opus
include $(CLEAR_VARS)
LOCAL_MODULE := libopus
LOCAL_SRC_FILES := $(TARGET_ARCH_ABI)/libopus.a
LOCAL_EXPORT_C_INCLUDES := $(LOCAL_PATH)/include
include $(PREBUILT_STATIC_LIBRARY)

LOCAL_PATH := $(PREBUILT_LIBS_DIR)/openssl
include $(CLEAR_VARS)
LOCAL_MODULE := libcrypto
LOCAL_SRC_FILES := $(TARGET_ARCH_ABI)/libcrypto.a
LOCAL_EXPORT_C_INCLUDES := $(LOCAL_PATH)/include
include $(PREBUILT_STATIC_LIBRARY)

LOCAL_PATH := $(PREBUILT_LIBS_DIR)/libexpat
include $(CLEAR_VARS)
LOCAL_MODULE := libexpat
LOCAL_SRC_FILES := $(TARGET_ARCH_ABI)/libexpat.a
LOCAL_EXPORT_C_INCLUDES := $(LOCAL_PATH)/include
include $(PREBUILT_STATIC_LIBRARY)

LOCAL_PATH := $(MY_LOCAL_PATH)

include $(CLEAR_VARS)
LOCAL_MODULE    := moonlight-core

LOCAL_SRC_FILES := moonlight-common-c/src/AudioStream.c \
                   moonlight-common-c/src/ByteBuffer.c \
                   moonlight-common-c/src/Connection.c \
                   moonlight-common-c/src/ConnectionTester.c \
                   moonlight-common-c/src/ControlStream.c \
                   moonlight-common-c/src/FakeCallbacks.c \
                   moonlight-common-c/src/InputStream.c \
                   moonlight-common-c/src/LinkedBlockingQueue.c \
                   moonlight-common-c/src/Misc.c \
                   moonlight-common-c/src/Pairing.c \
                   moonlight-common-c/src/Platform.c \
                   moonlight-common-c/src/PlatformCrypto.c \
                   moonlight-common-c/src/PlatformSockets.c \
                   moonlight-common-c/src/RtpAudioQueue.c \
                   moonlight-common-c/src/RtpVideoQueue.c \
                   moonlight-common-c/src/RtspConnection.c \
                   moonlight-common-c/src/RtspParser.c \
                   moonlight-common-c/src/SdpGenerator.c \
                   moonlight-common-c/src/SimpleStun.c \
                   moonlight-common-c/src/VideoDepacketizer.c \
                   moonlight-common-c/src/VideoFormats.c \
                   moonlight-common-c/src/VideoStream.c \
                   moonlight-common-c/nanors/deps/obl/oblas_common.c \
                   moonlight-common-c/nanors/deps/obl/oblas_lite.c \
                   moonlight-common-c/nanors/rs.c \
                   moonlight-common-c/enet/callbacks.c \
                   moonlight-common-c/enet/compress.c \
                   moonlight-common-c/enet/host.c \
                   moonlight-common-c/enet/list.c \
                   moonlight-common-c/enet/packet.c \
                   moonlight-common-c/enet/peer.c \
                   moonlight-common-c/enet/protocol.c \
                   moonlight-common-c/enet/unix.c \
                   moonlight-common-c/enet/win32.c \
                   simplejni.c \
                   callbacks.c \
                   minisdl.c \


LOCAL_C_INCLUDES := $(LOCAL_PATH)/moonlight-common-c/enet/include \
                    $(LOCAL_PATH)/moonlight-common-c/nanors/deps/obl \
                    $(LOCAL_PATH)/moonlight-common-c/nanors \
                    $(LOCAL_PATH)/moonlight-common-c/src \

LOCAL_CFLAGS := -DHAS_SOCKLEN_T=1 -DLC_ANDROID -DHAVE_CLOCK_GETTIME=1

# Upstream debug builds define LC_DEBUG, which turns on validation asserts and
# FEC validation mode. Those abort (SIGABRT) on hosts whose audio FEC headers
# deviate from GFE's canonical values, so shipped builds of every type must
# use the upstream release behavior instead.

LOCAL_LDLIBS := -llog

LOCAL_STATIC_LIBRARIES := libopus libcrypto libexpat cpufeatures
LOCAL_LDFLAGS += -Wl,--exclude-libs,ALL

LOCAL_BRANCH_PROTECTION := standard

include $(BUILD_SHARED_LIBRARY)

$(call import-module,android/cpufeatures)