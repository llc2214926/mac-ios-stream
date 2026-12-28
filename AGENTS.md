# Nearview 项目指令

## App 构建

- 除非用户明确要求 Debug，构建 macOS 或 iOS App 一律显式指定 `-configuration Release`，包括预览版、内测版和性能测试版。不要依赖 Xcode 的默认配置。
- 默认构建参数为 `-configuration Release SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule GCC_OPTIMIZATION_LEVEL=s`；Release 名称本身不能保证此项目的 Swift 编译配置已设置优化，必须同时检查实际 build settings 或编译日志确认。
- iOS 性能测试优先构建真机版（`generic/platform=iOS`），模拟器版只用于功能验证，不能替代真机版。交付时说明目标平台、签名状态和产物路径。
