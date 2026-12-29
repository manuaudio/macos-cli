import ArgumentParser
import Foundation
import MacCLICore

// Photos control via JXA. May require Automation permission for Photos.

struct PhotosCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "photos",
        abstract: "Apple Photos — list albums, search photos",
        subcommands: [Albums.self, Search.self, Recent.self, Export.self, AddToAlbum.self, Delete.self]
    )

    // MARK: - Albums

    struct Albums: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List all photo albums")
        @Flag(name: .long, help: "Output JSON") var json = false

        func run() throws {
            try Auth.check("photos.read")
            let script = """
            const Photos = Application('Photos');
            const out = Photos.albums().map(a => {
                try { return {name: a.name(), count: a.mediaItems().length}; }
                catch(e) { return null; }
            }).filter(Boolean);
            JSON.stringify(out);
            """
            let raw = Process.capture(args: ["/usr/bin/osascript", "-l", "JavaScript", "-e", script], timeout: 10, fallback: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, let data = raw.data(using: .utf8),
                  let albums = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw CLIFailure.appError("Could not read Photos — check Automation permission for Photos in System Settings\n\(raw.prefix(200))")
            }
            if json {
                printJSON(albums)
            } else {
                for a in albums {
                    let name  = a["name"]  as? String ?? ""
                    let count = a["count"] as? Int ?? 0
                    print("\(name)  (\(count) items)")
                }
                print("\(albums.count) album(s)")
            }
        }
    }

    // MARK: - Search

    struct Search: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Search photos by keyword")

        @Argument(help: "Search query (searches titles and descriptions)")
        var query: String

        @Option(name: .long, help: "Max results (default: 20)") var limit: Int = 20
        @Flag(name: .long, help: "Output JSON") var json = false

        func run() throws {
            try Auth.check("photos.read")
            let escaped = jxaEscape(query)
            let script = """
            const Photos = Application('Photos');
            const q = '\(escaped)'.toLowerCase();
            const results = [];
            Photos.mediaItems().slice(0, 2000).forEach(item => {
                try {
                    const name = (item.filename() || '').toLowerCase();
                    const desc = (item.description ? item.description() || '' : '').toLowerCase();
                    if (name.includes(q) || desc.includes(q)) {
                        results.push({
                            filename: item.filename(),
                            date: item.date() ? item.date().toISOString().split('T')[0] : '',
                            description: item.description ? (item.description() || '').substring(0, 100) : ''
                        });
                    }
                } catch(e) {}
            });
            JSON.stringify(results.slice(0, \(limit)));
            """
            guard let rawOpt = Process.capture(args: ["/usr/bin/osascript", "-l", "JavaScript", "-e", script], timeout: 45),
                  !rawOpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIFailure.timeout("Photos search timed out — large libraries may take longer. Try a more specific query.")
            }
            let raw = rawOpt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = raw.data(using: .utf8),
                  let photos = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw CLIFailure.appError("Could not search Photos — check Automation permission\n\(raw.prefix(200))")
            }
            if json {
                printJSON(photos)
            } else {
                for p in photos {
                    let fn   = p["filename"] as? String ?? ""
                    let date = p["date"]     as? String ?? ""
                    let desc = p["description"] as? String ?? ""
                    print("[\(date)] \(fn)")
                    if !desc.isEmpty { print("  \(desc)") }
                }
                print("\(photos.count) result(s)")
            }
        }
    }

    // MARK: - Export

    struct Export: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "export", abstract: "Export photo(s) to a directory")

        @Option(name: .long, help: "Photo filename or title to find (partial match)")
        var name: String?

        @Option(name: .long, help: "Photo id, exactly as `photos recent --json` lists it (one item, never a lookalike)")
        var id: String?

        @Option(name: .long, help: "Destination directory path (default: ~/Desktop)") var to: String = "~/Desktop"
        @Option(name: .long, help: "Max photos to export (default: 1)") var limit: Int = 1
        @Flag(name: .long, help: "Output JSON") var json = false

        func validate() throws {
            if (name == nil) == (id == nil) {
                throw ValidationError("Give --name or --id, one of them.")
            }
        }

        func run() throws {
            try Auth.check("photos.read")
            let destDir = (to as NSString).expandingTildeInPath
            let escapedDir = jxaEscape(destDir)
            let match = id.map { "item.id() === '\(jxaEscape($0))'" }
                ?? "(item.filename() || '').toLowerCase().includes('\(jxaEscape(name ?? ""))'.toLowerCase())"
            let script = """
            const Photos = Application('Photos');
            const matches = Photos.mediaItems().filter(item => {
                try { return \(match); }
                catch(e) { return false; }
            }).slice(0, \(limit));
            if (matches.length === 0) { JSON.stringify({exported: 0, to: '\(escapedDir)'}); }
            else {
                Photos.export(matches, {to: Path('\(escapedDir)')});
                JSON.stringify({exported: matches.length, to: '\(escapedDir)'});
            }
            """
            guard let rawOpt = Process.capture(args: ["/usr/bin/osascript", "-l", "JavaScript", "-e", script], timeout: 15),
                  !rawOpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIFailure.timeout("Photos export timed out — check Automation permission for Photos in System Settings")
            }
            let raw = rawOpt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = raw.data(using: .utf8),
                  let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CLIFailure.appError("Could not export Photos — check Automation permission\n\(raw.prefix(200))")
            }
            let exported = result["exported"] as? Int ?? 0
            let toPath   = result["to"] as? String ?? destDir
            if exported == 0 {
                throw CLIFailure.notFound("No photos found matching '\(id ?? name ?? "")'")
            }
            if json {
                printJSON(result)
            } else {
                print("Exported \(exported) photo(s) to \(toPath)")
            }
        }
    }

    // MARK: - AddToAlbum

    struct AddToAlbum: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "add-to-album", abstract: "Add a photo to an album")

        @Option(name: .long, help: "Photo name or filename (partial match)")
        var name: String

        @Option(name: .long, help: "Album name to add to")
        var album: String

        @Flag(name: .long, help: "Output JSON") var json = false

        func run() throws {
            try Auth.check("photos.write")
            let escapedName  = jxaEscape(name)
            let escapedAlbum = jxaEscape(album)
            let script = """
            try {
            const Photos = Application('Photos');
            const qPhoto = '\(escapedName)'.toLowerCase();
            const qAlbum = '\(escapedAlbum)'.toLowerCase();
            const photo = Photos.mediaItems().find(item => {
                try { return (item.filename() || '').toLowerCase().includes(qPhoto); }
                catch(e) { return false; }
            });
            if (!photo) { JSON.stringify({ok:false, error:'no-photo'}); }
            else {
                const targetAlbum = Photos.albums().find(a => {
                    try { return (a.name() || '').toLowerCase().includes(qAlbum); }
                    catch(e) { return false; }
                });
                if (!targetAlbum) { JSON.stringify({ok:false, error:'no-album'}); }
                else {
                    Photos.add([photo], {to: targetAlbum});
                    JSON.stringify({ok:true, result:'added'});
                }
            }
            } catch(e) { JSON.stringify({ok:false, error: String(e&&e.message?e.message:e)}); }
            """
            let raw = Process.capture(args: ["/usr/bin/osascript", "-l", "JavaScript", "-e", script], timeout: 15, fallback: "")
            guard let env = parseJXAEnvelope(raw) else {
                throw CLIFailure.appError("Could not add photo to album\n\(raw.prefix(200))")
            }
            if !env.ok {
                if env.error == "no-photo" {
                    throw CLIFailure.notFound("No photo found matching '\(name)'")
                } else if env.error == "no-album" {
                    throw CLIFailure.notFound("No album found matching '\(album)'")
                }
                throw CLIFailure.appError("Could not add photo to album\n\(env.error)")
            }
            if json {
                printJSON(["added": true])
            } else {
                print("Added '\(name)' to album '\(album)'")
            }
        }
    }

    // MARK: - Delete

    struct Delete: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete photo(s) from the library")

        @Option(name: .long, help: "Photo name or filename (partial match)")
        var name: String

        @Option(name: .long, help: "Max photos to delete (default: 1, safety limit)") var limit: Int = 1
        @Flag(name: .long, help: "Output JSON") var json = false

        func run() throws {
            try Auth.check("photos.delete")
            let escapedName = jxaEscape(name)
            let script = """
            const Photos = Application('Photos');
            const q = '\(escapedName)'.toLowerCase();
            const matches = Photos.mediaItems().filter(item => {
                try { return (item.filename() || '').toLowerCase().includes(q); }
                catch(e) { return false; }
            }).slice(0, \(limit));
            if (matches.length === 0) { JSON.stringify({deleted: 0}); }
            else {
                Photos.delete(matches);
                JSON.stringify({deleted: matches.length});
            }
            """
            guard let rawOpt = Process.capture(args: ["/usr/bin/osascript", "-l", "JavaScript", "-e", script], timeout: 15),
                  !rawOpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIFailure.timeout("Photos delete timed out — check Automation permission for Photos in System Settings")
            }
            let raw = rawOpt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = raw.data(using: .utf8),
                  let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CLIFailure.appError("Could not delete from Photos — check Automation permission\n\(raw.prefix(200))")
            }
            let deleted = result["deleted"] as? Int ?? 0
            if deleted == 0 {
                throw CLIFailure.notFound("No photos found matching '\(name)'")
            }
            if json {
                printJSON(result)
            } else {
                print("Deleted \(deleted) photo(s)")
            }
        }
    }

    // MARK: - Recent

    struct Recent: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List recently added photos (JSON: id, name, description, keywords, location [lat, lon])")

        @Option(name: .long, help: "Number of recent items (default: 10)") var limit: Int = 10
        @Flag(name: .long, help: "Output JSON") var json = false

        func run() throws {
            try Auth.check("photos.read")
            let script = """
            const Photos = Application('Photos');
            const items = Photos.mediaItems().slice(-\(limit)).reverse();
            const out = items.map(item => {
                try {
                    const loc = item.location();
                    return {
                        id: item.id(),
                        filename: item.filename(),
                        name: item.name() || '',
                        description: item.description() || '',
                        keywords: item.keywords() || [],
                        location: loc && loc[0] !== null && loc[0] !== undefined ? loc : null,
                        date: item.date() ? item.date().toISOString().split('T')[0] : '',
                        width: item.width ? item.width() : 0,
                        height: item.height ? item.height() : 0
                    };
                } catch(e) { return null; }
            }).filter(Boolean);
            JSON.stringify(out);
            """
            guard let rawOpt = Process.capture(args: ["/usr/bin/osascript", "-l", "JavaScript", "-e", script], timeout: 30),
                  !rawOpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CLIFailure.timeout("Photos timed out — check Automation permission for Photos in System Settings")
            }
            let raw = rawOpt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = raw.data(using: .utf8),
                  let photos = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw CLIFailure.appError("Could not read Photos — check Automation permission\n\(raw.prefix(200))")
            }
            if json {
                printJSON(photos)
            } else {
                for p in photos {
                    let fn   = p["filename"] as? String ?? ""
                    let date = p["date"]     as? String ?? ""
                    let w    = p["width"]  as? Int ?? 0
                    let h    = p["height"] as? Int ?? 0
                    print("[\(date)] \(fn)  \(w > 0 ? "\(w)×\(h)" : "")")
                }
                print("\(photos.count) recent item(s)")
            }
        }
    }
}
