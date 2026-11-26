import SwiftUI

/// Выбор файлов торрента: дерево директорий, чекбоксы, выбор всего/ничего.
struct TorrentSelectionView: View {
    @ObservedObject var viewModel: LinkDownloadViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L10n.t("Contents"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("Select All")) {
                    viewModel.selectAllTorrentFiles()
                }
                .controlSize(.mini)
                Button(L10n.t("Deselect All")) {
                    viewModel.selectNoTorrentFiles()
                }
                .controlSize(.mini)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(viewModel.torrentTree) { node in
                        TorrentNodeRow(node: node, viewModel: viewModel, depth: 0)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 210)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.5))
            )

            HStack {
                Text(L10n.f("Selected: %@", ItemCountFormatter.string(viewModel.torrentSelectedCount)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(FileSizeFormatter.string(for: viewModel.torrentSelectedSize))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct TorrentNodeRow: View {
    let node: TorrentTreeNode
    @ObservedObject var viewModel: LinkDownloadViewModel
    let depth: Int

    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                if node.isDirectory {
                    Button {
                        expanded.toggle()
                    } label: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .frame(width: 10)
                    }
                    .buttonStyle(.plain)
                } else {
                    Color.clear.frame(width: 10)
                }

                Button {
                    viewModel.toggleTorrentNode(node)
                } label: {
                    Image(systemName: selectionIcon)
                        .foregroundStyle(selectionColor)
                }
                .buttonStyle(.plain)
                .help(node.isDirectory ? L10n.t("Select folder") : L10n.t("Select file"))

                Image(systemName: node.isDirectory ? "folder" : "doc")
                    .foregroundStyle(node.isDirectory ? Color.accentColor : Color.secondary)
                    .font(.caption)

                Text(node.name)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 6)

                Text(FileSizeFormatter.string(for: node.totalSize))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            .padding(.leading, CGFloat(depth) * 15)
            .padding(.trailing, 6)
            .padding(.vertical, 1)

            if node.isDirectory, expanded {
                ForEach(node.children) { child in
                    TorrentNodeRow(
                        node: child,
                        viewModel: viewModel,
                        depth: depth + 1
                    )
                }
            }
        }
    }

    private var selectionIcon: String {
        switch viewModel.nodeSelectionState(node) {
        case .all: "checkmark.square.fill"
        case .partial: "minus.square.fill"
        case .none: "square"
        }
    }

    private var selectionColor: Color {
        viewModel.nodeSelectionState(node) == .none ? .secondary : .accentColor
    }
}
