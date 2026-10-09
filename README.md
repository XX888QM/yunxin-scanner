# 云鑫全能扫描

云鑫全能扫描是一款 iPhone 文档扫描 App，用来拍收据、笔记、教材和其他纸质内容。扫描件保存在本机资料库，并可通过你自己的 iCloud 同步到其他设备。

本项目基于 [Open Scanner](https://github.com/pencilresearch/OpenScanner)（MIT 协议）改编，已改成云鑫自己的应用标识、中文界面和品牌页。

## 功能

- 调用系统文档相机扫描纸质内容
- 本地资料库管理扫描件，支持分类、搜索、收藏
- 资料夹、标签、日期筛选与置顶管理
- 本机文字识别，导出带文字层的可搜索 PDF
- 导出 PDF / 图片 / 文本，可保存到相册、打印或存入常用文件夹
- 从相册、文件导入，支持加页与重扫单页
- 可编辑办事材料清单，按顺序导出 PDF 或 ZIP
- 可保存并复用本地清单模板；只复制条目结构，不复制扫描件关联
- 收据字段可核对、修改并对照原图，按月份导出 CSV 和票据 ZIP
- 证件正反面合成与号码遮挡
- 长时间导入、OCR 和导出支持查看进度、取消及恢复
- 最近删除，30 天内可恢复
- 面容 / 密码锁定资料库与单份扫描件
- 桌面小组件一键开扫
- 无广告、无内购、无订阅

## 权限

- **相机**：拍摄和扫描，必须授权
- **相册**：可选，仅在「保存到相册」时写入图片
- **面容 ID / 密码**：可选，用于锁定资料库和单份扫描件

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
