import AppKit
import PDFKit
import SwiftUI

struct VisualCropSession: Equatable {
    var insets: CropInsets = CropInsets()
    var scope: CropScope = .current
}

/// Interactive canvas crop overlay displaying a dark outside scrim, cobalt crop rectangle,
/// 4 corner handles + 4 edge handles, live dimensions readout, and Editorial Studio action bar.
struct VisualCropOverlay: View {
    @Bindable var pdf: PDFController
    let reader: ReadingView
    @State private var dragStartInsets: CropInsets?

    private enum Handle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    var body: some View {
        if let session = pdf.presentation.cropSession,
           let page = reader.currentPage ?? (try? pdf.page(pdf.pageNumber)),
           let geometry = try? PageGeometryEngine(page) {
            GeometryReader { geo in
                let pageDisplaySize = geometry.displayedSize
                let pageViewRect = convertedPageRect(page: page, in: geo.size)
                if pageViewRect.width > 20, pageViewRect.height > 20,
                   pageDisplaySize.width > 1, pageDisplaySize.height > 1 {
                    let ptToViewX = pageViewRect.width / pageDisplaySize.width
                    let ptToViewY = pageViewRect.height / pageDisplaySize.height
                    let cropRect = CGRect(
                        x: pageViewRect.minX + CGFloat(session.insets.left) * ptToViewX,
                        y: pageViewRect.minY + CGFloat(session.insets.top) * ptToViewY,
                        width: max(20, pageViewRect.width - CGFloat(session.insets.left + session.insets.right) * ptToViewX),
                        height: max(20, pageViewRect.height - CGFloat(session.insets.top + session.insets.bottom) * ptToViewY)
                    )
                    let resultW = max(36, Int(round(pageDisplaySize.width - CGFloat(session.insets.left + session.insets.right))))
                    let resultH = max(36, Int(round(pageDisplaySize.height - CGFloat(session.insets.top + session.insets.bottom))))

                    ZStack(alignment: .topLeading) {
                        // Dimmed outside scrim around the crop rectangle using even-odd fill.
                        Path { path in
                            path.addRect(CGRect(origin: .zero, size: geo.size))
                            path.addRect(cropRect)
                        }
                        .fill(Color.black.opacity(0.42), style: FillStyle(eoFill: true))
                        .allowsHitTesting(false)

                        // Rule-of-thirds guides + crisp cobalt border.
                        Path { path in
                            for i in 1...2 {
                                let x = cropRect.minX + cropRect.width * CGFloat(i) / 3
                                path.move(to: CGPoint(x: x, y: cropRect.minY))
                                path.addLine(to: CGPoint(x: x, y: cropRect.maxY))
                                let y = cropRect.minY + cropRect.height * CGFloat(i) / 3
                                path.move(to: CGPoint(x: cropRect.minX, y: y))
                                path.addLine(to: CGPoint(x: cropRect.maxX, y: y))
                            }
                        }
                        .stroke(Color.white.opacity(0.32), style: StrokeStyle(lineWidth: 0.75, dash: [4, 3]))
                        .allowsHitTesting(false)

                        Rectangle()
                            .path(in: cropRect)
                            .stroke(DesignTokens.accentPrimary, lineWidth: 1.75)
                            .allowsHitTesting(false)

                        // Live dimensions badge
                        Text("\(resultW) × \(resultH) pt")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(DesignTokens.accentPrimary.opacity(0.92), in: Capsule())
                            .position(x: cropRect.midX, y: max(22, cropRect.minY - 14))
                            .allowsHitTesting(false)

                        // 8 draggable handles
                        ForEach(Handle.allCases, id: \.self) { handle in
                            let pos = position(for: handle, in: cropRect)
                            handleView(for: handle)
                                .position(pos)
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { value in
                                            if dragStartInsets == nil { dragStartInsets = session.insets }
                                            guard let base = dragStartInsets else { return }
                                            let dxPt = Double(value.translation.width / max(0.01, ptToViewX))
                                            let dyPt = Double(value.translation.height / max(0.01, ptToViewY))
                                            updateInsets(base: base, handle: handle, dxPt: dxPt, dyPt: dyPt,
                                                         pageSize: pageDisplaySize)
                                        }
                                        .onEnded { _ in dragStartInsets = nil }
                                )
                        }
                    }
                    .overlay(alignment: .bottom) {
                        cropControlBar(session: session)
                            .padding(.bottom, 18)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func handleView(for handle: Handle) -> some View {
        let isCorner = [.topLeft, .topRight, .bottomLeft, .bottomRight].contains(handle)
        let size: CGSize = isCorner
            ? CGSize(width: 11, height: 11)
            : ([.top, .bottom].contains(handle) ? CGSize(width: 22, height: 7) : CGSize(width: 7, height: 22))
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(Color.white)
            .overlay(RoundedRectangle(cornerRadius: 2.5, style: .continuous).stroke(DesignTokens.accentPrimary, lineWidth: 1.5))
            .frame(width: size.width, height: size.height)
            .shadow(color: .black.opacity(0.24), radius: 2, y: 1)
            .contentShape(Rectangle().inset(by: -8))
    }

    private func cropControlBar(session: VisualCropSession) -> some View {
        HStack(spacing: 10) {
            Picker("范围", selection: Binding(
                get: { pdf.presentation.cropSession?.scope ?? .current },
                set: { pdf.presentation.cropSession?.scope = $0 }
            )) {
                ForEach(CropScope.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
            .frame(width: 96)

            Divider().frame(height: 16)

            Button("恢复原边界") {
                pdf.attempt { try pdf.resetCrop(scope: session.scope) }
                pdf.presentation.cropSession = nil
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("数值微调…") {
                pdf.presentation.cropSession = nil
                pdf.sheet = .crop
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("取消") {
                pdf.presentation.cropSession = nil
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("应用裁剪") {
                pdf.attempt { try pdf.applyCrop(session.insets, scope: session.scope) }
                pdf.presentation.cropSession = nil
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.primary.opacity(0.14), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }

    private func convertedPageRect(page: PDFPage, in containerSize: CGSize) -> CGRect {
        let raw = reader.convert(page.bounds(for: reader.displayBox), from: page)
        if reader.isFlipped { return raw }
        return CGRect(x: raw.minX, y: containerSize.height - raw.maxY, width: raw.width, height: raw.height)
    }

    private func position(for handle: Handle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: CGPoint(x: rect.minX, y: rect.minY)
        case .top: CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: CGPoint(x: rect.maxX, y: rect.minY)
        case .right: CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: CGPoint(x: rect.minX, y: rect.maxY)
        case .left: CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func updateInsets(base: CropInsets, handle: Handle, dxPt: Double, dyPt: Double, pageSize: CGSize) {
        var next = base
        let minDim = 36.0
        let maxW = Double(pageSize.width)
        let maxH = Double(pageSize.height)

        if [.topLeft, .left, .bottomLeft].contains(handle) {
            next.left = max(0, min(maxW - next.right - minDim, base.left + dxPt))
        }
        if [.topRight, .right, .bottomRight].contains(handle) {
            next.right = max(0, min(maxW - next.left - minDim, base.right - dxPt))
        }
        if [.topLeft, .top, .topRight].contains(handle) {
            next.top = max(0, min(maxH - next.bottom - minDim, base.top + dyPt))
        }
        if [.bottomLeft, .bottom, .bottomRight].contains(handle) {
            next.bottom = max(0, min(maxH - next.top - minDim, base.bottom - dyPt))
        }
        pdf.presentation.cropSession?.insets = next
    }
}
