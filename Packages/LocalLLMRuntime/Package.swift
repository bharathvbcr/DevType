// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LocalLLMRuntime",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "LocalLLMRuntime",
            targets: ["LocalLLMRuntime"]
        )
    ],
    targets: [
        .target(
            name: "CLocalLLMRuntime",
            publicHeadersPath: "include",
            cxxSettings: [
                .define("LOCAL_LLM_RUNTIME_VERSION", to: "\"1.0.0\"")
            ]
        ),
        .target(
            name: "LocalLLMRuntime",
            dependencies: ["CLocalLLMRuntime"]
        )
    ],
    cxxLanguageStandard: .cxx17
)
