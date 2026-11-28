/// Keeps the most recent usable committed frames for direct pixel queries.
struct CommittedPhotoViews {
    static let capacity = 6
    private var views: [CommittedPhotoView] = []

    mutating func insert(_ view: CommittedPhotoView) {
        if views.count == Self.capacity { views.removeFirst() }
        views.append(view)
    }

    func hasPhoto(_ patch: LiveCoveragePatch) -> Bool {
        views.reversed().contains { $0.hasPhoto(patch) }
    }
}
