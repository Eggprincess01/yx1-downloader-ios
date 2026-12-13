import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var viewModel: AppViewModel
    @Binding var selectedTab: Int

    var body: some View {
        NavigationStack {
            List {
                Section("主機連線狀態") {
                    HStack {
                        Image(systemName: viewModel.isConnected ? "checkmark.circle.fill" : "wifi.exclamationmark")
                            .foregroundColor(viewModel.isConnected ? .green : .orange)
                            .font(.title2)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(viewModel.connectionStatusText)
                                .font(.headline)
                            HStack(spacing: 6) {
                                Text("主機 IP：")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                TextField("192.72.1.1", text: $viewModel.hostIP)
                                    .font(.caption.monospaced())
                                    .keyboardType(.numbersAndPunctuation)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        Spacer()
                        if viewModel.isCheckingConnection || viewModel.isLoadingList || viewModel.isDiscoveringIP {
                            ProgressView()
                        }
                    }

                    Button {
                        Task { await viewModel.autoDetectIP() }
                    } label: {
                        Label("自動偵測目前 Wi-Fi 記錄器 IP", systemImage: "dot.radiowaves.left.and.right")
                    }
                    .disabled(viewModel.isDiscoveringIP || viewModel.isCheckingConnection)

                    Button {
                        Task { await viewModel.connectAndLoadVideos() }
                    } label: {
                        Label(
                            viewModel.isLoadingList ? "讀取清單中（\(viewModel.loadedVideoCount) 筆）..." : "連線並重新整理影片清單",
                            systemImage: "arrow.clockwise"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isCheckingConnection || viewModel.isLoadingList)

                    if let error = viewModel.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if viewModel.allPairedVideos.isEmpty, let debugPreview = viewModel.rawDirDebugPreview {
                        DisclosureGroup("除錯：主機原始回應預覽") {
                            Text(debugPreview)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                        .font(.caption)
                    }
                }

                Section("系統概況") {
                    LabeledContent("前鏡頭影片總數", value: "\(viewModel.allPairedVideos.count) 部")
                    LabeledContent("目前篩選數量", value: "\(viewModel.filteredVideos.count) 組")
                    LabeledContent(
                        "即時下載速度",
                        value: String(format: "%.2f MB/s", viewModel.downloadManager.totalSpeedBytesPerSec / 1_048_576.0)
                    )
                    LabeledContent("手機剩餘空間", value: viewModel.freeDiskSpaceText)
                }

                Section("快速任務與工具") {
                    Button {
                        viewModel.applyPreset20261212()
                        selectedTab = 1
                    } label: {
                        Label("套用 2026/12/12 00:00~02:00 篩選", systemImage: "calendar.badge.clock")
                    }

                    Button {
                        selectedTab = 2
                    } label: {
                        HStack {
                            Label("前往下載管理", systemImage: "arrow.down.circle")
                            Spacer()
                            Text("剩餘 \(viewModel.downloadManager.remainingCount) 筆")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("P1 協議與效能探測（唯讀）") {
                    Button {
                        Task { await viewModel.runHTTPRangeProbe() }
                    } label: {
                        HStack {
                            Label("測試 HTTP Range (bytes=0-1023)", systemImage: "speedometer")
                            Spacer()
                            if viewModel.isProbingRange {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(viewModel.isProbingRange)

                    if let probe = viewModel.rangeProbeResult {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(probe.message)
                                .font(.caption)
                                .foregroundStyle(probe.supportsRange ? .green : .secondary)
                            if let cr = probe.contentRange {
                                Text("Content-Range: \(cr)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let ar = probe.acceptRanges {
                                Text("Accept-Ranges: \(ar)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("儲存位置說明") {
                    Text("影片將以原始 TS 格式串流儲存至：\n「檔案」App → 我的 iPhone → YX-1 下載器 → YX-1 / 日期 / Front & Rear")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("YX-1 下載器")
        }
    }
}
