<img src="Screenshots/Relay.png" width="72" alt="">

# Relay

**在 Mac 上把 GPT 和 Gemini 拉进同一个对话。** 可以同时问两边，也可以让一方接着另一方的回答聊。

![在 Relay 里向 GPT 和 Gemini 提问、点名追问，并引用双方原话](Screenshots/chat.png)

## 怎么聊

按 **⌘N** 开启新对话，选好工作文件夹（支持一键切换最近常用目录）和模型。

- **问谁**　直接发送就问两边，输入 `@GPT` / `@Gemini` 或点输入框上方的切换栏只问一边。
- **是否共享**　在输入框左上方切换「共享」或「隔离」。进入「隔离」时输入框会以橙色高亮提示，发出的消息带常驻隔离标记；右键开关可预览双方将收到的记录，切回共享后下次提问自动补发。
- **边生成边读**　两家回答以全宽上下排列、淡色底区分边界，流式输出中即实时排版 Markdown 与公式；超长提问默认折叠，点底部按钮展开。
- **引用与附件**　选中文字右键「引用」，可从两边各选几段，附上[图片或文档](GUIDE.md#图片和文档)一次发出。
- **找回与续聊**　按 **⌘F** 在当前对话查找，跨对话搜索用侧栏；任意对话可在侧栏或右上角「…」随时切换模型与思考强度。意外中断的回复支持手动一键重发，按 **⌘,** [自定义快捷键](GUIDE.md#快捷键)。

## 在 Mac 上运行

准备好 Swift 工具链、ChatGPT 自带的 Codex CLI 和 Antigravity CLI（`agy`）。两端分别登录，提问使用各自的额度。

```sh
git clone https://github.com/zju-SWJ/Relay.git
cd Relay
./build.sh
open .build/Relay.app
```

[使用指南](GUIDE.md) · [本机数据](GUIDE.md#本机数据) · [MIT 许可](LICENSE)
