# 本 Fork 的维护说明

这是 `AuraYoona/Azurlane-Build` 的个人维护分支，目标是**稳定给自己出包**，当前优先支持 **EN / JP（以及 TW）的 XAPK 构建**，不承诺社区级支持。

## 一、首次启用（只需做一次）

1. 打开仓库的 **Actions** 页面，点击启用工作流（fork 默认不运行 Actions）。
2. 打开 **Settings → Actions → General → Workflow permissions**，选择 **Read and write permissions** 并保存，否则最后的 Release 步骤会因权限不足失败。
3. 如需接收构建失败通知，在 GitHub 通知设置里订阅本仓库的 Actions。

## 二、如何出包

1. 进入 **Actions → XAPK AzurLane JMBQ Build Work → Run workflow**。
2. 选择区服：`EN` / `JP` / `TW`（KR 已知启动无响应，已不提供）。
3. `use_latest_mod` 保持 `false` 时使用仓库内置的 MOD 3.4.0 备份；只有确认上游出了新 MOD 时才选 `true`。
4. `xapk_url` 可留空（默认用 apkeep 从 APKPure 下载）；APKPure 抽风时，把 XAPK 上传到网盘并填直链即可绕过 apkeep。
5. `publish` 首次验证建议选 `false`：只构建并保留 Actions 产物，不创建 Release。确认安装启动正常后再选 `true` 正式发布。
6. 构建完成后，分卷文件会发布到本仓库的 Releases（tag 形如 `3.4.0-XAPK`），同时在 Actions 页面保留 7 天的构建产物。

APK 渠道服使用另一个工作流 `APK AzurLane JMBQ Build Work`，需要自己提供安装包 http(s) 直链。

## 三、构建链里固定了哪些东西

| 组件 | 固定版本 | 说明 |
| --- | --- | --- |
| Apktool | TW：v2.12.1；EN/JP：v3.0.3 | TW 固定旧版规避 AndroidManifest 报错；EN/JP 沿用上游最后成功构建的版本 |
| apkeep | 1.0.0 | 新版本默认走 Google Play，需要鉴权，不能直接替换 |
| Android build-tools | 35.0.0 | 工作流显式安装 |
| JDK | 21 (temurin) | 工作流显式安装 |
| MOD 补丁 | 3.4.0（`vendor/`） | 仓库内备份，避免 JMBQ01 删号/删 Release 断供 |

所有工具下载后都会校验 SHA-256；任何校验失败或注入失败都会让构建直接失败，不会发布“没有 MOD 的官包”。

## 四、上游更新时怎么维护

### 1. MOD 出新版本

1. 从 `https://github.com/JMBQ01/azurlan/releases` 下载新的 `MOD_MENU_<版本>.zip`。
2. 替换 `vendor/MOD_MENU_3.4.0.zip`（或另存新文件名并同步修改 `merge_build.sh` 顶部的 `VENDOR_MOD`）。
3. 把 `vendor/MOD_VERSION` 改成新版本号。
4. 先在本仓库手动跑一次 XAPK 构建验证；确认可用再提交。

> 不想改仓库时，可以在运行工作流时把 `use_latest_mod` 设为 `true`，直接拉取上游最新 MOD。

### 2. 游戏大版本更新

游戏更新后，如果 MOD 还未适配，构建出来的包可能闪退或触发校验。建议顺序：

1. 先确认 JMBQ01 已发布对应游戏版本的 MOD。
2. 更新 `vendor/` 后手动构建 EN、JP 各一次。
3. 构建脚本会自动读取游戏 `versionName`/`versionCode`；3.4.0 起不再注入悬浮窗权限（MOD 已改用无悬浮窗权限方案）。

### 3. 工具升级

- Apktool：修改 `merge_build.sh` 顶部 `APKTOOL_VERSION` 和 `APKTOOL_SHA256`（SHA-256 可从 GitHub Release 资产的 `digest` 字段获取）。
- apkeep：默认不要升级；如必须升到 1.1.0+，需要显式指定下载源并处理 Google Play 鉴权。
- build-tools/JDK：同步修改 `.github/workflows/*.yml` 和 `BUILD_TOOLS_VERSION`。

升级后至少验证：反编译、重建、zipalign、签名、注入类检查全部通过，并真机安装启动一次。

## 五、已知限制与风险

- 使用公开的 AOSP testkey 重新签名，与官方签名不同；第三方登录可能失败，请优先使用扫码/验证码登录。证书 SHA-256：`A4:0D:A8:0A:59:D1:70:CA:A9:50:CF:15:C1:8C:45:4D:47:A3:9B:26:98:9D:8B:64:0E:CD:74:5B:A7:1B:F5:DC`。
- 韩服（KR）启动无响应，默认不构建；华为渠道服可能因 HMS Core 签名校验卡顿。
- XAPK 由 APKPure 提供，若其接口/包结构变化，构建会失败；日志里会给出具体步骤。
- MOD 的功能、语言、适配问题属于上游 `JMBQ01/azurlan`，本仓库只负责打包。
- `vendor/` 中的 MOD 补丁来自 `JMBQ01/azurlan`，仅作断供备份；如上游作者要求删除，请移除并改回在线下载。
- 修改客户端违反游戏用户协议，存在账号封禁风险；请自行评估后使用。

## 六、回滚

- 代码：`git revert` 对应提交，或在 Releases/Tags 中找到上一个可用的构建。
- 工具：`APKTOOL_VERSION` / `APKTOOL_SHA256` / `APKEEP_VERSION` 都集中在 `merge_build.sh` 顶部，改回旧值即可。
- MOD：`vendor/` 始终保留一个已验证版本，替换前先备份。
