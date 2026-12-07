# Phase 4 · 深度 AI 集成

基线为 GitHub `phase3/editing-workbench` 的 `da28d5c`。Phase 4 在 `phase4/ai-deep-integration` 开发。

| 能力 | 实现与验证 |
|---|---|
| 本地混合检索 | 首次调用才从 `PageSource` 扫描指定范围，按页和自然断点分块，目标 350–540 字、重叠 60 字。用中英文分词和词形归一计算 BM25，与 Apple 句向量或可用词向量的余弦排名做 RRF。无向量时可正常检索。按页版本和页序校验缓存，关闭文档清理。 |
| 引用 | `[p.12]`、`[P12]`、`[第12页]` 和带原文短语的 `[p.12 "短语"]` 可点按。代码中的字面量保留。跳转到活动视口并绘制约 1.2 秒定位提示，遵循减弱动态效果。 |
| 模型与视觉 | DeepSeek、OpenAI、OpenAI 兼容、Anthropic 和 Ollama 按各自协议组装载荷。Anthropic 保留带签名的思考块和工具结果，DeepSeek 保留工具回放需要的推理字段。凭据按接口地址从钥匙串读取。视觉默认关闭，开启后发送前显示目标地址与页码并等待批准。JPEG 长边约 1,536 像素，支持可视页面比例裁片。 |
| 批量 OCR | 当前页、范围或全书扫描页使用独立页面读取器执行 Vision，画布显示进度，可取消。识别结果一次嵌入并登记撤销。含链接或表单控件的目标扫描页会报错并保留原文档。 |
| 编辑工具 | 脱敏先计算匹配数并等待批准，导出仍由用户从画布发起。目录支持新增、重命名和删除，有撤销。超过五页的裁剪或重置会提交审批。确认时重新核对文档版本，阻止沿用已过期的范围。 |
| 对话与上下文 | 单条工具结果限制为约 16,000 字符，较早工具结果在请求时压缩，保留消息角色及工具调用标识。助手可根据文档推荐场景，并可将对话和行动记录保存为 Markdown。 |

新增宿主测试覆盖检索排序、范围、重排和取消，供应商 JSON 请求与 Anthropic SSE 重放，引用解析与 PDFView 定位，以及 OCR 识别、审批和撤销。构建仍使用 Swift 6 且无外部运行时依赖。真实付费模型接入和不同模型的图像理解质量需使用用户自己的配置验证。检索向量是否可用取决于系统和语言模型，完整范围的首次检索需要扫描所选页，OCR 嵌入的最后提交时间取决于实际识别页数。

## 本机验收

在 Apple Silicon、macOS 27.0.1、Xcode 27.2 上构建 Debug 和 arm64/x86_64 Release，两份日志均无编译警告。82 项宿主测试全部通过。1,500 页样本首次显示 0.199 秒，同进程重开 0.180 秒。

| 纸张主题 | 60 Hz 回调工作耗时 p95 | 120 Hz 回调工作耗时 p95 |
|---|---:|---:|
| 纯净原稿 | 1.78 ms | 1.12 ms |
| 智能深色 | 1.03 ms | 1.05 ms |

以上为本机完整套件中的一次实测。该轮两种主题均未检测到缺失的显示回调时隙。该指标衡量回调执行与间隔，实际屏幕呈现需另测。macOS 15 的 Xcode 16.4 结果可在 [GitHub Actions 工作流](https://github.com/ScottChen0115/NovaPDF/actions/workflows/macos-ci.yml?query=branch%3Aphase4%2Fai-deep-integration) 按提交核对。

协议参考见 [DeepSeek Thinking Mode](https://api-docs.deepseek.com/guides/thinking_mode/)、[Anthropic Streams](https://platform.claude.com/docs/en/build-with-claude/streaming) 与 [GitHub macOS 15 工具列表](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-arm64-Readme.md)。
