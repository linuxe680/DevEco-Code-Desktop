import SwiftUI

/// Inline change summary pinned under the assistant reply that produced it.
/// Mirrors Codex's compact file-change card: heading, +/- totals, the first
/// three files, a "show more" row, and the two recovery actions.
struct FileChangeCard: View {
    let summary: FileChangeSummary
    var onRevert: () -> Void
    var onShowChanges: () -> Void

    @State private var showAll = false

    private var visibleFiles: [FileDiff] {
        showAll ? summary.files : Array(summary.files.prefix(3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.subtleFill)
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(String(
                        format: NSLocalizedString("Edited %lld files", comment: "inline file change card"),
                        summary.fileCount
                    ))
                    .font(.system(size: 13, weight: .semibold))
                    HStack(spacing: 5) {
                        Text("+\(summary.totalAdditions)")
                            .foregroundStyle(Theme.diffAdded)
                        Text("-\(summary.totalDeletions)")
                            .foregroundStyle(Theme.diffRemoved)
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                }

                Spacer(minLength: 8)

                Button(action: onRevert) {
                    HStack(spacing: 3) {
                        Text(NSLocalizedString("Undo", comment: "inline file change card"))
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(NSLocalizedString("Revert the changes in this session", comment: "inline file change card"))

                Button(action: onShowChanges) {
                    Text(NSLocalizedString("View changes", comment: "inline file change card"))
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .background(Theme.chipFill, in: Capsule())
                .overlay(Capsule().stroke(Theme.hairline))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                ForEach(visibleFiles) { file in
                    HStack(spacing: 8) {
                        Text(file.file)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text("+\(file.safeAdditions)")
                            .foregroundStyle(Theme.diffAdded)
                        Text("-\(file.safeDeletions)")
                            .foregroundStyle(Theme.diffRemoved)
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                }

                if summary.files.count > 3 {
                    Button {
                        showAll.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(String(
                                format: NSLocalizedString("Show %lld more files", comment: "inline file change card"),
                                summary.files.count - 3
                            ))
                            Image(systemName: showAll ? "chevron.up" : "chevron.down")
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                }
            }
            .padding(.vertical, 4)
        }
        .background(Theme.refinedCardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.hairline)
        )
    }
}
