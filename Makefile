APP := GLBQuickLook
DERIVED := build
FIXTURE_BASE := https://github.com/KhronosGroup/glTF-Sample-Assets/raw/main/Models

GLTFKIT2_REVISION := 5e7ba313760399019087b68fa370f34ff4599563
GLTFKIT2_REPOSITORY := https://github.com/otri/GLTFKit2.git
GLTFKIT2_LOCAL ?= ../GLTFKit2
GLTFKIT2_BUILD := vendor/otri/$(GLTFKIT2_REVISION)-arm64-core
GLTFKIT2_SOURCE := $(GLTFKIT2_BUILD)/source

.PHONY: gen build install test ql reset fixtures fuzz-fixtures fuzz-fixtures-check fuzz-test vendor release release-check

GLTFKIT2_AVIF_PATCH := $(CURDIR)/ThirdParty/GLTFKit2/avif-source.patch

$(GLTFKIT2_BUILD)/.built: Makefile $(GLTFKIT2_AVIF_PATCH)
	git init --quiet "$(GLTFKIT2_SOURCE)"
	@if git -C "$(GLTFKIT2_LOCAL)" cat-file -e "$(GLTFKIT2_REVISION)^{commit}" 2>/dev/null; then \
		git -C "$(GLTFKIT2_SOURCE)" fetch --depth=1 "$(abspath $(GLTFKIT2_LOCAL))" "$(GLTFKIT2_REVISION)"; \
	else \
		git -C "$(GLTFKIT2_SOURCE)" fetch --depth=1 "$(GLTFKIT2_REPOSITORY)" "$(GLTFKIT2_REVISION)"; \
	fi
	git -C "$(GLTFKIT2_SOURCE)" checkout --quiet --detach "$(GLTFKIT2_REVISION)"
	git -C "$(GLTFKIT2_SOURCE)" restore --source=HEAD -- GLTFKit2/GLTFKit2/impl/GLTFAssetReader.m
	git -C "$(GLTFKIT2_SOURCE)" apply "$(GLTFKIT2_AVIF_PATCH)"
	xcodebuild -project "$(GLTFKIT2_SOURCE)/GLTFKit2/GLTFKit2.xcodeproj" -scheme GLTFKit2 \
		-configuration Release -destination 'generic/platform=macOS' -derivedDataPath "$(GLTFKIT2_BUILD)/derived" \
		MACOSX_DEPLOYMENT_TARGET=15.0 ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO BUILD_LIBRARY_FOR_DISTRIBUTION=YES EXCLUDED_SOURCE_FILE_NAMES="GLTFRealityKit.swift GLTFAnimationHelpers.swift" build
	ditto "$(GLTFKIT2_BUILD)/derived/Build/Products/Release/GLTFKit2.framework" "$(GLTFKIT2_BUILD)/GLTFKit2.framework"
	touch "$@"

vendor: $(GLTFKIT2_BUILD)/.built
	ln -sfn "$(GLTFKIT2_REVISION)-arm64-core" vendor/otri/current

.PHONY: renderer
renderer: vendor
	cmake -S Experiments/NoGraphicsRenderer -B build/viewer-runtime -DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_OSX_ARCHITECTURES=arm64 -DGLB_VIEWER_LIBRARY=ON -DBUILD_TESTING=OFF \
		$(if $(wildcard build/nographics-source/CMakeLists.txt),-DFETCHCONTENT_SOURCE_DIR_NOGRAPHICSAPI="$(CURDIR)/build/nographics-source")
	cmake --build build/viewer-runtime --target model_gpu --parallel

gen: renderer
	xcodegen generate

build: gen
	xcodebuild -project $(APP).xcodeproj -scheme $(APP) -configuration Release \
		-derivedDataPath $(DERIVED) build

LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister

install: build
	-pkill -x $(APP)
	-$(LSREGISTER) -u $(DERIVED)/Build/Products/Release/$(APP).app
	rm -rf /Applications/$(APP).app
	ditto $(DERIVED)/Build/Products/Release/$(APP).app /Applications/$(APP).app
	$(LSREGISTER) -f -R -trusted /Applications/$(APP).app
	open /Applications/$(APP).app

test: gen
	xcodebuild -project $(APP).xcodeproj -scheme $(APP) -configuration Debug \
		-derivedDataPath $(DERIVED) test

ql:
	qlmanage -p fixtures/Box.glb

reset:
	qlmanage -r && qlmanage -r cache

release:
	bash scripts/release.sh

release-check:
	bash scripts/release.sh check

fuzz-fixtures:
	python3 scripts/generate_fuzz_fixtures.py

fuzz-fixtures-check:
	python3 scripts/generate_fuzz_fixtures.py --check

fuzz-test: gen fuzz-fixtures-check
	xcodebuild -project $(APP).xcodeproj -target FuzzProbe -configuration Debug \
		SYMROOT=$(CURDIR)/$(DERIVED)/Build/Products build
	python3 scripts/run_fuzz_fixtures.py

fixtures:
	mkdir -p fixtures
	curl -L --max-time 120 -o fixtures/Box.glb           $(FIXTURE_BASE)/Box/glTF-Binary/Box.glb
	curl -L --max-time 120 -o fixtures/Duck.glb          $(FIXTURE_BASE)/Duck/glTF-Binary/Duck.glb
	curl -L --max-time 120 -o fixtures/DamagedHelmet.glb $(FIXTURE_BASE)/DamagedHelmet/glTF-Binary/DamagedHelmet.glb
	curl -L --max-time 120 -o fixtures/Fox.glb           $(FIXTURE_BASE)/Fox/glTF-Binary/Fox.glb
	printf 'this is not a glb' > fixtures/broken.glb

# Generate the geometry-heavy fixture locally so it stays out of Git.
$(DERIVED)/load-stress/grid.glb:
	mkdir -p $(DERIVED)/load-stress
	python3 scripts/generate_load_stress.py "$@"

.PHONY: stress-test
stress-test: gen $(DERIVED)/load-stress/grid.glb
	TEST_RUNNER_GLB_STRESS_MODEL="$(abspath $(DERIVED)/load-stress/grid.glb)" xcodebuild \
		-project $(APP).xcodeproj -scheme $(APP) -configuration Release -derivedDataPath $(DERIVED) \
		-parallel-testing-enabled NO -only-testing:UnitTests/ModelLoadStressTests test

.PHONY: compatibility-test
compatibility-test: vendor
	python3 scripts/compatibility/fetch.py
	cmake -S Experiments/NoGraphicsRenderer -B build/compatibility-harness -DCMAKE_BUILD_TYPE=Release \
		-DBUILD_TESTING=ON -DBUILD_ASSET_TOOLS=OFF \
		$(if $(wildcard build/nographics-source/CMakeLists.txt),-DFETCHCONTENT_SOURCE_DIR_NOGRAPHICSAPI="$(CURDIR)/build/nographics-source")
	cmake --build build/compatibility-harness --target glb-model-frame --parallel
	python3 scripts/compatibility/verify.py build/compatibility-harness/bin/glb-model-frame
