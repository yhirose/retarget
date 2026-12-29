/// Whole rows of one plane of one rect that lie next to each other in a frame
/// payload, ready to be copied into that plane's texture.
public struct RowRun: Equatable, Sendable {
    public var rect: PixelRect
    /// The CbCr plane (half size, 2 bytes per 2x2 pixels) rather than Y.
    public var chroma: Bool
    /// The first row, counted within the rect's plane.
    public var firstRow: Int
    public var rows: Int
    public var payloadOffset: Int

    public init(rect: PixelRect, chroma: Bool, firstRow: Int, rows: Int, payloadOffset: Int) {
        self.rect = rect; self.chroma = chroma; self.firstRow = firstRow
        self.rows = rows; self.payloadOffset = payloadOffset
    }

    /// Bytes per row in the payload; the same for both planes.
    public var bytesPerRow: Int { rect.width }
}

/// Follows a frame payload as it arrives (each rect's Y rows, then its CbCr
/// rows, all rect.width bytes long) and hands out the rows that are complete,
/// so they can be used before the rest has arrived.
public struct PayloadCursor {
    private let rects: [PixelRect]
    private var rectIndex = 0
    private var chroma = false
    private var row = 0
    private var offset = 0

    public init(rects: [PixelRect]) {
        self.rects = rects
    }

    /// True once every row has been handed out.
    public var isComplete: Bool { rectIndex == rects.count }

    /// The rows completed now that the first `received` bytes are in,
    /// which were not handed out before.
    public mutating func advance(to received: Int) -> [RowRun] {
        var runs: [RowRun] = []
        while rectIndex < rects.count {
            let rect = rects[rectIndex]
            let planeRows = chroma ? rect.height / 2 : rect.height
            let rows = min(planeRows - row, max(0, received - offset) / rect.width)
            guard rows > 0 else { break }
            runs.append(RowRun(rect: rect, chroma: chroma, firstRow: row, rows: rows, payloadOffset: offset))
            row += rows
            offset += rows * rect.width
            if row == planeRows {
                row = 0
                if chroma { rectIndex += 1 }
                chroma.toggle()
            }
        }
        return runs
    }
}

/// Where part of a frame payload lies in the captured 4:2:0 picture: a run of
/// bytes in its Y plane (0) or its CbCr plane (1).
public struct PlaneSegment: Equatable, Sendable {
    public var plane: Int
    public var offset: Int
    public var length: Int
    public init(plane: Int, offset: Int, length: Int) {
        self.plane = plane; self.offset = offset; self.length = length
    }
}

/// The payload for `rects`, in wire order (each rect's Y rows, then its CbCr
/// rows), as runs of the planes it is read from, so it can be sent straight
/// out of the picture. Rows that follow each other in memory, as across a
/// full-width rect, come as one run.
public func payloadSegments(_ rects: [PixelRect], lumaStride: Int, chromaStride: Int) -> [PlaneSegment] {
    var segments: [PlaneSegment] = []
    func add(_ plane: Int, _ offset: Int, _ length: Int) {
        if let last = segments.last, last.plane == plane, last.offset + last.length == offset {
            segments[segments.count - 1].length += length
        } else {
            segments.append(PlaneSegment(plane: plane, offset: offset, length: length))
        }
    }
    for r in rects {
        for row in r.y..<(r.y + r.height) {
            add(0, row * lumaStride + r.x, r.width)
        }
        // One CbCr pair (2 bytes) per 2x2 pixels: byte x of a chroma row is
        // pixel column x.
        for row in (r.y / 2)..<((r.y + r.height) / 2) {
            add(1, row * chromaStride + r.x, r.width)
        }
    }
    return segments
}
