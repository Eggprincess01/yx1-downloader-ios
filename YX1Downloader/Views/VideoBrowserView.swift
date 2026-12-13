import SwiftUI

struct VideoBrowserView: View {
    @EnvironmentObject var viewModel: AppViewModel
    @Binding var selectedTab: Int

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                filterPanel

                if viewModel.filteredVideos.isEmpty {
                    ContentUnavailableViewCompat(
                        title: viewModel.allPairedVideos.isEmpty ? "尚未載入影片清單" : "此時間範圍無符合影片",
                        subtitle: viewModel.allPairedVideos.isEmpty
                            ? "請先連上 GlobalEagle YX-1 Wi-Fi 並點擊「主頁 → 連線並重新整理」"
                            : "請調整開始／結束時間，或開啟「包含重疊影片」",
                        systemImage: "film.stack"
                    )
                } else {
                    List {
                        Section {
                            ForEach(viewModel.filteredVideos) { item in
                                VideoRowView(
                                    item: item,
                                    isSelected: viewModel.selectedIds.contains(item.id)
                                )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    toggleSelection(item.id)
                                }
                            }
                        } header: {
                            HStack {
                                Text("共 \(viewModel.filteredVideos.count) 組")
                                Spacer()
                                if viewModel.isVerifyingRear {
                                    Text("正在驗證後鏡頭...")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }

                bottomActionBar
            }
            .navigationTitle("影片瀏覽")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(viewModel.selectedIds.count == viewModel.filteredVideos.count && !viewModel.filteredVideos.isEmpty ? "取消全選" : "全選") {
                        if viewModel.selectedIds.count == viewModel.filteredVideos.count {
                            viewModel.deselectAll()
                        } else {
                            viewModel.selectAllFiltered()
                        }
                    }
                    .disabled(viewModel.filteredVideos.isEmpty)

                    Button("驗證後鏡頭") {
                        Task { await viewModel.verifyRearForFiltered() }
                    }
                    .disabled(viewModel.filteredVideos.isEmpty || viewModel.isVerifyingRear || !viewModel.isConnected)
                }
            }
        }
    }

    private var filterPanel: some View {
        VStack(spacing: 8) {
            HStack {
                Toggle("啟用時間篩選", isOn: $viewModel.isTimeFilterEnabled)
                    .font(.subheadline)
                Spacer()
                Picker("鏡頭", selection: $viewModel.cameraMode) {
                    ForEach(CameraSelectionMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.menu)
            }

            Picker("分類", selection: $viewModel.categoryFilter) {
                ForEach(VideoCategoryFilter.allCases) { cat in
                    Text(cat.rawValue).tag(cat)
                }
            }
            .pickerStyle(.segmented)

            if viewModel.isTimeFilterEnabled {
                DatePicker("開始時間", selection: $viewModel.startDate, displayedComponents: [.date, .hourAndMinute])
                    .font(.subheadline)
                DatePicker("結束時間", selection: $viewModel.endDate, displayedComponents: [.date, .hourAndMinute])
                    .font(.subheadline)
                Toggle("包含重疊區間", isOn: $viewModel.includeOverlapping)
                    .font(.caption)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    private var bottomActionBar: some View {
        HStack(spacing: 12) {
            Button {
                Task {
                    await viewModel.enqueueSelected()
                    selectedTab = 2
                }
            } label: {
                Text("下載已選 (\(viewModel.selectedIds.count))")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.selectedIds.isEmpty || viewModel.isVerifyingRear)

            Button {
                Task {
                    await viewModel.enqueueAllFiltered()
                    selectedTab = 2
                }
            } label: {
                Text("下載篩選全部 (\(viewModel.filteredVideos.count))")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.filteredVideos.isEmpty || viewModel.isVerifyingRear)
        }
        .padding()
        .background(Color(.systemBackground))
    }

    private func toggleSelection(_ id: String) {
        if viewModel.selectedIds.contains(id) {
            viewModel.selectedIds.remove(id)
        } else {
            viewModel.selectedIds.insert(id)
        }
    }
}

private struct VideoRowView: View {
    let item: PairedVideoItem
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .font(.title3)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(item.dateString) \(item.timeString)")
                        .font(.headline)
                    Spacer()
                    if let seq = item.sequenceNumber {
                        Text("#\(seq)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    if let front = item.front {
                        Label("前 \(front.formattedSize)", systemImage: "video")
                            .font(.caption)
                            .foregroundStyle(.blue)
                    }

                    switch item.rearCheckState {
                    case .unchecked:
                        Text("後：未驗證")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    case .checking:
                        Text("後：驗證中...")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    case .available:
                        if let rear = item.rear {
                            Label("後 \(rear.formattedSize)", systemImage: "video.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    case .unavailable:
                        Text("後：無檔案")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct ContentUnavailableViewCompat: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: systemImage)
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
    }
}
