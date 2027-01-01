#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist build
xcrun swiftc -O -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/NativeNetworking.swift Sources/NativeDownloadLinks.swift Sources/NativeMediaReferences.swift Sources/NativeConversationPresentation.swift Sources/NativeToolPresentation.swift Tests/NativePresentationTests.swift -o build/presentation
build/presentation
xcrun swiftc -parse-as-library Sources/NativeScrollPolicy.swift Tests/NativeScrollPolicyTests.swift -o build/scroll
build/scroll
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/AGYFilePresentation.swift Tests/AGYFilePresentationTests.swift -o build/files
build/files
xcrun swiftc -parse-as-library Sources/NativeLocalFileStore.swift Tests/NativeLocalFileStoreTests.swift -o build/local-files
build/local-files
xcrun swiftc -parse-as-library Sources/NativeMediaPreviewCache.swift Sources/NativeLocalFileStore.swift Tests/NativeMediaPreviewCacheTests.swift -o build/media-preview-cache
build/media-preview-cache
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/NativeCache.swift Tests/NativeCacheTests.swift -o build/cache
build/cache
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/AGYStoreObservationSupport.swift Tests/AGYStoreObservationTests.swift -o build/store-observation
build/store-observation
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/NativeNetworking.swift Sources/NativeDownloadLinks.swift Sources/NativeMarkdownTableSupport.swift Tests/NativeMarkdownTableTests.swift -o build/markdown-table
build/markdown-table
xcrun swiftc -parse-as-library Sources/NativeSVGDocument.swift Tests/NativeSVGDocumentTests.swift -o build/svg-document
build/svg-document
xcrun swiftc -parse-as-library Shared/AGYActivityState.swift Sources/NativeCore.swift Sources/AGYDomain.swift Sources/NativeNetworking.swift Sources/NativeDownloadLinks.swift Sources/NativeAttachmentReader.swift Sources/NativeLocalFileStore.swift Sources/NativeMediaPreviewCache.swift Sources/NativeCache.swift Sources/AGYConfigurationMemory.swift Sources/AGYAPI.swift Sources/AGYStoreStartupSupport.swift Tests/AGYStoreStartupTests.swift -o build/store-startup
build/store-startup
swift scripts/prepare-icon.swift
xcodebuild -project AGY.xcodeproj -scheme AGY -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/AGY.xcarchive \
  -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY='' archive 2>&1 | tee dist/build.log
mkdir -p build/package/Payload
ditto build/AGY.xcarchive/Products/Applications/AGY.app build/package/Payload/AGY.app
codesign --force --sign - --generate-entitlement-der build/package/Payload/AGY.app/PlugIns/AGYLiveActivity.appex
codesign --force --sign - --generate-entitlement-der build/package/Payload/AGY.app
codesign --verify --deep --strict build/package/Payload/AGY.app
(cd build/package && ditto -c -k --keepParent Payload ../../dist/AGY-iPhone-resign.ipa)
python3 scripts/verify-ipa.py dist/AGY-iPhone-resign.ipa
