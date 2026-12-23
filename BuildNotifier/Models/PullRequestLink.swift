import Foundation

/// A GitHub pull request URL, as copied from any tab of the pull request page.
struct PullRequestLink: Equatable {
    let slug: String
    let number: Int

    init?(_ text: String) {
        let pattern = #/^(?:https?://)?(?:www\.)?github\.com/([^/\s]+/[^/\s]+)/pull/(\d+)(?:[/?#].*)?$/#
        guard let match = text.wholeMatch(of: pattern.ignoresCase()), let number = Int(match.2) else { return nil }
        self.slug = match.1.lowercased()
        self.number = number
    }

    enum LinkError: LocalizedError, Equatable {
        case notAPullRequest
        case otherRepository(String)

        var errorDescription: String? {
            switch self {
            case .notAPullRequest: return "Enter a branch name or a GitHub pull request link"
            case .otherRepository(let slug): return "This pull request belongs to \(slug)"
            }
        }
    }

    /// The branch to deploy for a typed branch name or a pasted pull request link.
    static func branch(for text: String, project: WatchedProject, builds: [Build]) throws -> String {
        guard let link = PullRequestLink(text) else {
            guard !text.contains("://") else { throw LinkError.notAPullRequest }
            return text
        }
        guard link.slug == project.slug.lowercased() else { throw LinkError.otherRepository(link.slug) }

        // Match on the number alone: build URLs can carry the organization's name from before a rename.
        let known = builds.first { build in
            build.branch?.hasPrefix("pull/") == false
                && (build.pullRequests ?? []).contains { $0.url.flatMap(PullRequestLink.init)?.number == link.number }
        }
        return known?.branch ?? "pull/\(link.number)/head"
    }
}
