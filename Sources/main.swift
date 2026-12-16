import AppKit

@main
enum TiziEntryPoint {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let controller = Controller()
        controller.start()
        application.run()
    }
}
