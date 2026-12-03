# Mayo Mobile（iOS）

桌面端 Mayo 三维看模软件的 iPhone / iPad 版本，SwiftUI + SceneKit 原生实现，UI 全部按 iOS 人机界面指南重做。

## STEP 直接打开（v1.2 起）

iOS 没有 B-rep 内核，这个版本把 **OpenCASCADE 编译成 WebAssembly** 塞进了 App：

- `Web/` 是离屏 `WKWebView` 里跑的内核页面，`mayo-asset://` 自定义 scheme 供给资源，绕开 `file://` 下取不到 wasm 的限制；
- `StepMesher.swift` 把 `.step/.stp` 的字节传进 JS，OCCT `STEPControl_Reader` 读实体 → `BRepMesh_IncrementalMesh` 三角化 → 逐面取 `Poly_Triangulation` 并套上 `TopLoc_Location` → base64 回传；
- Swift 侧拼 `SCNGeometry`（面积加权平滑法线），首屏转换结果缓存成 `.mayomesh`，第二次打开秒开。

所以从微信 / 文件 App「用其他应用打开」一个 `.stp`，App 会直接把它算成网格并显示，不再弹「没有 B-rep 内核」。

内核文件不进仓库：CI 里 `npm install opencascade.js@1.1.1` 后把 `dist/opencascade.wasm.js` 末行的 `export default` 改成 `window.OCCT` 写成 `Web/oc.js`，wasm 复制成 `Web/oc.wasm`（63MB，压缩进 ipa 后约 14MB）。

> 说明：`.ipa` 由 GitHub Actions 的 `macos-15` runner 编译打包，产物发布在 Releases 的 `latest`。

## 三步出 ipa

```bash
brew install xcodegen          # 只需一次
cd MayoMobile
chmod +x build_ipa.sh

# A. 没有开发者账号：出未签名 ipa，用 Sideloadly / AltStore 自签（免费账号 7 天有效期）
./build_ipa.sh

# B. 有付费开发者账号：直接导出可安装 ipa
TEAM_ID=你的TeamID METHOD=development ./build_ipa.sh
```

产物：`build/ipa/MayoMobile.ipa`（A 路线是 `build/MayoMobile-unsigned.ipa`）。

也可以不用脚本：`xcodegen generate` → 双击 `MayoMobile.xcodeproj` → 在 Signing & Capabilities 里选自己的 Team → 真机运行，或 Product ▸ Archive ▸ Distribute App。

## 界面结构

- **模型库**：大标题「模型」+ 右上 `+`；白色连续圆角卡片列表（54×54 缩略块 / 名称 / 格式·体积 / chevron），空态是虚线框 + 「选择文件…」胶囊按钮，和桌面端首页同一套语言。
- **查看器**：全屏 3D，浮层控件全部是 `.ultraThinMaterial` 毛玻璃胶囊 + 0.5pt 发丝描边；顶部「返回圆钮 + 文件名胶囊（含下拉菜单）」；底部工具胶囊：适应窗口、等轴测、前视、俯视、线框、模型树。
- **模型树**：半屏 sheet，`240` 圆角 + 拖拽指示条，每行 eye 开关控制实体显隐。
- **设置**：分组列表，4× MSAA、边线、坐标轴、自适应刷新率、库信息、关于。

## 技术要点

| 能力 | 实现 |
| --- | --- |
| 三维渲染 | SceneKit（Metal），PBR 材质、方向光 + 环境光、`allowsCameraControl` 轨道旋转（带惯性、限位 ±88°） |
| 高帧率 | `preferredFramesPerSecond = UIScreen.main.maximumFramesPerSecond`（ProMotion 120Hz），并设 `rendersContinuously = false` 静止不重绘 |
| 抗锯齿 | `antialiasingMode = .multisampling4X` |
| 边线 | 几何副本 + `fillMode = .lines` 深灰材质，1.0004 外扩避免 z-fighting；线框模式直接把实体材质切 `.lines` |
| 模型格式 | STL / OBJ / PLY 走 ModelIO；USDZ / USD / DAE / SCN 走 SceneKit 原生 |
| 文件导入 | `fileImporter` 选文件 → 复制进沙盒 Documents；开启 `UIFileSharingEnabled`，也能直接从「文件」App 拖进来 |

## 已知边界

- **STEP 不支持**：iOS 上没有 OpenCASCADE 的可用构建，SceneKit 也不解析 B-rep。桌面端 Mayo 里把 STEP 另存为 STL 或 USDZ 再导入手机即可（`文件 ▸ 导出`）。
- 装配体层级目前是扁平一层（模型树的根节点列表），没有做装配树递归。
- 工程不含 AppIcon 与启动图，上架前需要补一张 1024 图标。
