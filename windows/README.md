# CCUsage Tray for Windows

Windows 10/11 x64 系统托盘版。内置 ccusage，无需 Node.js。

运行 `CCUsageTray.exe` 后，图标会出现在任务栏右下角。鼠标悬停显示今日费用，左键打开七天用量面板，右键可以刷新或退出。

## 准备 ccusage

在项目根目录执行：

```bash
mkdir -p windows/vendor
cd windows/vendor
npm pack @ccusage/ccusage-win32-x64@20.0.17
mkdir -p ccusage-win32-x64
tar -xzf ccusage-ccusage-win32-x64-20.0.17.tgz -C ccusage-win32-x64 --strip-components=1
```
