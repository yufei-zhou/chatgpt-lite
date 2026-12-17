import AppKit

if CommandLine.arguments.contains("--eval") {
    Task { @MainActor in
        await EvalRunner.run(CommandLine.arguments)
        exit(0)
    }
    dispatchMain()
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    // NSApplication holds its delegate weakly; keep ours (and the hotkey it owns) alive for the whole run.
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
