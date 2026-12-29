import Foundation
import BozhouCore
import BozhouExtensions

private let providerID = "fixture.metadata"

extension CoreTests {
    func testMetadataPersistence() throws {
        var host = Host(name: "fixture-node", address: "192.0.2.8")
        let paths = try AppPaths(root: root.appendingPathComponent("metadata"))
        let store = try Store(url: paths.database)
        let other = try Store(url: paths.database)
        var oldJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as! [String: Any]
        for key in ["metadataBindings", "metadataSnapshots", "metadataLayouts"] { oldJSON[key] = nil }
        let legacy = try JSONDecoder().decode(Host.self, from: JSONSerialization.data(withJSONObject: oldJSON))
        XCTAssertEqual(legacy.metadataSnapshots, [:])
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).plugins.isEmpty)
        try store.save(host)
        let draft = host
        let snapshot = MetadataSnapshot(providerID: providerID, subjectKey: MetadataSubject(host: host, providerID: providerID).key,
                                        resourceID: "fixture-node", region: "test-region", accountID: "100", environment: "test",
                                        fields: [.init(id: "future/value", title: "Future property", value: "new")], notices: [])
        try other.savePassword("changed-by-helper", hostID: host.id)
        XCTAssertTrue(try store.saveMetadata(snapshot, hostID: host.id))
        host = try XCTUnwrap(other.list(Host.self).first)
        XCTAssertEqual(host.password, "changed-by-helper")
        XCTAssertEqual(host.metadataSnapshot(for: providerID), snapshot)
        var edited = draft; edited.notes = "edited while fetching"; edited.password = host.password
        var layout = MetadataLayout()
        layout.hidden = ["future/value"]; layout.order = ["future/value"]
        edited.metadataLayouts[providerID] = layout
        try store.saveHostPreservingObservations(edited)
        host = try XCTUnwrap(other.list(Host.self).first)
        XCTAssertEqual(host.metadataSnapshot(for: providerID), snapshot)
        XCTAssertEqual(host.metadataLayouts[providerID], layout)
        XCTAssertEqual(host.notes, edited.notes)
        var settings = AppSettings(); var config = PluginSettings(); config.layout = layout
        settings.plugins[providerID] = config
        try store.saveSettings(settings)
        XCTAssertEqual(try other.loadSettings(), settings)
        let archive = root.appendingPathComponent("metadata.bozhoubackup")
        try WorkspaceBackup.capture(store: store, paths: paths).write(to: archive)
        let restored = try WorkspaceBackup.read(from: archive).restore(to: root.appendingPathComponent("metadata-restored"))
        XCTAssertEqual(try Store(url: restored.database).list(Host.self).first, host)
        XCTAssertEqual(try Store(url: restored.database).loadSettings(), settings)
        host.address = "192.0.2.9"; try other.save(host)
        XCTAssertTrue(try !store.saveMetadata(snapshot, hostID: host.id))
        XCTAssertNil(host.metadataSnapshot(for: providerID))
        try other.delete(Host.self, id: host.id)
        XCTAssertTrue(try !store.saveMetadata(snapshot, hostID: host.id))
        XCTAssertTrue(try store.list(Host.self).isEmpty)
        let fields = ["a", "b", "c"].map { MetadataField(id: $0, title: $0, value: $0) }
        layout = MetadataLayout(); layout.hidden = ["b"]; layout.move("c", by: -1, fields: fields)
        XCTAssertEqual(layout.arrange(fields, includeHidden: true).map(\.id), ["a", "c", "b"])
        XCTAssertEqual(layout.arrange(fields).map(\.id), ["a", "c"])
        XCTAssertEqual(layout.arrange(fields + [.init(id: "new", title: "new", value: "")]).map(\.id), ["a", "c", "new"])
    }
}

enum MetadataTests {
    static func run() async throws {
        let host = Host(name: "fixture-node", address: "192.0.2.8")
        let snapshot = MetadataSnapshot(providerID: providerID, subjectKey: MetadataSubject(host: host, providerID: providerID).key,
                                        resourceID: "fixture-node", region: "", accountID: "", environment: "", fields: [], notices: [])
        var settings = PluginSettings(); settings.enabled = true
        try await testCoordinator(host: host, snapshot: snapshot, settings: settings)
    }
    @MainActor static func testCoordinator(host: BozhouCore.Host, snapshot: MetadataSnapshot, settings: PluginSettings) async throws {
        let gate = MetadataGate(snapshot: snapshot)
        let coordinator = MetadataCoordinator(providers: [gate])
        var received = 0
        coordinator.onSnapshot = { _, _ in received += 1 }
        coordinator.request(host)
        try await Task.sleep(for: .milliseconds(20))
        let initialCount = await gate.count
        XCTAssertEqual(initialCount, 0)
        coordinator.configure([providerID: settings])
        coordinator.request(host); coordinator.request(host)
        try await wait { await gate.count == 1 }
        coordinator.configure([:])
        await gate.release()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(received, 0)
        XCTAssertTrue(coordinator.statuses.isEmpty)
        coordinator.configure([providerID: settings])
        coordinator.request(host)
        try await wait { await gate.count == 2 }
        coordinator.cancel(hostID: host.id)
        await gate.release()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(received, 0)
        coordinator.request(host)
        try await wait { await gate.count == 3 }
        await gate.release()
        try await wait { @MainActor in received == 1 }
        let second = BozhouCore.Host(name: "second", address: "192.0.2.2")
        let third = BozhouCore.Host(name: "third", address: "192.0.2.3")
        coordinator.request(host, force: true)
        coordinator.request(second)
        coordinator.request(third)
        coordinator.request(third, priority: true)
        try await wait { await gate.count == 4 }
        await gate.release()
        try await wait { await gate.count == 5 }
        let nextID = await gate.subjectIDs.last
        XCTAssertEqual(nextID, third.id)
        await gate.release()
        try await wait { await gate.count == 6 }
        let lastID = await gate.subjectIDs.last
        XCTAssertEqual(lastID, second.id)
        coordinator.cancelAll() // Workspace replacement while a provider still has a late reply.
        await gate.release()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(received, 3)
        XCTAssertTrue(coordinator.statuses.isEmpty)
        coordinator.cancelAll()
        print("PASS metadata queue: opt-in, deduplication, disable/delete late replies, successful delivery")
    }
    private static func wait(_ predicate: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw BozhouError.invalid("Metadata test timed out")
    }
}

private actor MetadataGate: HostMetadataProvider {
    nonisolated var id: String { providerID }
    nonisolated var title: String { "Fixture" }
    var count = 0
    var subjectIDs: [UUID] = []
    let snapshot: MetadataSnapshot
    var continuation: CheckedContinuation<Void, Never>?
    init(snapshot: MetadataSnapshot) { self.snapshot = snapshot }
    func fetch(_ subject: MetadataSubject, settings: PluginSettings) async throws -> MetadataSnapshot {
        count += 1
        subjectIDs.append(subject.hostID)
        await withCheckedContinuation { continuation = $0 }
        // Intentionally ignores cancellation to exercise the lifecycle guard.
        var reply = snapshot; reply.subjectKey = subject.key
        return reply
    }
    func release() { continuation?.resume(); continuation = nil }
}
