import Foundation
import Testing
@testable import OrcaCore
@testable import OrcaProtocol

@Test func attachmentRestartUsesSamePasteIDAndByteOffsets() async throws {
    let fake = UploadHost(mode: .interrupt)
    let client = AttachmentClient { try await fake.call($0, $1, mutating: $2) }
    let bytes = Data(repeating: 7, count: AttachmentClient.chunkBytes + 3)
    let pasteID = try #require(UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
    let stored = try await client.upload(session: "chat", name: "test.txt", bytes: bytes, image: false, pasteID: pasteID)
    #expect(stored.byteLength == bytes.count)
    #expect(await fake.startIDs == [pasteID.uuidString, pasteID.uuidString])
    #expect(await fake.offsets == [0, 0, 393_216])
    #expect(await fake.chunkSizes == [393_216, 393_216, 3])
    #expect(await fake.aborts == 1)
    #expect(await fake.commits == 1)
    let send = try AgentWire.sendFields("review", attachments: [stored])
    #expect(send["body"]?["blocks"].array?.first?["text"].string?.contains("@/") == true)
}

@Test func attachmentLostCommitReconcilesAndCancellationAborts() async throws {
    let replay = UploadHost(mode: .lostCommit)
    let client = AttachmentClient { try await replay.call($0, $1, mutating: $2) }
    let stored = try await client.upload(session: "chat", name: "empty.txt", bytes: Data(), image: true, pasteID: UUID())
    #expect(stored.byteLength == 0)
    #expect(await replay.offsets == [0])
    #expect(await replay.commits == 1)
    #expect(await replay.aborts == 1)
    let body = try AgentWire.sendFields("", attachments: [stored])
    #expect(body["body"]?["blocks"].array?.first?["type"] == .string("image-ref"))

    let canceled = UploadHost(mode: .cancel)
    let abortable = AttachmentClient { try await canceled.call($0, $1, mutating: $2) }
    await #expect(throws: CancellationError.self) {
        try await abortable.upload(session: "chat", name: "stop.txt", bytes: Data([1]), image: false, pasteID: UUID())
    }
    #expect(await canceled.aborts == 1)
    #expect(await canceled.commits == 0)
}

private actor UploadHost {
    enum Mode { case interrupt, lostCommit, cancel }
    let mode: Mode
    private(set) var startIDs: [String] = []
    private(set) var offsets: [Int] = []
    private(set) var chunkSizes: [Int] = []
    private(set) var commits = 0
    private(set) var aborts = 0
    private var size = 0

    init(mode: Mode) { self.mode = mode }

    func call(_ method: String, _ params: JSON, mutating: Bool) throws -> JSON {
        guard mutating else { throw OrcaError.disconnected }
        switch method {
        case "agentSessionAttachment.uploadStart":
            startIDs.append(params["pasteId"].string ?? "")
            size = params["byteLength"].int ?? 0
            if mode == .lostCommit, commits == 1 { return .object(["uploadId": .string("id"), "committed": result]) }
            return .object(["uploadId": .string("id")])
        case "agentSessionAttachment.uploadAppend":
            offsets.append(params["offset"].int ?? -1)
            chunkSizes.append(Data(base64Encoded: params["contentBase64"].string ?? "")?.count ?? -1)
            if mode == .cancel { throw CancellationError() }
            if mode == .interrupt, offsets.count == 1 { throw OrcaError.deliveryUnknown }
        case "agentSessionAttachment.uploadCommit":
            commits += 1
            if mode == .lostCommit { throw OrcaError.deliveryUnknown }
            return result
        case "agentSessionAttachment.uploadAbort": aborts += 1
        default: throw OrcaError.disconnected
        }
        return .object([:])
    }

    private var result: JSON {
        .object(["path": .string("/host/agent-session-attachments/12345678-1234-1234-1234-123456789abc/test.txt"),
                 "name": .string("test.txt"), "byteLength": .integer(size)])
    }
}
