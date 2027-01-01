#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -m unittest discover -s Server -v
python3 scripts/generate-project.py
if ! command -v xcrun >/dev/null 2>&1; then
  echo "Backend checks passed. SKIPPED: native executable tests and iOS archive require a Mac with Xcode."
  exit 0
fi
mkdir -p build
xcrun swiftc -parse-as-library Sources/NativeCore.swift Tests/NativeCoreTests.swift -o build/core
build/core
xcrun swiftc -parse-as-library Sources/NativeScrollPolicy.swift Tests/NativeScrollPolicyTests.swift -o build/scroll
build/scroll
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/NativeSessionHistory.swift Tests/NativeHistoryTests.swift -o build/history
build/history
xcrun swiftc -O -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/NativeNetworking.swift Sources/NativeDownloadLinks.swift Sources/NativeMediaReferences.swift Sources/NativeConversationPresentation.swift Sources/NativeToolPresentation.swift Tests/NativePresentationTests.swift -o build/presentation
build/presentation
xcrun swiftc -parse-as-library Sources/NativeAttachmentReader.swift Sources/NativePhotoEncoding.swift Tests/NativeAttachmentTests.swift -o build/attachments
build/attachments
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/AGYFilePresentation.swift Tests/AGYFilePresentationTests.swift -o build/files
build/files
xcrun swiftc -parse-as-library Sources/AGYConfigurationMemory.swift Tests/AGYConfigurationMemoryTests.swift -o build/configuration
build/configuration
xcrun swiftc -parse-as-library Sources/NativeLocalFileStore.swift Tests/NativeLocalFileStoreTests.swift -o build/local-files
build/local-files
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/NativeCache.swift Tests/NativeCacheTests.swift -o build/cache
build/cache
xcrun swiftc -parse-as-library Sources/NativeMediaPreviewCache.swift Sources/NativeLocalFileStore.swift Tests/NativeMediaPreviewCacheTests.swift -o build/media-preview-cache
build/media-preview-cache
xcrun swiftc -parse-as-library Shared/AGYActivityState.swift Sources/AGYActivityRefreshPolicy.swift Tests/AGYActivityPolicyTests.swift -o build/activity
build/activity
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/AGYStoreObservationSupport.swift Tests/AGYStoreObservationTests.swift -o build/store-observation
build/store-observation
xcrun swiftc -parse-as-library Sources/NativeCore.swift Sources/AGYDomain.swift Sources/NativeNetworking.swift Sources/NativeDownloadLinks.swift Sources/NativeMarkdownTableSupport.swift Tests/NativeMarkdownTableTests.swift -o build/markdown-table
build/markdown-table
xcrun swiftc -parse-as-library Sources/NativeSVGDocument.swift Tests/NativeSVGDocumentTests.swift -o build/svg-document
build/svg-document
xcrun swiftc -parse-as-library Shared/AGYActivityState.swift Sources/NativeCore.swift Sources/AGYDomain.swift Sources/NativeNetworking.swift Sources/NativeDownloadLinks.swift Sources/NativeAttachmentReader.swift Sources/NativeLocalFileStore.swift Sources/NativeMediaPreviewCache.swift Sources/NativeCache.swift Sources/AGYConfigurationMemory.swift Sources/AGYAPI.swift Sources/AGYStoreStartupSupport.swift Tests/AGYStoreStartupTests.swift -o build/store-startup
build/store-startup
echo "Local executable checks passed; use bash scripts/package.sh for the separate iPhone archive. No Actions are invoked."
