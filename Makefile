# AdBlocker 编译配置（Theos）
# 生成的是「裸 dylib」，不含 Substrate/ElleKit 依赖，可直接用 TrollFools 注入。
# 编译：把本目录放入 Theos 工程后执行 `make`；产物在 .theos/obj/AdBlocker.dylib

TARGET := iphone:clang:14.0:11.0
ARCHS := arm64 arm64e
INSTALL_TARGET_PROCESSES = *

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = AdBlocker
AdBlocker_FILES = AdBlocker.m
AdBlocker_FRAMEWORKS = Foundation UIKit
AdBlocker_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-objc-method-access

include $(THEOS_MAKE_PATH)/library.mk
