import SwiftUI

struct ModeChooserView: View {
    @EnvironmentObject private var store: AppStore
    var body: some View {
        WelcomeSpace(english:store.language == .en) { personal in
            store.enterProductMode(personal ? .vita : .opera)
        }
    }
}
