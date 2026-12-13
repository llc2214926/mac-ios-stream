# 近映原型

近映通过本地网络，在 iPhone 上只读浏览 Mac 选择的文件夹并播放原视频。Mac 不转码或压缩文件。配对使用一次性二维码和 HTTPS；iPhone 会固定 Mac 的证书。

## 要求

- Xcode 16 或更新版本
- Mac 使用 macOS 14 或更新版本；iPhone 使用 iOS 17 或更新版本
- 当前附带的 dufs 文件服务仅支持 Apple Silicon Mac（arm64）
- Mac 使用系统自带的 `/usr/bin/openssl`；代码也支持 MacPorts/Homebrew 路径
- 首次配对时允许 iPhone 使用相机和本地网络

## 运行

1. 在 Xcode 中打开 `Nearview.xcodeproj`。
2. 选择 `Nearview Mac` scheme，在 Mac 上运行。
3. 选择要共享的文件夹并开启共享。Mac 与 iPhone 需连接同一局域网。
4. 选择 `Nearview iOS` scheme，安装到 iPhone 或启动 iPhone 模拟器。
5. 在 iPhone 点“配对”→“扫描二维码”，扫描 Mac 窗口中的二维码；也可以粘贴 Mac 提供的配对 JSON。
6. 浏览文件夹并点选视频。点“停止共享”可关闭服务并使当前配对信息失效。

Mac 的目录选择只授权本次运行。共享服务只读，不能上传、改名或删除文件。配对二维码含有本次服务的连接凭据，请只展示给你信任的设备。

## 原型限制

当前 dufs 二进制只支持 Apple Silicon。连接地址限于 IPv4 私有局域网；不支持 IPv6、互联网远程访问或 Bonjour 自动发现。Xcode 会为内嵌 dufs helper 签入沙盒继承权限；尚未启动 GUI 验证完整宿主/子进程流程。视频格式支持、实际 iPhone 播放和网络表现仍需真机验证；此原型尚未完成分发签名或公证。

## dufs 许可

随包文件服务使用 dufs 0.47.0，按 MIT 或 Apache License 2.0 授权。许可文本见 `ThirdParty/dufs/`。
