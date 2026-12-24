# ChatGPT Lite

A lightweight macOS pop-up for asking ChatGPT, Claude or Gemini a quick question, using your own API keys. A global
shortcut opens a small floating panel over whatever you are doing; Esc closes it. No Dock icon, no menu-bar icon.

Unofficial: not made by or affiliated with OpenAI, Anthropic or Google.

- **Three services, one window.** Tab switches between ChatGPT, Claude and Gemini, also in the middle of a chat.
- **Web search** with sources shown as small links, **images** by paste or drop, Markdown, code and LaTeX math.
- **History** stays on your Mac, with search.
- **API keys** are stored only in the Keychain. Questions go straight from your Mac to the service you chose.

## 安装 / 更新

需要 macOS 26 或更高版本。在「终端」里运行这一行（安装和以后更新都是它）：

```bash
curl -fsSL https://raw.githubusercontent.com/yufei-zhou/chatgpt-lite/main/install.sh | bash
```

第一次打开时：

1. 在弹出的窗口里粘贴 OpenAI API Key，按回车。想用 Claude 或 Gemini，按 Tab 切过去，再粘贴对应的 Key。三个里有一个就能用，费用由你自己的 API 账号承担。
2. 按 ⌘, 打开设置，把快捷键换成顺手的。默认是 F18，大多数键盘上没有这个键；可以用单个组合（⌥Space）、连按两下的组合（⌘C C），或者双击某个修饰键（⌘ ⌘）。后两种需要按提示允许「输入监控」。

App 在后台运行，没有图标。没设好快捷键时，从 Spotlight 或访达里再打开一次它，窗口就会出现。安装后会自动加入登录项，可以在设置里关掉。

更新后第一次使用时，系统可能要求输入电脑密码来读取钥匙串里的 Key，输入后点「始终允许」即可。

## 快捷键

| 按键 | 作用 |
|---|---|
| ↩ / ⇧↩ | 发送 / 换行 |
| Tab | 切换 ChatGPT、Claude、Gemini |
| ↑（输入框为空时） | 修改上一个问题 |
| ⌘N | 新对话 |
| ⌘Y | 历史记录（⌘⌫ 删除选中的对话） |
| ⌘R | 重新回答 |
| ⌘. | 停止回答 |
| ⇧⌘C | 复制上一个回答 |
| ⌘S | 再存一次（输入条出现红色标记，表示有内容还没存到磁盘） |
| ⌘, | 设置 |
| Esc / ⌘W | 关闭窗口 |

拖动窗口：按住窗口最上面一条，或者按住 ⌘ 拖任意位置。

## 卸载

先在设置里关掉「Open at login」，再运行：

```bash
pkill -x "ChatGPT Lite"; rm -rf "/Applications/ChatGPT Lite.app" "$HOME/Applications/ChatGPT Lite.app"
```

聊天记录在 `~/Library/Application Support/ChatGPT Lite`，API Key 在「钥匙串访问」里，名称是 ChatGPT Lite API keys，需要的话可以一并删除。

## Build

```bash
./build.sh              # build/ChatGPT Lite.app
./build.sh --install    # also copy it to ~/Applications
swift test              # offline; no API key needed
```

Requires macOS 26 and Xcode. The Swift package is still called `Ask`, the app's first name. The system prompts are in
`Resources/prompt/`. [markdown-it](https://github.com/markdown-it/markdown-it),
[highlight.js](https://github.com/highlightjs/highlight.js) and [KaTeX](https://github.com/KaTeX/KaTeX) are bundled in
`Resources/web/vendor/` under their own licenses.
