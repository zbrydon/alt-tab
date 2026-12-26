APP := AltTab.app
BIN := $(APP)/Contents/MacOS/AltTab
# Set to a code-signing identity (e.g. a self-signed cert) so the Accessibility grant survives rebuilds.
SIGN_ID ?= AltTab Local

all: $(BIN)

$(BIN): main.swift Info.plist
	mkdir -p $(APP)/Contents/MacOS
	cp Info.plist $(APP)/Contents/
	swiftc -O -wmo -swift-version 5 -F /System/Library/PrivateFrameworks -framework SkyLight -o $@ main.swift
	strip -x $@
	codesign --force --options runtime -s "$(SIGN_ID)" $(APP)

run: all
	killall AltTab 2>/dev/null || true
	open $(APP)

install: all
	killall AltTab 2>/dev/null || true
	rm -rf ~/Applications/$(APP)
	mkdir -p ~/Applications
	cp -R $(APP) ~/Applications/
	open ~/Applications/$(APP)

reset:
	tccutil reset Accessibility local.alttab
	tccutil reset ScreenCapture local.alttab

# End-to-end tests. They take over keyboard and focus. ONLY=<scenario> runs one, REPEAT=<n> repeats each.
T := tests/build
FIXTURES := $(foreach n,A B C,$(T)/Fixture$(n).app/Contents/MacOS/Fixture)

test: all test-build
	REPEAT=$(REPEAT) $(T)/e2e $(APP) $(T) $(ONLY)

# The same against Ghostty, Firefox Developer Edition and Zed, in new windows that it closes again.
test-apps: all test-build
	$(T)/e2e $(APP) $(T) real-apps,real-tabs

test-build: $(T)/e2e $(FIXTURES)

$(T)/e2e: tests/e2e.swift
	mkdir -p $(T)
	swiftc -swift-version 5 -o $@ $<

$(T)/Fixture%.app/Contents/MacOS/Fixture: tests/Fixture.swift
	mkdir -p $(@D)
	plutil -create xml1 $(@D)/../Info.plist
	plutil -insert CFBundleExecutable -string Fixture $(@D)/../Info.plist
	plutil -insert CFBundleIdentifier -string local.alttab.fixture$* $(@D)/../Info.plist
	plutil -insert CFBundleName -string "Fixture $*" $(@D)/../Info.plist
	plutil -insert CFBundlePackageType -string APPL $(@D)/../Info.plist
	swiftc -swift-version 5 -o $@ $<

clean:
	rm -rf $(APP) $(T)

.PHONY: all run install reset clean test test-apps test-build
