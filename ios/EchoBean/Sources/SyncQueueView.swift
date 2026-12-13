import EchoBeanCore
import SwiftUI

/// Full offline sync queue view showing pending/uploaded audio chunks (with local playback) and video clips.
struct SyncQueueView: View {
    @ObservedObject var syncManager: BonjourSyncManager
    @ObservedObject var playbackController: AudioPlaybackController

    var body: some View {
        List {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("待同步任务")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("\(syncManager.totalPendingCount) 项")
                            .font(.title2.weight(.bold))
                            .monospacedDigit()
                    }
                    Spacer()
                    Button {
                        syncManager.triggerSync()
                    } label: {
                        HStack(spacing: 6) {
                            if syncManager.isSyncing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(syncManager.isSyncing ? "同步中" : "立即同步")
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(EchoBeanTheme.teal, in: Capsule())
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(syncManager.isSyncing)
                }
                .padding(.vertical, 4)

                if let msg = syncManager.lastSyncMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let playError = playbackController.errorMessage {
                    Text(playError)
                        .font(.caption)
                        .foregroundStyle(EchoBeanTheme.coral)
                }
            }

            Section("语音切片（\(syncManager.recentAudioChunks.count)）") {
                if syncManager.recentAudioChunks.isEmpty {
                    Text("暂无语音切片记录")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(syncManager.recentAudioChunks) { chunk in
                        audioRow(chunk)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    if playbackController.isActiveLocal(chunk.chunkId) {
                                        playbackController.stop()
                                    }
                                    syncManager.removeAudioChunk(chunk.chunkId)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                }
            }

            Section("视频 / 网页链接（\(syncManager.recentClips.count)）") {
                if syncManager.recentClips.isEmpty {
                    Text("暂无视频链接记录")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(syncManager.recentClips) { clip in
                        clipRow(clip)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    syncManager.removeClip(clip.clipId)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                }
            }
        }
        .navigationTitle("离线同步队列")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("清理已完成") {
                    syncManager.pruneUploadedHistory()
                }
            }
        }
    }

    private func audioRow(_ chunk: ChunkQueueItem) -> some View {
        let localFileExists = FileManager.default.fileExists(
            atPath: chunk.fileURL(in: syncManager.audioDirectoryURL).path
        )
        let isPlaying = playbackController.isPlayingLocal(chunk.chunkId)

        return HStack(spacing: 12) {
            if localFileExists {
                Button {
                    playbackController.toggleLocalChunk(chunk, audioDirectory: syncManager.audioDirectoryURL)
                } label: {
                    Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(isPlaying ? EchoBeanTheme.coral : EchoBeanTheme.teal)
                }
                .buttonStyle(.plain)
            } else {
                Image(systemName: chunk.isHighlight ? "star.fill" : "waveform")
                    .foregroundStyle(chunk.isHighlight ? EchoBeanTheme.amber : .secondary)
                    .frame(width: 28)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("语音 \(EchoBeanTheme.formatChineseDuration(chunk.durationSec))")
                        .font(.subheadline.weight(.semibold))
                    if let label = chunk.sessionLabel, !label.isEmpty {
                        Text(label)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(EchoBeanTheme.teal.opacity(0.12), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.teal)
                    }
                    if chunk.isHighlight {
                        Text("高光")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(EchoBeanTheme.amber.opacity(0.18), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.amber)
                    }
                }

                Text("省去静音 \(EchoBeanTheme.formatChineseDuration(chunk.savedSilenceSec)) · \(EchoBeanTheme.formatLocalHHMMSS(chunk.recordedAt))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                if playbackController.isActiveLocal(chunk.chunkId) && playbackController.duration > 0 {
                    ProgressView(value: playbackController.progress(for: .localChunk(chunk.chunkId)))
                        .tint(EchoBeanTheme.teal)
                }

                if !chunk.highlightNote.isEmpty {
                    Text("笔记：\(chunk.highlightNote)")
                        .font(.caption)
                        .foregroundStyle(EchoBeanTheme.amber)
                }
                if let error = chunk.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            Spacer()
            statusBadge(chunk.status)
        }
        .padding(.vertical, 3)
    }

    private func clipRow(_ clip: ClipQueueItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: EchoBeanTheme.sourceSymbolName(clip.sourceApp))
                .foregroundStyle(EchoBeanTheme.teal)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(EchoBeanTheme.sourceDisplayName(clip.sourceApp))
                    .font(.subheadline.weight(.semibold))
                Text(clip.url)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !clip.note.isEmpty {
                    Text(clip.note)
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                if let error = clip.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }

            Spacer()
            statusBadge(clip.status)
        }
        .padding(.vertical, 3)
    }

    private func statusBadge(_ status: SyncItemStatus) -> some View {
        let (label, color): (String, Color) = {
            switch status {
            case .pending: return ("待上传", .orange)
            case .uploading: return ("上传中", EchoBeanTheme.teal)
            case .uploaded: return ("已同步", .green)
            case .failed: return ("待重试", .red)
            }
        }()

        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}
