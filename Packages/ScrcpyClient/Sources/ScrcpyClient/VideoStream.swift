import Network

public typealias VideoFrame = MediaFrame

public actor VideoStream {
  private let conn: NWConnection

  public init(connection: NWConnection) {
    conn = connection
  }

  public func nextFrame() async throws -> VideoFrame {
    try await conn.readMediaFrame(video: true)
  }

  public func close() { conn.cancel() }
}
