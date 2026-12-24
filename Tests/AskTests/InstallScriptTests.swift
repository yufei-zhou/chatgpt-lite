import XCTest

/// install.sh, Tools/install-app.sh and release.sh, run with every outside command replaced by a stand-in.
///
/// Each script runs in /bin/bash with a PATH that holds one folder only. In it are stand-ins for everything that
/// would reach outside (the network, the signature check, the running app, launching) and plain passes to the few
/// file tools the scripts need, some of which can be told to fail at a given call. HOME, TMPDIR and the folder
/// installed into are all inside one temporary folder, and the "apps" are folders with an Info.plist and a text
/// file. Nothing is downloaded, nothing real is signed, quit, launched, installed or published.
final class InstallScriptTests: XCTestCase {
    private let fm = FileManager.default
    private let app = "ChatGPT Lite"
    private var root: URL!
    private var bin: URL { root.appendingPathComponent("bin") }
    private var apps: URL { root.appendingPathComponent("Applications") }
    private var state: URL { root.appendingPathComponent("state") }
    private var log: URL { root.appendingPathComponent("calls.log") }
    private var zip: URL { root.appendingPathComponent("download.zip") }
    private var target: URL { apps.appendingPathComponent("\(app).app") }
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("script-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        for d in [bin, apps, state, root.appendingPathComponent("home"), root.appendingPathComponent("tmp")] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        fm.createFile(atPath: log.path, contents: nil)

        // The file tools the scripts may use as they are.
        for (tool, path) in [("mkdir", "/bin/mkdir"), ("mktemp", "/usr/bin/mktemp"), ("seq", "/usr/bin/seq"),
                             ("plutil", "/usr/bin/plutil"), ("basename", "/usr/bin/basename"), ("dirname", "/usr/bin/dirname"),
                             ("tar", "/usr/bin/tar"), ("grep", "/usr/bin/grep"), ("tail", "/usr/bin/tail"),
                             ("ps", "/bin/ps"), ("rmdir", "/bin/rmdir")] {
            try fm.createSymbolicLink(at: bin.appendingPathComponent(tool), withDestinationURL: URL(fileURLWithPath: path))
        }
        let count = #"n=$(( $(/bin/cat "$STANDIN_STATE/count.$tool" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STANDIN_STATE/count.$tool""#
        try standIn("sw_vers", #"echo "${FAKE_OS:-26.1}""#)
        try standIn("sleep", "exit 0")
        try standIn("xattr", "exit 0")
        try standIn("rm", #"exec /bin/rm "$@""#)
        try standIn("curl", #"""
            out=""; prev=""
            for a in "$@"; do if [ "$prev" = "-o" ]; then out="$a"; fi; prev="$a"; done
            case "$*" in
              *releases/latest*) printf '%s' "https://github.com/stand/in/releases/tag/v$FAKE_LATEST" ;;
              *releases/download*)
                if [ -e "$STANDIN_STATE/hold" ] && /bin/mkdir "$STANDIN_STATE/held" 2>/dev/null; then
                  while [ -e "$STANDIN_STATE/hold" ]; do /bin/sleep 0.05; done
                fi
                if [ "${FAKE_DOWNLOAD:-ok}" = fail ]; then exit 22; fi; /bin/cp "$FAKE_ZIP" "$out" ;;
              *) exit 2 ;;
            esac
            """#)
        // A bundle holding a file named BAD-SIGNATURE does not pass; nor does the call numbered FAIL_CODESIGN_AT.
        try standIn("codesign", #"""
            tool=codesign; \#(count)
            app="${@: -1}"
            if [ -e "$app/Contents/BAD-SIGNATURE" ]; then exit 3; fi
            case ",${FAIL_CODESIGN_AT:-0}," in *",$n,"*) exit 3 ;; esac
            exit 0
            """#)
        // The "running app" is a file: there while it runs.
        try standIn("pgrep", #"if [ -e "$STANDIN_STATE/running" ]; then echo 4242; exit 0; fi; exit 1"#)
        // "refuse": the app does not answer and stays; "cancel": it answers that it stays, as the real one does
        // when its question about unsaved work is answered with Cancel.
        try standIn("osascript", #"""
            case "${FAKE_QUIT:-ok}" in
              refuse) ;;
              cancel) echo "execution error: Error: Error: User canceled. (-128)" >&2; exit 1 ;;
              *) /bin/rm -f "$STANDIN_STATE/running" ;;
            esac
            """#)
        try standIn("pkill", #"if [ -e "$STANDIN_STATE/running" ]; then /bin/rm -f "$STANDIN_STATE/running"; exit 0; fi; exit 1"#)
        try standIn("open", #": > "$STANDIN_STATE/running""#)
        // Copies and renames are real, inside the temporary folder. The calls numbered in FAIL_…_AT ("2", or "2,3")
        // fail (a copy leaves part of itself behind); TERM_… also stops the script, as closing its window would.
        try standIn("ditto", #"""
            tool=ditto; \#(count)
            fail=0; case ",${FAIL_DITTO_AT:-0}," in *",$n,"*) fail=1 ;; esac
            if [ "$fail" = 1 ] || [ "${TERM_AT_DITTO:-0}" = "$n" ]; then
              dest="${@: -1}"; /bin/mkdir -p "$dest/Contents"; echo partial > "$dest/Contents/partial"
              if [ "${TERM_AT_DITTO:-0}" = "$n" ]; then kill -TERM "$PPID"; fi
              exit 6
            fi
            exec /usr/bin/ditto "$@"
            """#)
        try standIn("mv", #"""
            tool=mv; \#(count)
            case ",${FAIL_MV_AT:-0}," in *",$n,"*) echo "mv: stand-in failure" >&2; exit 1 ;; esac
            /bin/mv "$@" || exit $?
            if [ "${TERM_AFTER_MV_AT:-0}" = "$n" ]; then kill -TERM "$PPID"; fi
            exit 0
            """#)
        // For release.sh: the repository is "offline" and "clean"; its tree is the folder FAKE_TREE.
        try standIn("git", #"""
            case "$*" in
              "status --porcelain") exit 0 ;;
              ls-remote*) exit 1 ;;
              init*) /bin/mkdir -p "${@: -1}" ;;
              archive*) /usr/bin/tar -c -f - -C "$FAKE_TREE" . ;;
              *rev-list*) echo 0 ;;
            esac
            exit 0
            """#)
        try standIn("swift", #"echo "Executed 0 tests, with 0 failures""#)
        try standIn("gh", "exit 0")
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: root)
    }

    // MARK: Pieces

    /// A stand-in command: it notes that it was called, then does `body`.
    private func standIn(_ tool: String, _ body: String) throws {
        let text = "#!/bin/bash\necho \"\(tool) $*\" >> \"$STANDIN_LOG\"\n" + body + "\n"
        let url = bin.appendingPathComponent(tool)
        try Data(text.utf8).write(to: url)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// A folder that passes for the app: its version, and a word to tell copies apart.
    private func bundle(_ url: URL, version: String, mark: String, badSignature: Bool = false) throws {
        let contents = url.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleShortVersionString": version, "CFBundleIdentifier": "test.stand-in"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try Data(mark.utf8).write(to: contents.appendingPathComponent("MacOS/\(app)"))
        if badSignature { try Data().write(to: contents.appendingPathComponent("BAD-SIGNATURE")) }
    }

    /// What a release offers for download: the app of that version, zipped the way release.sh zips it.
    private func offer(version: String, mark: String = "new", badSignature: Bool = false) throws {
        let dir = root.appendingPathComponent("offer-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("\(app).app")
        try bundle(app, version: version, mark: mark, badSignature: badSignature)
        try? fm.removeItem(at: zip)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--keepParent", app.path, zip.path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    private struct Outcome { let code: Int32; let out: String; let err: String }

    private func run(_ script: URL, _ args: [String] = [], _ extra: [String: String] = [:]) throws -> Outcome {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script.path] + args
        p.currentDirectoryURL = root
        var env = [
            "PATH": bin.path, "HOME": root.appendingPathComponent("home").path,
            "TMPDIR": root.appendingPathComponent("tmp").path + "/", "INSTALL_DIR": apps.path,
            "STANDIN_LOG": log.path, "STANDIN_STATE": state.path, "FAKE_ZIP": zip.path, "LC_ALL": "en_US.UTF-8",
        ]
        for (k, v) in extra { env[k] = v }
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        // No run may hang a test: one that is still going after a minute is stopped, and fails what follows.
        let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        return Outcome(code: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self))
    }

    private func install(latest: String, _ extra: [String: String] = [:]) throws -> Outcome {
        var env = extra
        env["FAKE_LATEST"] = latest
        return try run(Self.repo.appendingPathComponent("install.sh"), [], env)
    }

    /// Between two runs in one test: nothing installed, no calls noted, every count back to none.
    private func startOver() throws {
        try? fm.removeItem(at: target)
        for f in (try? fm.contentsOfDirectory(atPath: state.path)) ?? [] { try? fm.removeItem(at: state.appendingPathComponent(f)) }
        try Data().write(to: log)
    }

    /// The commands called, by name, in order.
    private var names: [String] { calls.map { String($0.split(separator: " ").first ?? "") } }

    private var calls: [String] {
        (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }
    private func called(_ start: String) -> Int { calls.filter { $0.hasPrefix(start) }.count }
    /// The word in the installed copy ("" when nothing is installed).
    private var installed: String {
        (try? String(contentsOf: target.appendingPathComponent("Contents/MacOS/\(app)"), encoding: .utf8)) ?? ""
    }
    private var installedVersion: String {
        guard let d = try? Data(contentsOf: target.appendingPathComponent("Contents/Info.plist")),
              let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { return "" }
        return p["CFBundleShortVersionString"] as? String ?? ""
    }
    /// Everything in the folder installed into, hidden entries too.
    private var folder: [String] { ((try? fm.contentsOfDirectory(atPath: apps.path)) ?? []).sorted() }
    private var running: Bool { fm.fileExists(atPath: state.appendingPathComponent("running").path) }
    private func setRunning() { fm.createFile(atPath: state.appendingPathComponent("running").path, contents: nil) }

    /// What holds after every run: one app or none in the folder, nothing else left behind, and the installed
    /// copy itself was never handed to `rm`.
    private func checkTidy(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(folder == ["\(app).app"] || folder.isEmpty, "left in the folder: \(folder)", file: file, line: line)
        for c in calls where c.hasPrefix("rm ") {
            XCTAssertFalse(c.hasSuffix(target.path) || c.contains(target.path + " "), "rm was given the installed copy: \(c)", file: file, line: line)
            XCTAssertTrue(c.contains("/.chatgpt-lite-update."), "rm outside the run's own folder: \(c)", file: file, line: line)
        }
    }

    // MARK: install.sh

    func testAFirstInstallation() throws {
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3")
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(installed, "new")
        XCTAssertEqual(installedVersion, "1.0.3")
        XCTAssertTrue(r.out.contains("已安装 ChatGPT Lite 1.0.3"))
        XCTAssertEqual(called("open "), 2, "started, and opened once more to show the window")
        XCTAssertEqual(called("osascript"), 0)
        checkTidy()
    }

    func testAnUpdateReplacesTheInstalledCopy() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        setRunning()
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3")
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(installed, "new")
        XCTAssertTrue(r.out.contains("已从 1.0.2 更新到 1.0.3。"))
        XCTAssertEqual(called("osascript"), 1, "the running copy is asked to quit")
        XCTAssertEqual(called("open "), 1)
        // The new copy was unpacked and checked before the running one was asked to quit, and checked again in place.
        XCTAssertEqual(names.filter { ["codesign", "osascript", "mv"].contains($0) }, ["codesign", "osascript", "mv", "mv", "codesign"])
        checkTidy()
    }

    func testTheSameVersionIsLeftAlone() throws {
        try bundle(target, version: "1.0.3", mark: "old")
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3")
        XCTAssertEqual(r.code, 0)
        XCTAssertTrue(r.out.contains("已是最新版本（1.0.3）"))
        XCTAssertEqual(installed, "old")
        XCTAssertEqual(calls.filter { $0.contains("releases/download") }.count, 0, "nothing is downloaded")
        XCTAssertEqual(called("mv "), 0)
        checkTidy()
    }

    /// The reviewed script compared the two versions as text only, so a newer local copy was replaced by the
    /// older release.
    func testANewerInstalledCopyIsNotReplacedByAnOlderRelease() throws {
        try bundle(target, version: "1.1.0", mark: "old")
        setRunning()
        try offer(version: "1.0.2")
        let r = try install(latest: "1.0.2")
        XCTAssertEqual(r.code, 0)
        XCTAssertEqual(installed, "old")
        XCTAssertEqual(installedVersion, "1.1.0")
        XCTAssertTrue(r.out.contains("已安装的 ChatGPT Lite 1.1.0 比最新发布的 1.0.2 新，没有改动。"), r.out)
        XCTAssertEqual(calls.filter { $0.contains("releases/download") }.count, 0)
        XCTAssertEqual(called("osascript"), 0, "the running copy is not disturbed")
        XCTAssertTrue(running)
        checkTidy()
    }

    func testGoingBackToAnOlderReleaseHasToBeAskedFor() throws {
        try bundle(target, version: "1.1.0", mark: "old")
        try offer(version: "1.0.2")
        let r = try install(latest: "1.0.2", ["ALLOW_DOWNGRADE": "1"])
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(installed, "new")
        XCTAssertEqual(installedVersion, "1.0.2")
        checkTidy()
    }

    func testVersionsAreComparedAsNumbers() throws {
        // installed, latest, replaced?
        let rows: [(String, String, Bool)] = [
            ("1.9.0", "1.10.0", true), ("1.10.0", "1.9.0", false), ("1.0.3", "1.0.4", true), ("2.0.0", "1.99.99", false),
            ("1.0", "1.0.0", false), ("1.0.08", "1.0.9", true), ("1.0.9", "1.0.10", true), ("0.9.9", "1.0.0", true),
        ]
        for (have, latest, replaced) in rows {
            try startOver()
            try bundle(target, version: have, mark: "old")
            try offer(version: latest)
            let r = try install(latest: latest)
            XCTAssertEqual(r.code, 0, "\(have) → \(latest): \(r.err)")
            XCTAssertEqual(installed, replaced ? "new" : "old", "\(have) → \(latest)")
            checkTidy()
        }
    }

    func testADownloadWithTheWrongSignatureChangesNothing() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        setRunning()
        try offer(version: "1.0.3", badSignature: true)
        let r = try install(latest: "1.0.3")
        XCTAssertEqual(r.code, 1)
        XCTAssertTrue(r.err.contains("签名校验失败，已取消安装。"))
        XCTAssertEqual(installed, "old")
        XCTAssertEqual(called("osascript"), 0, "the running copy is not even asked to quit")
        XCTAssertTrue(running)
        XCTAssertEqual(called("mv "), 0)
        checkTidy()
    }

    func testADownloadThatIsNotTheAnnouncedVersionChangesNothing() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        try offer(version: "1.0.1")
        let r = try install(latest: "1.0.3")
        XCTAssertEqual(r.code, 1)
        XCTAssertTrue(r.err.contains("下载到的版本（1.0.1）不是 1.0.3"), r.err)
        XCTAssertEqual(installed, "old")
        checkTidy()
    }

    func testAFailedDownloadChangesNothing() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3", ["FAKE_DOWNLOAD": "fail"])
        XCTAssertNotEqual(r.code, 0)
        XCTAssertEqual(installed, "old")
        XCTAssertEqual(called("mv "), 0)
        checkTidy()
    }

    /// The reviewed script removed the installed copy first and copied after: a copy that failed left no app.
    func testACopyThatFailsHalfWayLeavesTheInstalledCopy() throws {
        for how in ["FAIL_DITTO_AT", "TERM_AT_DITTO"] {
            try startOver()
            try bundle(target, version: "1.0.2", mark: "old")
            setRunning()
            try offer(version: "1.0.3")
            let r = try install(latest: "1.0.3", [how: "1"])
            XCTAssertNotEqual(r.code, 0, how)
            XCTAssertEqual(installed, "old", how)
            XCTAssertEqual(installedVersion, "1.0.2", how)
            XCTAssertTrue(running, "\(how): the running copy was never asked to quit")
            XCTAssertEqual(called("osascript"), 0, how)
            checkTidy()
        }
    }

    func testAFailedSwapPutsTheInstalledCopyBack() throws {
        // The first rename moves the installed copy aside; the second puts the new one in its place.
        for (fault, moved) in [("FAIL_MV_AT", "1"), ("FAIL_MV_AT", "2"), ("TERM_AFTER_MV_AT", "1"), ("TERM_AFTER_MV_AT", "2")] {
            try startOver()
            try bundle(target, version: "1.0.2", mark: "old")
            setRunning()
            try offer(version: "1.0.3")
            let r = try install(latest: "1.0.3", [fault: moved])
            let what = "\(fault)=\(moved)"
            XCTAssertNotEqual(r.code, 0, what)
            XCTAssertEqual(installed, "old", what)
            XCTAssertEqual(installedVersion, "1.0.2", what)
            if !(fault == "FAIL_MV_AT" && moved == "1") {
                XCTAssertTrue(r.err.contains("更新没有完成，原来的版本已放回。"), "\(what): \(r.err)")
            }
            XCTAssertTrue(running, "\(what): it was running before, so it is started again")
            XCTAssertEqual(calls.last { $0.hasPrefix("open ") }, "open \(target.path)", what)
            checkTidy()
        }
    }

    /// Whatever single step fails or is cut off, the folder ends with an app in it: the new one and success, or the
    /// earlier one and an error. (The reviewed script, failing at its last copy, ended with neither.)
    func testNoSingleFailureLeavesTheFolderWithoutAnApp() throws {
        var faults: [(String, String)] = []
        for n in 1...3 { faults += [("FAIL_DITTO_AT", "\(n)"), ("TERM_AT_DITTO", "\(n)"), ("FAIL_CODESIGN_AT", "\(n)")] }
        for n in 1...4 { faults += [("FAIL_MV_AT", "\(n)"), ("TERM_AFTER_MV_AT", "\(n)")] }
        for (fault, n) in faults {
            try startOver()
            try bundle(target, version: "1.0.2", mark: "old")
            try offer(version: "1.0.3")
            let r = try install(latest: "1.0.3", [fault: n])
            let what = "\(fault)=\(n)"
            if r.code == 0 {
                XCTAssertEqual(installed, "new", what)
                XCTAssertEqual(installedVersion, "1.0.3", what)
            } else {
                XCTAssertEqual(installed, "old", "\(what): exit \(r.code), \(r.err)")
                XCTAssertEqual(installedVersion, "1.0.2", what)
            }
            XCTAssertEqual(folder, ["\(app).app"], what)
        }
    }

    /// The swap fails and so does putting the earlier copy back: the copy is kept where it was set aside, the
    /// message says where, and the next run puts it back before doing anything else.
    func testAnEarlierCopyThatCannotBePutBackIsKeptAndComesBackNextTime() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3", ["FAIL_MV_AT": "2,3"])
        XCTAssertNotEqual(r.code, 0)
        XCTAssertEqual(installed, "", "nothing is in place for the moment")
        let kept = folder.filter { $0.hasPrefix(".chatgpt-lite-update.") }
        XCTAssertEqual(kept.count, 1, "the folder with the earlier copy is not removed")
        let previous = apps.appendingPathComponent(kept.first ?? "?").appendingPathComponent("previous.app")
        XCTAssertTrue(r.err.contains("更新没有完成。原来的版本在：\(previous.path)"), r.err)
        XCTAssertEqual(try String(contentsOf: previous.appendingPathComponent("Contents/MacOS/\(app)"), encoding: .utf8), "old")

        // Next time, with the same release still the latest: the earlier copy is back first, then updated.
        try fm.removeItem(at: state.appendingPathComponent("count.mv"))
        let latest = try install(latest: "1.0.2")
        XCTAssertEqual(latest.code, 0, latest.err)
        XCTAssertEqual(installed, "old")
        XCTAssertTrue(latest.out.contains("已是最新版本（1.0.2）"))
        XCTAssertEqual(folder, ["\(app).app"])
    }

    func testANewCopyThatFailsItsCheckInPlaceIsTakenOutAgain() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3", ["FAIL_CODESIGN_AT": "2"])
        XCTAssertEqual(r.code, 1)
        XCTAssertTrue(r.err.contains("安装后的校验没有通过。"))
        XCTAssertTrue(r.err.contains("更新没有完成，原来的版本已放回。"))
        XCTAssertEqual(installed, "old")
        XCTAssertFalse(running, "it was not running before, so it is not started")
        checkTidy()

        // A first installation that fails the same check leaves no app at all.
        try startOver()
        let first = try install(latest: "1.0.3", ["FAIL_CODESIGN_AT": "2"])
        XCTAssertEqual(first.code, 1)
        XCTAssertEqual(folder, [])
        checkTidy()
    }

    func testARunningCopyThatDoesNotQuitIsLeftRunning() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        setRunning()
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3", ["FAKE_QUIT": "refuse"])
        XCTAssertEqual(r.code, 1)
        XCTAssertTrue(r.err.contains("ChatGPT Lite 没有退出，请稍后再试。"))
        XCTAssertEqual(installed, "old")
        XCTAssertEqual(called("mv "), 0)
        XCTAssertEqual(called("open "), 0, "it is still running: not opened again")
        checkTidy()
    }

    /// An update cut off for good between the two renames (no handler could run): the next run finds the copy that
    /// was moved aside and puts it back first.
    func testACopyLeftAsideByAKilledUpdateComesBack() throws {
        let left = apps.appendingPathComponent(".chatgpt-lite-update.Ab12Cd")
        try bundle(left.appendingPathComponent("previous.app"), version: "1.0.3", mark: "old")
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3")
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(installed, "old")
        XCTAssertTrue(r.out.contains("已是最新版本（1.0.3）"))
        XCTAssertEqual(folder, ["\(app).app"])

        // Killed after the second rename instead: the new copy is in place and passes, so it stays.
        try bundle(left.appendingPathComponent("previous.app"), version: "1.0.2", mark: "older")
        let again = try install(latest: "1.0.3")
        XCTAssertEqual(again.code, 0)
        XCTAssertEqual(installed, "old")
        XCTAssertEqual(folder, ["\(app).app"])

        // …and one in place that does not pass gives way to the copy set aside.
        try bundle(left.appendingPathComponent("previous.app"), version: "1.0.3", mark: "good")
        try Data().write(to: target.appendingPathComponent("Contents/BAD-SIGNATURE"))
        let third = try install(latest: "1.0.3")
        XCTAssertEqual(third.code, 0, third.err)
        XCTAssertEqual(installed, "good")
        XCTAssertEqual(folder, ["\(app).app"])
    }

    func testAnOlderMacIsRefusedBeforeAnything() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        let r = try install(latest: "1.0.3", ["FAKE_OS": "15.6"])
        XCTAssertEqual(r.code, 1)
        XCTAssertEqual(called("curl"), 0)
        XCTAssertEqual(installed, "old")
    }

    // MARK: Tools/install-app.sh (build.sh --install)

    private func place(_ extra: [String: String] = [:]) throws -> Outcome {
        let built = root.appendingPathComponent("build/\(app).app")
        try? fm.removeItem(at: built)
        try bundle(built, version: "1.0.3", mark: "new")
        return try run(Self.repo.appendingPathComponent("Tools/install-app.sh"), [built.path, apps.path], extra)
    }

    func testABuiltAppReplacesTheInstalledOne() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        setRunning()
        let r = try place()
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(installed, "new")
        XCTAssertFalse(running, "the copy that was replaced is stopped")
        // Until the seventh review the running copy was stopped outright here (pkill), which this line pinned. It is
        // now asked to quit, as the download script asks it (testTheDeveloperInstallAsksTheRunningCopyToQuit); the
        // order of the steps is what it was.
        XCTAssertEqual(names.filter { ["ditto", "codesign", "pkill", "osascript", "mv", "rm"].contains($0) },
                       ["ditto", "codesign", "osascript", "mv", "mv", "codesign", "rm"], "copied and checked first, quit and swapped after")
        checkTidy()

        try startOver()
        let first = try place()
        XCTAssertEqual(first.code, 0, first.err)
        XCTAssertEqual(installed, "new")
        checkTidy()
    }

    func testABuiltAppThatCannotBeCopiedOrCheckedLeavesTheInstalledOne() throws {
        for fault in ["FAIL_DITTO_AT", "TERM_AT_DITTO", "FAIL_CODESIGN_AT"] {
            try startOver()
            try bundle(target, version: "1.0.2", mark: "old")
            setRunning()
            let r = try place([fault: "1"])
            XCTAssertNotEqual(r.code, 0, fault)
            XCTAssertEqual(installed, "old", fault)
            XCTAssertTrue(running, "\(fault): the installed copy keeps running")
            XCTAssertEqual(called("pkill"), 0, fault)
            XCTAssertEqual(called("osascript"), 0, "\(fault): and is not asked to quit")
            checkTidy()
        }
    }

    func testABuiltAppThatCannotTakeItsPlaceGivesItBack() throws {
        for (fault, n) in [("FAIL_MV_AT", "1"), ("FAIL_MV_AT", "2"), ("TERM_AFTER_MV_AT", "1"), ("TERM_AFTER_MV_AT", "2"), ("FAIL_CODESIGN_AT", "2")] {
            try startOver()
            try bundle(target, version: "1.0.2", mark: "old")
            let r = try place([fault: n])
            XCTAssertNotEqual(r.code, 0, "\(fault)=\(n)")
            XCTAssertEqual(installed, "old", "\(fault)=\(n)")
            XCTAssertEqual(installedVersion, "1.0.2", "\(fault)=\(n)")
            checkTidy()
        }
    }

    // MARK: release.sh (kept out of the published tree, so skipped there)

    func testAReleaseIsPutTogetherInAFolderOfItsOwn() throws {
        let script = Self.repo.appendingPathComponent("release.sh")
        try XCTSkipUnless(fm.fileExists(atPath: script.path), "release.sh is not part of this tree")
        // The script works from its own folder; a copy of it runs in the temporary one.
        let copy = root.appendingPathComponent("release.sh")
        try fm.copyItem(at: script, to: copy)
        // The tree the stand-in git "archives": an Info.plist and a build.sh that makes a folder for an app.
        let tree = root.appendingPathComponent("tree")
        try fm.createDirectory(at: tree.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "0.0.0", "CFBundleVersion": "0"], format: .xml, options: 0)
            .write(to: tree.appendingPathComponent("Resources/Info.plist"))
        let build = tree.appendingPathComponent("build.sh")
        try Data("#!/bin/bash\nmkdir -p \"build/ChatGPT Lite.app/Contents\"\necho built\n".utf8).write(to: build)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: build.path)

        // A folder that an earlier run, or anything else, left where the reviewed script would have cleared it.
        let work = root.appendingPathComponent("work")
        let mine = work.appendingPathComponent("chatgpt-lite")
        try fm.createDirectory(at: mine, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: mine.appendingPathComponent("notes.txt"))

        var made: [String] = []
        for _ in 0..<2 {
            let r = try run(copy, ["9.9.9", "notes"], ["WORK_DIR": work.path, "DRY_RUN": "1", "FAKE_TREE": tree.path])
            XCTAssertEqual(r.code, 0, r.err + r.out)
            let ready = r.out.split(separator: "\n").last { $0.hasPrefix("ready: ") }.map { String($0.dropFirst(7)) } ?? ""
            XCTAssertTrue(ready.hasPrefix(work.path + "/chatgpt-lite."), "made inside WORK_DIR under a name of its own: \(ready)")
            XCTAssertTrue(fm.fileExists(atPath: ready + "/Resources/Info.plist"))
            made.append(ready)
        }
        XCTAssertNotEqual(made[0], made[1], "each run has its own folder")
        XCTAssertEqual(try String(contentsOf: mine.appendingPathComponent("notes.txt"), encoding: .utf8), "keep me")
        XCTAssertEqual(called("rm "), 0, "nothing is removed")
        XCTAssertEqual(called("gh "), 0, "a dry run publishes nothing")
        XCTAssertEqual(calls.filter { $0.hasPrefix("git ") && $0.contains(" push ") }.count, 0)

        // Without WORK_DIR the folder is made in the temporary folder.
        let r = try run(copy, ["9.9.9"], ["DRY_RUN": "1", "FAKE_TREE": tree.path])
        XCTAssertEqual(r.code, 0, r.err + r.out)
        XCTAssertTrue(r.out.contains("ready: \(root.path)/tmp/chatgpt-lite."), r.out)
    }
}

// MARK: - D10: a copy that only looks up to date, what a cut-off run set aside, and whose folder is whose

extension InstallScriptTests {
    private var prefix: String { ".chatgpt-lite-update." }
    private var download: URL { Self.repo.appendingPathComponent("install.sh") }
    private var developer: URL { Self.repo.appendingPathComponent("Tools/install-app.sh") }

    /// Who a folder left beside the installed copy says it belongs to.
    private enum Owner {
        /// No mark: made by an earlier version of the scripts, or by something else.
        case none
        /// A run that is over.
        case dead
        /// A run that is over, whose process id now belongs to another process.
        case reused
        /// A run that is still going (this test's own process stands in for it).
        case live
    }

    /// When a process started, in the words the scripts use.
    private func startOf(_ pid: Int32) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-p", "\(pid)", "-o", "lstart="]
        p.environment = ["LC_ALL": "C", "TZ": "UTC"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A folder with the scripts' prefix beside the installed copy.
    @discardableResult
    private func leftover(_ name: String, _ owner: Owner, previous: (version: String, mark: String, bad: Bool)? = nil,
                          files: [String] = []) throws -> URL {
        let d = apps.appendingPathComponent(prefix + name)
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        let me = ProcessInfo.processInfo.processIdentifier
        switch owner {
        case .none: break
        case .live: try Data("\(me)\n\(try startOf(me))\n".utf8).write(to: d.appendingPathComponent("owner"))
        case .reused: try Data("\(me)\nThu Jan 1 00:00:00 1970\n".utf8).write(to: d.appendingPathComponent("owner"))
        case .dead:
            let gone = Process()
            gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try gone.run()
            gone.waitUntilExit()
            try Data("\(gone.processIdentifier)\nThu Jan 1 00:00:00 1970\n".utf8).write(to: d.appendingPathComponent("owner"))
        }
        if let previous { try bundle(d.appendingPathComponent("previous.app"), version: previous.version, mark: previous.mark, badSignature: previous.bad) }
        for f in files {
            let url = d.appendingPathComponent(f)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("keep me".utf8).write(to: url)
        }
        return d
    }

    private func inside(_ d: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).sorted() }
    private func word(_ app: URL) -> String {
        (try? String(contentsOf: app.appendingPathComponent("Contents/MacOS/\(self.app)"), encoding: .utf8)) ?? ""
    }
    /// Between two runs in one test: the folder installed into is empty again as well.
    private func clear() throws {
        try startOver()
        for f in folder { try fm.removeItem(at: apps.appendingPathComponent(f)) }
        try? fm.removeItem(at: root.appendingPathComponent("build"))
    }
    /// One run of either script. The developer one puts a build marked "new" in place; the other a release.
    private func go(_ script: String, latest: String = "1.2.0", _ extra: [String: String] = [:]) throws -> Outcome {
        if script == "developer" { return try place(extra) }
        if !fm.fileExists(atPath: zip.path) { try offer(version: latest) }
        return try install(latest: latest, extra)
    }
    /// No `rm` was given anything outside the folders that carry the prefix, nor the installed copy.
    private func checkRemovals(file: StaticString = #filePath, line: UInt = #line) {
        for c in calls where c.hasPrefix("rm ") {
            XCTAssertFalse(c.hasSuffix(target.path) || c.contains(target.path + " "), "rm was given the installed copy: \(c)", file: file, line: line)
            XCTAssertTrue(c.contains("/" + prefix), "rm outside a run's folder: \(c)", file: file, line: line)
        }
    }

    // MARK: (a) the same version, not usable

    /// The reviewed script compared the numbers only: a copy with the latest version's number that does not pass
    /// its check was called up to date, and nothing was checked.
    func testACopyOfTheLatestVersionThatFailsItsCheckIsInstalledAgain() throws {
        try bundle(target, version: "1.2.0", mark: "damaged", badSignature: true)
        setRunning()
        try offer(version: "1.2.0")
        let r = try install(latest: "1.2.0")
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertFalse(r.out.contains("已是最新版本"), r.out)
        XCTAssertTrue(r.out.contains("已安装的 ChatGPT Lite 1.2.0 没有通过签名校验"), r.out)
        XCTAssertTrue(r.out.contains("已重新安装 ChatGPT Lite 1.2.0。"), r.out)
        XCTAssertEqual(installed, "new")
        XCTAssertEqual(installedVersion, "1.2.0")
        XCTAssertFalse(fm.fileExists(atPath: target.appendingPathComponent("Contents/BAD-SIGNATURE").path))
        XCTAssertEqual(called("codesign"), 3, "the installed copy, the download, the new copy in place")
        XCTAssertEqual(called("osascript"), 1, "the copy being replaced is asked to quit")
        XCTAssertTrue(running, "and the new one is started")
        checkTidy()
    }

    func testACopyOfTheLatestVersionIsCheckedBeforeItIsCalledUpToDate() throws {
        try bundle(target, version: "1.2.0", mark: "old")
        setRunning()
        try offer(version: "1.2.0")
        let r = try install(latest: "1.2.0")
        XCTAssertEqual(r.code, 0)
        XCTAssertTrue(r.out.contains("已是最新版本（1.2.0）"))
        XCTAssertEqual(called("codesign"), 1, "the installed copy is checked")
        XCTAssertEqual(calls.filter { $0.contains("releases/download") }.count, 0, "nothing is downloaded")
        XCTAssertEqual(called("osascript"), 0)
        XCTAssertEqual(installed, "old")
        checkTidy()
    }

    /// The copy that fails its check can't be replaced: it stays where it is (there is nothing better), the run
    /// fails and nothing is left behind.
    func testARepairThatFailsLeavesWhatWasThere() throws {
        // Checks: 1 the installed copy, 2 the download, 3 the new copy in place. Renames: 1 aside, 2 into place.
        let faults: [[String: String]] = [["FAKE_DOWNLOAD": "fail"], ["FAIL_DITTO_AT": "1"], ["FAIL_CODESIGN_AT": "2"],
                                          ["FAIL_MV_AT": "1"], ["FAIL_MV_AT": "2"], ["TERM_AFTER_MV_AT": "1"], ["FAIL_CODESIGN_AT": "3"]]
        for fault in faults {
            try clear()
            try bundle(target, version: "1.2.0", mark: "damaged", badSignature: true)
            try offer(version: "1.2.0")
            let r = try install(latest: "1.2.0", fault)
            XCTAssertNotEqual(r.code, 0, "\(fault)")
            XCTAssertEqual(installed, "damaged", "\(fault): \(r.err)")
            XCTAssertFalse(r.out.contains("已是最新版本"), "\(fault)")
            XCTAssertFalse(r.out.contains("已重新安装"), "\(fault)")
            checkTidy()
        }
    }

    /// A copy newer than the latest release is never replaced unasked, usable or not; one that does not pass
    /// its check is said to be so.
    func testANewerCopyThatFailsItsCheckIsLeftAloneAndSaidSo() throws {
        try bundle(target, version: "1.10.0", mark: "mine", badSignature: true)
        setRunning()
        try offer(version: "1.2.0")
        let r = try install(latest: "1.2.0")
        XCTAssertEqual(r.code, 0)
        XCTAssertEqual(installed, "mine")
        XCTAssertTrue(r.out.contains("已安装的 ChatGPT Lite 1.10.0 比最新发布的 1.2.0 新，没有改动。"), r.out)
        XCTAssertTrue(r.out.contains("没有通过签名校验"), r.out)
        XCTAssertTrue(r.out.contains("ALLOW_DOWNGRADE=1 bash"), r.out)
        XCTAssertEqual(calls.filter { $0.contains("releases/download") }.count, 0)
        XCTAssertEqual(called("osascript"), 0, "the running copy is not disturbed")
        XCTAssertEqual(called("mv "), 0)
        checkTidy()

        let asked = try install(latest: "1.2.0", ["ALLOW_DOWNGRADE": "1"])
        XCTAssertEqual(asked.code, 0, asked.err)
        XCTAssertEqual(installed, "new")
        XCTAssertTrue(asked.out.contains("已从 1.10.0 换回 1.2.0。"), asked.out)
        XCTAssertFalse(asked.out.contains("更新到"), "going back is not called an update")
        checkTidy()
    }

    // MARK: (b) the copy a cut-off run set aside

    /// An earlier run was cut off for good. What stands in the app's place can't be used; the copy that run set
    /// aside can. The next run can't make its new copy. The reviewed developer script put the copy set aside back
    /// only where nothing stood in its place: here it removed it, failed, and left the unusable one.
    func testTheGoodCopySetAsideComesBackThoughTheNextRunFails() throws {
        for script in ["developer", "download"] {
            for owner in [Owner.none, .dead, .reused] {
                try clear()
                try bundle(target, version: "1.1.0", mark: "half-written", badSignature: true)
                try leftover("Ab12Cd", owner, previous: ("1.1.0", "good", false), files: owner == .none ? [] : ["new/part", "download.zip"])
                let r = try go(script, script == "developer" ? ["FAIL_DITTO_AT": "1"] : ["FAKE_DOWNLOAD": "fail"])
                let what = "\(script), \(owner)"
                XCTAssertNotEqual(r.code, 0, what)
                XCTAssertEqual(installed, "good", "\(what): \(r.err)")
                XCTAssertFalse(fm.fileExists(atPath: target.appendingPathComponent("Contents/BAD-SIGNATURE").path), what)
                XCTAssertEqual(folder, ["\(app).app"], what)
                checkRemovals()
            }
        }
    }

    /// The same start, and the next run goes through: the new copy is installed and nothing is left.
    func testACutOffRunIsPutRightBeforeTheNextOneGoesOn() throws {
        for script in ["developer", "download"] {
            for owner in [Owner.none, .dead] {
                // Nothing stands in the app's place (cut off between the two renames): the copy set aside is back
                // before anything else, so a run that then fails still leaves it.
                try clear()
                try leftover("Ab12Cd", owner, previous: ("1.1.0", "good", false))
                var r = try go(script, script == "developer" ? ["FAIL_DITTO_AT": "1"] : ["FAKE_DOWNLOAD": "fail"])
                XCTAssertNotEqual(r.code, 0, "\(script), \(owner)")
                XCTAssertEqual(installed, "good", "\(script), \(owner): \(r.err)")
                XCTAssertEqual(folder, ["\(app).app"], "\(script), \(owner)")

                try clear()
                try bundle(target, version: "1.1.0", mark: "half-written", badSignature: true)
                try leftover("Ab12Cd", owner, previous: ("1.1.0", "good", false))
                r = try go(script)
                XCTAssertEqual(r.code, 0, "\(script), \(owner): \(r.err)")
                XCTAssertEqual(installed, "new", "\(script), \(owner)")
                XCTAssertEqual(folder, ["\(app).app"], "\(script), \(owner)")
                checkRemovals()
            }
        }
    }

    /// What stands in the app's place passes its check: the copy set aside is not needed and is cleared away,
    /// whether or not the run then has anything to do.
    func testACopySetAsideIsClearedAwayOnceTheInstalledOnePasses() throws {
        try bundle(target, version: "1.2.0", mark: "fine")
        try leftover("Ab12Cd", .dead, previous: ("1.1.0", "older", false), files: ["download.zip"])
        try offer(version: "1.2.0")
        let r = try install(latest: "1.2.0")
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertTrue(r.out.contains("已是最新版本（1.2.0）"))
        XCTAssertEqual(installed, "fine")
        XCTAssertEqual(folder, ["\(app).app"])
        checkRemovals()
    }

    /// Neither passes: nothing is moved and the copy set aside is kept. It goes only once a copy that passes is
    /// in place.
    func testACopySetAsideIsKeptWhileNothingInstalledPasses() throws {
        for script in ["developer", "download"] {
            try clear()
            try bundle(target, version: "1.1.0", mark: "half-written", badSignature: true)
            let left = try leftover("Ab12Cd", .dead, previous: ("1.0.0", "doubtful", true))
            var r = try go(script, script == "developer" ? ["FAIL_DITTO_AT": "1"] : ["FAKE_DOWNLOAD": "fail"])
            XCTAssertNotEqual(r.code, 0, script)
            XCTAssertEqual(installed, "half-written", script)
            XCTAssertEqual(word(left.appendingPathComponent("previous.app")), "doubtful", "\(script): still there")
            XCTAssertEqual(folder, [prefix + "Ab12Cd", "\(app).app"], script)
            checkRemovals()

            try Data().write(to: log)
            for f in inside(state) { try fm.removeItem(at: state.appendingPathComponent(f)) }
            r = try go(script)
            XCTAssertEqual(r.code, 0, "\(script): \(r.err)")
            XCTAssertEqual(installed, "new", script)
            XCTAssertEqual(folder, ["\(app).app"], "\(script): cleared away now that a copy that passes is in place")
            checkRemovals()
        }
    }

    // MARK: (c) whose folder is whose

    /// A folder another run is still using is not touched, and this run does not go on beside it. The reviewed
    /// scripts cleared away every folder with the prefix.
    func testARunDoesNotGoOnBesideAnotherThatIsStillGoing() throws {
        for script in ["developer", "download"] {
            for installedNow in [true, false] {
                try clear()
                if installedNow { try bundle(target, version: "1.1.0", mark: "old") }
                setRunning()
                // The other run has the installed copy set aside (it is between its two renames when none is installed).
                let other = try leftover("Zz99Yy", .live, previous: ("1.1.0", "theirs", false), files: ["download.zip", "new/part"])
                let r = try go(script)
                let what = "\(script), installed: \(installedNow)"
                XCTAssertEqual(r.code, 1, what)
                XCTAssertTrue(r.err.contains(script == "developer" ? "another install" : "另一个安装或更新正在进行"), "\(what): \(r.err)")
                XCTAssertEqual(installed, installedNow ? "old" : "", what)
                XCTAssertEqual(inside(other), ["download.zip", "new", "owner", "previous.app"], what)
                XCTAssertEqual(word(other.appendingPathComponent("previous.app")), "theirs", what)
                XCTAssertEqual(folder, installedNow ? [prefix + "Zz99Yy", "\(app).app"] : [prefix + "Zz99Yy"], what)
                XCTAssertTrue(running, "\(what): the running copy is not asked to quit")
                XCTAssertEqual(called("osascript"), 0, what)
                XCTAssertEqual(called("mv "), 0, what)
                XCTAssertEqual(calls.filter { $0.contains("releases/download") }.count, 0, what)
                XCTAssertEqual(called("ditto"), 0, what)
                checkRemovals()
            }
        }
    }

    /// Two real runs at once: the second finds the first one's folder and stops; the first goes through.
    func testTheSecondOfTwoRunsStopsAndTheFirstGoesThrough() throws {
        try bundle(target, version: "1.1.0", mark: "old")
        try offer(version: "1.2.0")
        fm.createFile(atPath: state.appendingPathComponent("hold").path, contents: nil)
        let first = Process()
        first.executableURL = URL(fileURLWithPath: "/bin/bash")
        first.arguments = [download.path]
        first.currentDirectoryURL = root
        first.environment = [
            "PATH": bin.path, "HOME": root.appendingPathComponent("home").path, "TMPDIR": root.appendingPathComponent("tmp").path + "/",
            "INSTALL_DIR": apps.path, "STANDIN_LOG": log.path, "STANDIN_STATE": state.path, "FAKE_ZIP": zip.path,
            "LC_ALL": "en_US.UTF-8", "FAKE_LATEST": "1.2.0",
        ]
        let firstOut = root.appendingPathComponent("first.out")
        fm.createFile(atPath: firstOut.path, contents: nil)
        let sink = try FileHandle(forWritingTo: firstOut)
        first.standardOutput = sink
        first.standardError = sink
        try first.run()
        defer { if first.isRunning { first.terminate() } }
        // The first run is held in its download.
        let deadline = Date().addingTimeInterval(20)
        while calls.filter({ $0.contains("releases/download") }).isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(calls.filter { $0.contains("releases/download") }.count, 1, "the first run is downloading")
        let its = folder.filter { $0.hasPrefix(prefix) }
        XCTAssertEqual(its.count, 1)

        for script in ["download", "developer"] {
            let r = try go(script)
            XCTAssertEqual(r.code, 1, script)
            XCTAssertTrue(r.err.contains(script == "developer" ? "another install" : "另一个安装或更新正在进行"), "\(script): \(r.err)")
            XCTAssertEqual(installed, "old", script)
            XCTAssertEqual(folder, its + ["\(app).app"], "\(script): the first run's folder is as it was, and no other is left")
        }
        XCTAssertEqual(calls.filter { $0.contains("releases/download") }.count, 1, "the second run downloaded nothing")

        try fm.removeItem(at: state.appendingPathComponent("hold"))
        first.waitUntilExit()
        try sink.close()
        let said = (try? String(contentsOf: firstOut, encoding: .utf8)) ?? ""
        XCTAssertEqual(first.terminationStatus, 0, said)
        XCTAssertTrue(said.contains("已从 1.1.0 更新到 1.2.0。"), said)
        XCTAssertEqual(installed, "new")
        XCTAssertEqual(folder, ["\(app).app"])
        checkRemovals()
    }

    /// A folder with the prefix that these scripts did not make is left exactly as it is, whatever it holds and
    /// however the run ends.
    func testAFolderOfUnknownOriginIsLeftAsItIs() throws {
        for script in ["developer", "download"] {
            for fails in [false, true] {
                try clear()
                try bundle(target, version: "1.1.0", mark: "old")
                let notes = try leftover("notes", .none, files: ["notes.txt", "new/draft.txt", "download.zip", "rejected.app/x"])
                let empty = try leftover("empty", .none)
                // A mark that can't be read as one is no mark.
                let odd = try leftover("odd", .none, files: ["owner"])
                let r = try go(script, fails ? (script == "developer" ? ["FAIL_DITTO_AT": "1"] : ["FAKE_DOWNLOAD": "fail"]) : [:])
                let what = "\(script), fails: \(fails)"
                XCTAssertEqual(r.code == 0, !fails, "\(what): \(r.err)")
                XCTAssertEqual(installed, fails ? "old" : "new", what)
                XCTAssertEqual(inside(notes), ["download.zip", "new", "notes.txt", "rejected.app"], what)
                XCTAssertEqual(try String(contentsOf: notes.appendingPathComponent("new/draft.txt"), encoding: .utf8), "keep me", what)
                XCTAssertEqual(inside(empty), [], what)
                XCTAssertEqual(inside(odd), ["owner"], what)
                XCTAssertEqual(folder, [prefix + "empty", prefix + "notes", prefix + "odd", "\(app).app"], what)
                for c in calls where c.hasPrefix("rm ") || c.hasPrefix("rmdir ") || c.hasPrefix("mv ") {
                    for name in ["notes", "empty", "odd"] { XCTAssertFalse(c.contains(prefix + name), "\(what): \(c)") }
                }
                checkRemovals()
            }
        }
    }

    /// From a folder an earlier version of the scripts left, the copy set aside comes back and what those
    /// scripts put there goes. Anything else in it stays, and the folder with it.
    func testOnlyWhatTheScriptsPutInAnOlderFolderIsTakenOut() throws {
        for script in ["developer", "download"] {
            try clear()
            let old = try leftover("Ab12Cd", .none, previous: ("1.2.0", "good", false), files: ["notes.txt", "ChatGPT-Lite.zip", "new/part"])
            let r = try go(script, script == "developer" ? ["FAIL_DITTO_AT": "1"] : [:])
            XCTAssertEqual(installed, "good", "\(script): \(r.err)")
            XCTAssertEqual(inside(old), ["notes.txt"], script)
            XCTAssertEqual(try String(contentsOf: old.appendingPathComponent("notes.txt"), encoding: .utf8), "keep me", script)
            XCTAssertEqual(folder, [prefix + "Ab12Cd", "\(app).app"], script)
            checkRemovals()
        }
    }

    /// What a finished run left (its download, a copy it rejected) is cleared away by the next run, also by one
    /// that has nothing to install. A process id that now belongs to another process does not keep it alive.
    func testWhatAFinishedRunLeftIsClearedAway() throws {
        for owner in [Owner.dead, .reused] {
            try clear()
            try bundle(target, version: "1.2.0", mark: "fine")
            try leftover("Ab12Cd", owner, files: ["download.zip", "new/\(app).app/Contents/x", "rejected.app/Contents/x"])
            try offer(version: "1.2.0")
            let r = try install(latest: "1.2.0")
            XCTAssertEqual(r.code, 0, "\(owner): \(r.err)")
            XCTAssertTrue(r.out.contains("已是最新版本（1.2.0）"), "\(owner)")
            XCTAssertEqual(installed, "fine", "\(owner)")
            XCTAssertEqual(folder, ["\(app).app"], "\(owner)")
            checkRemovals()

            try clear()
            try bundle(target, version: "1.1.0", mark: "old")
            try leftover("Ab12Cd", owner, files: ["new/\(app).app/Contents/x"])
            let built = try place()
            XCTAssertEqual(built.code, 0, "\(owner): \(built.err)")
            XCTAssertEqual(installed, "new", "\(owner)")
            XCTAssertEqual(folder, ["\(app).app"], "\(owner)")
            checkRemovals()
        }
    }

    /// The folder a run works in says whose it is from the start, and is gone at the end.
    func testARunMarksItsFolderAsItsOwn() throws {
        try bundle(target, version: "1.1.0", mark: "old")
        try offer(version: "1.2.0")
        fm.createFile(atPath: state.appendingPathComponent("hold").path, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [download.path]
        p.currentDirectoryURL = root
        p.environment = [
            "PATH": bin.path, "HOME": root.appendingPathComponent("home").path, "TMPDIR": root.appendingPathComponent("tmp").path + "/",
            "INSTALL_DIR": apps.path, "STANDIN_LOG": log.path, "STANDIN_STATE": state.path, "FAKE_ZIP": zip.path,
            "LC_ALL": "zh_CN.UTF-8", "TZ": "Asia/Shanghai", "FAKE_LATEST": "1.2.0",
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        let deadline = Date().addingTimeInterval(20)
        while calls.filter({ $0.contains("releases/download") }).isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        let its = folder.filter { $0.hasPrefix(prefix) }
        XCTAssertEqual(its.count, 1)
        let owner = (try? String(contentsOf: apps.appendingPathComponent(its.first ?? "?").appendingPathComponent("owner"), encoding: .utf8)) ?? ""
        // Its process and when that started, in words that don't depend on the Terminal's language or time zone.
        XCTAssertEqual(owner, "\(p.processIdentifier)\n\(try startOf(p.processIdentifier))\n")
        try fm.removeItem(at: state.appendingPathComponent("hold"))
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertEqual(folder, ["\(app).app"])
    }

    // MARK: The developer install quits the running copy the normal way

    /// It used to stop the running copy outright, which loses whatever that copy had not saved yet. Now it asks
    /// it to quit as the download script does, by its process, and waits.
    func testTheDeveloperInstallAsksTheRunningCopyToQuit() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        setRunning()
        let r = try place()
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(installed, "new")
        XCTAssertEqual(called("pkill"), 0, "nothing is stopped outright")
        XCTAssertEqual(calls.filter { $0.hasPrefix("osascript") }, ["osascript -l JavaScript -e Application(4242).quit()"], "asked by its process")
        XCTAssertEqual(names.filter { ["ditto", "codesign", "osascript", "mv"].contains($0) }, ["ditto", "codesign", "osascript", "mv", "mv", "codesign"],
                       "copied and checked first, asked to quit and swapped after")
        checkTidy()
    }

    func testTheDownloadScriptAsksOnlyTheCopyItReplaces() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        setRunning()
        try offer(version: "1.0.3")
        let r = try install(latest: "1.0.3")
        XCTAssertEqual(r.code, 0, r.err)
        XCTAssertEqual(calls.filter { $0.hasPrefix("osascript") }, ["osascript -l JavaScript -e Application(4242).quit()"],
                       "by its process: another copy of the app that is open somewhere else is not the one asked")
    }

    func testACopyThatDoesNotQuitStopsTheDeveloperInstall() throws {
        try bundle(target, version: "1.0.2", mark: "old")
        setRunning()
        let r = try place(["FAKE_QUIT": "refuse"])
        XCTAssertEqual(r.code, 1)
        XCTAssertTrue(r.err.contains("did not quit"), r.err)
        XCTAssertEqual(installed, "old")
        XCTAssertTrue(running, "it is not stopped by force")
        XCTAssertEqual(called("pkill"), 0)
        XCTAssertEqual(called("mv "), 0)
        XCTAssertEqual(called("open "), 0, "it is still running: not opened again")
        checkTidy()
    }

    /// The app answers that it stays open (its question about unsaved work was answered with Cancel): the run
    /// stops at once instead of waiting for it, and nothing is changed.
    func testACopyThatSaysItStaysOpenStopsTheRunAtOnce() throws {
        for script in ["developer", "download"] {
            try clear()
            try bundle(target, version: "1.0.2", mark: "old")
            setRunning()
            let r = try go(script, ["FAKE_QUIT": "cancel"])
            XCTAssertEqual(r.code, 1, script)
            XCTAssertTrue(r.err.contains(script == "developer" ? "did not quit" : "ChatGPT Lite 没有退出，请稍后再试。"), "\(script): \(r.err)")
            if script == "download" { XCTAssertTrue(r.err.contains("它如果正在询问还没存好的内容，请先在它的窗口里处理。"), r.err) }
            XCTAssertEqual(installed, "old", script)
            XCTAssertTrue(running, script)
            XCTAssertEqual(called("osascript"), 1, script)
            XCTAssertEqual(called("sleep"), 0, "\(script): no waiting for a copy that has said it stays")
            XCTAssertEqual(called("mv "), 0, script)
            XCTAssertEqual(called("open "), 0, "\(script): it is still running: not opened again")
            checkTidy()
        }
    }

    /// The copy was quit for the install and the install then failed: the earlier copy is back and started again.
    func testAFailedDeveloperInstallStartsTheCopyItQuitAgain() throws {
        for (fault, n) in [("FAIL_MV_AT", "1"), ("FAIL_MV_AT", "2"), ("TERM_AFTER_MV_AT", "2"), ("FAIL_CODESIGN_AT", "2")] {
            try clear()
            try bundle(target, version: "1.0.2", mark: "old")
            setRunning()
            let r = try place([fault: n])
            let what = "\(fault)=\(n)"
            XCTAssertNotEqual(r.code, 0, what)
            XCTAssertEqual(installed, "old", what)
            XCTAssertTrue(running, "\(what): it was running before, so it is started again")
            XCTAssertEqual(calls.last { $0.hasPrefix("open ") }, "open \(target.path)", what)
            checkTidy()
        }
    }

    // MARK: One set of rules

    /// The two scripts can't share a file (one of them is piped from the network into bash), so the part that
    /// decides what a run may touch and what comes back is kept word for word the same in both.
    func testBothScriptsCarryTheSameRules() throws {
        func rules(_ url: URL) throws -> String {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard let from = text.range(of: "# >>> shared"), let to = text.range(of: "# <<< shared") else { return "" }
            return String(text[from.lowerBound..<to.upperBound])
        }
        let a = try rules(download), b = try rules(developer)
        XCTAssertFalse(a.isEmpty, "install.sh has no shared part")
        XCTAssertEqual(a, b)
        for piece in ["claim()", "settle()", "retire()", "cleanup()", "quit_running()", "swap()", "trap cleanup EXIT"] {
            XCTAssertTrue(a.contains(piece), piece)
        }
    }
}
