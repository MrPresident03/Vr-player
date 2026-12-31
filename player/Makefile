LIBUSB := $(shell brew --prefix libusb)
APP = build/VR Player.app
BIN = build/vrplayer
TARGET = arm64-apple-macos15.0
VERSION ?= 0.1

all: app

# Files that need only Foundation (no AppKit, no libusb): also built into the checks
CORE = media.swift sites.swift streamloader.swift hevtag.swift webpages.swift places.swift pacing.swift headposition.swift diskaccess.swift hdr.swift
APP_SWIFT = main.swift overlay.swift sweeper.swift meta.swift passthrough.swift remux.swift subtitles.swift siteview.swift controls.swift audio.swift webview.swift webkeyboard.swift room.swift upscale.swift

test: $(CORE) tests/main.swift
	mkdir -p build
	swiftc -target $(TARGET) $(CORE) tests/main.swift -framework AVFoundation -o build/checks
	./build/checks

build/cpsvr2.o: cpsvr2.c cpsvr2.h
	mkdir -p build
	clang -O2 -Wall -target $(TARGET) -I$(LIBUSB)/include/libusb-1.0 -c cpsvr2.c -o $@

build/lut.o: lut.c
	mkdir -p build
	clang -O2 -target $(TARGET) -c lut.c -o $@

$(BIN): $(APP_SWIFT) $(CORE) build/cpsvr2.o build/lut.o cpsvr2.h
	swiftc -O -target $(TARGET) -import-objc-header cpsvr2.h $(APP_SWIFT) $(CORE) build/cpsvr2.o build/lut.o \
		-L$(LIBUSB)/lib -lusb-1.0 -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
		-framework AppKit -framework Metal -framework MetalKit \
		-framework AVFoundation -framework CoreAudio -framework CoreVideo -framework WebKit -framework CoreML -framework Accelerate -framework VideoToolbox \
		-o $@

build/AppIcon.icns: icon.png
	rm -rf build/AppIcon.iconset && mkdir -p build/AppIcon.iconset
	for s in 16 32 128 256 512; do \
		sips -z $$s $$s icon.png --out build/AppIcon.iconset/icon_$${s}x$${s}.png >/dev/null; \
		sips -z $$((s*2)) $$((s*2)) icon.png --out build/AppIcon.iconset/icon_$${s}x$${s}@2x.png >/dev/null; \
	done
	iconutil -c icns build/AppIcon.iconset -o $@

# The bundle is needed for more than launching from Finder: without Info.plist
# macOS cannot show the external-disk access prompt, and reading the volume
# hangs forever. libusb travels inside it, so nothing has to be installed
app: $(BIN) build/AppIcon.icns Info.plist environment.jpg agent.js Upscale.mlpackage
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" "$(APP)/Contents/Frameworks"
	cp Info.plist "$(APP)/Contents/Info.plist"
	plutil -replace CFBundleShortVersionString -string "$(VERSION)" "$(APP)/Contents/Info.plist"
	plutil -replace CFBundleVersion -string "$(VERSION)" "$(APP)/Contents/Info.plist"
	cp $(BIN) "$(APP)/Contents/MacOS/vrplayer"
	cp environment.jpg agent.js build/AppIcon.icns ../LICENSE ../THIRD-PARTY.md "$(APP)/Contents/Resources/"
	xcrun coremlcompiler compile Upscale.mlpackage "$(APP)/Contents/Resources/"
	cp $(LIBUSB)/lib/libusb-1.0.0.dylib "$(APP)/Contents/Frameworks/"
	chmod u+w "$(APP)/Contents/Frameworks/libusb-1.0.0.dylib"
	install_name_tool -id @rpath/libusb-1.0.0.dylib "$(APP)/Contents/Frameworks/libusb-1.0.0.dylib"
	install_name_tool -change "$$(otool -L $(BIN) | awk '/libusb/{print $$1}')" @rpath/libusb-1.0.0.dylib "$(APP)/Contents/MacOS/vrplayer"
	codesign --force --sign - "$(APP)/Contents/Frameworks/libusb-1.0.0.dylib"
	codesign --force --sign - "$(APP)"
	codesign --verify --deep --strict "$(APP)"

clean:
	rm -rf build

.PHONY: all app clean test
