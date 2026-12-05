.PHONY: build build-universal build-debug release test run install clean

build:
	bash scripts/bundle-app.sh release

build-universal:
	UNIVERSAL=1 bash scripts/bundle-app.sh release

build-debug:
	bash scripts/bundle-app.sh debug

release:
	bash scripts/package-release.sh

test:
	cd core && go test -v ./...
	@if [ -z "$$SDKROOT" ] && [ ! -d "/Applications/Xcode.app" ] && [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then \
		cd macos && SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swift test -Xswiftc -load-plugin-library -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib; \
	else \
		cd macos && swift test; \
	fi

run: build
	open build/GMessage.app

install: build
	@mkdir -p /Applications/GMessage.app
	@rm -rf /Applications/GMessage.app/Contents
	@cp -R build/GMessage.app/Contents /Applications/GMessage.app/Contents
	@touch /Applications/GMessage.app
	@echo "Installed /Applications/GMessage.app"

clean:
	rm -rf build macos/.build
