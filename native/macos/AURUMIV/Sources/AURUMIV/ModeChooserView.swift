import AURUMCore
import SwiftUI

struct ModeChooserView: View {
    @EnvironmentObject private var store: AurumAppStore
    @State private var entering = false
    var body: some View {
        WelcomeSpace(english:!store.language.isChinese, busy:entering, remember:Binding(
            get:{ store.rememberProductMode }, set:{ store.rememberProductMode = $0; store.persistProductModePrefs() }
        )) { personal in
            guard !entering else { return }
            entering = true
            Task {
                await store.enterProductMode(personal ? .vita : .opera)
                entering = false
            }
        }
    }
}
