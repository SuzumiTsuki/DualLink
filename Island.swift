import SwiftUI
import WidgetKit
import ActivityKit

@main struct LinkWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LinkAttributes.self) { context in
            HStack {
                Image(systemName: "link.circle.fill").font(.largeTitle).foregroundStyle(.mint)
                VStack(alignment: .leading) {
                    Text("DualLink").font(.headline)
                    Text(context.isStale ? "等待刷新" : context.state.status).font(.subheadline)
                }
                Spacer()
                Text(context.state.power).monospacedDigit()
            }.padding().activityBackgroundTint(.black).foregroundStyle(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Label("DualLink",systemImage:"link").foregroundStyle(.mint) }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.power) }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Text(context.isStale ? "等待刷新" : context.state.status)
                        Spacer()
                        Text("收发 \(context.state.total) 条").foregroundStyle(.secondary)
                    }.padding(.horizontal)
                }
            } compactLeading: {
                Image(systemName:context.isStale ? "clock" : "link").foregroundStyle(.mint)
            } compactTrailing: {
                Text(context.isStale ? "…" : context.state.power).font(.caption2)
            } minimal: {
                Image(systemName:context.isStale ? "clock" : "link").foregroundStyle(.mint)
            }
        }
    }
}
