# mpv_config

基于 [dyphire/mpv-config](https://github.com/dyphire/mpv-config/) 与个人长期调优整理的 Windows 便携版 MPV 配置，集成高画质渲染着色器、现代 UI、在线弹幕、缓存代理、自动 HDR 适配与一键自动更新工具。

---

## 快速开始

1. 前往 [Releases](https://github.com/ZBound/mpv_config/releases) 下载最新 `mpv.lite.vYYYYMMDD.7z` 整合包并解压。
2. 直接双击 `mpv.exe` 即可使用（纯净便携，所有配置与数据均在 `portable_config` 目录内）。
3. **设为系统默认播放器**：进入 `installer` 文件夹，右键以管理员身份运行 `mpv-install.bat`。

---

## 一键自动更新（主程序 / yt-dlp / 脚本）

双击根目录的 `updater.bat`，可按需选择：
- `[1]` **全部更新**：自动更新 `mpv` 主程序（默认 `dyphire/mpv-winbuild` `x86_64-v3`）、`yt-dlp.exe`（带官方 `SHA256` 校验）以及清单内追踪的上游脚本/插件。
- `[2]` **仅更新主程序与 yt-dlp**
- `[3]` **仅更新上游脚本与插件**
- `[4]` **仅检查版本**（不修改本地文件）

> 安全保障：更新前自动检测 `mpv` 进程占用、使用临时暂存区下载、覆盖前自动对所有 Lua 脚本执行 `luajit.exe` 语法校验并保留最近 3 份自动回滚快照，且**绝不覆盖**你的 `*.conf` 个人配置、观看记录以及自定义锁定脚本。
>
> 如需切换 `mpv` 源（例如改用日更 `shinchiro/mpv-winbuild-cmake`）或配置代理/GitHub Token，可在 `installer/` 下新建 `updater.local.json`（不随更新覆盖）：
> ```json
> {
>   "mpvRepo": "dyphire/mpv-winbuild",
>   "mpvArch": "x86_64-v3",
>   "githubProxy": "",
>   "githubToken": ""
> }
> ```

---

## 常见问题

### 单击左键暂停、双击左键全屏/取消全屏怎么改？

在 `portable_config\input.conf` 中将对应鼠标左键配置替换为：
```conf
MBTN_LEFT        cycle pause;script-message-to uosc flash-pause-indicator
MBTN_LEFT_DBL    ignore
```
并在 `portable_config\inputevent_key.conf` 末尾加入：
```conf
MBTN_LEFT       cycle pause;script-message-to uosc flash-pause-indicator  #event:click
MBTN_LEFT       cycle fullscreen                                          #event:double_click
```

---

## 致谢

感谢 [mpv-player](https://github.com/mpv-player) 以及以下开源项目和所有贡献者：

- [MPV_lazy / mpv_PlayKit](https://github.com/hooke007/mpv_PlayKit)
- [mpv-config](https://github.com/dyphire/mpv-config)
- [PiliPili-Squad/mpv_config](https://github.com/PiliPili-Squad/mpv_config)
- [uosc](https://github.com/tomasklaen/uosc)
- [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku)
- [yt-dlp](https://github.com/yt-dlp/yt-dlp)
