<img src="Screenshots/Relay.png" width="72" alt="">

# Relay

**在同一个窗口和 GPT、Gemini 聊天。随时选择谁来回答、是否共享记录。**

![Relay 示例对话，双栏对照和单独追问](Screenshots/chat.png)

## 怎么聊

按 **⌘N** 新建对话，选好工作文件夹和模型。

- **问谁**　直接发送就问两边，用 `@GPT` 或 `@Gemini` 单独问一边。
- **是否共享**　点双精灵随时切换。「一起问」共享之前的问答，「分别问」暂停共享。恢复共享后，下次提问也会带上暂停期间的记录。

已有 Codex 和 Antigravity 对话？也可以[选几条消息，接着聊](GUIDE.md#接着已有对话聊)。

## 在 Mac 上运行

准备好 Swift 工具链、ChatGPT 自带的 Codex CLI 和 Antigravity CLI（`agy`）。两端分别登录，提问使用各自的额度。

```sh
git clone https://github.com/zju-SWJ/Relay.git
cd Relay
./build.sh
open .build/Relay.app
```

[使用指南](GUIDE.md) · [本机数据](GUIDE.md#本机数据) · [MIT 许可](LICENSE)
