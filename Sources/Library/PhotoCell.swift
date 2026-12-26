import SwiftUI

/// One photo with its marks, for small strips (the board's tray). The library grid draws its own.
struct PhotoCell: View {
    let item: PhotoItem
    let api: API?
    let onPhone: Bool
    let selecting: Bool
    let selected: Bool

    var body: some View {
        RemoteImage(request: api?.thumb(item))
            .opacity(item.rating < 0 ? 0.35 : 1)
            .overlay(alignment: .bottomLeading) {
                if item.rating > 0 {
                    Text(String(repeating: "★", count: item.rating)).font(.system(size: 8)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 1).padding(4)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if onPhone {
                    PhoneBadge(id: item.id)
                }
            }
            .overlay(alignment: .topLeading) {
                if selecting {
                    Star().fill(selected ? Theme.red : Color.clear)
                        .overlay(Star().stroke(selected ? Theme.red : .white, lineWidth: 1.4))
                        .frame(width: 18, height: 18).shadow(color: .black.opacity(0.4), radius: 1).padding(6)
                }
            }
            .overlay { if selected { Rectangle().stroke(Theme.red, lineWidth: 3) } }
    }
}
