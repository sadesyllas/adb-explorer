// Append this fixture to ADBExplorerApp.swift in a disposable signed probe.

import Vision

@MainActor
func renderM8GreekPortLabels(controller: DomainController) async throws -> [String] {
    let ports: Set<UInt16> = [15437, 15441]
    for _ in 0..<50 {
        if Set(controller.connection.servers.map(\.port)) == ports { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    let menu = ADBExplorerMenu(controller: controller)
        .environment(\.locale, Locale(identifier: "el_GR"))
        .foregroundStyle(.black)
        .background(.white)
        .preferredColorScheme(.light)
    let renderer = ImageRenderer(content: menu)
    renderer.scale = 3
    guard let image = renderer.cgImage else { throw CocoaError(.fileReadUnknown) }
    let request = VNRecognizeTextRequest()
    request.recognitionLanguages = ["en-US"]
    try VNImageRequestHandler(cgImage: image).perform([request])
    return request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
}
