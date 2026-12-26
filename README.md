# mpv_bangumi_sync

用 mpv 看动画时，自动将观看进度同步到 Bangumi。默认播放到 **90%** 时将当前集标记为“已看”。按 **Alt+o** 可查看番剧信息和追番进度。

- 支持本地视频、WebDAV、视频直链和流媒体。
- 自动识别番名、季度和集数，匹配有误时可手动选集。
- 支持逐集同步、批量同步，也可以关闭自动点格子，只查看信息。
- 可在全部正片看完后自动将番剧标记为“看过”，默认关闭。

<details>
<summary>查看番剧信息窗口截图</summary>

![番剧信息窗口](doc/anime-info.png)
![番剧详情](doc/anime-info2.png)

</details>

## 安装与配置

请先确保 mpv 能使用 `curl` 和 `ffprobe`。安装 [uosc](https://github.com/tomasklaen/uosc) 后，按 **Alt+o** 可打开交互菜单，未安装时仅显示文字信息。[MPV_lazy](https://github.com/hooke007/MPV_lazy) 通常已包含这些组件。

以下以 Windows 便携版为例。mpv 配置目录为 `mpv.exe` 或 `mpvnet.exe` 旁的 `portable_config`，缺少的文件夹可自行新建。

1. 从[发布页](https://github.com/x-Armin/mpv_bangumi_sync/releases) 下载 `mpv_bangumi_sync.zip`，解压到 `portable_config/scripts/`。确认文件路径为 `portable_config/scripts/mpv_bangumi_sync/main.lua`。
2. 将插件目录中的 [mpv_bangumi_sync.conf](mpv_bangumi_sync.conf) 复制到 `portable_config/script-opts/`。
3. [生成 Bangumi 访问令牌](https://next.bgm.tv/demo/access-token)，在复制后的配置文件中填入令牌和动画目录。只用一组目录时，留空 `storage2`。

```conf
bgm_access_token=你的访问令牌
storage1=D:/Anime/
storage2=
```

保存后重启 mpv，播放动画并按 **Alt+o** 查看匹配结果。请勿公开访问令牌或包含令牌的配置文件。

## 日常使用

### 匹配番剧

打开视频后，匹配在后台进行。按 **Alt+o** 可以立即查看匹配状态，使用 uosc 时也可以直接开始手动匹配。已打开的菜单和番剧详情面板会在匹配完成后自动更新。切集、切换网络模式或重新匹配时，插件会取消旧的匹配请求。已经提交的点格子操作仍会按顺序执行。

- **本地视频**需放在已配置的目录下。文件名只有集数时，建议按番名和季度分目录存放，例如 `圣诞之吻/第二季/1.mp4`。
- **网络视频**无需配置本地目录。识别有误时，可在 uosc 菜单的“匹配模式”中切换“完整文件”和“流媒体”。
- **匹配有误时**，在 uosc 菜单中选择“手动匹配”，通过弹弹play 或 Bangumi 搜索番剧并选集。流媒体直接使用 Bangumi 搜索。选定单集后才会保存绑定。

多季连续编号时，手动确认新一季的第一集即可。例如将 `13.mp4` 绑定到第二季第 1 集后，插件会尝试将同目录的 `14.mp4` 匹配到第二季第 2 集。

### 查看和修改进度

在 uosc 菜单中，点击“进度”可浏览单集列表，按 **Ctrl+F** 搜索集数或标题。要修改当前集的观看状态，请点击“状态”旁的编辑按钮。菜单也可用于刷新信息、切换自动点格子或打开 Bangumi 条目。

将单集标记为“已看”时，插件会把未收藏或处于“想看”“搁置”“抛弃”的番剧设为“在看”。已标记为“看过”的番剧会保留原状态。单集状态和已看集数以 Bangumi 确认的单集进度为准。

批量等待时，菜单显示“看完，待同步”。请求发出后显示“同步中”。若显示“同步失败，待重试”，可等待自动重试，也可在当前集的状态菜单中选择“立即同步已看”。选择“取消待同步”可撤销尚未提交的批量记录。若请求已经发出，选择“标记为未看”会提交更正，本次播放不会再次自动标记。

点击「番剧详情」可查看封面、简介、评分、制作人员和剧集列表。用左右方向键切换页签，按 `Esc` 关闭。设置 `panel_auto_show=yes` 可在匹配到单集后自动打开面板。

### 添加 uosc 控制栏按钮

在 `script-opts/uosc.conf` 的 `controls=` 列表中加入下面这一项，用英文逗号与其他按钮分隔。

```text
command:info:script-message open-bangumi-info?番剧信息
```

## 同步设置

在 `script-opts/mpv_bangumi_sync.conf` 中调整以下选项。

| 选项 | 默认值 | 用途 |
| --- | --- | --- |
| `enable_auto_mark` | `yes` | 设为 `no` 可关闭自动点格子，仍可手动标记。菜单开关只对当前视频生效 |
| `enable_stream_match` | `yes` | 设为 `no` 可跳过流媒体自动匹配，仍可手动选集或切换模式。完整文件和本地视频不受影响 |
| `progress_mark_threshold` | `0.9` | 播放到 90% 时标记当前集为已看 |
| `enable_auto_complete` | `no` | 设为 `yes` 后，最后一集同步成功且全部正片已看时，自动将番剧标记为“看过” |
| `storage1_batch_sync_threshold` | `1` | 第一组目录默认每看完 1 集就同步 |
| `storage2_batch_sync_threshold` | `4` | 第二组目录默认同一部番剧每看完 4 集同步一次 |

想让新番逐集同步、补番时每 4 集同步一次，可以这样分组。每组可填写多个目录，Windows 用分号分隔，Linux 和 macOS 用冒号分隔。

```conf
storage1=D:/新番/;E:/新番/
storage2=D:/补番/
```

退出 mpv 或关闭自动点格子时，插件会提交剩余集数。将某组的批量同步数量设为 `0`，可让该组只在这两个时机同步。

单次 HTTP 请求最多等待 30 秒。断网、超时、限流或服务器出错后，插件依次等待 10 秒、30 秒、1 分钟，之后每 5 分钟重试一次。令牌或权限错误会暂停定时重试。关闭自动点格子后，自动提交失败的记录会等到重新开启时再试。

退出 mpv 时最多等待 5 秒。下次启动时，插件会自动补交未确认的记录，无需重新播放。队列按 Bangumi API 地址和访问令牌隔离，换用新令牌后不会提交旧令牌下的记录。

### 数据目录

默认使用 mpv 配置目录下的 `script-data/mpv_bangumi_sync/`。可在配置文件中指定 `data_path=D:/mpv-data/bangumi` 或相对于 mpv 配置目录的路径。修改后重启 mpv。请使用可读写的专用目录。目录不可用时插件会停止加载并提示检查配置。

切换目录不会自动搬移数据。退出所有播放器后再复制匹配记录、手动绑定和待同步文件 `pending_syncs_*.json`。清理缓存时请保留待同步文件。迁移前请先阅读[测试版升级提醒](https://github.com/x-Armin/mpv_bangumi_sync/releases/tag/v1.3.0-beta.1)。

代理、备用 Bangumi 服务地址、网络视频域名和番剧信息面板的设置见[配置示例](mpv_bangumi_sync.conf)。

## 感谢

本项目大量借用 [mpv_bangumi](https://github.com/slqy123/mpv_bangumi) 的代码，在此基础上删除了弹幕功能，移除了对 Python 和闭源可执行程序的依赖，纯 Lua 实现。

番剧信息窗口依赖 [uosc UI 框架](https://github.com/tomasklaen/uosc)。如果使用 [MPV_lazy](https://github.com/hooke007/MPV_lazy) 等内置 uosc 的懒人包，只需安装本插件即可。

感谢[弹弹play](https://www.dandanplay.com/)提供的番剧匹配API

## 其他
如果需要使用弹幕功能，推荐安装[uosc_danmaku](https://github.com/Tony15246/uosc_danmaku)
