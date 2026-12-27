THEOS ?= $(HOME)/theos
IDEVICE_SOURCE ?= $(HOME)/.local/share/ipados-gpu-mvp/idevice-source
IDEVICE_LIB ?= $(IDEVICE_SOURCE)/target/aarch64-apple-ios/release/libidevice_ffi.a
ARCHS := arm64
IOS_SDK_VERSION ?= 16.5
TARGET := iphone:clang:$(IOS_SDK_VERSION):17.0
PACKAGE_FORMAT := ipa

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME := GPUProbe
GPUProbe_FILES := main.m LocalDevice.m Dashboard.m Telemetry.m MonitorPiP.m Processes.m
GPUProbe_USE_MODULES := 0
GPUProbe_CFLAGS := -fobjc-arc -Wall -I$(IDEVICE_SOURCE)/ffi
GPUProbe_FRAMEWORKS := UIKit Foundation CoreGraphics QuartzCore BackgroundTasks UserNotifications UniformTypeIdentifiers Security SystemConfiguration IOKit Network AVKit AVFoundation CoreMedia CoreVideo
GPUProbe_LDFLAGS := $(IDEVICE_LIB) -lresolv

include $(THEOS_MAKE_PATH)/application.mk
