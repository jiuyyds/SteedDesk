import SwiftUI

struct DeskNavigation<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 16, macOS 13, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }
                #if os(iOS)
                .navigationViewStyle(.stack)
                #endif
        }
    }
}

#if os(macOS)
typealias DeskLabeledContent = LabeledContent
#else
struct DeskLabeledContent<Content: View>: View {
    let title: LocalizedStringKey
    let content: Content

    init(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    init(_ title: LocalizedStringKey, value: String) where Content == Text {
        self.init(title) { Text(value) }
    }

    var body: some View {
        if #available(iOS 16, *) {
            LabeledContent(title) { content }
        } else {
            HStack {
                Text(title)
                Spacer()
                content.foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }.accessibilityElement(children: .combine)
        }
    }
}
#endif

struct DeskCountdown: View {
    let until: Date

    var body: some View {
        Group {
            if #available(iOS 16, macOS 13, *) {
                Text(timerInterval: Date.distantPast...until, countsDown: true)
            } else {
                Text(until, style: .timer)
            }
        }
        .monospacedDigit()
        .multilineTextAlignment(.trailing)
    }
}

extension View {
    @ViewBuilder func deskFormStyle() -> some View {
        if #available(iOS 16, macOS 13, *) {
            formStyle(.grouped)
        } else {
            self
        }
    }

    @ViewBuilder func dismissKeyboardOnScroll() -> some View {
        if #available(iOS 16, macOS 13, *) {
            scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }
}
