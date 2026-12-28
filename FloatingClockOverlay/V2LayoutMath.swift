import CoreGraphics

struct V2BarPlacement {
    let origin: CGPoint
    let below: Bool
    let right: Bool
}

enum V2LayoutMath {
    /// Prefer the display containing the clock's center when it spans displays.
    static func screenIndex(windowFrame: CGRect, screenFrames: [CGRect]) -> Int? {
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        if let index = screenFrames.firstIndex(where: { $0.contains(center) }) { return index }
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (index, frame) in screenFrames.enumerated() {
            let overlap = frame.intersection(windowFrame)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestIndex = index
                bestArea = area
            }
        }
        return bestIndex
    }

    /// Places the detached control bar on the side farther from the screen
    /// edge, then clamps it to the visible frame. The same rule covers all four
    /// corners and every display.
    static func barPlacement(
        windowFrame: CGRect,
        visibleFrame: CGRect,
        barSize: CGSize,
        vertical: Bool,
        gap: CGFloat = 8,
        margin: CGFloat = 8
    ) -> V2BarPlacement {
        var origin = CGPoint.zero
        var below = true
        var right = true

        if vertical {
            let spaceRight = visibleFrame.maxX - windowFrame.maxX
            let spaceLeft = windowFrame.minX - visibleFrame.minX
            right = spaceRight >= barSize.width + gap + margin || spaceRight >= spaceLeft
            origin.x = right ? windowFrame.maxX + gap : windowFrame.minX - gap - barSize.width
            origin.y = windowFrame.midY - barSize.height / 2
        } else {
            let spaceBelow = windowFrame.minY - visibleFrame.minY
            let spaceAbove = visibleFrame.maxY - windowFrame.maxY
            below = spaceBelow >= barSize.height + gap + margin || spaceBelow >= spaceAbove
            origin.y = below ? windowFrame.minY - gap - barSize.height : windowFrame.maxY + gap
            origin.x = windowFrame.midX - barSize.width / 2
        }

        origin.x = min(max(origin.x, visibleFrame.minX + margin),
                       max(visibleFrame.minX + margin, visibleFrame.maxX - barSize.width - margin))
        origin.y = min(max(origin.y, visibleFrame.minY + margin),
                       max(visibleFrame.minY + margin, visibleFrame.maxY - barSize.height - margin))
        return V2BarPlacement(origin: origin, below: below, right: right)
    }
}
