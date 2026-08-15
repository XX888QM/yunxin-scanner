# 云鑫全能扫描

云鑫全能扫描是一款 iPhone 文档扫描 App，用来拍收据、笔记、教材和其他纸质内容。扫描件保存在本机资料库，并可通过你自己的 iCloud 同步到其他设备。

本项目基于 [Open Scanner](https://github.com/pencilresearch/OpenScanner)（MIT 协议）改编，已改成云鑫自己的应用标识、中文界面和品牌页。

## 功能

- 调用系统文档相机扫描纸质内容
- 本地资料库管理扫描件
- 可选记录拍摄地点
- 导出 PDF / 文本
- 桌面小组件一键开扫
- 无广告、无内购、无订阅

## 权限

- **相机**：拍摄和扫描，必须授权
- **定位**：可选，仅用于在扫描件上标注地点

## 工程配置

- 显示名：云鑫全能扫描
- Bundle ID：`com.yunxin.scanner`
- 小组件：`com.yunxin.scanner.widget`
- Team：`GQ88TJ8DVY`
- iCloud 容器：`iCloud.com.yunxin.scanner`
- App Group：`group.com.yunxin.scanner`

第一次用 Xcode 打开时，在 Signing & Capabilities 里确认已勾选 iCloud（CloudKit）和 App Groups。自动签名一般会在你的开发者账号下创建对应容器。

技术栈：Swift / SwiftUI，Core Data 本地存储，CloudKit 同步。支持 iOS 16.0+。

## 开源说明

原始项目由 Pencil Research 以 MIT 协议发布。你可以自由使用、修改和再发布，但必须保留原许可证与版权声明。
