# Top-level build. Run scripts/bootstrap.sh once first (vendor deps + DeepFilterNet C library).
APP_BUILD   := app/build/Build/Products/Release/Mic Enhancer.app
APP_DEST    := /Applications/Mic Enhancer.app
DRIVER_DEST := /Library/Audio/Plug-Ins/HAL/MicEnhancer.driver

.PHONY: all bootstrap engine driver app install install-driver install-app uninstall release clean

all: engine driver app

bootstrap:
	scripts/bootstrap.sh

engine:
	cmake -S engine -B engine/build
	cmake --build engine/build

driver:
	cmake -S driver -B driver/build
	cmake --build driver/build

app: engine
	cd app && xcodegen generate
	xcodebuild -project app/MicEnhancer.xcodeproj -scheme MicEnhancer -configuration Release \
		-derivedDataPath app/build CODE_SIGN_IDENTITY=- build

install: install-driver install-app

# Restarts coreaudiod: all audio drops out for a second.
install-driver: driver
	sudo rm -rf "$(DRIVER_DEST)"
	sudo mkdir -p "$(dir $(DRIVER_DEST))"
	sudo cp -R driver/build/MicEnhancer.driver "$(DRIVER_DEST)"
	sudo chown -R root:wheel "$(DRIVER_DEST)"
	sudo killall coreaudiod

install-app: app
	-osascript -e 'quit app "Mic Enhancer"'
	rm -rf "$(APP_DEST)"
	cp -R "$(APP_BUILD)" "$(APP_DEST)"
	open "$(APP_DEST)"

uninstall:
	-osascript -e 'quit app "Mic Enhancer"'
	rm -rf "$(APP_DEST)"
	sudo rm -rf "$(DRIVER_DEST)"
	sudo killall coreaudiod

# Release archive for the Homebrew cask, built from scratch into dist/
# (scripts/release/build-release.sh). Usage: make release VERSION=0.1.0
release:
	@test -n "$(VERSION)" || { echo "Usage: make release VERSION=<MAJOR.MINOR.PATCH>" >&2; exit 1; }
	scripts/release/build-release.sh "$(VERSION)"

clean:
	rm -rf engine/build driver/build app/build app/MicEnhancer.xcodeproj dist
