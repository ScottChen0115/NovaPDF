# NovaPDF

NovaPDF 是一款原生 macOS PDF 阅读与编辑器。你可以在本机给文档加批注、整理页面、识别扫描件，也可以连接 DeepSeek，让助手解释选段、查找原文或按要求编辑文档。

## 开始使用

需要 macOS 14 或更高版本，以及支持 Swift 6 的 Xcode。打开 `NovaPDF.xcodeproj`，选择 `NovaPDF` scheme 和本机 Mac，按 ⌘R 运行。首次启动会打开一份可编辑的示例 PDF。

也可以在项目根目录构建并运行测试：

```sh
xcodebuild -scheme NovaPDF -destination 'platform=macOS' build
xcodebuild -scheme NovaPDF -destination 'platform=macOS' test
```

## 阅读与编辑

- 「文件 → 以兼容阅读模式打开…」会用独立的系统 PDFKit 窗口查看磁盘上的 PDF。遇到特殊表单或链接时，可以用它对照编辑窗口。
- 选中文字后可以高亮、加下划线或添加备注。点按已有批注即可更改颜色或删除，⌘Z 可以撤销。
- 在「页面」中旋转、拖动排序、插入或提取页面。在「编辑」中修改文字、插入图片或签章，也可以用系统 Vision 离线识别扫描页。
- 普通保存会保留可编辑的覆盖层，原始文字可能仍可提取。需要移除被遮盖的底层文字时，请使用「固化导出」，并核对导出副本。

## 使用 DeepSeek

按 ⌘, 打开设置，填写接口地址、模型和自己的 API 密钥。密钥按接口地址保存在 macOS 钥匙串中。按 ⇧⌘A 展开助手。发送请求后，提示词及助手调用工具取得的文档文字会发往所配置的接口。阅读、批注和本地 OCR 可离线使用。

本分支的几何、读写、窗口交互与大文档性能验收记录见[第一阶段验证报告](docs/architecture/phase1-status.md)。

## 许可证

本项目使用 [MIT 许可证](LICENSE)。
