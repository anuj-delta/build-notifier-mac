import SwiftUI

struct DeployBranchOverlay: View {
    let project: WatchedProject
    let appState: AppState
    let onDismiss: () -> Void

    private enum Field {
        case branch
    }

    @State private var branch: String
    @State private var env: DeployEnvironment = .devnet
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @FocusState private var focusedField: Field?
    @Namespace private var envSelection

    init(
        project: WatchedProject,
        branch: String = "",
        appState: AppState,
        onDismiss: @escaping () -> Void
    ) {
        self.project = project
        self.appState = appState
        self.onDismiss = onDismiss
        _branch = State(initialValue: branch)
    }

    private var input: String {
        branch.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var resolvedBranch: Result<String, Error> {
        Result {
            try PullRequestLink.branch(
                for: input,
                project: project,
                builds: appState.buildsByProject[project.slug] ?? []
            )
        }
    }

    private var canDeploy: Bool {
        guard !input.isEmpty, !isSubmitting, case .success = resolvedBranch else { return false }
        return true
    }

    var body: some View {
        ZStack {
            ModalScrim(isDismissable: !isSubmitting, onDismiss: onDismiss)

            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AppChrome.accent)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(AppChrome.accent.opacity(0.14)))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Deploy a Branch")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AppChrome.text)

                        Text("\(project.orgName)/\(project.repoName)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AppChrome.textMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        field(label: "Branch", field: .branch, hint: "or pull request link") {
                            TextField("feature/my-branch", text: $branch)
                                .focused($focusedField, equals: .branch)
                                .onSubmit { if canDeploy { deploy() } }
                        }
                        resolvedBranchLabel
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        fieldHeader(label: "Environment", hint: "pipeline parameter · env")
                        environmentSelector
                    }
                }

                if let message = errorMessage ?? successMessage {
                    statusBanner(message: message, isError: errorMessage != nil)
                }

                HStack(spacing: 10) {
                    Button("Cancel") { onDismiss() }
                        .buttonStyle(ModalActionButtonStyle(kind: .secondary))
                        .disabled(isSubmitting)

                    Button {
                        deploy()
                    } label: {
                        HStack(spacing: 6) {
                            if isSubmitting {
                                ProgressView().controlSize(.small)
                            }
                            Text(isSubmitting ? "Deploying" : "Deploy")
                        }
                    }
                    .buttonStyle(ModalActionButtonStyle(kind: .primary))
                    .disabled(!canDeploy)
                }
            }
            .padding(20)
            .modalSurface(width: 324)
        }
        .task {
            focusedField = .branch
            await placeCaretAfterBranch()
        }
    }

    @ViewBuilder
    private var resolvedBranchLabel: some View {
        switch resolvedBranch {
        case .success(let name) where name != input:
            Text("Deploys \(name)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppChrome.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(name)
        case .failure(let error):
            Text(error.localizedDescription)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppChrome.danger)
                .fixedSize(horizontal: false, vertical: true)
        default:
            EmptyView()
        }
    }

    /// AppKit selects the whole string when a text field takes focus, and a prefilled branch is
    /// there to extend, not to replace. The field editor becomes first responder a beat after the
    /// focus assignment, so wait for it.
    private func placeCaretAfterBranch() async {
        guard !branch.isEmpty else { return }
        for _ in 0..<10 {
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                editor.selectedRange = NSRange(location: editor.string.count, length: 0)
                return
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    @ViewBuilder
    private func field(
        label: String,
        field: Field,
        hint: String? = nil,
        @ViewBuilder content: () -> some View
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: AppChrome.radiusSmall, style: .continuous)
        let isFocused = focusedField == field

        VStack(alignment: .leading, spacing: 6) {
            fieldHeader(label: label, hint: hint)

            content()
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(AppChrome.text)
                .disabled(isSubmitting)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(shape.fill(AppChrome.glassPanel))
                .overlay(shape.strokeBorder(isFocused ? AppChrome.accent.opacity(0.9) : AppChrome.glassStroke, lineWidth: 1))
                .animation(.easeOut(duration: 0.12), value: isFocused)
        }
    }

    @ViewBuilder
    private func fieldHeader(label: String, hint: String?) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AppChrome.text)
            if let hint {
                Text(hint)
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(AppChrome.textMuted)
            }
        }
    }

    private var environmentSelector: some View {
        let shape = RoundedRectangle(cornerRadius: AppChrome.radiusSmall, style: .continuous)
        return HStack(spacing: 4) {
            ForEach(DeployEnvironment.allCases, id: \.self) { option in
                let isSelected = env == option
                Button {
                    env = option
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: option.badgeIcon)
                            .font(.system(size: 8, weight: .semibold))
                        Text(option.label)
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(isSelected ? option.badgeColor : AppChrome.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: AppChrome.radiusSmall - 3, style: .continuous)
                                .fill(option.badgeColor.opacity(0.15))
                                .matchedGeometryEffect(id: "envSegment", in: envSelection)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
            }
        }
        .padding(3)
        .background(shape.fill(AppChrome.glassPanel))
        .overlay(shape.strokeBorder(AppChrome.glassStroke, lineWidth: 1))
        .animation(Motion.spring, value: env)
        .disabled(isSubmitting)
    }

    @ViewBuilder
    private func statusBanner(message: String, isError: Bool) -> some View {
        let tint = isError ? AppChrome.danger : AppChrome.accent
        HStack(spacing: 7) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: AppChrome.radiusSmall, style: .continuous)
                .fill(tint.opacity(0.12))
        )
    }

    private func deploy() {
        guard canDeploy, let branchName = try? resolvedBranch.get() else { return }
        let envName = env.rawValue
        focusedField = nil
        isSubmitting = true
        errorMessage = nil
        successMessage = nil

        Task {
            do {
                let pipeline = try await appState.triggerDeployment(
                    project: project,
                    branch: branchName,
                    env: envName
                )
                successMessage = "Triggered pipeline #\(pipeline.number)"
                try? await Task.sleep(nanoseconds: 1_100_000_000)
                onDismiss()
            } catch {
                isSubmitting = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
