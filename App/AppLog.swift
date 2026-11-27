import Foundation

/// 进程内日志环形缓冲。用于把 App 内日志通过自带 HTTPS 服务实时吐出，
/// 免去连 USB 抓 NSLog 的麻烦（手机浏览器开 https://<ip>:9889/log.html 即可）。
final class AppLog {
    static let shared = AppLog()
    private var entries: [String] = []
    private let lock = NSLock()
    private let capacity = 3000

    func append(_ line: String) {
        lock.lock()
        entries.append(line)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        mirrorToFile(line + "\n")
        lock.unlock()
    }

    // MARK: - 落盘（会话超时后服务会停，网页就打不开了；文件仍可事后取）
    // 位置：App 沙盒 Documents/CarWithin-log.txt，Info.plist 已开 UIFileSharingEnabled，
    // 可直接在「文件」App → 我的 iPhone → CarWithin 里看到并 AirDrop 出来。

    private var handle: FileHandle?
    private let maximumFileBytes = 2 * 1024 * 1024

    private var fileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CarWithin-log.txt")
    }

    private func mirrorToFile(_ text: String) {
        guard let url = fileURL else { return }
        if handle == nil {
            let manager = FileManager.default
            if let size = try? manager.attributesOfItem(atPath: url.path)[.size] as? Int, size > maximumFileBytes {
                try? manager.removeItem(at: url)
            }
            if !manager.fileExists(atPath: url.path) {
                manager.createFile(atPath: url.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
        }
        try? handle?.write(contentsOf: Data(text.utf8))
    }

    func clear() {
        lock.lock(); entries.removeAll(keepingCapacity: true); lock.unlock()
    }

    func text(tail: Int? = nil) -> String {
        lock.lock()
        let slice = tail.map { Array(entries.suffix($0)) } ?? entries
        lock.unlock()
        return slice.joined(separator: "\n") + (slice.isEmpty ? "" : "\n")
    }

    /// 实时日志页：每 700ms 拉一次 /log，自动滚到底。
    static let page = """
    <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>CarWithin 实时日志</title>
    <style>
    :root{color-scheme:dark}
    body{margin:0;background:#0e1116;color:#d7dde6;font:13px/1.55 ui-monospace,SFMono-Regular,Menlo,monospace}
    header{position:sticky;top:0;display:flex;gap:10px;align-items:center;padding:10px 14px;
      background:#151a21;border-bottom:1px solid #232b36;font-family:-apple-system,sans-serif}
    header b{font-size:14px;font-weight:600;margin-right:auto}
    button{font:12px -apple-system,sans-serif;padding:5px 12px;border-radius:7px;border:1px solid #2c3644;
      background:#1c232c;color:#cfd8e3;cursor:pointer}
    button.on{border-color:#2f6df6;background:#173059;color:#dbe8ff}
    #state{font-size:12px;color:#7c8798}
    pre{margin:0;padding:12px 14px;white-space:pre-wrap;word-break:break-all}
    .hl{color:#ffd166}
    </style></head><body>
    <header><b>CarWithin 实时日志</b>
      <span id="state">连接中…</span>
      <button id="pause">暂停</button>
      <button id="clear">清空</button>
    </header>
    <pre id="out"></pre>
    <script>
    const out=document.getElementById('out'),st=document.getElementById('state'),pb=document.getElementById('pause');
    let paused=false,last='';
    pb.onclick=()=>{paused=!paused;pb.classList.toggle('on',paused);pb.textContent=paused?'已暂停':'暂停';};
    document.getElementById('clear').onclick=()=>{last='';out.textContent='';};
    async function tick(){
      if(paused)return;
      try{
        const r=await fetch('/log?tail=600',{cache:'no-store'});
        const t=await r.text();
        st.textContent='在线 · '+new Date().toLocaleTimeString();
        if(t!==last){last=t;out.textContent=t;window.scrollTo(0,document.body.scrollHeight);}
      }catch(e){st.textContent='断开，重试中…';}
    }
    tick();setInterval(tick,700);
    </script></body></html>
    """
}
