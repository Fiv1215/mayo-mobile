# Mayo Mobile（iOS）

把桌面版 Mayo 三维看模软件搬到 iPhone / iPad。SwiftUI + SceneKit 原生界面，STEP 的 B-rep 解析靠编译成 WebAssembly 的 OpenCASCADE 完成，离线运行，不需要服务器。

当前版本：**1.5 (build 32)**，bundle id `com.mayomobile.viewer`，最低 iOS 17.0，产物为**未签名 ipa**（Sideloadly / AltStore 自签安装）。

---

## 1. 目录结构

```
MayoMobile/
├── project.yml                 XcodeGen 工程定义（版本号在这里改，见第 3 节）
├── build_ipa.sh                本地 macOS 出包脚本
├── .github/workflows/ios.yml   GitHub Actions：macos-15 编译未签名 ipa 并发 Release
├── MayoMobile/                 Swift 源码
│   ├── App.swift               入口、全局设置
│   ├── LibraryScreen.swift     模型库（文件列表、导入）
│   ├── ModelLibrary.swift      库文件管理与沙盒拷贝
│   ├── ViewerScreen.swift      查看器界面：顶栏、底部工具条、模型树、配色面板
│   ├── SceneViewport.swift     ViewerEngine：装载、相机、选中高亮、棱线、线框、可见性
│   ├── StepMesher.swift        STEP → 网格：WKWebView 桥接、压缩上传、分片回传、网格缓存
│   ├── SettingsScreen.swift    设置（抗锯齿、隐藏背面、边线、关于）
│   ├── Theme.swift             视觉标尺（配色、圆角、液态玻璃 GlassBackground）
│   └── Assets.xcassets         图标与启动图
└── Web/                        离屏 WKWebView 里的内核页面
    ├── step.html               页面骨架，加载 oc.js
    ├── step-convert.js         全部 OCCT 调用都在这里（精度、拆实体、边线、包围盒）
    ├── oc.js                   ← 不进仓库，CI 从 npm 生成
    └── oc.wasm                 ← 不进仓库，CI 从 npm 复制（63MB）
```

`Web/oc.js` 与 `Web/oc.wasm` 必须构建时生成：

```bash
npm install opencascade.js@1.1.1
sed 's/^export default opencascade;$/window.OCCT = opencascade;/' \
  node_modules/opencascade.js/dist/opencascade.wasm.js > Web/oc.js
cp node_modules/opencascade.js/dist/opencascade.wasm.wasm Web/oc.wasm
```

CI 里已经写好（`Fetch OpenCASCADE (WASM)` 步骤），本地跑请照抄。

---

## 2. 出包

### 2.1 走 GitHub Actions（推荐，当前一直用这条）

仓库：https://github.com/Fiv1215/mayo-mobile

```bash
git add -A && git commit -m "build NN: ..." && git push

gh workflow run build-ipa -R Fiv1215/mayo-mobile            # 手工触发，别依赖 push
gh api repos/Fiv1215/mayo-mobile/actions/runs/<id> --jq '.status+" "+.conclusion'
gh run download <id> -R Fiv1215/mayo-mobile -n MayoMobile-unsigned-ipa -D /tmp/artN
gh release upload latest <ipa> --clobber -R Fiv1215/mayo-mobile
```

> **坑**：push 触发的 run 经常延迟很久才排队。曾出现 build 22 的 push run 晚于手工 dispatch 的 run 结束，把旧 ipa 又写回 Release，下载到的是上一版。**固定走手工 dispatch + 自己 download + 自己 upload --clobber**。

直链：https://github.com/Fiv1215/mayo-mobile/releases/latest/download/MayoMobile-unsigned.ipa

### 2.2 本地 macOS

```bash
brew install xcodegen
./build_ipa.sh                        # 未签名 → build/MayoMobile-unsigned.ipa
TEAM_ID=XXXXXXXXXX ./build_ipa.sh     # 有付费账号，直接出可安装 ipa
```

### 2.3 交付前必查（解包核对）

```bash
python3 - <<'PY'
import zipfile, plistlib
z = zipfile.ZipFile('MayoMobile-unsigned.ipa')
n = [x for x in z.namelist() if 'Payload/' in x and x.endswith('Info.plist')][0]
p = plistlib.loads(z.read(n))
print(p['CFBundleShortVersionString'], p['CFBundleVersion'])
print([x for x in z.namelist() if '/Web/' in x])
PY
```

---

## 3. 版本号要改四处（漏一处 ipa 里就是旧版本）

`project.yml`：

```yaml
settings.base.MARKETING_VERSION                                 # 1.5
settings.base.CURRENT_PROJECT_VERSION                           # 32
targets.MayoMobile.info.properties.CFBundleShortVersionString   # 1.5
targets.MayoMobile.info.properties.CFBundleVersion              # 32
```

外加 `SettingsScreen.swift` 里「关于」写死的文案。

---

## 4. STEP 链路架构

```
STEP 文件（沙盒 Documents）
   │  StepMesher.run()
   ├─ deflate 压缩（>1MB 才压，62.9MB → 18.8MB）
   ├─ 分片过桥 262,144/片 → WKWebView（mayoPushPacked / mayoPush）
   ├─ 写进 wasm MEMFS → STEPControl_Reader 读
   └─ step-convert.js
        ├─ bboxOf()            遍历 VERTEX 求包围盒，算零件尺度
        ├─ countFaces()        按面数自动选精度档
        ├─ collectSolids()     按 SOLID 拆实体（退化时 SHELL → FACE）
        ├─ 逐实体 BRepMesh_IncrementalMesh_2 + 逐面取 Poly_Triangulation
        ├─ extractEdges()      按 B-rep 解析曲线自适应离散出面边界线
        ├─ 面积加权法线（面内光顺、面间硬棱）
        └─ 回传：顶点/索引/法线/边线 + 每实体区间 + 进度（messageHandler）
   │
   ├─ MeshFactory.geometry()   每个实体一份 SCNGeometry，共用缓冲
   ├─ MeshCache.save()         .mayomesh 二进制缓存，二次打开秒开
   └─ ViewerEngine.load()      建节点、建棱线、取景
```

### 关键实现约束（踩过的坑，别改回去）

| 事项 | 结论 |
| --- | --- |
| 包围盒 | **不能用 `BRepBndLib.Add`**：这个 opencascade.js 构建关掉了 C++ 异常捕获，任何异常都会 `___cxa_can_catch is not defined` 崩掉整个运行时。必须遍历 `TopExp_Explorer(VERTEX)` + `BRep_Tool.Pnt` |
| 精度 | `BRepMesh_IncrementalMesh_2(shape, lin, false, ang, true)`，**角度必须显式传**；同一个 shape 二次调用会复用旧三角化 |
| 精度分档 | 面数 >1200 / >2500 / >3000（或对角线 >300mm）逐级放宽到弦高 0.5mm、角度 0.5rad。**大件必须一上来就粗**，细档会 OOM 抛异常，之后所有实体都是 `memory access out of bounds` |
| 内存 | 60MB 的件 Node 端 RSS ≈1.0–1.1GB，属 iPhone WKWebView 内容进程极限边缘 |
| 单实体失败 | `buildAll` 里 `break` 保留已算好的实体，回传 `skipped`，不再整件失败 |
| 边线 | `GCPnts_QuasiUniformDeflection` 构造器不可用，只能自写递归细分；端点 key 去重；输出成独立线段对（SceneKit `.line` 两两成段） |
| 重件边线 | 面数 >4000 时内核不生成边线，由 Swift 按实体各算一份折角线（`MeshFactory.edges(from:part:)`），隐藏实体时线才能一起消失 |
| 上传 | 单次过桥 1MB 会直接抛 JS 异常；现在 262,144/片，失败自动减半到 32,768 |
| 进度 | 解析期间**不能**用 `callAsyncJavaScript` 并发轮询，会把异常算到挂起调用上。走单向 `webkit.messageHandlers.mayoStatus` |
| 本地文件 | `fetch("mayo-asset://…")` 拿不到文件，WKURLSchemeHandler 只处理页面级请求，别试 |
| 缓存格式 | `MeshCache` 的 magic 改了旧缓存整体失效（加字段必须改 magic，否则旧缓存解析错位） |

---

## 5. 当前界面与交互

- **查看器**：全屏 3D，浮层全是液态玻璃胶囊。顶部：返回圆钮 + 文件名菜单 + 右上配色盘。
- **底部工具条**：适应窗口 · 视图下拉（等轴测/前视/后视/左视/右视/俯视/仰视）· 隐藏选中 · 线框 · 模型树。
- **选中**：单击实体立刻变 CAD 橙（#FF951F），底部浮出「实体 N」胶囊，模型树对应行同步高亮；点空白取消。
- **配色**：右上调色盘 → 10 色板，只作用于当前选中实体，切换选中/线框都不丢。
- **隐藏**：工具栏眼睛键单击藏选中实体，**0.45s 内双击恢复全部**；有实体被隐藏时该键变蓝。模型树里的眼睛与它共享同一份状态。
- **线框**：有 B-rep 轮廓线时实体透明、只留边界（NX 线框显示）；STL 之类退回三角线框。
- **设置**：抗锯齿（关闭/4×/8×/16×，SceneKit 只有 2×/4×，高档靠 `layer.contentsScale` 超采样 1.3/1.5 叠出来）、隐藏背面、显示边线、坐标轴、自适应刷新。

---

## 6. 已知边界

- **60MB 级装配**（「战斗暴龙兽」809,311 行 / 52 solids / 4504 面）：能打开，粗档 110,583 三角 / 56 实体 / 约 63s（Mac 实测），手机上更慢，内存贴着 WKWebView 上限，有被系统回收的风险（会明确提示「内核被进程回收」）。
- 装配体只有一层「实体 N」列表，没有按 STEP 产品名递归装配树。
- 没有 B-rep 编辑能力：只能看、选、上色、隐藏，不能改几何。
- 与 NX/UG 的差距是结构性的：那边是常驻 Parasolid 内核 + 按需 LOD，这边是一次性 wasm 全量三角化。要质的飞跃只能换路线（桌面端预转 STL / 服务端转换 / 原生内核）。
