import Cocoa
import ApplicationServices

struct Problem: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}
func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(element,key as CFString,&result)
    return result
}
func elements(_ root: AXUIElement) -> [AXUIElement] {
    [root] + (value(root,"AXChildren") as? [AXUIElement] ?? []).flatMap(elements)
}
func label(_ item: AXUIElement) -> String {
    for key in ["AXTitle","AXDescription","AXValue"] {
        if let s = value(item,key) as? String, !s.isEmpty { return s }
    }
    return ""
}
func press(_ item: AXUIElement) throws {
    guard AXUIElementPerformAction(item,kAXPressAction as CFString) == .success else { throw Problem("极速版按钮不可用") }
    Thread.sleep(forTimeInterval:0.4)
}
func scan() throws -> Any {
    guard let p = NSRunningApplication.runningApplications(withBundleIdentifier:"com.nfsqapp.clients.apex").first else { throw Problem("请先打开极速版") }
    let app = AXUIElementCreateApplication(p.processIdentifier)
    AXUIElementSetAttributeValue(app,"AXManualAccessibility" as CFString,kCFBooleanTrue)
    func rows() throws -> [AXUIElement] {
        guard let w = (value(app,"AXWindows") as? [AXUIElement])?.first else { throw Problem("请打开极速版主窗口，并允许辅助功能访问") }
        return elements(w)
    }
    func current(_ rows: [AXUIElement]) -> (AXUIElement,String)? {
        for item in rows {
            let parts = label(item).components(separatedBy:"\n")
            if let i = parts.firstIndex(of:"当前节点"), i+1 < parts.count { return (item,parts[i+1]) }
        }
        return nil
    }
    let args = Array(CommandLine.arguments.dropFirst())
    let home = current(try rows())
    if args.first == "current" { guard let home else {throw Problem("无法回读首页节点")}; return home.1 }
    if let home { try press(home.0) }
    var seen: [String] = []
    var previous = ""
    for _ in 0..<45 {
        let cards = try rows().filter { (value($0,"AXRole") as? String) == "AXButton" && label($0).range(of:"[A-Z]{2,4}[0-9]{2,3}(?:$|\\n)",options:.regularExpression) != nil }
        guard let first = cards.first, previous != label(first) else {break}
        previous = label(first)
        AXUIElementPerformAction(first,"AXScrollToVisible" as CFString)
        Thread.sleep(forTimeInterval:0.25)
    }
    previous = ""
    for _ in 0..<45 {
        let nodes = try rows().filter { (value($0,"AXRole") as? String) == "AXButton" && label($0).range(of:"[A-Z]{2,4}[0-9]{2,3}(?:$|\\n)",options:.regularExpression) != nil }
        func name(_ node: AXUIElement) -> String {
            let line = label(node).components(separatedBy:"\n")[0]
            return line.trimmingCharacters(in:CharacterSet(charactersIn:Unicode.Scalar(0x1f1e6)!...Unicode.Scalar(0x1f1ff)!).union(.whitespaces))
        }
        for n in nodes {
            let key = name(n)
            if !seen.contains(key) {seen.append(key)}
            if args.first == "select" && (key == args.last) {
                try press(n)
                for _ in 0..<15 {
                    if current(try rows())?.1 == key {return key}
                    Thread.sleep(forTimeInterval:0.15)
                }
                throw Problem("选中后回读失败")
            }
        }
        if args == ["select","自动选择"], let auto = try rows().first(where:{label($0).hasPrefix("自动选择\nURLTest")}) {try press(auto);return "自动选择"}
        guard let last = nodes.last, name(last) != previous else {break}
        previous = name(last)
        AXUIElementPerformAction(last,"AXScrollToVisible" as CFString)
        Thread.sleep(forTimeInterval:0.35)
    }
    if args.first == "list" && !seen.isEmpty {return seen}
    throw Problem("极速版页面没有找到指定节点")
}
do {print(String(data:try JSONSerialization.data(withJSONObject:scan(),options:.fragmentsAllowed),encoding:.utf8)!)}
catch { FileHandle.standardError.write(Data(error.localizedDescription.utf8));exit(1) }
