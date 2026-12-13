import SwiftUI

@main
struct YX1DownloaderApp: App {
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(viewModel)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var viewModel: AppViewModel
    @State private var selectedTab: Int = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            DashboardView(selectedTab: $selectedTab)
                .tabItem {
                    Label("主頁", systemImage: "antenna.radiowaves.left.and.right")
                }
                .tag(0)

            VideoBrowserView(selectedTab: $selectedTab)
                .tabItem {
                    Label("影片瀏覽", systemImage: "film.stack")
                }
                .tag(1)

            DownloadManagerView()
                .tabItem {
                    Label("下載管理", systemImage: "arrow.down.circle")
                }
                .badge(viewModel.downloadManager.remainingCount)
                .tag(2)

            LocalMediaView()
                .tabItem {
                    Label("本機媒體", systemImage: "play.rectangle.on.rectangle")
                }
                .tag(3)

            LiveAndHostView()
                .tabItem {
                    Label("即時與主機", systemImage: "video.badge.waveform")
                }
                .tag(4)
        }
    }
}
