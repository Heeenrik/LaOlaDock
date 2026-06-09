APP_NAME    = LaOlaWelle
BUNDLE_ID   = com.laolawelle.app
ICON_FILE   = AppIcon1.icns
BUILD_DIR   = .build/release
ARCH_DIR    = .build/arch
APP_BUNDLE  = $(APP_NAME).app

# Universal binary: Apple Silicon + Intel
ARCHS ?= arm64 x86_64
MACOS_DEPLOYMENT_TARGET ?= 13.0

.PHONY: app build clean

app: build
	rm -rf "$(APP_BUNDLE)"
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS"
	mkdir -p "$(APP_BUNDLE)/Contents/Resources"

	# Copy universal binary
	cp "$(BUILD_DIR)/$(APP_NAME)" "$(APP_BUNDLE)/Contents/MacOS/"

	# Copy app resources (icons, colors, fans, etc.)
	cp -r Resources/ "$(APP_BUNDLE)/Contents/Resources/"

	# Copy app icon if present
	-cp "$(ICON_FILE)" "$(APP_BUNDLE)/Contents/Resources/"

	# Write Info.plist
	@printf '<?xml version="1.0" encoding="UTF-8"?>\n\
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n\
<plist version="1.0">\n\
<dict>\n\
\t<key>CFBundleName</key>\n\
\t<string>$(APP_NAME)</string>\n\
\t<key>CFBundleIdentifier</key>\n\
\t<string>$(BUNDLE_ID)</string>\n\
\t<key>CFBundleExecutable</key>\n\
\t<string>$(APP_NAME)</string>\n\
\t<key>CFBundleIconFile</key>\n\
\t<string>$(ICON_FILE)</string>\n\
\t<key>CFBundleVersion</key>\n\
\t<string>1</string>\n\
\t<key>CFBundleShortVersionString</key>\n\
\t<string>1.0</string>\n\
\t<key>CFBundlePackageType</key>\n\
\t<string>APPL</string>\n\
\t<key>NSHighResolutionCapable</key>\n\
\t<true/>\n\
\t<key>NSPrincipalClass</key>\n\
\t<string>NSApplication</string>\n\
\t<key>LSUIElement</key>\n\
\t<true/>\n\
</dict>\n\
</plist>\n' > "$(APP_BUNDLE)/Contents/Info.plist"

	# Ad-hoc code sign
	codesign --force --sign - "$(APP_BUNDLE)"

	@echo "Built $(APP_BUNDLE)"

build:
	rm -rf "$(BUILD_DIR)" "$(ARCH_DIR)"
	@set -e; \
	for arch in $(ARCHS); do \
		scratch="$(ARCH_DIR)/$$arch"; \
		triple="$$arch-apple-macosx$(MACOS_DEPLOYMENT_TARGET)"; \
		swift build -c release --triple "$$triple" --scratch-path "$$scratch"; \
	done; \
	mkdir -p "$(BUILD_DIR)"; \
	if [ "$(words $(ARCHS))" -gt 1 ]; then \
		lipo -create $(foreach arch,$(ARCHS),"$(ARCH_DIR)/$(arch)/release/$(APP_NAME)") \
			-output "$(BUILD_DIR)/$(APP_NAME)"; \
	else \
		cp "$(ARCH_DIR)/$(ARCHS)/release/$(APP_NAME)" "$(BUILD_DIR)/$(APP_NAME)"; \
	fi

clean:
	rm -rf "$(APP_BUNDLE)" .build
