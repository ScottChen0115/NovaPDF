# NovaPDF 4.0：架构与验收记录

**交付物：** `phase-v4/cursor-for-pdf` 上的 macOS 应用源码，Info.plist 版本 **4.0.0 (20)**。主文档仍是原生 NSDocument，关联材料只读。没有创建 4.0 标签、签名安装包或 GitHub Release。

## 一次完整的审阅

1. 打开自己的 PDF，给一段文字建立选区，按 **⌘K**。使用配置的模型生成提案，或在「编辑原文」工具用双击直接重排段落。没有选区时 ⌘K 打开命令面板；⇧⌘P 始终打开命令面板。⌘/ 显示按场景分组的快捷键。
2. 核对红色旧文、绿色提案、页码与理由。⌥↑ / ⌥↓ 查看前后项；⌘N 放弃、⌘Y 接受、⇧⌘Y 整批接受。提案生成与采纳是两步；采纳进编辑文档后还需自行保存。整批变更只需一次 ⌘Z。
3. 用 ⇧⌘O 或拖进项目栏添加另一版本，⌥⌘D 打开双 PDF 对比。两边跳转到各自真实页码。差异报告可导出 Markdown；调用模型解释另需主动操作。
4. 在助手顶栏选择工作流。没有模型时，财报核验与隐私初筛完全本地运行，学术精读保留原文证据矩阵，合同流程给出可回查的材料，不伪造模型结论。
5. 涉及隐私：先暂存建议，再由人核对、采纳黑框，最后**另行导出真脱敏副本**。普通存盘后的遮盖仍可编辑，不等于销毁原文。

## 程序边界及关键模块

| 层 | 主要文件（相对 NovaPDF/） | 数据所有权和契约 |
|---|---|---|
| 编辑与审阅 | Editing/StagedDiffEngine.swift、Workspace/InlineEditPopover.swift、Views/Canvas/StagedCanvasOverlay.swift、StagedDiffReviewBar.swift | 主线程持有 PDFController、PDFKit 对象和临时提案。提案不是批注；按页绘制的 ghost 排除打印，不是持久内容。 |
| 版面与编辑几何 | Domain/PageLayoutAST.swift、Editing/ParagraphReflowEngine.swift、Workspace/SmartTablePill.swift、AI/TableExtractionTool.swift | PageWorker 用自己的页面副本提取；actor 之间传块、单元格、坐标、字符串等值，主画布不共享 PDFPage。 |
| 知识库与会话 | Persistence/WorkspaceStore.swift、AI/DocumentKnowledgeIndex.swift、AI/DocumentRetrieval.swift、Models/AgentSession.swift | SQLite 单 actor 串行访问，检索按页增量；UI 的段落位置、文档版本、请求与异步写入状态均有失效检查。 |
| 文档项目与引用 | Workspace/ProjectWorkspace.swift、MentionAutocomplete.swift、AI/ContextGraph.swift、MultiDocRetriever.swift、DocumentCitation.swift | 关联数据源持有磁盘快照租约，只有当前需要的视图建立原生阅读对象；可写入口仅指向根文档。 |
| 双 PDF 对比 | Editing/SemanticDocumentDiff.swift、Workspace/DocumentCompareView.swift | 版面块在 worker 上生成，值序列离屏计算。两个原生 PDF 视口独立定位；切换文档、移除来源或版本改变不能提交旧报告。 |
| 领域工具 | AI/ProactiveCopilot.swift、DomainPlaybooks.swift、FinancialCrosscheck.swift、PrivacyPlaybook.swift、Rendering/RedactionEngine.swift | 主动提示不自动发送；金融核验不调用模型；隐私候选的原始标识只在本地判别。 |
| 指南与界面 | App/FieldGuide.swift、Workspace/ShortcutCheatSheet.swift、Workspace/DesignTokens.swift | 保留「纸上阅读／与编辑」首页选区。非模态帮助面板、焦点路由、输入法组字保护、语义配色和键帽与主窗口一致。 |

### M1 · 暂存、原位编辑和 SQLite

批量操作先验证文档可写、目标页、边界、敏感区域与源内容；只有接受才经既有编辑方法执行并归入 UndoManager。覆盖文字、替换现有批注、高亮／下划线、便签、脱敏标记、目录、裁剪、整理等走同一约束。流式回复更新浮窗，不将部分令牌写入页面。选区、可编辑对象及区域有不同锚点；打开项目中的只读文档不会误改隐藏的主文档。保存、打印和两种导出从文档而非 UI 预览取材。

默认工作区数据库在用户 Application Support 的 NovaPDF 目录；临时文档只使用会话身份。测试主程序默认内存库，磁盘回归使用临时目录。持久化用 SQLite3 系统模块、WAL、synchronous=NORMAL、foreign_keys=ON 和 secure_delete=ON。schema 版本 2 在解析规则更新时重建页面缓存、保留对话：

| 表 | 键 | 主要内容 |
|---|---|---|
| documents | doc_hash | 文件显示名、页数、更新时间。文件身份是流式 CryptoKit SHA-256，不以路径或文件名代替。 |
| page_cache | doc_hash + page_number | page_revision、text_hash：缓存块（含坐标、词频和向量）校验和；未命中或损坏走解析。 |
| page_chunks | doc_hash + page_number + chunk_index | page_revision、block_kind、bounds_json、text、terms_json、vector_blob、language。块与页外键级联。 |
| chat_threads | thread_id；doc_hash / updated_at 有索引 | 线程标题、净化后的文本消息、更新时间。同一文件可建多个线程、切换与删除。 |

重开时整文件指纹先约束**磁盘原文身份**，再验证页修订及缓存块校验和；不是为了“校验”再解析 1,500 页原文。编辑中的脏页只走内存；保存产生新指纹时按可验证的页映射复用未动页，移动或改变的内容不能盲用原序号。发现脱敏标记会失效已有检索、对话及仍在飞行中的工作，对旧指纹执行隔离；未保存和受保护文件不进入持久库。全量清除使旧并发代次失效，删除级联记录并截断 WAL。**缓存不是加密容器**：正常可读 PDF 的已允许文本与聊天可能是本地明文；目录/库权限 0700/0600 不等于磁盘加密，也不会抹除外部备份。API 密钥保存在系统钥匙串，不存入 SQLite；图像请求不保存图片负载。

### M2 · 几何、表格与多行重排

坐标先经旋转、裁剪和原点变换到统一视觉空间，优先使用原生行框；无文字层时使用本地 Vision OCR，而且只在**烧黑保护区域**后的图像上识别。页边上下 7% 且重复或符合页码的短行标为 headerFooter，正文检索略过。识别跨栏通栏内容，用水平投影寻找稳定中缝，递归按栏读；按行距、字号、缩进与符号识别段落、标题、列表或公式。不把 OCR 置信不足、插图或排版不规则强行称为确切阅读序。

表格需多个相邻行、稳定水平分隔及对齐列。部分 PDFKit 版本的逻辑字符串包含合成空白，字符框序号与该字符串索引并非一一对应。这里聚合**实际字形几何**、排除跨栏巨大空白、在每格单独做有限区域选择；检查实际回选区域、相邻列间距、裁剪和已保护区域，不能安全取值便不读。Markdown 转义竖线，CSV 处理逗号、双引号和换行；CSV 保留原值，导入电子表格时外部数据宜按文本导入。阅读器悬停胶囊与 extract_tables_from_pages 共用表数据；不保证无边框合并格、任意图片表或每种复杂排版都能还原，不为未识别值填零。

CoreText 在原宽度和段落框内测量实际多行文字；用原字体大小，必要时二分调整到 82%–100%。在下限仍放不下时保留完整源字符串、提示可扩框，不压盖后面的原文。旧行逐行上底色遮罩；文本对象与各遮罩共享编辑组，完整精准字号以 PDF 默认样式序列化，重开可以继续编辑。**这是可逆版面编辑，不是安全擦除。**

### M3 · 项目、来源与两级比对

最多挂载 20 份相关 PDF；快照不可变，打开时核验重复内容和主文档身份，同名文件有不暴露绝对路径的区别标识。通过项目树、文档标签和右侧分屏查看。@ 自动补全支持文档、指定页／范围／当前页、目录、表格和批注。上下键、Tab/Return、Esc 不抢输入法组字焦点。ContextGraph 最多保留 8 项，结构化上下文总预算 11,500 UTF-8 字节，截断或省略有标记。跨文档检索用词法和语义排名的 Reciprocal Rank Fusion；来源携带显示名、页码、块范围与短片段。点来源徽章打开相应只读页；歧义名称或已移除来源不猜。

对比把两份 PDF 的正文块归一化后对齐，去掉页眉页脚，不拿“第 N 页 vs 第 N 页”冒充语义比对。以 Myers 求段落序列编辑，在相邻变化段中以 0.45 相似度门槛匹配修改，再算词级添加和删除；显示两侧原始几何与各自页码。数字差异保留，即便大段移到下一页也可找到对应条款。处理上限包括输入合计 6,000 页、100,000 块、3,000,000 词元和有界编辑距离；超过能力范围明确报告，不返回假装完整的部分结果。大规模重新排序、复杂表格或缺失 OCR 层仍应人工复核。

### M4 · 主动提示和四个工作流

主动提示只有三个来源：同章在 180 秒内新增三处高亮；语义比较出现实际修改；用户手动框选的敏感内容命中某种可识别类型。点击或 Tab 采纳后才继续，Esc／× 可以让当前会话保持安静，设置支持关闭。提示去重并重新验证来源；高亮和比较不会自行发给模型。金额类同类扫描只在明确发起该类扫描时使用，普通隐私预筛不把每一个金额都列为敏感信息。

| 工作流 | 实际调用链 | 结果怎么用、不能据此推断什么 |
|---|---|---|
| 学术精读与多文献对比 | 跨文档检索 + 主文档表格工具／关联文档版面抽样 → 带来源 ID 的有界证据 → 可选模型结构化回答 | 给出贡献、方法、实验、局限与页码；没有证据则留空。列出实际检索和抽样覆盖。模型输出只允许引用已提供的 ID，保留原文供核查；不是逐页人工评阅，也不能从 ID 有效推断观点一定正确。 |
| 合同立场风险审查 | 甲方／乙方／中立立场 → 本地候选条款 → 可选模型结构化提案 → 当下验证唯一引文、坐标、保护区域及数值 → propose_document_edits | 逐条进入原文所在页的暂存层；没有模型、无法唯一定位、超出证据的数字等不自动改。普通用户选择与撤销机制不绕过。不是法律意见。 |
| 财报与数据表勾稽 | 用户选择本书或页码范围 → 逐页保护版面 → Decimal 金额／单位解析、行列合计与相邻正文声明 → 标记来源 | 分开列出「通过」「疑似出入」「待核验」。区分货币、单位、期间、百分比与百分点；合并格、缺值、不同口径不按零计算。不使用模型猜值，不是审计或投资建议。 |
| 隐私排查与真脱敏 | 本地模式和校验位初筛 → 可选匿名类型复核 → 候选框 → 手动采纳 → 明确选择另存位置 → SanitizedPageWriter + ExportVerifier | 识别邮箱、港／内地电话与证件、银行卡、IBAN、带标签的机密号；OCR 候选可保守扩大到整行。模型只收到随机 ID、类型和上下文标签，绝不收到实际标识、周边字串、文件名或坐标。不会替用户接受、导出或解释为没有遗漏。 |

隐私扫描单次最多暂存 200 处，可选复核最多送 80 个枚举提示；达到上限、页不可读、模型停用或候选无法定位均明确说明。原件编辑、扫描、模型复核、保存面板等异步边界均重新核对文档状态，避免使用换页／换文档前的旧结果。已标记区域不应经搜索、索引、选区、OCR、工具或页面截图进入模型；图像发送也保留单独的用户确认。外部模型能看到用户主动为该任务选定的非保护文字，且可能答错；本项目不替供应商作留存保证。

真脱敏写入新的 PDF，受影响页的标记毁入像素且不复制旧页对象／原文字层，无标记的页可保留矢量。验证阶段以 PDFKit 和 CoreGraphics 重读临时产物，检查页数、受影响页可提取文本与批注、已知应删除字串等；验证通过才交付。目标不能与源文件相同，包括可解析的符号链接。此操作**不会销毁原始 PDF、外部副本或第三方曾收到的信息**，也不保证发现一切未标记的隐私信息。

## 原生测试、指标和重现

不使用真实客户文件、账号或真实付费 API 做回归。结构与负原点测试直接生成小型原始 PDF；不让 PDFKit 在构造夹具时重写负原点。流式替身仅用于替代网络供应商，测试仍经实际窗口、快捷键、暂存、导出与重开等产品入口。AppKit 窗口截图在 XCTest 结果包中，含真实双栏比较与暂存审阅条：可以看见独立文档、红删绿改、三个完整键帽。截图不来自真实用户文件。

| 里程碑 | 核心提交／验收提交 | macOS 15 / Xcode 16.4 托管结果 |
|---|---|---|
| 3.x 对照 | 6cb49b6 | [85 项，零失败](https://github.com/ScottChen0115/NovaPDF/actions/runs/47996807182) |
| M1 | 1d6d964 → e14b663 | [116 项，零失败；Debug／Universal Release 零警告](https://github.com/ScottChen0115/NovaPDF/actions/runs/48517111720) |
| M2 | efeeefb → 69d3fd5 | [138 项，零失败；Debug／Universal Release 零警告](https://github.com/ScottChen0115/NovaPDF/actions/runs/48519177722) |
| M3 | f9baa14 → 57ccc2d | [164 项，零失败；Debug／Universal Release 零警告](https://github.com/ScottChen0115/NovaPDF/actions/runs/48521028763) |

**为何分别测三类开销：** 首窗只计窗口展示；全书开库检索另外包括指纹、数据库还原和真实搜索；滚动工作耗时不含等待下一次刷新，不能把它当屏幕实际帧率。设备、运行模式、系统缓存、目标显示刷新率会影响结果。

| 测量 | 环境与观测 |
|---|---|
| 1,500 页原生窗口：首次／同进程重开 | 3.x 物理 Mac：0.180／0.275 秒；同一基线 GitHub runner：0.365／0.226 秒。M2 物理 Mac：0.188／0.164 秒。 |
| 真正关闭后重开并查询 1,500 页 | M4 74edd55，物理 Mac／Xcode 27.2：初次 4.281 秒（解析 1,500 页）；新控制器和新数据库连接重开 0.365 秒（解析 0 页，还原 1,500 页，命中内容和排序相同）。免的是重复解析，不是零毫秒。 |
| 100 MiB + 3 字节文件指纹 | 相同内容的 SHA-256。M2 旧实现物理 Mac 约 39.0–39.8 毫秒；M2 CI 97.37 毫秒。M4 正式代码使用固定 1 MiB 缓冲、处理中断／取消，物理 Mac 热读 34.01 毫秒。40 毫秒不是所有硬件和磁盘的保证。 |
| 独立分配对照 | 相同合成文件、优化编译、交错进行 5 次热读：1 MiB FileHandle 分配中位 38.78 毫秒；1 MiB 复用 33.60 毫秒；4 MiB 复用 33.90 毫秒。按摘要逐次检查，选择较小缓冲。 |
| 原生刷新基线 | 3.x 物理 Mac：60 Hz 两模式工作 p95 0.95–2.17 毫秒、120 Hz 0.95–0.97 毫秒。3.x CI 60 Hz 原色／智能深色工作 p95 5.39／6.08 毫秒，错过时隙 17.51%／2.72%；CI 不是物理 120 Hz 面板。 |

### M4 的物理 Mac 对照

性能测量提交 [1078ed3](https://github.com/ScottChen0115/NovaPDF/commit/1078ed3865ed3124b39feddd8a9e788f3875148e)；Apple Silicon、Xcode 27.2。全量 **202 项通过，0 失败，0 跳过**，Debug 和 Universal Release 构建均无警告；对产物执行 lipo -archs，确认同时包含 x86_64 与 arm64，内置 Info.plist 为 4.0.0 (20)。首窗与滚动使用原有原生真实窗口／屏幕回调测试，而非模拟 120 Hz。新资料包括合成 PDF 的真实 PDF 写入→重开→书签跳转、受遮蔽几何不进入检测、实际工作流入口只检查选中页，以及即使独立模型复核不可用也不会自动导出。

| 基准（初始 main → 上述 M4 代码，同一台 Mac） | 物理刷新或首窗实测 |
|---|---|
| 完整套件前后：1,500 页首次／同进程重开 | 0.169／0.188 → 0.148／0.156 秒 |
| 同一组完整数据：原色／智能深色，60 Hz 工作 p95 | 2.10／1.07 → 3.50／0.94 毫秒。原色工作时间在这组变长，不能只报告较好的一次。 |
| 同一组完整数据：原色／智能深色，120 Hz 工作 p95 | 1.00／1.09 → 1.01／0.96 毫秒。两边原色无错过时隙；深色两边均 0.28%。 |
| 再次交错配对：1,500 页首次／重开 | 0.170／0.178 → 0.170／0.181 秒 |
| 再次交错配对：60 Hz，原色／智能深色 p95 | 2.70／1.07 → 2.82／1.07 毫秒 |
| 再次交错配对：120 Hz，原色／智能深色 p95 | 1.02／1.07 → 1.02／1.03 毫秒。最终版四种模式均没有错过时隙；基线深色 120 Hz 错过 0.55%。 |
| 上述 M4 代码的真正关窗／重开后全书检索 | 冷 4.455 秒：解析 1,500 页；热 0.380 秒：解析 0 页，还原 1,500 页，返回相同命中。100 MiB + 3 字节 SHA-256 热读 34.27 毫秒。 |

[该次 Xcode 16.4 CI](https://github.com/ScottChen0115/NovaPDF/actions/runs/48524755693) 的两种构建通过，202 项测试中旧版 PDFKit 对内置指南第 3 页中文标题的文字检索未通过；其余 201 项通过。物理 Mac 上 202 项全绿不能替代这次跨系统验证。 后续 [5373452](https://github.com/ScottChen0115/NovaPDF/commit/5373452306bb6062202d2c7a4a76f4c7e88ff892) 将该可见章节标题用独立的简体中文 CoreText 文本行绘制，未放宽测试断言。该提交在实机 Xcode 27.2 上 Debug 和 Universal Release 均无警告，双架构及 4.0.0 (20) 已从产物再次确认，**202/202** 无失败、无跳过。

该提交实机：1,500 页首窗／重开 0.188／0.159 秒；首次／重开后全书检索 4.426／0.385 秒（1,500／0 页重新解析）；100 MiB + 3 字节 SHA-256 热读 34.47 毫秒。60 Hz 原色／智能深色工作 p95 为 3.49／1.04 毫秒；120 Hz 为 1.09／0.96 毫秒，四组均未错过刷新时隙。

[第二次旧系统回归](https://github.com/ScottChen0115/NovaPDF/actions/runs/48526514003) 的原始诊断显示，视觉标题完整，旧 PDFKit 把「文／比」导出成字形相同的康熙部首「⽂／⽐」；问题不是文字被截去。普通查找现在针对这种单字符等价展开查询，直接在 PDFKit 原始字符串匹配，保持选区 UTF-16 坐标；正则模式有意保持精确码点。验收既检查解码后的完整标题，也实际走工具栏查找、定位第 3 页并核对高亮原文。查找引擎返回精确的原字符串范围；个别 PDFKit 版本的选区范围元数据还包含一个合成换行符，实际选区文字不含它。在第三方软件查看通过 PDFKit 复制的原始字符串时，旧系统仍可能返回兼容字符。

这两个完整配对中未见用户可见的掉帧恶化；不能凭少量重复测量宣称统计等价，也不能把工作耗时等同显示延迟。另有一次交错尝试两版各缺一项屏幕回调，未纳入配对，不以缺测充当通过。自动化没有访问真实用户 PDF，也没有向真实外部 LLM 发请求，因此以上证明本机链路与受控模型协议，不代表某个在线供应商持续可用。

关键新覆盖包括 StagedDiffTests、InlineEditRoutingTests、WorkspaceStoreTests、LayoutASTAndTableTests、ParagraphReflowTests、MultiDocAndSemanticDiffTests；另有保护区域、表格工具、项目快照与引用、主动提示、四个工作流、帮助面板和 1,500 页真实缓存回归。原 85 个测试用例保留。原批注坐标和批量操作测试改为先断言 PDF 未改，再实际采纳并检验原终态及撤销；大批量脱敏审批另有独立覆盖。包含真实刷新链路的测试需要未锁屏且有回调的显示器；无物理 120 Hz 样本不能标作通过 120 Hz 验证。

在单独的工作区从仓库根目录运行（Xcode 16.4 的 macOS 15 CI 与新版 Xcode 的同名 scheme）：

```bash
set -euo pipefail
test "$(git branch --show-current)" = phase-v4/cursor-for-pdf
xcodebuild -scheme NovaPDF -destination 'platform=macOS' build 2>&1 | tee /tmp/novapdf-v4-debug.log
! grep -i 'warning:' /tmp/novapdf-v4-debug.log
xcodebuild -scheme NovaPDF -configuration Release -destination 'platform=macOS' \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO build 2>&1 | tee /tmp/novapdf-v4-release.log
! grep -i 'warning:' /tmp/novapdf-v4-release.log
xcodebuild -scheme NovaPDF -destination 'platform=macOS' test
! rg -n '\.indigo|systemIndigo|@unchecked Sendable' NovaPDF/
git diff --check 6cb49b6..HEAD
git diff --name-only 6cb49b6..HEAD -- NovaPDF.xcodeproj .github/workflows
```

### 分支保护的真实基准

开始时远端 main 已是 `6cb49b6899690d38888a8861df71e2cbd0e05464`，而 v3.0.0 指向 `a11c0d10f42adc903a67d1b3bcf3b97f9cfe2d89`（附注标签对象 `283325c221a48300af4b019757be51ab8a084f25`）。两者**原本就有 README.md／README.en.md 两个文档的差异**，所以验收不伪造 “git diff main..v3.0.0 为空”。应检查三项远端引用仍分别等于其初始对象，4.0 历史仅在指定分支上前进。该分支触发常规 macOS CI，不触发 release 工作流。未添加依赖、修改 Xcode 工程文件或更改 CI 来迁就测试。
