# ScrollSnap — 自用 iOS 滚动长截图工具（仿 Picsew）

专为 iOS 16+ 设计的轻量级自用滚动长截图应用，零第三方重型依赖，支持 **ReplayKit 录屏自动滚动截屏** 与 **相册多图自动拼接**。

## 核心特性
1. **滚动录屏长截图（ReplayKit Broadcast Upload Extension）**
   - 严格针对 iOS 扩展 50MB 内存红线优化：在 YUV 亮度平面直接做零分配 16×24 灰度指纹对比，仅在画面发生实质滚动时压缩落盘，峰值内存低于 20MB。
   - 录屏结束后自动发送本地通知，切回 App 一键无缝拼接。
2. **智能去除固定顶栏与底栏**
   - 自动识别滚动过程中静止不动的状态栏、导航栏与底部 TabBar / 小白条，避免长图中间出现重复 UI 切片。
3. **粗搜 + 像素级精搜重叠匹配**
   - 自动避开最右侧 iOS 滚动条干扰，对纯色区域增加防误匹配惩罚，精准对齐拼接缝。
4. **相册多图手动拼接**
   - 也可直接在 App 内选择多张重叠截图，一键生成高清长图并保存到系统相册或分享。

---

## 如何在 Windows 上免费打包成 `.ipa` 并导入 iPhone？

由于苹果系统限制，Windows 本机无法直接编译 iOS 原生 `.ipa`。本项目已内置 **GitHub Actions 云端 macOS 自动编译脚本**（`.github/workflows/build-ipa.yml`），全程免费且无需 Mac 电脑：

### 第一步：上传到 GitHub 自动编译 `.ipa`
1. 在 GitHub 上新建一个仓库（如 `ScrollSnap`，公开或私有均可）。
2. 在本文件夹打开终端，执行以下命令推送代码：
   ```bash
   git init
   git add .
   git commit -m "init ScrollSnap iOS project"
   git branch -M main
   git remote add origin <你的GitHub仓库地址>
   git push -u origin main
   ```
3. 打开 GitHub 仓库页面 → 点击顶部 **Actions** → 等待 `Build ScrollSnap iOS IPA` 绿勾完成（约 2~3 分钟）。
4. 点进该次构建记录 → 在底部 **Artifacts** 下载 `ScrollSnap-IPA` 压缩包，解压即可得到 `ScrollSnap.ipa`。

### 第二步：将 `.ipa` 导入 iPhone（自签安装）
推荐使用以下任意一种自签工具（免费 Apple ID 即可，7 天续签一次；若有巨魔 TrollStore 或个人开发者证书则永久有效）：
- **SideStore / AltStore**（推荐）：支持自动重写主 App 与录屏扩展（Broadcast Extension）的 App Group，确保录屏帧能正常传回主 App。
- **Sideloadly**（Windows 电脑端 USB 导入）：打开 Sideloadly，拖入 `ScrollSnap.ipa`，输入 Apple ID 点击 Start 即可安装。
- **重要提醒**：安装时若弹窗提示是否保留 App Extensions（录屏扩展），**务必选择保留/签名扩展**（不要移除扩展），否则无法使用控制中心录屏滚动截图（仅能使用相册多图拼接）。

---

## 使用方法
1. 打开 **ScrollSnap**，点击 **开始滚动截屏**（或在 iPhone 控制中心长按「屏幕录制」选择 `ScrollSnap 滚动长截图`）。
2. 切到微信、Safari、小红书等需要截长图的页面，**匀速向下滑动**。
3. 滑到底部后点击顶部红条/灵动岛停止录屏。
4. 点击通知或切回 **ScrollSnap**，自动拼接完成，预览并点击 **保存到相册**。
