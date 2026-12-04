THEOS_PACKAGE_SCHEME ?= roothide
ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = AnyDesk

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AnyDeskHelper

AnyDeskHelper_FILES = Tweak.mm
AnyDeskHelper_CFLAGS = -fobjc-arc -Wall -Wno-unused-function
AnyDeskHelper_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

# Ghi chú build:
# - Mặc định build cho Dopamine RootHide (cần roothide/theos):
#     make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
# - Build Rootless (Dopamine rootless / Palera1n rootless):
#     make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
# - Build Rootful (Checkra1n / Unc0ver / Taurine):
#     make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=
