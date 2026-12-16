import SwiftUI

extension View {
    @ViewBuilder func floatingControl(tint: Color, clear: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if clear { glassEffect(.clear.interactive(),in:Circle()) }
            else { glassEffect(.regular.tint(tint).interactive(),in:Circle()) }
        } else {
            background(Color(uiColor:.secondarySystemGroupedBackground).opacity(0.94),in:Circle())
                .background(tint,in:Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.12)))
        }
    }
}

struct InlineRemoval: View {
    let title: String
    let action: String
    let cancel: () -> Void
    let confirm: () -> Void
    var body: some View {
        VStack(alignment:.leading,spacing:9) {
            Divider()
            Text(title).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            ViewThatFits(in:.horizontal) {
                HStack { Spacer(); actions }.fixedSize(horizontal:true,vertical:false)
                VStack(alignment:.leading) { actions }
            }
        }.padding(.vertical,5).transition(.opacity)
    }
    @ViewBuilder private var actions: some View {
        Button("Отмена",action:cancel).buttonStyle(.bordered)
        Button(action,role:.destructive,action:confirm).buttonStyle(.borderedProminent).tint(.red)
    }
}

extension Root {
    func page<Content:View>(@ViewBuilder content: () -> Content) -> some View {
        NavigationStack { content() }
            .safeAreaInset(edge:.bottom,alignment:.trailing,spacing:0) {
                Button { showSupport = true } label: {
                    Image(systemName:"headphones")
                        .font(.system(size:23,weight:.semibold))
                        .foregroundStyle(Color.primary)
                        .shadow(color:Color(uiColor:.systemBackground).opacity(0.8),radius:2)
                        .frame(width:54,height:54).contentShape(Circle())
                        .floatingControl(tint:accent.opacity(0.1),clear:true)
                }.buttonStyle(.plain)
                 .accessibilityLabel("Поддержка").accessibilityIdentifier("tab.support")
                 .padding(.trailing,18).padding(.bottom,9)
            }
    }
}
