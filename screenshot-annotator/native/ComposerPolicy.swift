import Foundation

/// 支持自动附图的桌面目标应用；按默认回退优先级排列（未记录最近使用时优先 Codex）。
enum TargetAppKind: String, CaseIterable {
    case codex = "com.openai.codex"
    case antigravity = "com.google.antigravity"

    /// 展示给用户的客户端名称。
    var displayName: String {
        switch self {
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    /// 仅 Codex 会在系统临时目录生成可核对的剪贴板图片文件。
    var verifiesClipboardTempFile: Bool { self == .codex }
}

/// 正在运行的受支持目标进程快照；供纯策略测试使用，不依赖 NSRunningApplication。
struct RunningTarget: Equatable {
    let kind: TargetAppKind
    let pid: Int32
    let isFrontmost: Bool
}

/// 多目标选择结果：明确命中唯一进程、没有运行任何支持的应用，或目标应用存在多个未激活实例。
enum TargetSelectionResult: Equatable {
    case selected(RunningTarget)
    case noneRunning
    case ambiguous(TargetAppKind)
}

/// 依据前台状态、最近使用时间和默认回退顺序（Codex → Antigravity）选择唯一目标进程。
enum TargetSelectionPolicy {
    /// 优先当前前台目标；否则选最近激活过的运行中目标；若无时间记录则优先 Codex，再回退 Antigravity。
    static func select(running: [RunningTarget], lastUsed: [TargetAppKind: Double]) -> TargetSelectionResult {
        guard !running.isEmpty else { return .noneRunning }
        if let frontmost = running.first(where: { $0.isFrontmost }) {
            return .selected(frontmost)
        }
        let runningKinds = TargetAppKind.allCases.filter { kind in running.contains { $0.kind == kind } }
        let chosenKind: TargetAppKind
        let timedKinds = runningKinds.compactMap { kind -> (TargetAppKind, Double)? in
            guard let timestamp = lastUsed[kind] else { return nil }
            return (kind, timestamp)
        }
        if let latest = timedKinds.max(by: { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
            // 时间戳完全一致时保持 TargetAppKind.allCases 的默认优先级（Codex 优先）。
            let leftIndex = TargetAppKind.allCases.firstIndex(of: lhs.0) ?? Int.max
            let rightIndex = TargetAppKind.allCases.firstIndex(of: rhs.0) ?? Int.max
            return leftIndex > rightIndex
        }) {
            chosenKind = latest.0
        } else {
            chosenKind = runningKinds[0]
        }
        let instances = running.filter { $0.kind == chosenKind }
        guard instances.count == 1 else { return .ambiguous(chosenKind) }
        return .selected(instances[0])
    }

    /// 将最近激活时间编码为命令行参数，仅包含 bundle identifier 与时间戳，不含任何用户内容。
    static func encode(lastUsed: [TargetAppKind: Double]) -> String {
        TargetAppKind.allCases.compactMap { kind in
            guard let timestamp = lastUsed[kind], timestamp.isFinite else { return nil }
            return "\(kind.rawValue)=\(timestamp)"
        }.joined(separator: ",")
    }

    /// 解析命令行传入的最近激活时间；忽略非法项，避免参数损坏影响默认回退。
    static func decode(_ raw: String) -> [TargetAppKind: Double] {
        var result: [TargetAppKind: Double] = [:]
        for entry in raw.split(separator: ",") {
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2,
                  let kind = TargetAppKind(rawValue: String(parts[0])),
                  let timestamp = Double(parts[1]), timestamp.isFinite else { continue }
            result[kind] = timestamp
        }
        return result
    }
}

/// 输入框的最小结构信息；策略测试不读取或操作真实 App。
struct ComposerCandidate {
    /// AX 角色、可访问提示，以及完成时是否已聚焦。
    let role: String
    let hint: String
    let focused: Bool
    /// 只有可设置文字选区的输入框才能安全保留草稿。
    let writableRange: Bool
}

/// 从可访问提示或用户明确聚焦的输入框选择唯一目标，绝不按屏幕坐标猜测。
enum ComposerPolicy {
    /// 快捷启动允许使用用户预先聚焦的 textarea；普通 MCP 入口仍要求聊天提示匹配。
    static func select(_ candidates: [ComposerCandidate], allowFocused: Bool, target: TargetAppKind = .codex) -> Int? {
        let textAreas = candidates.indices.filter { candidates[$0].role == "AXTextArea" }
        let excluded = ["terminal", "code editor", "search", "终端", "搜索"]
        let focusedWritable = textAreas.filter { candidates[$0].focused && candidates[$0].writableRange }
        if allowFocused && focusedWritable.count == 1 {
            let hint = candidates[focusedWritable[0]].hint.lowercased()
            if !excluded.contains(where: { hint.contains($0) }) { return focusedWritable[0] }
        }
        // Antigravity 的富文本聊天框可能不暴露可写 AXSelectedTextRange，仅在快捷启动且唯一聚焦时放宽。
        if allowFocused && target == .antigravity {
            let focusedAny = textAreas.filter { candidates[$0].focused }
            if focusedAny.count == 1 {
                let hint = candidates[focusedAny[0]].hint.lowercased()
                if !excluded.contains(where: { hint.contains($0) }) { return focusedAny[0] }
            }
        }
        var keywords = ["codex", "composer", "prompt-input", "message", "ask", "消息", "一起工作"]
        if target == .antigravity {
            keywords.append(contentsOf: ["antigravity", "chat", "prompt", "提问", "对话"])
        }
        let matches = textAreas.filter { index in
            let hint = candidates[index].hint.lowercased()
            return !excluded.contains(where: { hint.contains($0) }) && keywords.contains { hint.contains($0) }
        }
        let focusedMatches = matches.filter { candidates[$0].focused }
        if focusedMatches.count == 1 { return focusedMatches[0] }
        return matches.count == 1 ? matches[0] : nil
    }
}

/// 粘贴前验证草稿、折叠选区和实际 PNG 内容；剪贴板管理器重写同图不应误报。
enum PastePolicy {
    static func rejection(original: String, current: String, selection: NSRange, expectedPNG: Data, clipboardPNG: Data?) -> String? {
        if original != current { return "草稿在准备粘贴时发生变化，未执行粘贴。" }
        if selection.length != 0 || selection.location < 0 || selection.location > current.utf16.count {
            return "输入框仍有文字选区或光标位置无效，未执行粘贴。"
        }
        if clipboardPNG != expectedPNG { return "剪贴板中的图片已变化，未执行粘贴。标注图仍保存在本地。" }
        return nil
    }
}

/// 仅标记输入框尚未出现在 AX 树中的可重试失败，不包含权限或粘贴错误。
struct ComposerNotFound: LocalizedError {
    /// 最后一次扫描得到的诊断信息，不包含聊天内容。
    let message: String
    var errorDescription: String? { message }
}

/// 等待客户端控件树短暂恢复；只重试查找，成功后只回调一次。
enum ComposerLookup {
    /// 先准备控件树一次，再每隔 0.5 秒最多重试六次，覆盖 Chromium 两秒防抖；调度器可用于无桌面测试。
    static func resolve<T>(prepare: () -> Void = {},
                           lookup: @escaping () throws -> T,
                           schedule: @escaping (@escaping () -> Void) -> Void = { work in
                               DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
                           },
                           completion: @escaping (Result<T, Error>) -> Void) {
        /// 每次重新读取当前窗口，耗尽次数或遇到非查找错误即结束。
        func attempt(_ remainingRetries: Int) {
            do {
                completion(.success(try lookup()))
            } catch is ComposerNotFound where remainingRetries > 0 {
                schedule { attempt(remainingRetries - 1) }
            } catch {
                completion(.failure(error))
            }
        }
        prepare()
        attempt(6)
    }
}
