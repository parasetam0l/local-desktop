import SwiftUI

extension View {
    /// A sheet on an iPhone. On an iPad, where a sheet is a large fixed page whatever it
    /// holds, a popover of `padSize` next to the control that opened it.
    ///
    /// With `padMinHeight` the popover is only as tall as its content, from that height
    /// up to `padSize.height`; without it, it is always `padSize.height` tall.
    @ViewBuilder
    func adaptiveSheet<Content: View>(isPresented: Binding<Bool>, padSize: CGSize,
                                      padMinHeight: CGFloat? = nil,
                                      @ViewBuilder content: @escaping () -> Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            popover(isPresented: isPresented) {
                if let padMinHeight {
                    content()
                        .frame(width: padSize.width)
                        .frame(minHeight: padMinHeight, maxHeight: padSize.height, alignment: .top)
                } else {
                    content().frame(width: padSize.width, height: padSize.height)
                }
            }
        } else {
            sheet(isPresented: isPresented, content: content)
        }
    }
}
