
extension ADBLocalServerDiscoveryTests {
    func testM13MalformedFollowupDoesNotEraseKnownForwardEvidence() async throws {
        let forward = try ScriptedADBPeer(verification() + verification())
        try await forward.start()
        let origin = try ScriptedADBPeer(
            verification(forwards: "fixture tcp:\(forward.port) tcp:5555\n")
            + [service("host:version", "OKAY0004junk")]
        )
        try await origin.start()
        let ports: Set<UInt16> = [origin.port, forward.port]
        let discovery = ADBLocalServerDiscovery(allowedPorts: ports)
        let initial = await discovery.servers(knownPorts: ports)
        let following = await discovery.servers(knownPorts: ports)
        XCTAssertEqual(initial.map(\.port), [origin.port])
        XCTAssertTrue(following.isEmpty)
        await origin.close()
        await forward.close()
    }
}
