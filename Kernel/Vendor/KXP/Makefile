# KXP - DarkSword kernel-primitive framework for the VantaHUD project
#
#   make          -> ./kxp + ./libKXP.dylib   (arm64 + arm64e, iOS 15.0+)
#   make kxp      -> standalone harness binary only
#   make dylib    -> libKXP.dylib, for injection into a host app
#   make sign     -> ldid/zsign both artifacts
#   make test     -> host-side static suite (no compiler needed)
#   make clean

TARGET := kxp
DYLIB  := libKXP.dylib
HUD    := HUDSpringBoard.dylib
SDK    := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC     := xcrun --sdk iphoneos clang

ARCHS  := -arch arm64 -arch arm64e
CFLAGS := -isysroot $(SDK) $(ARCHS) -miphoneos-version-min=15.0 -fobjc-arc -O2 -g \
          -I. -Ivendor -Ivendor/kexploit -Ivendor/kpf \
          -Ivendor/XPF/src -Ivendor/XPF/external/ChOma/include \
          -Wno-unused-function -Wno-unused-variable \
          -Wno-incompatible-pointer-types -Wno-deprecated-declarations \
          -Wno-nonportable-include-path -Wno-format

LDFLAGS := -isysroot $(SDK) $(ARCHS) -miphoneos-version-min=15.0 \
           -framework Foundation -framework UIKit -framework IOKit \
           -framework CoreFoundation \
           -F$(SDK)/System/Library/PrivateFrameworks -framework IOSurface \
           -lsandbox -lz

OBJC := main.m KXP.m sb_inject.m \
        vendor/kexploit/kexploit_opa334.m \
        vendor/kexploit/krw.m \
        vendor/kexploit/kutils.m \
        vendor/kexploit/offsets.m \
        vendor/kexploit/vnode.m \
        vendor/kpf/patchfinder.m \
        sandbox_escape.m apfs_own.m

CSRC := $(wildcard vendor/utils/*.c) \
        $(wildcard vendor/XPF/src/*.c) \
        $(wildcard vendor/XPF/external/ChOma/src/*.c)

SRC := $(OBJC) $(CSRC)

all: $(TARGET) $(HUD)

dylib: $(DYLIB)

hud: $(HUD)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(SRC)

$(DYLIB): $(SRC)
	$(CC) $(CFLAGS) $(LDFLAGS) -dynamiclib -install_name @rpath/$(DYLIB) -o $@ $(SRC)

$(HUD): hud/HUDSpringBoard.m
	$(CC) $(CFLAGS) $(LDFLAGS) -dynamiclib -install_name @rpath/$(HUD) -o $@ $<

sign: $(TARGET) $(DYLIB)
	@if command -v ldid >/dev/null 2>&1; then \
	    ldid -Sentitlements.plist $(TARGET) $(DYLIB) && echo "signed with ldid"; \
	elif command -v zsign >/dev/null 2>&1; then \
	    zsign -a $(TARGET) && zsign -a $(DYLIB) && echo "signed with zsign"; \
	else echo "no ldid/zsign on this host -- artifact left unsigned (ad-hoc at install time)"; fi

test:
	python3 tools/kxp_static_test.py
	python3 tools/offset_sim.py --quiet
	python3 tools/proto_check.py

clean:
	rm -f $(TARGET) $(DYLIB) $(HUD) kc

.PHONY: all dylib hud sign test clean
