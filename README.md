# 知行 iOS 原生壳（WKWebView + H5 热更新）

与 `android/` 共享同一套 `web/` H5 业务代码与 `ZhixingBridge` 协议，实现：
- 原生网络请求与 SSE 流式对话（兼容 `123.57.24.43:28101` 自签名证书）
- 反馈系统客户端（`123.57.24.43:28402`，支持多图/文件附件与悬浮截屏 `captureScreen`）
- H5 离线包加载（`zhixing://app/`）与重启热更新（`WebBundleManager` + 零依赖 `ZipExtractor`）
- 本地通知提醒（`UNUserNotificationCenter`）、触感反馈与点击音效

## 云端编译（GitHub Actions + `code` 平台联动）

工作流定义见 `.github/workflows/ios-build.yml`：
- 配置以下 GitHub Repository Secrets 后自动导出 **已签名 `.ipa`**（Ad Hoc / UDID 证书）：
  - `IOS_P12_BASE64`：`base64 -i cert.p12 | tr -d '\n'`
  - `IOS_P12_PASSWORD`：`.p12` 证书密码
  - `IOS_PROVISION_BASE64`：`base64 -i profile.mobileprovision | tr -d '\n'`
- 未配置 Secrets 时自动导出 **未签名 `.ipa`**，可直接导入全能签 / 爱思助手签名安装。
