import Foundation

public enum FinderFolderTuning {
    public static let axTimeout: Float = 0.1               // 5.0 进程级 AX 上限
    public static let probeBudget = 0.150                  // 5.1 回调内总预算
    public static let maxChildren = 32                     // 5.2 W 的直接子元素
    public static let maxGrandchildren = 16                // 5.2 外层 sheet 的子元素
    public static let identifierOnlyFromMajor: Int? = nil  // 5.2 校准后收紧(如 26)
    public static let coalesceWindow = 1.5                 // 5.3
    public static let watchdog = 20.0                      // 5.3
    public static let permissionWait = 1.0                 // 5.4-1
    public static let osascriptTimeout = 10.0              // 5.4-2
    public static let osascriptKillGrace = 0.2             // 5.4-2 超时 terminate 后、SIGKILL 前的宽限
    public static let recheckInterval = 0.030              // 5.4-3
    public static let recheckMax = 1.0                     // 5.4-3
    public static let sameDialogWindow = 30.0              // 5.0 同一性退化判定
    public static let modifierWaitMax = 0.5                // 5.4-5.1
    public static let pollInterval = 0.025                 // 5.4 各轮询
    public static let goToWaitMax = 1.0                    // 5.4-5.4
    public static let focusWaitMax = 0.5                   // 5.4-5.6
    public static let focusAfterSetMax = 0.2               // 5.4-5.6
    public static let focusSettle = 0.05                   // 5.4-5.6
    public static let writeReadbackMax = 0.3               // 5.4-6
    public static let suggestionWaitMax = 0.3              // 5.4-7
    public static let preReturnDelay = 0.1                 // 5.4-7
    public static let closeWaitMax = 0.8                   // 5.4-9
    public static let pasteConfirmMax = 0.5                // 5.5-5
    public static let pasteLateMax = 2.0                   // 5.5-5
    public static let keyDownUpGap = 0.0                   // §10 校准常量
    public static let goToSearchDepth = 4                  // 小窗子树搜索深度
    public static let goToSearchNodes = 60                 // 小窗子树搜索节点上限
    public static let parentHops = 3                       // 5.4-5.4 AXParent 向上层数
    public static let dumpDepth = 6                        // 7.1
    public static let dumpNodes = 300                      // 7.1
    public static let dumpBudget = 0.5                     // 7.1
    public static let dumpValueChars = 120                 // 7.1
    public static let dumpTitleChars = 40                  // 7.1
    public static let frameMatchTolerance = 1.0            // 5.8 AX 窗口 ↔ 系统窗口列表的位置大小
    public static let groupBoundsTolerance = 4.0           // 5.8 脚本 bounds ↔ 窗口位置大小(±4 pt)
    public static let tabReadBudget = 0.150                // 5.8 辅助功能读标签栏总预算
    public static let finderSnapshotDelay = 0.3            // 5.8 记住的 Finder 状态:去抖延迟
}
