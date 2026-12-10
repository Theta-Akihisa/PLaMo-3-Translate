// Runs the real PlamoTranslateCore `PDFTextReflow` over extracted page texts.
// Built by bench.py together with apple/PlamoTranslateKit/Sources/PlamoTranslateCore/PDFTextReflow.swift:
//   swiftc -O PDFTextReflow.swift main.swift -o reflow-runner
// stdin:  {"docs": [{"id": "...", "pages": ["page 1 text", ...]}, ...]}
// stdout: {"<id>": "reflowed text", ...}
import Foundation

let input = FileHandle.standardInput.readDataToEndOfFile()
guard let root = try JSONSerialization.jsonObject(with: input) as? [String: Any],
      let docs = root["docs"] as? [[String: Any]] else {
    FileHandle.standardError.write("bad input\n".data(using: .utf8)!)
    exit(1)
}
var out: [String: String] = [:]
for d in docs {
    guard let id = d["id"] as? String, let pages = d["pages"] as? [String] else { continue }
    out[id] = PDFTextReflow.paragraphs(fromPages: pages)
}
let data = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
FileHandle.standardOutput.write(data)
