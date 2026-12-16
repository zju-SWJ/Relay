<img src="Screenshots/Relay.png" width="72" alt="">

# Relay

**在 Mac 上把 GPT 和 Gemini 拉进同一个群聊。** 可以同时问两边，也可以让一方接着另一方的回答聊。

![在 Relay 并排看两份回答，点名 GPT 追问，再引用双方的原话](Screenshots/chat.png)

## 怎么聊

按 **⌘N** 新建群聊，选好工作文件夹和模型。

- **问谁**　直接发送就问两边，输入 `@GPT` 或 `@Gemini` 只问一边。
- **是否共享**　在输入框左上方切换「共享」或「隔离」，右键开关可预览双方将收到的记录。恢复共享后，下次提问会补发隔离期间的记录。
- **引用原话**　选中文字，右键点「引用」。可以从两边各选几段，附上[图片或文档](GUIDE.md#图片和文档)，一次发出。
- **找回上文**　按 **⌘F** 在当前对话里查找，跨对话搜索用侧栏。按 **⌘,** [自定义快捷键](GUIDE.md#快捷键)。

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
