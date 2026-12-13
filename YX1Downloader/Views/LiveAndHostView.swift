import SwiftUI
import WebKit

struct LiveAndHostView: View {
    @EnvironmentObject var viewModel: AppViewModel
    @State private var searchText: String = ""
    @State private var reloadToken = UUID()

    private var filteredProperties: [HostPropertyItem] {
        if searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            return viewModel.hostProperties
        }
        return viewModel.hostProperties.filter {
            $0.key.localizedCaseInsensitiveContains(searchText) ||
            $0.value.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("即時畫面預覽 (AIT Web Preview)") {
                    if let url = URL(string: "\(AITClient.currentBaseURLString)/index.html") {
                        DashcamWebPreview(url: url, reloadToken: reloadToken)
                            .frame(height: 240)
                            .clipShape(RoundedRectangle(cornerRadius: 12))

                        HStack {
                            Text("來源：\(url.absoluteString)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("重新載入") {
                                reloadToken = UUID()
                            }
                            .font(.caption)
                        }
                    }
                }

                if !viewModel.rtspURLs.isEmpty {
                    Section("RTSP 即時串流網址（可複製至 VLC）") {
                        ForEach(viewModel.rtspURLs, id: \.self) { rtsp in
                            HStack {
                                Text(rtsp)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                Spacer()
                                Button {
                                    UIPasteboard.general.string = rtsp
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                Section("主機唯讀參數 (\(filteredProperties.count))") {
                    Button {
                        Task { await viewModel.loadHostProperties() }
                    } label: {
                        HStack {
                            Label("讀取主機全部參數", systemImage: "cpu")
                            Spacer()
                            if viewModel.isLoadingProperties {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(viewModel.isLoadingProperties)

                    if !viewModel.hostProperties.isEmpty {
                        TextField("搜尋參數名稱或數值", text: $searchText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    ForEach(filteredProperties) { item in
                        LabeledContent(item.key, value: item.value.isEmpty ? "-" : item.value)
                            .font(.caption)
                    }
                }
            }
            .navigationTitle("即時與主機")
        }
    }
}

private struct DashcamWebPreview: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.scrollView.bounces = false
        context.coordinator.lastToken = reloadToken
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastToken != reloadToken || uiView.url == nil {
            context.coordinator.lastToken = reloadToken
            uiView.load(URLRequest(url: url))
        }
    }

    final class Coordinator {
        var lastToken: UUID?
    }
}
