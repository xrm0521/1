# 文析 · Gnoix 插件版（MVP 脚手架）

把「文析助手 AsterLink」的核心体验做成 Gnoix 的 `.gnoixplugin` 插件：
在 Gnoix 宿主内运行，宿主底部 Tab 栏保留；插件不用底部 Tab，
改用右下角悬浮按钮，点开向上展开圆角菜单（首页 / 发现 / 传输 / 我的），
避免和宿主底部重叠。

## 为什么是 SwiftUI 重写，而不是把 Flutter App 直接塞进来

文析本体是 Flutter（481 个 Dart 文件）+ Go 原生下载核心（XCFramework）+
media_kit / inappwebview / secure_storage 等一串原生插件。Flutter add-to-app
理论上能把引擎嵌进 framework，但插件注册、资源 bundle、原生通道、
后台下载、包体积（100MB+）和宿主 dlopen 重签叠加，脆弱且工作量巨大。
Gnoix 第三方插件的成熟路径（己阅、imusic）都是原生 Swift framework，
所以本项目走 SwiftUI 重写：先做链接识别 + 下载骨架 + 完整 UI，
各网盘直链解析逐个接入。

## 当前做到什么程度

- ✅ 插件契约：`WenxiPluginEntry`（@objc 入口）+ `GnoixModule` 注册，
  manifest.json（apiVersion 1，与宿主 `ModulePluginLoader.apiVersion` 一致）
- ✅ UI：浅色蓝绿品牌色、大圆角卡片、毛玻璃悬浮菜单（弹簧动画）、
  顶部标题+副标题、胶囊搜索框、分类下划线标签、四页（首页/发现/传输/我的）
- ✅ 链接识别：从分享文案抽 URL、判定 17 家网盘、提取提取码
- ✅ 下载骨架：URLSession 直链下载到插件专属目录，传输页显示进度
- ⏳ 待接入：各网盘直链解析（逐个做，建议顺序 蓝奏→123→阿里→夸克→百度）、
  资源搜索源、账号登录、在线播放

## 怎么构建（我们只有 Linux，必须靠 GitHub Actions 的 macOS runner）

1. 把本目录推到你自己的 GitHub 仓库（公开私有都行）。
2. 打开仓库 Actions 页 → **Build Wenxi plugin** → **Run workflow**。
3. 跑完在 Artifacts 下载 `wenxi.gnoixplugin.zip`。
4. 在 Gnoix 里：设置 → 插件管理 → 导入这个 zip（或放 Documents/Plugins）。
5. 回到 Gnoix 主界面，底部 Tab 里会出现「文析」。

本地有 Mac 的话：先 `git clone https://github.com/oilycn/Gnoix.git` 到本目录下，
`brew install xcodegen && xcodegen generate`，再用 Xcode 打开工程构建
WenxiPlugin scheme，把产物 framework 和 manifest.json 打包成
`wenxi.gnoixplugin/` 目录再 zip。

> 注意：本脚手架尚未在 Actions 上实际跑过，第一次构建可能要修
> PluginKit 契约细节（宿主更新后 apiVersion/符号变化时尤其如此）。

## 许可证

功能与体验参考开源项目 [z7786/wenxi](https://github.com/z7786/wenxi)
（AsterLink，AGPL-3.0）；本仓库代码为独立重写，按 AGPL-3.0 发布，
分发时须附源码。Gnoix 本体同为 AGPL-3.0。
网盘解析能力受各平台接口与风控影响，不保证长期可用；
请只下载你有权下载的文件。

<!-- 重新触发构建：上一轮 macOS runner 排队 15 分钟后被取消，未执行任何步骤 -->

<!-- v0.2.0 构建 -->

<!-- retrigger fix build -->

<!-- retrigger fix build 2 -->

<!-- retrigger 3 -->
