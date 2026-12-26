import SwiftUI

/// Bottom sheet grouping books by narrator, narrators with the most books first.
/// Same cards as the genre sheet; picking one filters the library to that narrator.
struct NarratorBrowseSheet: View {
    @EnvironmentObject var libraryVM: LibraryViewModel
    @Environment(\.dismiss) private var dismiss

    /// Built once when the sheet opens: grouping splits every book's narrator names
    @State private var groups: [(name: String, books: [Book])] = []

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    /// Up to four covers, books with real art first
    private func covers(for books: [Book]) -> [UIImage] {
        let ordered = books.filter { $0.coverArtData != nil } + books.filter { $0.coverArtData == nil }
        return ordered.prefix(4).map { $0.thumbnailImage }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(groups, id: \.name) { group in
                        Button {
                            libraryVM.selectedNarrator = group.name
                            dismiss()
                        } label: {
                            GenreCardView(
                                genre: group.name,
                                bookCount: group.books.count,
                                covers: covers(for: group.books),
                                isSelected: libraryVM.selectedNarrator == group.name
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .overlay {
                if groups.isEmpty {
                    ContentUnavailableView("No Narrators Yet", systemImage: "person.wave.2",
                                           description: Text("Narrators appear as Bookdrive reads your files."))
                }
            }
            .navigationTitle("Narrators")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if libraryVM.selectedNarrator != nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Show All") {
                            libraryVM.selectedNarrator = nil
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                groups = LibraryViewModel.narratorGroups(libraryVM.books)
            }
        }
    }
}
