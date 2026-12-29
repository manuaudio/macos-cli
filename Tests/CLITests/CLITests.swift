import EventKit
import Foundation
import MacCLICore
import XCTest

/// Runs the built `macos-cli` binary the way an agent does and checks what it promises:
/// the exit code, a single JSON error envelope on stdout under `--json`, and an empty
/// stderr. Every case either fails before it reads anything, or reads with a policy
/// file that denies the read, so no calendar, contact, note or reminder is touched.
final class CLITests: XCTestCase {

    struct Run {
        let status: Int32
        let stdout: String
        let stderr: String

        var json: [String: Any]? {
            guard let data = stdout.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    /// A HOME of the test's own, so `~/.config/macos-cli/auth.json` is ours.
    var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("macos-cli-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    static var binary: URL {
        // The test bundle sits next to the products SwiftPM built.
        Bundle(for: CLITests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("macos-cli")
    }

    func writePolicy(_ capabilities: [String: Bool]) throws {
        let dir = home.appendingPathComponent(".config/macos-cli")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body: [String: Any] = ["version": 1, "capabilities": capabilities]
        try JSONSerialization.data(withJSONObject: body).write(to: dir.appendingPathComponent("auth.json"))
    }

    func run(_ arguments: [String], input: String? = nil, environment extra: [String: String] = [:]) throws -> Run {
        let binary = Self.binary
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            XCTFail("no built binary at \(binary.path); run `swift build` first")
            throw CocoaError(.fileNoSuchFile)
        }
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        environment.merge(extra) { $1 }
        process.environment = environment
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let stdin = Pipe()
        process.standardInput = input == nil ? FileHandle.nullDevice : stdin
        try process.run()
        if let input = input {
            stdin.fileHandleForWriting.write(Data(input.utf8))
            try stdin.fileHandleForWriting.close()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(status: process.terminationStatus,
                   stdout: String(decoding: outData, as: UTF8.self),
                   stderr: String(decoding: errData, as: UTF8.self))
    }

    /// The envelope every failure under `--json` must be.
    func assertEnvelope(_ run: Run, code: String, status: Int32,
                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.status, status, "exit status; stdout: \(run.stdout)", file: file, line: line)
        guard let body = run.json else {
            return XCTFail("stdout is not one JSON object: \(run.stdout)", file: file, line: line)
        }
        XCTAssertEqual(body["ok"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(body["status"] as? String, "error", file: file, line: line)
        XCTAssertEqual(body["error"] as? String, code, file: file, line: line)
        XCTAssertEqual(body["exit_code"] as? Int, Int(status), file: file, line: line)
        XCTAssertFalse((body["message"] as? String ?? "").isEmpty, "message", file: file, line: line)
        XCTAssertEqual(run.stderr, "", "stderr stays empty under --json", file: file, line: line)
    }

    // MARK: - The README's and the skill's tables are the code's table

    /// Every row of an exit-code table, read from the file, against
    /// `MacCLICore.exitCode(forErrorCode:)`: each code it lists exits with its row's status.
    func assertExitCodeTable(in doc: String, heading: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let text = try String(contentsOf: Self.repoRoot.appendingPathComponent(doc), encoding: .utf8)
        guard let section = text.components(separatedBy: heading + "\n").dropFirst().first else {
            return XCTFail("\(doc) has no '\(heading)' section", file: file, line: line)
        }
        let level = String(heading.prefix { $0 == "#" })
        var checked = 0
        for row in (section.components(separatedBy: "\n\(level) ").first ?? "").components(separatedBy: "\n") {
            let cells = row.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count >= 4, let status = Int32(cells[1]), status != 0 else { continue }
            let codes = cells[3].components(separatedBy: "`").enumerated()
                .filter { $0.offset % 2 == 1 }.map(\.element)
                .filter { $0.allSatisfy { $0 == "_" || ($0.isLetter && $0.isLowercase) } }
            XCTAssertFalse(codes.isEmpty, "\(doc) row \(status) names no code", file: file, line: line)
            for code in codes {
                XCTAssertEqual(MacCLICore.exitCode(forErrorCode: code), status, "\(doc) row for `\(code)`",
                               file: file, line: line)
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 10, "the table in \(doc) was read", file: file, line: line)
    }

    func testReadmeExitCodeTableMatchesTheCode() throws {
        try assertExitCodeTable(in: "README.md", heading: "### Errors and exit codes")
    }

    func testSkillExitCodeTableMatchesTheCode() throws {
        try assertExitCodeTable(in: "SKILL.md", heading: "## Answers and errors")
    }

    // MARK: - The command catalogue and the skill

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Every runnable command ArgumentParser itself knows, from its own dump of the tree.
    func registeredCommands() throws -> Set<String> {
        let dump = try run(["--experimental-dump-help"])
        XCTAssertEqual(dump.status, 0, dump.stderr)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(dump.stdout.utf8)) as? [String: Any])
        var paths = Set<String>()
        func walk(_ node: [String: Any], _ path: [String]) {
            if node["shouldDisplay"] as? Bool == false { return }
            let subs = node["subcommands"] as? [[String: Any]] ?? []
            if subs.isEmpty { paths.insert(path.joined(separator: " ")); return }
            for sub in subs where !(path.isEmpty && sub["commandName"] as? String == "help") {
                walk(sub, path + [sub["commandName"] as? String ?? ""])
            }
        }
        walk(try XCTUnwrap(root["command"] as? [String: Any]), [])
        return paths
    }

    func testCommandsJSONListsEveryRegisteredCommandWithWrites() throws {
        let registered = try registeredCommands()
        XCTAssertGreaterThan(registered.count, 200, "the tree was read")

        let result = try run(["commands", "--json"])
        XCTAssertEqual(result.status, 0, result.stderr)
        let list = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [[String: Any]])
        let paths = list.compactMap { $0["path"] as? String }
        XCTAssertEqual(paths.count, registered.count)
        XCTAssertEqual(Set(paths), registered)
        XCTAssertEqual(paths, paths.sorted(), "sorted by path")
        for entry in list {
            XCTAssertTrue(entry["writes"] is Bool, "\(entry["path"] ?? "?") has writes")
            XCTAssertTrue(entry["flags"] is [String], "\(entry["path"] ?? "?") has flags")
        }
        XCTAssertEqual(Set(MacCLICore.commandWrites.keys), registered,
                       "commandWrites names every command once: missing \(registered.subtracting(MacCLICore.commandWrites.keys).sorted()), "
                       + "extra \(Set(MacCLICore.commandWrites.keys).subtracting(registered).sorted())")
        XCTAssertEqual(list.first { $0["path"] as? String == "calendar delete" }?["writes"] as? Bool, true)
        XCTAssertEqual(list.first { $0["path"] as? String == "calendar events" }?["writes"] as? Bool, false)

        let table = try run(["commands"])
        XCTAssertEqual(table.status, 0, table.stderr)
        XCTAssertEqual(table.stdout.split(separator: "\n").count, registered.count + 1, "a header and one row each")
    }

    /// Runs one of the repo's shell tests against this binary; on failure the message
    /// carries the script's failing lines, joined, so a remote check shows them.
    func runScript(_ name: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [Self.repoRoot.appendingPathComponent("scripts/tests/\(name)").path]
        var environment = ProcessInfo.processInfo.environment
        environment["MACOS_BIN"] = Self.binary.path
        environment["HOME"] = home.path
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let failing = output.components(separatedBy: "\n")
            .filter { $0.hasPrefix("-") || $0.hasPrefix("+") || $0.contains("✗") }
            .prefix(40).joined(separator: " ⏎ ")
        XCTAssertEqual(process.terminationStatus, 0, "\(name): \(failing)")
    }

    func testSkillIsCurrent() throws {
        try runScript("skill_is_current_test.sh")
    }

    func testReadmeAndSkillExamplesAreRealCommands() throws {
        try runScript("readme_examples_test.sh")
    }

    func testMissingDirectoryIsNotFound() throws {
        let missing = home.appendingPathComponent("no-such-directory").path
        assertEnvelope(try run(["file", "list", missing, "--json"]), code: "not_found", status: 3)
    }

    // MARK: - Success

    func testInfoSystemJSONExitsZero() throws {
        let result = try run(["info", "system", "--json"])
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertNotNil(result.json?["os"], "info system --json returns its object")
    }

    func testVersionComesFromVersionSwiftAndMatchesInfoPlist() throws {
        let plist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/macos-cli-Info.plist")
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil)
        let expected = (info as? [String: Any])?["CFBundleShortVersionString"] as? String
        let result = try run(["--version"])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), expected)
    }

    // MARK: - --json on the four exports

    /// The exports always printed JSON but refused the flag ("Unknown option '--json'",
    /// exit 64). With every read denied by policy, each one must get past the parser and
    /// stop at the policy check: `capability_denied`, exit 4, and nothing read.
    func testEveryExportAcceptsJSONFlag() throws {
        try writePolicy(["calendar.read": false, "contacts.read": false,
                         "notes.read": false, "reminders.read": false])
        for (area, capability) in [("calendar", "calendar.read"), ("contacts", "contacts.read"),
                                   ("notes", "notes.read"), ("reminders", "reminders.read"),
                                   ("messages", "messages.read")] {
            let result = try run([area, "export", "--json"])
            assertEnvelope(result, code: "capability_denied", status: 4)
            XCTAssertEqual(result.json?["capability"] as? String, capability, area)
        }
    }

    func testExportWithBadDateIsJSONError() throws {
        let result = try run(["calendar", "export", "--json", "--from", "bad"])
        assertEnvelope(result, code: "invalid_date", status: 64)
        XCTAssertEqual(result.json?["field"] as? String, "from")
    }

    func testExportFailuresAreJSONEvenWithoutTheFlag() throws {
        let result = try run(["calendar", "export", "--from", "2026-02-30"])
        assertEnvelope(result, code: "invalid_date", status: 64)
    }

    // MARK: - Usage

    func testUnknownOptionUnderJSONIsUsageEnvelope() throws {
        let result = try run(["calendar", "events", "--json", "--no-such-option"])
        assertEnvelope(result, code: "usage", status: 64)
    }

    func testCommandWithoutJSONOutputSaysSoInJSON() throws {
        let result = try run(["auth", "list", "--json"])
        assertEnvelope(result, code: "usage", status: 64)
        XCTAssertEqual(result.json?["message"] as? String, "This command has no --json output.")
    }

    func testUsageWithoutJSONStaysPlainText() throws {
        let result = try run(["calendar", "events", "--no-such-option"])
        XCTAssertEqual(result.status, 64)
        XCTAssertEqual(result.stdout, "")
        XCTAssertTrue(result.stderr.contains("Unknown option '--no-such-option'"), result.stderr)
    }

    // MARK: - Permission

    func testDeniedCapabilityIsJSONUnderFlag() throws {
        try writePolicy(["calendar.read": false])
        let result = try run(["calendar", "events", "--json"])
        assertEnvelope(result, code: "capability_denied", status: 4)
        XCTAssertNotNil(result.json?["hint"], "a denial says how to allow it")
    }

    /// `photos export --id` names one item exactly (the factory's media-router exports by id, never by a filename
    /// another photo may share); it reaches the capability check like `--name` does, and one of the two is required.
    func testPhotosExportById() throws {
        try writePolicy(["photos.read": false])
        let byId = try run(["photos", "export", "--id", "ABCD-1234/L0/001", "--to", home.path, "--json"])
        assertEnvelope(byId, code: "capability_denied", status: 4)
        let neither = try run(["photos", "export", "--to", home.path, "--json"])
        assertEnvelope(neither, code: "usage", status: 64)
    }

    func testDeniedCapabilityIsOneLineWithoutFlag() throws {
        try writePolicy(["calendar.read": false])
        let result = try run(["calendar", "events"])
        XCTAssertEqual(result.status, 4)
        XCTAssertEqual(result.stdout, "")
        XCTAssertTrue(result.stderr.hasPrefix("Error: 'calendar.read' is denied"), result.stderr)
        XCTAssertFalse(result.stderr.contains("USAGE:"), "a denial is not a usage mistake")
    }

    /// `apps quit --pid` of a process the caller did not start (launchd, pid 1) needs apps.quit.
    func testQuitByPidOfAnotherProcessNeedsTheGrant() throws {
        try writePolicy(["apps.quit": false])
        let result = try run(["apps", "quit", "--pid", "1"])
        XCTAssertEqual(result.status, 4, result.stderr)
        XCTAssertTrue(result.stderr.hasPrefix("Error: 'apps.quit' is denied"), result.stderr)
    }

    /// A process the caller started itself (here a `sleep` beside the CLI, both the test's children) is the
    /// caller's to quit without the grant (the launch check quits the app it opened, 2026-11-17); not an app,
    /// it is not found rather than denied.
    func testQuitByPidOfTheCallersOwnProcessNeedsNoGrant() throws {
        try writePolicy(["apps.quit": false])
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { sleeper.terminate() }
        let result = try run(["apps", "quit", "--pid", String(sleeper.processIdentifier)])
        XCTAssertEqual(result.status, 3, result.stderr)
        XCTAssertTrue(result.stderr.contains("No app runs as pid \(sleeper.processIdentifier)"), result.stderr)
    }

    // MARK: - Not found

    /// An unknown calendar used to print the root usage text and exit 64. When this
    /// process may read calendars it is `calendar_not_found` (exit 3); where macOS has
    /// not granted calendars to it, the access failure must still be the envelope.
    func testUnknownCalendarIsNotFound() throws {
        let name = "no-such-calendar-\(UUID().uuidString)"
        let result = try run(["calendar", "events", "--json", "--calendar", name])
        switch result.json?["error"] as? String {
        case "access_denied":
            assertEnvelope(result, code: "access_denied", status: 4)
            throw XCTSkip("macOS has not granted calendars to this process; not-found path not reached")
        case "timeout":
            assertEnvelope(result, code: "timeout", status: 5)
            throw XCTSkip("the calendar permission request was not answered; not-found path not reached")
        default:
            assertEnvelope(result, code: "calendar_not_found", status: 3)
            XCTAssertEqual(result.json?["calendar"] as? String, name)
        }
    }

    // MARK: - Timeout

    func testScriptTimeoutIsTimeoutEnvelope() throws {
        try writePolicy(["script.run": true])
        let result = try run(["script", "run", "--json", "--timeout", "1", "--jxa", "delay(10)"])
        assertEnvelope(result, code: "timeout", status: 5)
    }

    func testScriptRunJSONReturnsOutput() throws {
        try writePolicy(["script.run": true])
        let result = try run(["script", "run", "--json", "--jxa", "6 * 7"])
        XCTAssertEqual(result.status, 0, result.stdout)
        XCTAssertEqual(result.json?["output"] as? String, "42")
    }

    // MARK: - doctor

    func testDoctorForAgentNamesEveryArea() throws {
        let result = try run(["doctor", "--for-agent"])
        XCTAssertEqual(result.status, 0, result.stderr)
        let body = try XCTUnwrap(result.json, result.stdout)
        let areas = try XCTUnwrap(body["areas"] as? [[String: Any]])
        let ids = Set(areas.compactMap { $0["area"] as? String })
        let expected: Set<String> = [
            "calendars", "reminders", "contacts", "full_disk_access", "accessibility", "screen_recording",
            "location", "automation.mail", "automation.messages", "automation.notes", "automation.safari",
            "automation.music", "automation.photos", "automation.finder", "automation.system_events",
        ]
        XCTAssertEqual(ids, expected)
        for area in areas {
            let state = area["state"] as? String ?? ""
            XCTAssertTrue(["granted", "denied", "not_determined", "restricted", "write_only", "unknown"].contains(state),
                          "\(area)")
            if state != "granted" { XCTAssertNotNil(area["hint"] as? String, "\(area)") }
        }
        XCTAssertEqual((body["binary"] as? [String: Any])?["bundle_id"] as? String, "com.manuaudio.macos-cli")
        XCTAssertEqual((body["session"] as? [String: Any])?["terminal"] as? Bool, false)
        XCTAssertEqual((body["capabilities"] as? [String: Bool])?["mail.send"], false, "the default policy")
        XCTAssertEqual(body["ready"] as? Bool, (body["missing"] as? [String])?.isEmpty)
    }

    // MARK: - Only a person widens the policy

    func policy() throws -> [String: Bool] {
        let url = home.appendingPathComponent(".config/macos-cli/auth.json")
        let body = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return body?["capabilities"] as? [String: Bool] ?? [:]
    }

    /// An agent granted itself capabilities with `auth grant`. Without a terminal it is
    /// refused, the answer piped to stdin does not count, and the policy is unchanged.
    func testAuthGrantWithoutTerminalRefuses() throws {
        try writePolicy(["mail.send": false])
        let result = try run(["auth", "grant", "mail.send"], input: "mail.send\ny\n")
        XCTAssertEqual(result.status, 4)
        XCTAssertTrue(result.stderr.hasPrefix("Error: Widening macos-cli's permissions needs a person"), result.stderr)
        XCTAssertEqual(try policy()["mail.send"], false)
    }

    func testAuthSetupAllAndResetWithoutTerminalRefuse() throws {
        try writePolicy(["calendar.read": false])
        for arguments in [["auth", "setup", "--all"], ["auth", "setup"], ["auth", "reset"]] {
            let result = try run(arguments, input: "all\nreset\ny\n")
            XCTAssertEqual(result.status, 4, "\(arguments): \(result.stderr)")
        }
        XCTAssertEqual(try policy(), ["calendar.read": false])
        XCTAssertEqual(try run(["auth", "setup", "--all", "--yes"]).status, 64, "--yes no longer skips the person")
    }

    func testAuthDenyNeedsNoPerson() throws {
        try writePolicy([:])
        let result = try run(["auth", "deny", "calendar.read"])
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertEqual(try policy()["calendar.read"], false)
    }

    // MARK: - Notes behind Full Disk Access

    func notesStore() -> URL {
        home.appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
    }

    /// Without Full Disk Access Notes answered `count: 0`, exit 0. A store this process
    /// cannot open is now a permission error naming the grant.
    func testNotesWithoutFullDiskAccessIsPermissionError() throws {
        let store = notesStore()
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: store.path, contents: Data(), attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path) }
        for arguments in [["notes", "list", "--json"], ["notes", "search", "x", "--json"], ["notes", "export"]] {
            let result = try run(arguments)
            assertEnvelope(result, code: "access_denied", status: 4)
            XCTAssertEqual(result.json?["area"] as? String, "full_disk_access", "\(arguments)")
        }
    }

    func testNotesWithoutStoreIsNotFound() throws {
        assertEnvelope(try run(["notes", "list", "--json"]), code: "not_found", status: 3)
    }

    // MARK: - Calendar flags

    func testStartIsAcceptedAsFrom() throws {
        let result = try run(["calendar", "export", "--start", "bad"])
        assertEnvelope(result, code: "invalid_date", status: 64)
        XCTAssertEqual(result.json?["field"] as? String, "from")
    }

    func testBadSinceAndTimezoneAreRefusedBeforeAnyRead() throws {
        let since = try run(["calendar", "export", "--since", "yesterday"])
        assertEnvelope(since, code: "invalid_date", status: 64)
        XCTAssertEqual(since.json?["field"] as? String, "since")
        assertEnvelope(try run(["calendar", "events", "--json", "--timezone", "Mars/Base"]),
                       code: "invalid_timezone", status: 64)
    }

    func testUpdateRefusesAlarmAndClearTogether() throws {
        assertEnvelope(try run(["calendar", "update", "--json", "--id", "x", "--alarm", "10", "--clear-alarms"]),
                       code: "usage", status: 64)
    }

    /// Writes only to calendars named by MACOS_CLI_TEST_CALENDAR on the Local source,
    /// made here and removed at the end. Two of them share the name, so a write by name
    /// is refused with both ids, and `--calendar-id` reaches the one it names.
    func testSharedCalendarNameAndCalendarId() throws {
        guard let name = ProcessInfo.processInfo.environment["MACOS_CLI_TEST_CALENDAR"], !name.isEmpty else {
            throw XCTSkip("set MACOS_CLI_TEST_CALENDAR to run the calendar write test")
        }
        let store = EKEventStore()
        guard EKEventStore.authorizationStatus(for: .event).rawValue == 3,
              let local = store.sources.first(where: { $0.sourceType == .local }) else {
            throw XCTSkip("this test process has no full calendar access, or the Mac has no Local source")
        }
        var made: [EKCalendar] = []
        defer { for cal in made { try? store.removeCalendar(cal, commit: true) } }
        for _ in 0..<2 {
            let cal = EKCalendar(for: .event, eventStore: store)
            cal.title = name
            cal.source = local
            try store.saveCalendar(cal, commit: true)
            made.append(cal)
        }
        try writePolicy(["calendar.read": true, "calendar.write": true, "calendar.delete": true])

        let byName = try run(["calendar", "create", "--json", "--title", "t", "--start", "2030-01-01 10:00",
                              "--calendar", name])
        assertEnvelope(byName, code: "ambiguous_calendar", status: 64)
        let ids = (byName.json?["candidates"] as? [[String: String]])?.compactMap { $0["id"] } ?? []
        XCTAssertEqual(Set(ids), Set(made.map { $0.calendarIdentifier }))

        let target = made[1].calendarIdentifier
        let created = try run(["calendar", "create", "--json", "--title", "t", "--start", "2030-01-01 10:00",
                               "--calendar-id", target, "--timezone", "UTC"])
        XCTAssertEqual(created.status, 0, created.stdout)
        XCTAssertEqual(created.json?["calendar_id"] as? String, target)
        let id = try XCTUnwrap(created.json?["id"] as? String)

        let updated = try run(["calendar", "update", "--json", "--id", id, "--alarm", "15", "--alarm", "60"])
        XCTAssertEqual(updated.status, 0, updated.stdout)
        XCTAssertEqual(updated.json?["alarms"] as? [Int], [15, 60])
        let cleared = try run(["calendar", "update", "--json", "--id", id, "--clear-alarms"])
        XCTAssertEqual(cleared.json?["alarms"] as? [Int], [])

        let export = try run(["calendar", "export", "--calendar-id", target, "--from", "2030-01-01", "--to", "2030-01-02"])
        XCTAssertEqual(export.json?["count"] as? Int, 1, export.stdout)
        XCTAssertEqual(try run(["calendar", "delete", "--json", "--id", id]).status, 0)
    }

    // MARK: - update

    /// A Release described the way GitHub's API does, served from files in the test's HOME.
    func release(_ tag: String, zip: Data, sha: String) throws -> [String: String] {
        let version = String(tag.dropFirst())
        let zipURL = home.appendingPathComponent("macos-cli-\(version)-arm64.zip")
        let shaURL = home.appendingPathComponent("macos-cli-\(version)-arm64.zip.sha256")
        try zip.write(to: zipURL)
        try Data("\(sha)  \(zipURL.lastPathComponent)\n".utf8).write(to: shaURL)
        let body: [String: Any] = ["tag_name": tag, "assets": [
            ["name": zipURL.lastPathComponent, "browser_download_url": zipURL.absoluteString],
            ["name": shaURL.lastPathComponent, "browser_download_url": shaURL.absoluteString],
        ]]
        let latest = home.appendingPathComponent("latest.json")
        try JSONSerialization.data(withJSONObject: body).write(to: latest)
        return ["MACOS_CLI_RELEASES_URL": latest.absoluteString]
    }

    func testUpdateCheckSaysUpToDateOnTheSameVersion() throws {
        let version = try run(["--version"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let env = try release("v\(version)", zip: Data(), sha: "")
        let checked = try run(["update", "--check", "--json"], environment: env)
        XCTAssertEqual(checked.status, 0, checked.stdout)
        XCTAssertEqual(checked.json?["update_available"] as? Bool, false)
        XCTAssertEqual(checked.json?["latest"] as? String, version)
        XCTAssertTrue(try run(["update"], environment: env).stdout.contains("is up to date"))
    }

    func testUpdateCheckReportsANewerReleaseAndReplacesNothing() throws {
        let before = try Data(contentsOf: Self.binary)
        let checked = try run(["update", "--check", "--json"], environment: try release("v99.0.0", zip: Data(), sha: ""))
        XCTAssertEqual(checked.status, 0, checked.stdout)
        XCTAssertEqual(checked.json?["update_available"] as? Bool, true)
        XCTAssertEqual(checked.json?["updated"] as? Bool, false)
        XCTAssertEqual(try Data(contentsOf: Self.binary), before)
    }

    func testUpdateRefusesADownloadWhoseHashDiffers() throws {
        let before = try Data(contentsOf: Self.binary)
        let env = try release("v99.0.0", zip: Data("not the release".utf8), sha: String(repeating: "0", count: 64))
        let failed = try run(["update", "--json"], environment: env)
        assertEnvelope(failed, code: "verification_failed", status: 6)
        XCTAssertEqual(try Data(contentsOf: Self.binary), before, "the binary is untouched")
    }

    func testUpdateWithNoReleaseIsNotFound() throws {
        let missing = home.appendingPathComponent("nothing.json").absoluteString
        assertEnvelope(try run(["update", "--check", "--json"], environment: ["MACOS_CLI_RELEASES_URL": missing]),
                       code: "not_found", status: 3)
    }

    // MARK: - Tour connectors (no network: credentials missing, or a feed on disk)

    /// No variables, no keychain: the documented code, naming what to set, never a crash.
    func testMasterTourWithoutCredentialsSaysWhatToSet() throws {
        let offline = ["MACOS_CLI_KEYCHAIN": "off", "MASTERTOUR_KEY": "", "MASTERTOUR_SECRET": ""]
        let result = try run(["mastertour", "tours"], environment: offline)
        assertEnvelope(result, code: "credentials_missing", status: 4)
        let message = result.json?["message"] as? String ?? ""
        XCTAssertTrue(message.contains("MASTERTOUR_KEY and MASTERTOUR_SECRET"), message)
        XCTAssertTrue((result.json?["hint"] as? String ?? "").contains("macos mastertour login"))

        let half = try run(["mastertour", "crew", "7"], environment: offline.merging(["MASTERTOUR_KEY": "k"]) { $1 })
        assertEnvelope(half, code: "credentials_missing", status: 4)
        XCTAssertTrue((half.json?["message"] as? String ?? "").contains("MASTERTOUR_SECRET is not set"))
    }

    func testDaysheetsWithoutAFeedSaysWhatToSet() throws {
        let result = try run(["daysheets", "days"], environment: ["MACOS_CLI_KEYCHAIN": "off", "DAYSHEETS_FEED_URL": ""])
        assertEnvelope(result, code: "credentials_missing", status: 4)
        XCTAssertTrue((result.json?["message"] as? String ?? "").contains("DAYSHEETS_FEED_URL"))
    }

    func testDaysheetsReadsAFeedAndNeverPrintsItsURL() throws {
        let feed = Self.repoRoot.appendingPathComponent("Tests/Fixtures/tour.ics")
        let environment = ["MACOS_CLI_KEYCHAIN": "off", "DAYSHEETS_FEED_URL": feed.absoluteString, "TZ": "America/Chicago"]
        let days = try run(["daysheets", "days", "--from", "2026-12-05"], environment: environment)
        XCTAssertEqual(days.status, 0, days.stdout)
        let list = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(days.stdout.utf8)) as? [[String: Any]])
        XCTAssertEqual(list.map { $0["date"] as? String }, ["2026-12-05", "2026-12-06"])
        XCTAssertFalse(days.stdout.contains(feed.path))

        let day = try run(["daysheets", "day", "2026-12-04", "--json"], environment: environment)
        XCTAssertEqual(day.status, 0, day.stdout)
        XCTAssertEqual((day.json?["events"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Austin", "Load in", "Show"])

        let empty = try run(["daysheets", "day", "2027-01-01"], environment: environment)
        XCTAssertEqual(empty.status, 0)
        XCTAssertEqual((empty.json?["events"] as? [Any])?.count, 0, "a day off is an empty list")

        assertEnvelope(try run(["daysheets", "day", "04/12/2026"], environment: environment), code: "invalid_date", status: 64)
        let missing = environment.merging(["DAYSHEETS_FEED_URL": feed.appendingPathExtension("gone").absoluteString]) { $1 }
        let gone = try run(["daysheets", "days"], environment: missing)
        assertEnvelope(gone, code: "not_found", status: 3)
        XCTAssertFalse(gone.stdout.contains("tour.ics"), "the feed URL is the key; no message carries it")
    }

    func testTourReadsFollowThePolicy() throws {
        try writePolicy(["daysheets.read": false])
        let feed = Self.repoRoot.appendingPathComponent("Tests/Fixtures/tour.ics")
        assertEnvelope(try run(["daysheets", "days"], environment: ["DAYSHEETS_FEED_URL": feed.absoluteString]),
                       code: "capability_denied", status: 4)
    }

    // MARK: - Messages, from a chat.db of the test's own

    /// A chat.db with chat.db's column names, in this test's HOME: three messages in one
    /// chat, the second with its body only in attributedBody, the third with an attachment.
    func writeChatDB() throws {
        let dir = home.appendingPathComponent("Library/Messages")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = Array("streamtyped".utf8) + Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2B, 0x0A]
            + Array("Soundcheck".utf8) + [0x86]
        let hex = body.map { String(format: "%02X", $0) }.joined()
        let sql = """
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
              handle_id INTEGER, service TEXT, date INTEGER, is_from_me INTEGER,
              associated_message_type INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0);
            CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT);
            CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT);
            CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER);
            CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE attachment (ROWID INTEGER PRIMARY KEY, filename TEXT, mime_type TEXT, transfer_name TEXT);
            CREATE TABLE message_attachment_join (message_id INTEGER, attachment_id INTEGER);
            INSERT INTO handle VALUES (1, '+15555550100');
            INSERT INTO chat VALUES (1, 'iMessage;-;+15555550100');
            INSERT INTO chat_handle_join VALUES (1, 1);
            INSERT INTO message VALUES (1, 'g1', 'Doors at 7', NULL, 1, 'iMessage', 784000000000000000, 0, 0, 0);
            INSERT INTO message VALUES (2, 'g2', NULL, X'\(hex)', 0, 'iMessage', 784000060000000000, 1, 0, 0);
            INSERT INTO message VALUES (3, 'g3', '', NULL, 1, 'SMS', 784000120000000000, 0, 0, 0);
            INSERT INTO chat_message_join VALUES (1, 1), (1, 2), (1, 3);
            INSERT INTO attachment VALUES (1, '~/Library/Messages/Attachments/a/plot.pdf', 'application/pdf', 'plot.pdf');
            INSERT INTO message_attachment_join VALUES (3, 1);
            """
        let sqlite = Process()
        sqlite.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        sqlite.arguments = [dir.appendingPathComponent("chat.db").path, sql]
        try sqlite.run()
        sqlite.waitUntilExit()
        XCTAssertEqual(sqlite.terminationStatus, 0, "fixture chat.db")
    }

    func testMessagesExportReadsRowsAfterTheRowid() throws {
        try writePolicy(["messages.read": true])
        try writeChatDB()
        let result = try run(["messages", "export", "--since-rowid", "1", "--json"])
        XCTAssertEqual(result.status, 0, result.stdout + result.stderr)
        let messages = result.json?["messages"] as? [[String: Any]] ?? []
        XCTAssertEqual(messages.map { $0["rowid"] as? Int }, [2, 3])
        XCTAssertEqual(result.json?["last_rowid"] as? Int, 3)
        XCTAssertEqual(messages.first?["text"] as? String, "Soundcheck", "the body from attributedBody")
        XCTAssertEqual(messages.first?["is_from_me"] as? Bool, true)
        XCTAssertEqual(messages.first?["chat_handles"] as? [String], ["+15555550100"])
        XCTAssertEqual(messages.last?["service"] as? String, "SMS")
        XCTAssertEqual(messages.last?["handle"] as? String, "+15555550100")
        let attachment = (messages.last?["attachments"] as? [[String: Any]])?.first
        XCTAssertEqual(attachment?["path"] as? String, home.path + "/Library/Messages/Attachments/a/plot.pdf")
        XCTAssertEqual(messages.first?["date"] as? String, "2025-11-05T01:47:40.000Z")
    }

    func testMessagesLatestNamesEachService() throws {
        try writePolicy(["messages.read": true])
        try writeChatDB()
        let result = try run(["messages", "latest", "--json"])
        XCTAssertEqual(result.status, 0, result.stdout + result.stderr)
        let rows = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8))) as? [[String: Any]] ?? []
        XCTAssertEqual(rows.map { $0["service"] as? String }, ["SMS", "iMessage"])
        XCTAssertEqual(rows.first?["rowid"] as? Int, 3)
    }

    func testMessagesWithoutAStoreIsNotFound() throws {
        try writePolicy(["messages.read": true])
        assertEnvelope(try run(["messages", "latest", "--json"]), code: "not_found", status: 3)
    }

    // MARK: - Network share mount: refused before anything touches the network

    func testShareURLWithAPasswordIsRefused() throws {
        let result = try run(["disk", "mount", "smb://manu:secret@nas.invalid/share", "--json"])
        assertEnvelope(result, code: "usage", status: 64)
        XCTAssertFalse(result.stdout.contains("secret"), "the password is never echoed")
    }

    func testPasswordEnvThatIsNotSetIsRefused() throws {
        let result = try run(["disk", "mount", "smb://manu@nas.invalid/share", "--password-env", "MACOS_CLI_TEST_UNSET", "--json"],
                             environment: ["MACOS_CLI_TEST_UNSET": ""])
        assertEnvelope(result, code: "usage", status: 64)
    }

    // MARK: - Safari page JavaScript has its own capability

    func testSafariJSIsDeniedByDefaultEvenWithSafariExecute() throws {
        try writePolicy(["safari.execute": true])
        let result = try run(["safari", "js", "--url", "example.com", "document.title"])
        XCTAssertEqual(result.status, 4)
        XCTAssertTrue(result.stderr.hasPrefix("Error: 'safari.js' is denied"), result.stderr)
    }
}

extension CLITests {
    /// These reads use the real store only when the non-prompting doctor says it is available.
    private var messagingHome: [String:String] {
        ["HOME":FileManager.default.homeDirectoryForCurrentUser.path]
    }

    struct Precondition: Error, CustomStringConvertible { let description: String }

    /// The factory Mac grants Mail Automation; a Mac that does not fails here, by name, instead of passing quietly.
    private func requireMailPermission() throws {
        let doctor=try run(["doctor","--json"],environment:messagingHome)
        let areas=doctor.json?["areas"] as? [[String:Any]] ?? []
        guard areas.contains(where: { $0["area"] as? String == "automation.mail" && $0["granted"] as? Bool == true }) else {
            throw Precondition(description: "doctor reports missing Mail Automation permission")
        }
    }

    func testMailAccountsIncludeAllAddresses() throws {
        try requireMailPermission()
        let result=try run(["mail","accounts","--json","--wait","20"],environment:messagingHome)
        XCTAssertEqual(result.status,0)
        let rows=try JSONSerialization.jsonObject(with:Data(result.stdout.utf8)) as? [[String:Any]]
        XCTAssertNotNil(rows)
        XCTAssertTrue(rows?.allSatisfy { $0["id"] is String && $0["name"] is String && $0["addresses"] is [String] } == true)
    }

    func testUnknownMailSenderCannotSend() throws {
        try requireMailPermission()
        try writePolicy(["mail.send": false])
        let result=try run(["mail","send","--from","nobody@example.com","--to","reader@example.com","--subject","Sender rejection test","--wait","20","--json"])
        XCTAssertEqual(result.status,3)
        XCTAssertEqual(result.json?["error"] as? String,"sender_not_found")
        XCTAssertTrue(result.stderr.isEmpty)
    }

    /// An address one of this Mac's Mail accounts owns: MACOS_CLI_TEST_MAIL_FROM, else the first address
    /// `mail accounts` lists. The test draft it writes is deleted at once; nothing is ever sent.
    private func ownedTestSender() throws -> String {
        if let from = ProcessInfo.processInfo.environment["MACOS_CLI_TEST_MAIL_FROM"], !from.isEmpty { return from }
        let result = try run(["mail","accounts","--json","--wait","20"],environment:messagingHome)
        let rows = try JSONSerialization.jsonObject(with:Data(result.stdout.utf8)) as? [[String:Any]] ?? []
        guard let from = rows.lazy.compactMap({ ($0["addresses"] as? [String])?.first }).first else {
            throw Precondition(description: "no Mail account on this Mac owns an address")
        }
        return from
    }

    /// The senders of drafts with this subject, in every account's Drafts, deleting them when asked.
    private func draftSenders(subject: String, delete: Bool = false) throws -> [String] {
        let script = """
        const M=Application('Mail');const out=[];
        for(const a of M.accounts()) for(const b of a.mailboxes().filter(b=>/draft/i.test(b.name())))
          for(const m of b.messages.whose({subject:'\(subject)'})()){out.push(m.sender());\(delete ? "M.delete(m);" : "")}
        for(const o of M.outgoingMessages()) if(o.subject()==='\(subject)') out.push('outgoing:'+o.sender());
        JSON.stringify(out)
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return try JSONSerialization.jsonObject(with: data) as? [String] ?? []
    }

    /// Drafts are not sends: with mail.send denied, a draft from an owned address is saved
    /// unsent in that account's Drafts, with that sender.
    func testMailDraftWorksWhileSendIsDenied() throws {
        try requireMailPermission()
        let from = try ownedTestSender()
        try writePolicy(["mail.send": false])
        let subject = "macos-cli draft test \(UUID().uuidString)"
        defer { _ = try? draftSenders(subject: subject, delete: true) }
        let result = try run(["mail", "draft", "--from", from, "--to", "reader@example.com", "--subject", subject,
                              "--body", "A test draft, deleted at once.", "--wait", "60", "--json"])
        XCTAssertEqual(result.status, 0, result.stdout + result.stderr)
        XCTAssertEqual(result.json?["draft_created"] as? Bool, true)
        XCTAssertNotNil(result.json?["id"])
        XCTAssertNotNil(result.json?["account"] as? String)
        let senders = try draftSenders(subject: subject).filter { !$0.hasPrefix("outgoing:") }
        XCTAssertEqual(senders.count, 1, "one saved draft")
        XCTAssertTrue(senders.first?.lowercased().contains(from.lowercased()) == true, "\(senders)")
    }

    /// With mail.send denied, `mail send` from an owned address stops before Mail creates anything.
    func testMailSendDeniedCreatesNothing() throws {
        try requireMailPermission()
        let from = try ownedTestSender()
        try writePolicy(["mail.send": false])
        let subject = "macos-cli send denied test \(UUID().uuidString)"
        let result = try run(["mail", "send", "--from", from, "--to", "reader@example.com", "--subject", subject,
                              "--body", "Must not be sent.", "--wait", "60", "--json"])
        assertEnvelope(result, code: "capability_denied", status: 4)
        XCTAssertEqual(try draftSenders(subject: subject), [], "no draft and no outgoing message")
    }

    func testWhatsAppChatsReadLive() throws {
        let doctor=try run(["whatsapp","doctor","--json"],environment:messagingHome)
        guard doctor.json?["reader_ready"] as? Bool == true else { throw Precondition(description: "WhatsApp doctor reports missing reader access or store") }
        let result=try run(["whatsapp","chats","--json","--limit","3"],environment:messagingHome)
        XCTAssertEqual(result.status,0)
        let rows=try JSONSerialization.jsonObject(with:Data(result.stdout.utf8)) as? [[String:Any]]
        XCTAssertNotNil(rows)
        XCTAssertLessThanOrEqual(rows?.count ?? 4,3)
    }

    func testWhatsAppSendDefaultsToDenied() throws {
        let result=try run(["whatsapp","send","+15555550100","--text","Do not send","--json"])
        assertEnvelope(result,code:"capability_denied",status:4)
    }
}
