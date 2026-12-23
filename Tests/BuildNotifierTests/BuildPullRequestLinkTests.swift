import XCTest
@testable import BuildNotifier

final class BuildPullRequestLinkTests: XCTestCase {
    func testOpenPullRequestWins() {
        let build = makeBuild(
            subject: "Merge pull request #281 from Delta-Exchange-Org/develop",
            pullRequests: [PullRequest(headSha: "abc123", url: "https://github.com/org/repo/pull/300")]
        )

        XCTAssertEqual(build.pullRequestUrl, "https://github.com/org/repo/pull/300")
        XCTAssertEqual(build.pullRequestNumber, 300)
    }

    func testMergeCommitSubjectLinksToTheMergedPullRequest() {
        let build = makeBuild(subject: "Merge pull request #281 from Delta-Exchange-Org/develop")

        XCTAssertEqual(build.pullRequestUrl, "https://github.com/org/repo/pull/281")
        XCTAssertEqual(build.pullRequestNumber, 281)
    }

    func testSquashMergeSubjectLinksToTheMergedPullRequest() {
        let build = makeBuild(subject: "Keep API tokens out of UserDefaults (#32)")

        XCTAssertEqual(build.pullRequestNumber, 32)
    }

    func testPullRequestReferenceMidSubjectIsIgnored() {
        let build = makeBuild(subject: "Revert the retry cap (#45) because deploys stalled")

        XCTAssertNil(build.pullRequestNumber)
    }

    func testBranchMergeSubjectHasNoPullRequest() {
        let build = makeBuild(subject: "Merge branch 'develop' into feature/DEA-632")

        XCTAssertNil(build.pullRequestUrl)
        XCTAssertNil(build.pullRequestNumber)
    }

    func testBitbucketMergeSubjectHasNoPullRequest() {
        let build = makeBuild(
            subject: "Merge pull request #281 from Delta-Exchange-Org/develop",
            vcsUrl: "https://bitbucket.org/org/repo"
        )

        XCTAssertNil(build.pullRequestUrl)
    }

    // MARK: - Deploying from a pasted link

    private let project = WatchedProject(id: "gh/org/repo", vcsType: "gh", orgName: "org", repoName: "repo")

    private func branch(for text: String, builds: [Build] = []) throws -> String {
        try PullRequestLink.branch(for: text, project: project, builds: builds)
    }

    func testBranchNamePassesThrough() throws {
        XCTAssertEqual(try branch(for: "feat/pull/300"), "feat/pull/300")
    }

    func testLinkResolvesToTheBranchOfALoadedBuild() throws {
        let build = makeBuild(
            subject: nil,
            branch: "feat/x",
            pullRequests: [PullRequest(headSha: "abc123", url: "https://github.com/org/repo/pull/300")]
        )
        for link in [
            "https://github.com/org/repo/pull/300",
            "https://github.com/Org/Repo/pull/300/files?w=1#diff",
            "github.com/org/repo/pull/300/"
        ] {
            XCTAssertEqual(try branch(for: link, builds: [build]), "feat/x", link)
        }
    }

    func testLinkResolvesWhenBuildsCarryTheOldOrganizationName() throws {
        let build = makeBuild(
            subject: nil,
            branch: "feat/x",
            pullRequests: [PullRequest(headSha: "abc123", url: "https://github.com/old-org/repo/pull/300")]
        )
        XCTAssertEqual(try branch(for: "https://github.com/org/repo/pull/300", builds: [build]), "feat/x")
    }

    func testLinkWithoutALoadedBuildUsesThePullRequestRef() throws {
        let merged = makeBuild(subject: "Merge pull request #300 from org/feat")
        let fork = makeBuild(
            subject: nil,
            branch: "pull/300",
            pullRequests: [PullRequest(headSha: "abc123", url: "https://github.com/org/repo/pull/300")]
        )
        XCTAssertEqual(try branch(for: "https://github.com/org/repo/pull/300", builds: [merged, fork]), "pull/300/head")
    }

    func testLinksThatCannotDeployAreRejected() {
        XCTAssertThrowsError(try branch(for: "https://github.com/org/other/pull/300")) {
            XCTAssertEqual($0 as? PullRequestLink.LinkError, .otherRepository("org/other"))
        }
        XCTAssertThrowsError(try branch(for: "https://github.com/org/repo/issues/300")) {
            XCTAssertEqual($0 as? PullRequestLink.LinkError, .notAPullRequest)
        }
    }

    private func makeBuild(
        subject: String?,
        branch: String = "main",
        vcsUrl: String = "https://github.com/org/repo",
        pullRequests: [PullRequest]? = nil
    ) -> Build {
        Build(
            vcsUrl: vcsUrl,
            buildUrl: "https://circleci.com/gh/org/repo/96",
            buildNum: 96,
            branch: branch,
            vcsRevision: "abc123",
            committerName: "Dev",
            committerEmail: "dev@example.com",
            authorName: "Dev",
            authorEmail: "dev@example.com",
            subject: subject,
            body: nil,
            why: "github",
            queuedAt: nil,
            startTime: nil,
            stopTime: nil,
            buildTimeMillis: nil,
            username: "org",
            reponame: "repo",
            lifecycle: "running",
            outcome: nil,
            status: "running",
            retryOf: nil,
            workflows: nil,
            pullRequests: pullRequests
        )
    }
}
